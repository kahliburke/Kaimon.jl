# ─────────────────────────────────────────────────────────────────────────────
# KaimonGate · session tools · image results · type reflection & coercion  (split from gate.jl; part of the KaimonGate module)
# ─────────────────────────────────────────────────────────────────────────────

# ── Session-Scoped Tools ──────────────────────────────────────────────────────

"""
    GateTool(name, handler; timeout_ms=nothing)

A tool declared by a gate session. The handler is a normal Julia function;
the gate infrastructure reflects on its signature to generate MCP schema
and reconstructs typed arguments from incoming Dict values.

`timeout_ms` declares how long the tool may go SILENT before the client gives up on it;
`nothing` (the default) means undeclared — the client applies its own. The client's
deadline is refreshed by every progress frame, so a tool that calls `progress(…)` needs
nothing here — this is for an operation that is legitimately slow AND produces no output
while it runs (a bulk file materialize, a long export). The tool's author knows that
budget; the calling agent does not, which is why it's declared here rather than passed
per call. Must be positive when given: "undeclared" is `nothing`, not `0`.

A tool whose work can outrun any sensible budget wants a background job, not a bigger number —
report progress (which refreshes the deadline) or hand back a job id and let the caller poll.

`schema` (a JSON schema for the tool's input, an object with `properties`) declares the parameters
instead of the handler's signature, for a handler that forwards its arguments elsewhere and has no
signature to reflect on. The handler is then called with the arguments as they come, one
`Dict{String,Any}`, and `description` is the tool's description.

# Example
```julia
function send_key(key::String, modifier::Symbol=:none)
    # handle key event
end

KaimonGate.serve(tools=[GateTool("send_key", send_key)])

GateTool("lookup", args -> forward("lookup", args);
         description = "Look a name up.",
         schema = Dict("type" => "object", "properties" => Dict("name" => Dict("type" => "string")),
                       "required" => ["name"]))
```
"""
struct GateTool
    name::String
    handler::Function
    timeout_ms::Union{Nothing,Int}
    schema::Union{Nothing,Dict{String,Any}}
    description::String
end
GateTool(name::String, handler::Function, timeout_ms::Union{Nothing,Int}) =
    GateTool(name, handler, timeout_ms, nothing, "")
function GateTool(name::AbstractString, handler::Function;
                  timeout_ms::Union{Nothing,Integer} = nothing,
                  schema::Union{Nothing,AbstractDict} = nothing,
                  description::AbstractString = "")
    if timeout_ms !== nothing && timeout_ms <= 0
        throw(ArgumentError("GateTool(\"$name\"): timeout_ms must be positive " *
                            "(got $timeout_ms); use `nothing` to leave it undeclared"))
    end
    if schema !== nothing && !(get(schema, "properties", Dict()) isa AbstractDict)
        throw(ArgumentError("GateTool(\"$name\"): a schema's `properties` must be an object"))
    end
    return GateTool(String(name), handler,
                    timeout_ms === nothing ? nothing : Int(timeout_ms),
                    schema === nothing ? nothing : _string_keys(schema), String(description))
end

_string_keys(d::AbstractDict) = Dict{String,Any}(string(k) => _string_keys(v) for (k, v) in d)
_string_keys(v::AbstractVector) = Any[_string_keys(x) for x in v]
_string_keys(x) = x

"""
    remove_tools!(names) -> Int

Stop offering the session tools named in `names`; how many were removed. The server hears of it on
its next ping and drops them from its tool list.
"""
function remove_tools!(names)
    drop = Set(String.(collect(names)))
    tools = _session_tools()
    kept = filter(t -> !(t.name in drop), tools)
    _session_tools!(kept)
    return length(tools) - length(kept)
end

"""
    _call_tool(tool, args)

Run `tool` on the call's arguments: as they come for a tool with a declared schema, otherwise
fitted to its handler's signature (`_dispatch_tool_call`).
"""
_call_tool(tool::GateTool, args::Dict{String,Any}) =
    tool.schema === nothing ? _dispatch_tool_call(tool.handler, args; tool_name = tool.name) : tool.handler(args)


# ── Tool-call observers ───────────────────────────────────────────────────────
# A hook for code that wants to KNOW a tool was called without changing what the call does — a
# session recording an agent's actions, an audit log, a UI that shows activity.
#
# It exists because the alternative does not work: wrapping a handler replaces its signature, and
# the signature IS the tool's MCP schema (`_reflect_tool` reads it), so a wrapped tool loses its
# parameters and becomes uncallable by the agent it was meant to serve.
#
# Observers run AFTER the handler, never affect its result, and a throwing observer is swallowed —
# observing a call must not be able to break it.
const _TOOL_OBSERVERS = Vector{Any}()

"""
    observe_tools!(f) -> f

Register `f(name, args, ok, result, seconds)` to be called after every session tool call.
`args` is the argument Dict as dispatched, `ok` is false when the handler threw, and `result` is
the handler's return (or the error message). Errors raised by an observer are discarded.
"""
function observe_tools!(f)
    push!(_TOOL_OBSERVERS, f)
    return f
end

"Drop every registered tool-call observer (a session teardown / test cleanup)."
unobserve_tools!() = (empty!(_TOOL_OBSERVERS); nothing)

function _notify_tool_observers(name, args, ok, result, seconds)
    isempty(_TOOL_OBSERVERS) && return nothing
    for f in _TOOL_OBSERVERS
        try
            Base.invokelatest(f, name, args, ok, result, seconds)
        catch e
            @debug "gate: tool observer failed" tool = name exception = e
        end
    end
    return nothing
end

"""Raised by the tool dispatcher when a call's arguments don't fit the handler's
parameters (missing required, unknown/misnamed). Its `msg` is a concise, agent-facing
explanation; the gate publishes it WITHOUT a backtrace (unlike a genuine runtime error),
since a stacktrace only adds noise to a plain usage mistake."""
struct ToolArgumentError <: Exception
    msg::String
end
Base.showerror(io::IO, e::ToolArgumentError) = print(io, e.msg)

# ── Rich tool results (images) ────────────────────────────────────────────────
# MCP tool results are otherwise plain text. A handler that wants to return an
# image returns this sentinel-tagged JSON envelope as its String result; the
# Kaimon server detects the prefix at tool-result egress, parses the JSON,
# downsamples any image blocks to its configured cap, and emits real MCP image
# content blocks. The string carrier rides the (string-only) gate transport
# untouched — see `image_result`.

"""
    KaimonGate.MCP_CONTENT_SENTINEL

Versioned prefix marking a tool result String as a structured MCP content
envelope (rich content / images) rather than plain text. Collision-proof: any
result not starting with this is treated as plain text — no parsing.
"""
const MCP_CONTENT_SENTINEL = "KAIMON-MCP-CONTENT/v1\n"

# Minimal JSON string encoder — avoids a JSON dependency in lightweight KaimonGate.
# (base64 payloads are JSON-safe; only free-text `text`/`mime` need escaping.)
function _json_str(s::AbstractString)
    io = IOBuffer()
    print(io, '"')
    for c in s
        if c == '"'
            print(io, "\\\"")
        elseif c == '\\'
            print(io, "\\\\")
        elseif c == '\n'
            print(io, "\\n")
        elseif c == '\r'
            print(io, "\\r")
        elseif c == '\t'
            print(io, "\\t")
        elseif c < ' '
            print(io, "\\u", lpad(string(UInt16(c), base = 16), 4, '0'))
        else
            print(io, c)
        end
    end
    print(io, '"')
    String(take!(io))
end

"""
    image_result(png; mime="image/png", text="") -> String

Build a structured MCP tool-result envelope carrying an image, for return from a
gate tool handler. `png` is raw image bytes (base64-encoded internally). The
Kaimon server unwraps this at tool-result egress into a real MCP image content
block, downsampling to its configured cap (`tool_image_max_long_edge`, default
1024 px) *before* the image reaches the agent — that is the tool-result cost
lever. An optional `text` block is included before the image.

```julia
GateTool("slate_view", a -> KaimonGate.image_result(render_png(a); text="Cell 3"))
```
"""
function image_result(
    png::AbstractVector{UInt8};
    mime::AbstractString = "image/png",
    text::AbstractString = "",
)
    b64 = Base64.base64encode(png)
    blocks = String[]
    isempty(text) || push!(blocks, "{\"type\":\"text\",\"text\":$(_json_str(text))}")
    push!(
        blocks,
        "{\"type\":\"image\",\"data\":$(_json_str(b64)),\"mimeType\":$(_json_str(mime))}",
    )
    return MCP_CONTENT_SENTINEL * "{\"content\":[" * join(blocks, ",") * "]}"
end

# ── Type Reflection & Coercion ────────────────────────────────────────────────
# Reflects on handler function signatures to build type metadata for MCP schema
# generation, and reconstructs typed Julia args from incoming Dict values.

"""Strip "No documentation found" boilerplate from docstrings."""
function _clean_docstring(s::String)::String
    isempty(s) && return ""
    # Remove the "No documentation found" preamble and everything after
    if startswith(s, "No documentation found")
        return ""
    end
    return strip(s)
end

"""
    _type_to_meta(T; depth=0, max_depth=5) -> Dict

Convert a Julia type to a metadata Dict for serialization. Handles primitives,
enums, structs (recursive), arrays, Union{T,Nothing}, and falls back to "any".
"""
function _type_to_meta(T; depth::Int = 0, max_depth::Int = 5)
    depth >= max_depth &&
        return Dict{String,Any}("kind" => "any", "julia_type" => string(T))

    # Handle Union{T, Nothing} → unwrap to T, mark optionality upstream
    if T isa Union
        non_nothing = [t for t in Base.uniontypes(T) if t !== Nothing]
        if length(non_nothing) == 1
            return _type_to_meta(non_nothing[1]; depth, max_depth)
        end
    end

    # Primitives
    T === Any && return Dict{String,Any}("kind" => "any", "julia_type" => "Any")
    T === String && return Dict{String,Any}("kind" => "string", "julia_type" => "String")
    T === Bool && return Dict{String,Any}("kind" => "boolean", "julia_type" => "Bool")
    T === Symbol && return Dict{String,Any}("kind" => "string", "julia_type" => "Symbol")
    T <: Integer && return Dict{String,Any}("kind" => "integer", "julia_type" => string(T))
    T <: AbstractFloat &&
        return Dict{String,Any}("kind" => "number", "julia_type" => string(T))

    # Enums
    if T isa DataType && T <: Enum
        vals = [string(x) for x in instances(T)]
        desc = try
            _clean_docstring(string(Base.Docs.doc(T)))
        catch
            ""
        end
        return Dict{String,Any}(
            "kind" => "enum",
            "julia_type" => string(T),
            "enum_values" => vals,
            "description" => desc,
        )
    end

    # Structs (but not String/Number/Array subtypes — arrays are handled below)
    if T isa DataType &&
       isstructtype(T) &&
       !(T <: AbstractString) &&
       !(T <: Number) &&
       !(T <: AbstractVector)
        fields = Dict{String,Any}[]
        for (fname, ftype) in zip(fieldnames(T), fieldtypes(T))
            fdoc = try
                _clean_docstring(string(Base.Docs.fielddoc(T, fname)))
            catch
                ""
            end
            push!(
                fields,
                Dict{String,Any}(
                    "name" => string(fname),
                    "type_meta" => _type_to_meta(ftype; depth = depth + 1, max_depth),
                    "description" => fdoc,
                ),
            )
        end
        desc = try
            _clean_docstring(string(Base.Docs.doc(T)))
        catch
            ""
        end
        return Dict{String,Any}(
            "kind" => "struct",
            "julia_type" => string(T),
            "fields" => fields,
            "description" => desc,
        )
    end

    # Arrays
    if T <: AbstractVector
        elem = eltype(T)
        return Dict{String,Any}(
            "kind" => "array",
            "julia_type" => string(T),
            "element_type" => _type_to_meta(elem; depth = depth + 1, max_depth),
        )
    end

    return Dict{String,Any}("kind" => "any", "julia_type" => string(T))
end

"""
    _is_optional_type(T) -> Bool

Returns true if `T` is `Union{..., Nothing}` — i.e. the argument is optional.
"""
function _is_optional_type(T)
    T isa Union || return false
    return Nothing in Base.uniontypes(T)
end

"""
    _source_docstring(f) -> String

Look for a triple-quoted string literal immediately before the line where `f`
is defined in its source file. This supports the closure-factory pattern:

```julia
function _make_my_tool()
    \"\"\"Tool description here.\"\"\"
    function my_tool(; arg::String)::String
        ...
    end
end
```

Since the inner function has no module-level binding, `Base.Docs.doc` cannot
attach a docstring to it. This function reads the source file directly and
extracts the string literal that precedes the function definition.
"""
function _source_docstring(f::Function)::String
    try
        m = methods(f)
        isempty(m) && return ""
        file = string(first(m).file)
        line = Int(first(m).line)
        isfile(file) || return ""
        st = stat(file)
        stamp = (Float64(st.mtime), Int(st.size))
        hit = lock(_SRC_LOCK) do
            c = get(_DOC_CACHE, (file, line), nothing)
            (c !== nothing && c[1] == stamp[1] && c[2] == stamp[2]) ? c[3] : nothing
        end
        hit === nothing || return hit
        doc = _scan_docstring(_source_lines(file, stamp), line)
        lock(_SRC_LOCK) do
            _DOC_CACHE[(file, line)] = (stamp[1], stamp[2], doc)
        end
        return doc
    catch
    end
    return ""
end

# Reflecting one tool means reading the whole file that defines it, and a client reflects EVERY tool
# on every heartbeat ping. Uncached, a gate that is doing nothing re-reads that file once per tool
# for as long as it runs, and the cost grows with each tool added.
#
# Two caches, both keyed by the file's mtime and size: the docstrings, so a warm gate reads nothing
# at all, and the lines themselves, so the cold pass reads each file once instead of once per tool
# (a session's tools are usually declared together in one file). Keying on the stamp is what keeps a
# source edit visible, which matters because these files are edited live under Revise.
#
# The line cache holds one entry per file that DEFINES a tool, which is one or two in practice.
const _SRC_CACHE = Dict{String,Tuple{Float64,Int,Vector{String}}}()
const _DOC_CACHE = Dict{Tuple{String,Int},Tuple{Float64,Int,String}}()
const _SRC_LOCK = ReentrantLock()

function _source_lines(file::AbstractString, stamp::Tuple{Float64,Int})
    lock(_SRC_LOCK) do
        c = get(_SRC_CACHE, file, nothing)
        (c !== nothing && c[1] == stamp[1] && c[2] == stamp[2]) && return c[3]
        lines = readlines(file)
        _SRC_CACHE[String(file)] = (stamp[1], stamp[2], lines)
        return lines
    end
end

"""Drop both source caches. For tests, and for anything that edits a file in place without moving
its mtime or size."""
function _clear_source_cache!()
    lock(_SRC_LOCK) do
        empty!(_SRC_CACHE)
        empty!(_DOC_CACHE)
        empty!(_REFLECT_CACHE)
    end
    return nothing
end

# The scan itself, unchanged: walk up from the definition line collecting a triple-quoted block.
function _scan_docstring(src::Vector{String}, line::Int)::String
    try
        # Scan backwards from the function definition line looking for \"\"\"...\"\"\".
        # Collect lines that are part of a triple-quoted block, stopping at the
        # first non-blank, non-closing-delimiter line that isn't a string.
        doc_lines = String[]
        in_block = false
        i = line - 1
        while i >= 1
            l = rstrip(src[i])
            stripped = strip(l)
            if !in_block
                # Closing delimiter of a block above (reading upward)
                if endswith(stripped, "\"\"\"")
                    if stripped == "\"\"\""
                        # Lone """ on its own line — closing delimiter, start accumulating
                        in_block = true
                    elseif startswith(stripped, "\"\"\"")
                        # Single-line: """content"""
                        # `chop` counts characters, so the delimiters come off
                        # cleanly even when content ends in a multi-byte one.
                        inner = chop(stripped; head = 3, tail = 3)
                        return strip(inner)
                    else
                        # content""" — content before the closing delimiter
                        pushfirst!(doc_lines, rstrip(chop(l; tail = 3)))
                        in_block = true
                    end
                elseif isempty(stripped)
                    i -= 1
                    continue
                else
                    break  # non-string content before the function
                end
            else
                if startswith(stripped, "\"\"\"")
                    pushfirst!(doc_lines, lstrip(l)[4:end])  # drop opening """
                    return strip(join(doc_lines, "\n"))
                else
                    pushfirst!(doc_lines, l)
                end
            end
            i -= 1
        end
    catch
    end
    return ""
end

"""
    _extract_kwarg_types(f) -> Dict{Symbol,Type}

Recover annotated kwarg types from a function handler. Tries two strategies:

1. **Module-level functions:** Use `code_lowered` to find the kwbody function
   (the `#funcname#N` inner function Julia generates for kwargs), then read
   its typed signature directly.

2. **Closure-based handlers** (e.g. inner `function foo(; kw::T...)` returned
   by a factory): Julia stores the typed implementation as a field of the outer
   callable struct. The inner method's positional signature is
   `(InnerType, kwarg_types..., OuterClosureType)`.

Falls back to an empty dict (callers treat missing entries as `Any`).
"""
function _extract_kwarg_types(f::Function)::Dict{Symbol,Type}
    kw_names = try
        Base.kwarg_decl(first(methods(f)))
    catch
        return Dict{Symbol,Type}()
    end
    isempty(kw_names) && return Dict{Symbol,Type}()

    # Strategy 1: code_lowered → find kwbody function → read typed signature
    result = _extract_kwarg_types_from_lowered(f, kw_names)
    !isempty(result) && return result

    # Strategy 2: closure struct field inspection (legacy pattern)
    return _extract_kwarg_types_from_closure(f, kw_names)
end

"""Extract kwarg types by finding the kwbody function via code_lowered."""
function _extract_kwarg_types_from_lowered(f::Function, kw_names::Vector{Symbol})::Dict{Symbol,Type}
    try
        cl = Base.code_lowered(f)
        isempty(cl) && return Dict{Symbol,Type}()
        ci = cl[1]

        # Find the kwbody function — it's a GlobalRef matching #funcname#N
        inner_f = nothing
        fname = string(nameof(f))
        for stmt in ci.code
            if stmt isa GlobalRef
                name_str = string(stmt.name)
                if startswith(name_str, "#") && contains(name_str, "#$(fname)#")
                    inner_f = getfield(stmt.mod, stmt.name)
                    break
                end
            end
        end
        inner_f === nothing && return Dict{Symbol,Type}()

        inner_ms = methods(inner_f)
        isempty(inner_ms) && return Dict{Symbol,Type}()
        sig = first(inner_ms).sig
        while sig isa UnionAll
            sig = sig.body
        end
        params = sig.parameters
        # params = (InnerFuncType, kwarg_types..., OuterFuncType, positional_types...)
        nkw = length(kw_names)
        length(params) < nkw + 2 && return Dict{Symbol,Type}()
        kw_types = params[2:1+nkw]
        Dict{Symbol,Type}(kw_names[i] => kw_types[i] for i in eachindex(kw_names))
    catch
        Dict{Symbol,Type}()
    end
end

"""Extract kwarg types from closure struct internals (legacy factory pattern)."""
function _extract_kwarg_types_from_closure(f::Function, kw_names::Vector{Symbol})::Dict{Symbol,Type}
    fnames = fieldnames(typeof(f))
    isempty(fnames) && return Dict{Symbol,Type}()
    try
        inner = getfield(f, fnames[1])
        ms = methods(inner)
        isempty(ms) && return Dict{Symbol,Type}()
        params = only(ms).sig.parameters   # (InnerT, kw_types..., OuterT)
        length(params) < 3 && return Dict{Symbol,Type}()
        kw_types = params[2:end-1]
        length(kw_types) == length(kw_names) || return Dict{Symbol,Type}()
        Dict{Symbol,Type}(kw_names[i] => kw_types[i] for i in eachindex(kw_names))
    catch
        Dict{Symbol,Type}()
    end
end

"""
    _extract_required_kwargs(f) -> Set{Symbol}

Detect which kwargs are required (have no default value) by inspecting lowered IR.
Julia emits `Core.UndefKeywordError(:name)` for required kwargs.
"""
function _extract_required_kwargs(f::Function)::Set{Symbol}
    required = Set{Symbol}()
    cl = try
        Base.code_lowered(f)
    catch
        return required
    end
    isempty(cl) && return required
    ci = cl[1]
    for stmt in ci.code
        if stmt isa Expr && stmt.head == :call && length(stmt.args) >= 2
            callee = stmt.args[1]
            if callee isa GlobalRef && callee.mod === Core && callee.name == :UndefKeywordError
                arg = stmt.args[2]
                if arg isa QuoteNode && arg.value isa Symbol
                    push!(required, arg.value)
                end
            end
        end
    end
    required
end

"""
    _reflect_tool(tool::GateTool) -> Dict

Reflect on a GateTool's handler to extract argument metadata and docstring.
Returns a serializable Dict sent to the TUI via pong for MCP schema generation.

Cached. The answer is derived entirely from the handler's method table and its source file, and it
is recomputed for every tool on every heartbeat ping, which on a session with many tools is the bulk
of what an idle gate does. The key covers both inputs: a re-registered tool is a different handler
object, and an edited file has a different stamp.
"""
function _reflect_tool(tool::GateTool)
    # A declared schema is the answer as it stands; one handler may be registered under several.
    tool.schema === nothing || return _declared_tool_meta(tool)
    key = _reflect_key(tool)
    if key !== nothing
        hit = lock(_SRC_LOCK) do; get(_REFLECT_CACHE, key, nothing); end
        # Copied on the way out: the caller owns its dict and may add to it before serializing.
        hit === nothing || return copy(hit)
    end
    meta = _reflect_tool_uncached(tool)
    key === nothing || lock(_SRC_LOCK) do
        # One live entry per tool name. Every re-registration is a new closure and every
        # source edit is a new stamp, so without this the cache gains an entry per tool per
        # reload and never gives one back — unbounded on a long-lived gate under Revise.
        filter!(kv -> kv.first[1] != tool.name, _REFLECT_CACHE)
        _REFLECT_CACHE[key] = copy(meta)
    end
    return meta
end

# (handler identity, source file, mtime, size). `nothing` when the handler has no source to stamp,
# in which case reflection is cheap anyway and simply is not cached.
const _REFLECT_CACHE = Dict{Tuple{String,UInt,String,Float64,Int},Dict{String,Any}}()

function _reflect_key(tool::GateTool)
    try
        m = methods(tool.handler)
        isempty(m) && return nothing
        file = string(first(m).file)
        isfile(file) || return nothing
        st = stat(file)
        return (tool.name, objectid(tool.handler), file, Float64(st.mtime), Int(st.size))
    catch
        return nothing
    end
end

function _reflect_tool_uncached(tool::GateTool)
    f = tool.handler
    ms = methods(f)

    if isempty(ms)
        return _with_declared_timeout(
            Dict{String,Any}("name" => tool.name, "description" => "", "arguments" => []), tool)
    end

    # A function with optional positional args defines one method PER ARITY. Reflect the
    # MOST complete signature for the full parameter list; `first(ms)` is unreliable —
    # for closure handlers it can be the lowest-arity stub, silently dropping every
    # optional param from the schema.
    allms = collect(ms)
    m = argmax(mm -> Int(mm.nargs), allms)
    nmin = minimum(Int(mm.nargs) for mm in allms)   # fewest args ⇒ required positional count

    # Argument names (first is the function itself)
    arg_names_all = Base.method_argnames(m)
    arg_names = length(arg_names_all) > 1 ? arg_names_all[2:end] : Symbol[]

    # Argument types from signature
    sig = m.sig
    while sig isa UnionAll
        sig = sig.body
    end
    sig_params = sig.parameters
    arg_types = length(sig_params) > 1 ? sig_params[2:end] : []

    # Build positional arg metadata
    args_meta = Dict{String,Any}[]
    for i in eachindex(arg_names)
        T = i <= length(arg_types) ? arg_types[i] : Any
        push!(
            args_meta,
            Dict{String,Any}(
                "name" => string(arg_names[i]),
                "type_meta" => _type_to_meta(T),
                "required" => !_is_optional_type(T),
                "is_kwarg" => false,
            ),
        )
    end

    # Mark args beyond the MINIMUM arity (the required count) as optional — params that
    # appear only in higher-arity methods carry defaults. (nargs counts the function.)
    nreq = nmin - 1
    for i in eachindex(args_meta)
        if i > nreq
            args_meta[i]["required"] = false
        end
    end

    # Keyword arguments — recover types and required status
    kw_names = try
        Base.kwarg_decl(m)
    catch
        Symbol[]
    end
    kw_types = _extract_kwarg_types(f)
    required_kws = _extract_required_kwargs(f)
    for kw in kw_names
        T = get(kw_types, kw, Any)
        push!(
            args_meta,
            Dict{String,Any}(
                "name" => string(kw),
                "type_meta" => _type_to_meta(T),
                "required" => kw in required_kws,
                "is_kwarg" => true,
            ),
        )
    end

    # Description: try Base.Docs first (named functions), then look for a
    # string literal immediately before the function definition in source
    # (the pattern used by closure-factory handlers).
    description = try
        _clean_docstring(string(Base.Docs.doc(f)))
    catch
        ""
    end
    if isempty(description)
        description = _source_docstring(f)
    end

    return _with_declared_timeout(
        Dict{String,Any}(
            "name" => tool.name,
            "description" => description,
            "arguments" => args_meta,
        ), tool)
end

# A tool with a declared schema: the schema itself (`input_schema`, which the server uses as it is),
# and the same parameters as reflected arguments for a server that reads only those.
function _declared_tool_meta(tool::GateTool)
    schema = tool.schema
    required = Set(String.(get(schema, "required", String[])))
    args = Dict{String,Any}[]
    for (name, prop) in get(schema, "properties", Dict{String,Any}())
        push!(args, Dict{String,Any}("name" => name, "type_meta" => _schema_type_meta(prop),
                                     "required" => name in required, "is_kwarg" => !(name in required)))
    end
    sort!(args; by = a -> (!a["required"], a["name"]))
    return _with_declared_timeout(
        Dict{String,Any}("name" => tool.name, "description" => tool.description,
                         "arguments" => args, "input_schema" => schema), tool)
end

function _schema_type_meta(prop)
    prop isa AbstractDict || return Dict{String,Any}("kind" => "any", "julia_type" => "Any")
    haskey(prop, "enum") && return Dict{String,Any}("kind" => "enum", "enum_values" => string.(prop["enum"]),
                                                    "description" => string(get(prop, "description", "")))
    t = get(prop, "type", "")
    t in ("string", "integer", "number", "boolean") && return Dict{String,Any}("kind" => t)
    t == "array" && return Dict{String,Any}("kind" => "array", "element_type" => _schema_type_meta(get(prop, "items", nothing)))
    return Dict{String,Any}("kind" => "any", "julia_type" => "Any")
end

# Attach the tool's declared silence budget, and ONLY when it has one. An undeclared tool
# omits the key entirely rather than sending a sentinel, so the two mixed-version cases both
# land on "absent ⇒ client default": an old gate never sends it, and a new gate talking to an
# old client sends a key the client ignores.
function _with_declared_timeout(meta::Dict{String,Any}, tool::GateTool)
    tool.timeout_ms === nothing || (meta["timeout_ms"] = tool.timeout_ms)
    return meta
end

"""
    _coerce_value(value, T) -> Any

Coerce a raw JSON value to the expected Julia type `T`.
Handles: primitives, Symbol, Enum, struct construction, vectors.
"""
function _coerce_value(value, T)
    # Already correct type
    value isa T && return value

    # Any — pass through
    T === Any && return value

    # Handle Union{T, Nothing}
    if T isa Union
        value === nothing && Nothing <: T && return nothing
        non_nothing = [t for t in Base.uniontypes(T) if t !== Nothing]
        if length(non_nothing) == 1
            return _coerce_value(value, non_nothing[1])
        end
    end

    # Primitives
    T === String && return string(value)
    T === Bool && value isa Bool && return value
    T === Bool && value isa AbstractString && return value in ("true", "1", "yes")
    T <: Integer && value isa Number && return T(value)
    T <: Integer && value isa AbstractString && return T(parse(Int, value))
    T <: AbstractFloat && value isa Number && return T(value)
    T <: AbstractFloat && value isa AbstractString && return T(parse(Float64, value))

    # Symbol
    T === Symbol && value isa String && return Symbol(value)

    # Enum
    if T isa DataType && T <: Enum && value isa String
        for inst in instances(T)
            string(inst) == value && return inst
        end
        error(
            "Invalid enum value '$value' for $T. Valid: $(join(string.(instances(T)), ", "))",
        )
    end

    # Struct from Dict
    if T isa DataType && isstructtype(T) && value isa Dict
        fnames = fieldnames(T)
        ftypes = fieldtypes(T)
        fargs = Any[]
        for (fname, ftype) in zip(fnames, ftypes)
            fval = get(value, string(fname), nothing)
            push!(fargs, _coerce_value(fval, ftype))
        end
        return T(fargs...)
    end

    # Vector
    if T <: AbstractVector && value isa Vector
        elem = eltype(T)
        isempty(value) && return elem[]
        return elem[_coerce_value(v, elem) for v in value]
    end

    # Fallback: try convert
    try
        return convert(T, value)
    catch
        return value
    end
end

"""Return a Dict mapping kwarg name → declared type, using the inner body function.

Works for both top-level functions (via Base.bodyfunction) and closures (by
extracting the inner body closure stored as a field of the outer kwarg wrapper).
In both cases the inner function's positional args are [self, kw1, kw2, ..., outer_fn].
"""
function _kwarg_types(handler::Function)::Dict{Symbol,Any}
    result = Dict{Symbol,Any}()
    try
        m = first(methods(handler))
        kw_names = Base.kwarg_decl(m)
        isempty(kw_names) && return result

        # Get the inner body function — it has kwargs as typed positional args.
        # For top-level functions, Base.bodyfunction works directly.
        # For closures, the outer kwarg wrapper captures the inner body as its
        # only field (e.g. handler.#foo#16).
        inner_fn = try
            body = Base.bodyfunction(m)
            isempty(methods(body)) ? nothing : body
        catch
            nothing
        end

        if inner_fn === nothing
            # Closure: extract inner body from the single captured field
            fnames = fieldnames(typeof(handler))
            if length(fnames) == 1
                candidate = getfield(handler, fnames[1])
                candidate isa Function && (inner_fn = candidate)
            end
        end

        inner_fn === nothing && return result

        inner_m = first(methods(inner_fn))
        sig = inner_m.sig
        while sig isa UnionAll; sig = sig.body; end
        # Layout: [typeof(inner), kwarg_types..., typeof(outer_fn)]
        params = sig.parameters
        for (i, kw) in enumerate(kw_names)
            idx = i + 1   # skip the function-type param at position 1
            idx < length(params) && (result[kw] = params[idx])
        end
    catch
    end
    return result
end

"""
    _is_dict_handler(handler) -> Bool

True only when `handler`'s first positional parameter is *explicitly* typed to
receive the raw args Dict (e.g. `f(args::Dict{String,Any})`).

`hasmethod(handler, Tuple{Dict{String,Any}})` alone is too loose: a handler whose
first positional is untyped (`::Any`, the common case — e.g. `f(cells; kw...)`)
also matches it, because a Dict satisfies `::Any`. Taking the fast path there
binds the *entire* args Dict to that one positional and silently drops every
other argument (positional and kwarg) to its default. We require the declared
type `T` to actually be a Dict supertype (and not `Any`) before short-circuiting.
"""
function _is_dict_handler(handler::Function)
    hasmethod(handler, Tuple{Dict{String,Any}}) || return false
    m = which(handler, Tuple{Dict{String,Any}})
    sig = m.sig
    while sig isa UnionAll
        sig = sig.body
    end
    params = sig.parameters
    length(params) >= 2 || return false
    T = params[2]
    return T !== Any && Dict{String,Any} <: T
end

"""
    _tool_param_names(handler) -> (positional::Vector{Symbol}, n_required::Int, keyword::Vector{Symbol})

Reflect the handler's parameters for validation/error messages: all positional names
(from the highest-arity method), how many are REQUIRED (the lowest-arity method, minus a
trailing vararg), and its declared keyword names (slurps like `kw...` dropped).
"""
function _tool_param_names(handler::Function)
    ms = collect(methods(handler))
    isempty(ms) && return (Symbol[], 0, Symbol[])
    nargs = [Int(m.nargs) for m in ms]
    mmax = ms[argmax(nargs)]
    mmin = ms[argmin(nargs)]
    all_names = Base.method_argnames(mmax)
    pos = length(all_names) > 1 ? all_names[2:end] : Symbol[]
    n_required = clamp(Int(mmin.nargs) - 1 - (mmin.isva ? 1 : 0), 0, length(pos))
    kw = try
        Symbol[k for k in Base.kwarg_decl(mmax) if !occursin("...", string(k))]
    catch
        Symbol[]
    end
    return (pos, n_required, kw)
end

"""Build a concise, agent-facing explanation of why `args` don't fit `handler` —
missing required params, unrecognized/misnamed ones, a did-you-mean for a 1:1 swap,
and the full expected-parameter list."""
function _tool_arg_error(tool_name::AbstractString, handler::Function, args::Dict{String,Any})
    pos, n_required, kw = _tool_param_names(handler)
    accepted = Set{String}(string(p) for p in pos)
    union!(accepted, (string(k) for k in kw))
    unknown = sort!(String[k for k in keys(args) if !(k in accepted)])
    missing_req = String[string(pos[i]) for i = 1:n_required if !(string(pos[i]) in keys(args))]
    tn = isempty(tool_name) ? "This tool" : "Tool '$tool_name'"
    parts = String[]
    push!(parts, isempty(missing_req) ?
        "$tn was called with parameters that don't match its signature." :
        "$tn is missing required parameter(s): $(join(missing_req, ", ")).")
    isempty(unknown) || push!(parts, "Unrecognized parameter(s) (ignored): $(join(unknown, ", ")).")
    length(missing_req) == 1 && length(unknown) == 1 &&
        push!(parts, "Did you mean '$(missing_req[1])' instead of '$(unknown[1])'?")
    expected = String[i <= n_required ? string(pos[i]) : string(pos[i]) * " (optional)" for i in eachindex(pos)]
    append!(expected, string(k) * " (keyword)" for k in kw)
    isempty(expected) || push!(parts, "Expected: $(join(expected, ", ")).")
    return join(parts, " ")
end

"""Coerce one argument value, turning a conversion failure into a `ToolArgumentError`
that names the parameter and its expected type — instead of a bare parse/convert error
(e.g. `invalid base 10 digit 'N'`) that doesn't say which parameter was wrong."""
function _coerce_arg(value, T, param::AbstractString, tool_name::AbstractString)
    try
        return _coerce_value(value, T)
    catch
        tn = isempty(tool_name) ? "This tool" : "Tool '$tool_name'"
        throw(ToolArgumentError(
            "$tn: parameter '$param' expects $(T), but $(repr(value)) can't be converted to it."))
    end
end

"""
    _dispatch_tool_call(handler, args::Dict{String,Any}; tool_name="")

Dispatch a tool call to the handler with properly typed arguments.
If the handler explicitly accepts a Dict, calls directly. Otherwise, reflects on
the method signature to reconstruct typed positional and keyword arguments. A
parameter mismatch (missing required, wrong name) raises a `ToolArgumentError` with
a concise message instead of a cryptic `MethodError`.
"""
function _dispatch_tool_call(handler::Function, args::Dict{String,Any}; tool_name::AbstractString = "")
    # Fast path: handler explicitly declares a single raw-Dict argument. Must be
    # an explicit Dict-typed param — an untyped (::Any) first positional also
    # accepts a Dict but would swallow all args into one param (see _is_dict_handler).
    if _is_dict_handler(handler)
        return handler(args)
    end

    ms = collect(methods(handler))
    isempty(ms) && error("No methods found for handler")
    # Reflect the MOST complete signature. A function with optional positional args compiles one
    # method PER ARITY, and the method table's ORDER IS NOT DEFINED — `first(ms)` can be the
    # lowest-arity stub, whose signature names none of the optional params and whose `kwarg_decl`
    # is empty. Every optional argument the caller sent is then dropped SILENTLY and the handler
    # runs on its defaults, with no error and no clue at the call site. `_reflect_tool` already
    # picks max-arity for the schema, so this is also what keeps the advertised parameters and
    # the actual call in agreement.
    m = argmax(mm -> Int(mm.nargs), ms)

    # Get arg names (skip first = function itself)
    arg_names_all = Base.method_argnames(m)
    arg_names = length(arg_names_all) > 1 ? arg_names_all[2:end] : Symbol[]

    # Get types from signature
    sig = m.sig
    while sig isa UnionAll
        sig = sig.body
    end
    sig_params = sig.parameters
    arg_types = length(sig_params) > 1 ? sig_params[2:end] : []

    # Check for a missing REQUIRED positional first — the common "wrong param name" mistake.
    # It must precede the gap check below, which would otherwise report a misnamed required arg
    # as an ordering problem instead of the tailored did-you-mean.
    pos_all, n_required, _ = _tool_param_names(handler)
    for i = 1:n_required
        haskey(args, string(pos_all[i])) ||
            throw(ToolArgumentError(_tool_arg_error(tool_name, handler, args)))
    end

    # Build positional args. These fill from the FRONT: a call site cannot skip one positional
    # and supply the next, so an argument sent after an omitted OPTIONAL would BIND TO THE WRONG
    # PARAMETER (`f(a, b="", c="")` given `a` and `c` would splat as `f(a, c)`, landing `c`'s
    # value in `b`). Stop at the first omission and reject anything supplied past it, rather than
    # silently misbinding it. (Keyword args have no such ordering constraint — which is why an
    # optional tool param is better written as a kwarg.)
    pos_args = Any[]
    first_gap = 0
    for i in eachindex(arg_names)
        name = string(arg_names[i])
        T = i <= length(arg_types) ? arg_types[i] : Any
        if !haskey(args, name)
            first_gap == 0 && (first_gap = i)
        elseif first_gap == 0
            push!(pos_args, _coerce_arg(args[name], T, name, tool_name))
        else
            throw(ToolArgumentError(
                (isempty(tool_name) ? "This tool" : "Tool '$tool_name'") *
                " was given '$name' but not '$(arg_names[first_gap])', which comes before it. " *
                "Positional parameters can only be omitted from the END — pass " *
                "'$(arg_names[first_gap])' as well, or leave '$name' out."))
        end
    end

    # Build kwargs
    kw_names = try
        Base.kwarg_decl(m)
    catch
        Symbol[]
    end
    kw_types = _kwarg_types(handler)
    kwargs = Pair{Symbol,Any}[]
    for kw in kw_names
        kw_str = string(kw)
        if haskey(args, kw_str)
            T = get(kw_types, kw, Any)
            push!(kwargs, kw => _coerce_arg(args[kw_str], T, kw_str, tool_name))
        end
    end

    try
        return handler(pos_args...; kwargs...)
    catch e
        # Only re-explain a mismatch on THIS handler's own call (e.g. an uncoercible type
        # left an arg wrong-typed); an inner MethodError from the handler's body must
        # surface as the real error, not be masked as a usage mistake.
        if e isa MethodError && e.f === handler
            throw(ToolArgumentError(_tool_arg_error(tool_name, handler, args)))
        end
        rethrow()
    end
end

