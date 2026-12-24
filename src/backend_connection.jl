"""
WebSocket connection to the AIVory backend.
"""

const MAX_QUEUE = 100
const MAX_BACKOFF = 60

mutable struct BackendConnection
    config::AgentConfig
    ws::Union{HTTP.WebSockets.WebSocket, Nothing}
    authenticated::Bool
    reconnect_attempts::Int
    message_queue::Vector{String}
    connected::Bool
    receiver_task::Union{Task, Nothing}
    stopped::Bool
    queue_lock::ReentrantLock
    send_lock::ReentrantLock
end

function BackendConnection(config::AgentConfig)
    BackendConnection(config, nothing, false, 0, String[], false, nothing, false,
                      ReentrantLock(), ReentrantLock())
end

"""
    connect!(conn::BackendConnection)

Starts the connection task. It reconnects until `disconnect!` or a rejected key.
"""
function connect!(conn::BackendConnection)
    if conn.receiver_task !== nothing && !istaskdone(conn.receiver_task)
        return
    end

    conn.stopped = false
    conn.receiver_task = @async run_connection!(conn)

    # Wait briefly for connection to establish
    sleep(0.5)
end

function run_connection!(conn::BackendConnection)
    while !conn.stopped
        try
            HTTP.WebSockets.open(conn.config.backend_url;
                headers = ["Authorization" => "Bearer $(conn.config.api_key)"],
                connect_timeout = 10, retry = false) do ws
                conn.ws = ws
                conn.connected = true

                if conn.config.debug
                    @info "[AIVory Monitor] WebSocket connected"
                end

                # Authenticate
                authenticate!(conn)

                for msg in ws
                    handle_message!(conn, String(msg))
                    conn.stopped && break
                end
            end
        catch e
            if conn.config.debug
                @warn "[AIVory Monitor] Connection error: $e"
            end
        end

        conn.ws = nothing
        conn.connected = false
        conn.authenticated = false
        wait_before_reconnect(conn)
    end
end

function wait_before_reconnect(conn::BackendConnection)
    conn.stopped && return

    delay = min(2^min(conn.reconnect_attempts, 6), MAX_BACKOFF)
    conn.reconnect_attempts += 1

    if conn.config.debug
        @info "[AIVory Monitor] Reconnecting in $(delay)s (attempt $(conn.reconnect_attempts))"
    end

    timedwait(() -> conn.stopped, Float64(delay); pollint = 0.1)
end

"""
    disconnect!(conn::BackendConnection)

Disconnects from the backend.
"""
function disconnect!(conn::BackendConnection)
    conn.stopped = true
    conn.authenticated = false

    ws = conn.ws
    if ws !== nothing
        @async try
            close(ws)
        catch
        end
    end

    task = conn.receiver_task
    if task !== nothing && task !== current_task()
        timedwait(() -> istaskdone(task), 1.0; pollint = 0.05)
    end
    conn.connected = false

    if conn.config.debug
        @info "[AIVory Monitor] Disconnected"
    end
end

"""
    flush_connection!(conn, timeout)

Waits until all queued messages are sent. Returns false if some are still queued.
"""
function flush_connection!(conn::BackendConnection, timeout::Real)::Bool
    isempty(conn.message_queue) && return true
    timedwait(() -> isempty(conn.message_queue) || conn.stopped, Float64(timeout); pollint = 0.02)
    return isempty(conn.message_queue)
end

"""
    send_exception!(conn::BackendConnection, capture::Dict)

Sends an exception to the backend.
"""
function send_exception!(conn::BackendConnection, capture::Dict)
    payload = Dict{String, Any}()
    # Copy capture fields
    for (k, v) in capture
        payload[string(k)] = v
    end
    # Add our fields (these take precedence)
    payload["agent_id"] = conn.config.agent_id
    payload["environment"] = conn.config.environment
    payload["runtime"] = "julia"
    payload["runtime_info"] = get_runtime_info(conn.config)

    message = Dict{String, Any}(
        "type" => "exception",
        "payload" => payload,
        "timestamp" => round(Int, time() * 1000)
    )

    if conn.config.debug
        @info "[AIVory Monitor] Sending exception payload with runtime=$(payload["runtime"])"
    end

    message["payload"] = scrub(payload)
    send!(conn, JSON3.write(message))
end

"""
    send_breakpoint_hit!(conn::BackendConnection, breakpoint_id::String, data::Dict)

Sends a breakpoint hit event to the backend.
"""
function send_breakpoint_hit!(conn::BackendConnection, breakpoint_id::String, data::Dict)
    payload = Dict{String, Any}()
    for (k, v) in data
        payload[string(k)] = v
    end
    payload["breakpoint_id"] = breakpoint_id
    payload["agent_id"] = conn.config.agent_id
    send!(conn, "breakpoint_hit", payload)
end

function authenticate!(conn::BackendConnection)
    auth_message = Dict{String, Any}(
        "type" => "register",
        "payload" => Dict{String, Any}(
            "api_key" => conn.config.api_key,
            "agent_id" => conn.config.agent_id,
            "hostname" => conn.config.hostname,
            "runtime" => "julia",
            "runtime_version" => string(VERSION),
            "agent_version" => "0.2.0",
            "environment" => conn.config.environment
        ),
        "timestamp" => round(Int, time() * 1000)
    )

    if conn.ws !== nothing && conn.connected
        try
            HTTP.WebSockets.send(conn.ws, JSON3.write(auth_message))
        catch e
            if conn.config.debug
                @warn "[AIVory Monitor] Auth send error: $e"
            end
        end
    end
end

function handle_message!(conn::BackendConnection, data::String)
    try
        message = JSON3.read(data)

        if conn.config.debug
            @info "[AIVory Monitor] Received: $(get(message, :type, "unknown"))"
        end

        msg_type = get(message, :type, nothing)

        if msg_type == "heartbeat_ack"
            # Known message, nothing to do
        elseif msg_type == "registered"
            conn.authenticated = true
            conn.reconnect_attempts = 0
            if conn.config.debug
                @info "[AIVory Monitor] Agent registered"
            end
            start_heartbeat!(conn)
            @async send_queued!(conn)
        elseif msg_type == "error"
            payload = get(message, :payload, Dict())
            error_code = get(payload, :code, "")
            @error "[AIVory Monitor] Backend error: $(get(payload, :message, "unknown"))"

            # Auth errors are not recoverable - stop reconnecting
            if error_code == "auth_error" || error_code == "invalid_api_key"
                @error "[AIVory Monitor] Authentication failed, disabling reconnect"
                disconnect!(conn)
            end
        end
    catch e
        if conn.config.debug
            @error "[AIVory Monitor] Failed to parse message: $e"
        end
    end
end

function send!(conn::BackendConnection, msg_type::String, payload::Dict)
    message = Dict{String, Any}(
        "type" => msg_type,
        "payload" => scrub(payload),
        "timestamp" => round(Int, time() * 1000)
    )
    send!(conn, JSON3.write(message))
end

function send!(conn::BackendConnection, message::String)
    lock(conn.queue_lock) do
        push!(conn.message_queue, message)
        length(conn.message_queue) > MAX_QUEUE && popfirst!(conn.message_queue)
    end
    conn.authenticated && @async send_queued!(conn)
    return
end

# A message leaves the queue only after it was sent.
function send_queued!(conn::BackendConnection)
    lock(conn.send_lock) do
        while conn.authenticated
            ws = conn.ws
            ws === nothing && break
            message = lock(conn.queue_lock) do
                isempty(conn.message_queue) ? nothing : first(conn.message_queue)
            end
            message === nothing && break
            try
                HTTP.WebSockets.send(ws, message)
            catch e
                if conn.config.debug
                    @warn "[AIVory Monitor] Send error: $e"
                end
                break
            end
            lock(conn.queue_lock) do
                if !isempty(conn.message_queue) && first(conn.message_queue) === message
                    popfirst!(conn.message_queue)
                end
            end
        end
    end
end

"""
    start_heartbeat!(conn::BackendConnection)

Starts an async task that sends a heartbeat every 30 seconds. It ends with its connection.
"""
function start_heartbeat!(conn::BackendConnection)
    ws = conn.ws
    @async while true
        sleep(30)
        (conn.stopped || conn.ws !== ws) && break
        message = Dict{String, Any}(
            "type" => "heartbeat",
            "payload" => Dict{String, Any}(
                "timestamp" => round(Int, time() * 1000),
                "agent_id" => conn.config.agent_id
            ),
            "timestamp" => round(Int, time() * 1000)
        )
        try
            lock(() -> HTTP.WebSockets.send(ws, JSON3.write(message)), conn.send_lock)
        catch e
            if conn.config.debug
                @warn "[AIVory Monitor] Heartbeat error: $e"
            end
            break
        end
    end
end
