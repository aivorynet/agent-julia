"""
Removes secrets before data leaves the process.
"""

const HIDDEN = "[hidden]"

const SECRET_NAME = r"pass(word|wd|phrase)?$|pwd|secret|token|api_?key|access_?key|private_?key|credential|authorization|cookie|session_?id|dsn$|connection_?string"i

const SECRET_TEXT = [
    # user:password@host in a URL
    r"(\b[a-z][a-z0-9+.-]*://[^\s:/@]*:)[^\s@/]+(@)"i => s"\1[hidden]\2",
    r"\b(bearer|basic)\s+[A-Za-z0-9._~+/=-]{8,}"i => s"\1 [hidden]",
    r"\b((?:password|passwd|pwd|secret|token|api_?key)[\"']?\s*[=:]\s*[\"']?)[^\s\"'&,;}]+"i => s"\1[hidden]",
    r"\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]*" => HIDDEN,
    r"\b(?:sk|pk|rk|ghp|gho|ghs|glpat|xox[abpr]|aiv_mon|AKIA)[-_]?[A-Za-z0-9_-]{12,}" => HIDDEN,
    r"-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?(?:-----END [A-Z ]*PRIVATE KEY-----|$)" => HIDDEN,
]

function scrub_text(text::AbstractString)::String
    result = String(text)
    if !isvalid(result)
        result = map(c -> isvalid(c) ? c : '?', result)
    end
    for rule in SECRET_TEXT
        result = replace(result, rule)
    end
    return result
end

is_secret_name(name) = occursin(SECRET_NAME, scrub_name(name))
scrub_name(name) = name isa Union{AbstractString, Symbol} && isvalid(string(name)) ? string(name) : ""

"A copy without secrets that JSON3 accepts. The input does not change."
function scrub(value, depth::Int=0, parents=Base.IdSet{Any}())
    value isa AbstractString && return scrub_text(value)
    value isa Symbol && return scrub_text(string(value))
    value isa AbstractFloat && return isfinite(value) ? value : string(value)
    value isa Number && return value
    (value === nothing || value === missing) && return nothing
    value isa Exception && return scrub_text(sprint(showerror, value))
    value isa Union{Dates.TimeType, UUID, VersionNumber} && return string(value)
    (value isa Function || value isa Type || value isa Module) && return string(nameof(value))
    (depth > 24 || value in parents) && return "[not shown]"

    push!(parents, value)
    result = if value isa Union{AbstractArray, Tuple, AbstractSet}
        Any[scrub(v, depth + 1, parents) for v in value]
    elseif value isa Union{AbstractDict, NamedTuple}
        scrub_pairs(pairs(value), depth, parents)
    elseif fieldcount(typeof(value)) > 0
        fields = [f => getfield(value, f) for f in fieldnames(typeof(value)) if isdefined(value, f)]
        scrub_pairs(fields, depth, parents)
    else
        string(nameof(typeof(value)))
    end
    delete!(parents, value)
    return result
end

function scrub_pairs(source, depth::Int, parents)
    entries = Dict{String, Any}(string(k) => v for (k, v) in source)

    # A captured variable: Dict("name" => "password", "type" => "String", "value" => "...")
    if haskey(entries, "value") && is_secret_name(get(entries, "name", nothing))
        return Dict{String, Any}("name" => string(entries["name"]), "type" => get(entries, "type", nothing), "value" => HIDDEN)
    end

    return Dict{String, Any}(
        k => (v !== nothing && is_secret_name(k)) ? HIDDEN : scrub(v, depth + 1, parents)
        for (k, v) in entries)
end
