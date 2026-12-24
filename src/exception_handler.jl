"""
Exception capture and reporting for Julia runtime.
"""

const MAX_VALUES = 1000

struct StackFrame
    method_name::String
    file_name::Union{String, Nothing}
    file_path::Union{String, Nothing}
    line_number::Union{Int, Nothing}
    is_native::Bool
end

mutable struct ExceptionHandler
    config::AgentConfig
    connection::BackendConnection
    installed::Bool
    captured::Vector{Tuple{Any, String}}
end

function ExceptionHandler(config::AgentConfig, connection::BackendConnection)
    ExceptionHandler(config, connection, false, Tuple{Any, String}[])
end

"""
    install!(handler::ExceptionHandler)

Installs the exception handler.
Julia has no global exception handler. An uncaught error of a script is read
at process exit (`report_uncaught`).
"""
function install!(handler::ExceptionHandler)
    if handler.installed
        return
    end

    handler.installed = true

    if handler.config.debug
        @info "[AIVory Monitor] Exception handlers installed"
    end
end

"""
    uninstall!(handler::ExceptionHandler)

Uninstalls the exception handler.
"""
function uninstall!(handler::ExceptionHandler)
    if !handler.installed
        return
    end

    handler.installed = false
end

"""
    capture(handler::ExceptionHandler, error, context, local_vars)

Capture an exception with optional local variables.
"""
function capture(handler::ExceptionHandler, error,
                 context::Union{Dict, Nothing}=nothing,
                 local_vars::Union{Dict, Nothing}=nothing;
                 backtrace=catch_backtrace())
    try
        if !should_sample(handler.config)
            return
        end

        capture_data = create_capture(handler, error, context, backtrace)

        # Capture provided local variables
        if local_vars !== nothing
            capture_data["local_variables"] = capture_variables(handler, local_vars)
        end

        push!(handler.captured, (error, capture_data["fingerprint"]))
        length(handler.captured) > 100 && popfirst!(handler.captured)

        send_exception!(handler.connection, capture_data)

        if handler.config.debug
            @info "[AIVory Monitor] Captured exception: $(typeof(error))"
        end
    catch e
        if handler.config.debug
            @warn "[AIVory Monitor] Capture error: $e"
        end
    end
    return
end

"""
    report_uncaught(handler::ExceptionHandler, stack)

Captures the error that ends the process, if it was not captured before.
"""
function report_uncaught(handler::ExceptionHandler, stack)
    isempty(stack) && return
    error, bt = last(stack)
    error isa LoadError && (error = error.error)
    error isa InterruptException && return

    fingerprint = calculate_fingerprint(error, parse_stack_trace(error, bt))
    any(c -> c[1] === error && c[2] == fingerprint, handler.captured) && return

    capture(handler, error; backtrace=bt)
end

function create_capture(handler::ExceptionHandler, error,
                       context::Union{Dict, Nothing}=nothing,
                       backtrace=catch_backtrace())::Dict{String, Any}
    stack_trace = parse_stack_trace(error, backtrace)
    fingerprint = calculate_fingerprint(error, stack_trace)

    merged_context = merge(
        get_custom_context(handler.config),
        context !== nothing ? Dict{String, Any}(string(k) => v for (k, v) in context) : Dict{String, Any}(),
        Dict{String, Any}("user" => get_user(handler.config))
    )

    return Dict{String, Any}(
        "id" => string(uuid4()),
        "exception_type" => string(typeof(error)),
        "message" => sprint(showerror, error),
        "fingerprint" => fingerprint,
        "stack_trace" => [frame_to_dict(f) for f in stack_trace],
        "local_variables" => Dict{String, Any}(),
        "context" => merged_context,
        "captured_at" => Dates.format(now(UTC), "yyyy-mm-ddTHH:MM:SS.sssZ")
    )
end

function frame_to_dict(frame::StackFrame)::Dict{String, Any}
    d = Dict{String, Any}(
        "methodName" => frame.method_name,
        "isNative" => frame.is_native
    )
    frame.file_name !== nothing && (d["fileName"] = frame.file_name)
    frame.file_path !== nothing && (d["filePath"] = frame.file_path)
    frame.line_number !== nothing && (d["lineNumber"] = frame.line_number)
    return d
end

function capture_variables(handler::ExceptionHandler, vars::AbstractDict, depth::Int=0,
                           budget::Ref{Int}=Ref(MAX_VALUES))::Dict{String, Any}
    result = Dict{String, Any}()

    for (name, value) in vars
        budget[] <= 0 && break
        result[string(name)] = capture_value_to_dict(handler, string(name), value, depth, budget)
    end

    return result
end

function capture_value_to_dict(handler::ExceptionHandler, name::String, value, depth::Int,
                               budget::Ref{Int}=Ref(MAX_VALUES))::Dict{String, Any}
    config = handler.config
    budget[] -= 1

    captured = Dict{String, Any}(
        "name" => name,
        "type" => string(typeof(value)),
        "value" => "",
        "isNull" => value === nothing,
        "isTruncated" => false
    )

    if value === nothing
        captured["value"] = "nothing"
        return captured
    end

    if value isa Bool || value isa Number
        captured["value"] = string(value)
    elseif value isa AbstractString
        if length(value) > config.max_string_length
            captured["value"] = first(value, config.max_string_length)
            captured["isTruncated"] = true
        else
            captured["value"] = value
        end
    elseif value isa Function
        captured["type"] = "Function"
        captured["value"] = "[Function: $(nameof(value))]"
    elseif value isa Symbol
        captured["type"] = "Symbol"
        captured["value"] = string(value)
    elseif value isa AbstractArray
        captured["type"] = "Array"
        captured["arrayLength"] = length(value)
        captured["value"] = "$(typeof(value))($(length(value)))"

        if depth < config.max_capture_depth && length(value) <= config.max_collection_size
            elements = Any[]
            for (i, item) in enumerate(value)
                budget[] <= 0 && break
                push!(elements, capture_value_to_dict(handler, "[$i]", item, depth + 1, budget))
            end
            captured["arrayElements"] = elements
        end
    elseif value isa AbstractDict
        captured["type"] = "Dict"
        captured["value"] = "Dict($(length(value)) entries)"

        if depth < config.max_capture_depth
            children = Dict{String, Any}()
            for (k, v) in Iterators.take(value, config.max_collection_size)
                budget[] <= 0 && break
                children[string(k)] = capture_value_to_dict(handler, string(k), v, depth + 1, budget)
            end
            if !isempty(children)
                captured["children"] = children
            end
        end
    elseif value isa Exception
        captured["type"] = string(typeof(value))
        captured["value"] = sprint(showerror, value)
    else
        # Struct or other complex type
        captured["type"] = string(typeof(value))
        # The type name only: repr would run show methods of the host
        captured["value"] = string(nameof(typeof(value)))

        if depth < config.max_capture_depth && isstructtype(typeof(value))
            children = Dict{String, Any}()
            for field in fieldnames(typeof(value))
                budget[] <= 0 && break
                try
                    field_val = getfield(value, field)
                    children[string(field)] = capture_value_to_dict(handler, string(field), field_val, depth + 1, budget)
                catch
                end
            end
            if !isempty(children)
                captured["children"] = children
            end
        end
    end

    return captured
end

function parse_stack_trace(error, raw=catch_backtrace())::Vector{StackFrame}
    frames = StackFrame[]

    try
        bt = raw
        if isempty(bt)
            bt = backtrace()
        end

        for frame in stacktrace(bt)
            func_name = string(frame.func)
            file = string(frame.file)
            line = frame.line

            # Determine if native
            is_native = startswith(file, "boot.jl") ||
                       startswith(file, "loading.jl") ||
                       contains(file, "julia/base")

            push!(frames, StackFrame(
                func_name,
                basename(file),
                file,
                line,
                is_native
            ))

            if length(frames) >= 50
                break
            end
        end
    catch e
        # Fallback: create minimal frame
        push!(frames, StackFrame(
            string(typeof(error)),
            nothing,
            nothing,
            nothing,
            false
        ))
    end

    return frames
end

function calculate_fingerprint(error, stack_trace::Vector{StackFrame})::String
    parts = [string(typeof(error))]

    added = 0
    for frame in stack_trace
        if added >= 5
            break
        end
        if frame.is_native
            continue
        end

        line_num = frame.line_number !== nothing ? frame.line_number : 0
        push!(parts, "$(frame.method_name):$(line_num)")
        added += 1
    end

    return bytes2hex(sha256(join(parts, ":")))[1:16]
end
