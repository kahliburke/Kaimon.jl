# Kaimon job-finished channel: a stdio MCP server that Claude Code launches and that pushes
# `notifications/claude/channel` into that session when an ex job or test run it backgrounded
# in Kaimon finishes.
#
#   julia --startup-file=no kaimon_channel.jl <channels dir>
#
# Kaimon writes event files into `<channels dir>/<claude pid>/`, where the Claude Code pid is
# the process that holds the MCP connection to Kaimon (see src/job_channel.jl). This process
# registers that directory, forwards each event file and deletes it, and removes the directory
# when Claude Code closes its stdin.
#
# Loads no packages: one of these runs per Claude Code session, so it has to start fast and
# stay small. `kaimon --channel-config` prints the `.mcp.json` entry.

module KaimonChannel

using FileWatching

const SERVER_NAME = "kaimon-jobs"
const SUPPORTED_PROTOCOLS = ("2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05")
const INSTRUCTIONS = """
Kaimon posts a <channel source="kaimon-jobs" kind="..." id="..." status="..."> event when a \
background job this session started finishes: an `ex` call that was promoted to a background \
job (kind="ex", id is the eval id), or a `run_tests` run that was backgrounded (kind="run_tests", \
id is the run id). The event carries a short summary. Collect the full result with \
check_eval(eval_id=...) or check_tests(run_id=...) when you need it, then carry on with what \
the job was for. These events are one-way; there is nothing to reply to."""

# ── Minimal JSON ──────────────────────────────────────────────────────────────
# Enough to read JSON-RPC messages: objects, arrays, strings, numbers, true/false/null.

struct JSONError <: Exception
    msg::String
end

mutable struct Reader
    s::String
    i::Int
end

function skipws!(r::Reader)
    while r.i <= ncodeunits(r.s) && r.s[r.i] in (' ', '\t', '\n', '\r')
        r.i = nextind(r.s, r.i)
    end
end

peekc(r::Reader) = (skipws!(r); r.i <= ncodeunits(r.s) ? r.s[r.i] : '\0')

function expect!(r::Reader, c::Char)
    peekc(r) == c || throw(JSONError("expected '$c' at $(r.i)"))
    r.i = nextind(r.s, r.i)
end

function parse_json(s::AbstractString)
    r = Reader(String(s), 1)
    v = parse_value!(r)
    peekc(r) == '\0' || throw(JSONError("trailing data at $(r.i)"))
    return v
end

function parse_value!(r::Reader)
    c = peekc(r)
    c == '{' && return parse_object!(r)
    c == '[' && return parse_array!(r)
    c == '"' && return parse_string!(r)
    for (lit, val) in (("true", true), ("false", false), ("null", nothing))
        if startswith(SubString(r.s, r.i), lit)
            r.i += length(lit)
            return val
        end
    end
    return parse_number!(r)
end

function parse_object!(r::Reader)
    expect!(r, '{')
    d = Dict{String,Any}()
    peekc(r) == '}' && (expect!(r, '}'); return d)
    while true
        k = parse_string!(r)
        expect!(r, ':')
        d[k] = parse_value!(r)
        peekc(r) == ',' ? expect!(r, ',') : (expect!(r, '}'); return d)
    end
end

function parse_array!(r::Reader)
    expect!(r, '[')
    a = Any[]
    peekc(r) == ']' && (expect!(r, ']'); return a)
    while true
        push!(a, parse_value!(r))
        peekc(r) == ',' ? expect!(r, ',') : (expect!(r, ']'); return a)
    end
end

function parse_string!(r::Reader)
    expect!(r, '"')
    io = IOBuffer()
    s = r.s
    while r.i <= ncodeunits(s)
        c = s[r.i]
        r.i = nextind(s, r.i)
        c == '"' && return String(take!(io))
        if c != '\\'
            write(io, c)
            continue
        end
        e = s[r.i]
        r.i = nextind(s, r.i)
        if e == 'u'
            u = parse(UInt16, s[r.i:r.i+3]; base = 16)
            r.i += 4
            if 0xd800 <= u <= 0xdbff && startswith(SubString(s, r.i), "\\u")
                lo = parse(UInt16, s[r.i+2:r.i+5]; base = 16)
                r.i += 6
                write(io, Char(0x10000 + ((UInt32(u) - 0xd800) << 10) + (UInt32(lo) - 0xdc00)))
            else
                write(io, Char(u))
            end
        else
            write(io, get(Dict('n' => '\n', 't' => '\t', 'r' => '\r', 'b' => '\b', 'f' => '\f'), e, e))
        end
    end
    throw(JSONError("unterminated string"))
end

function parse_number!(r::Reader)
    skipws!(r)
    m = match(r"-?\d+(\.\d+)?([eE][-+]?\d+)?", r.s, r.i)
    (m === nothing || m.offset != r.i) && throw(JSONError("unexpected character at $(r.i)"))
    r.i += ncodeunits(m.match)
    return m[1] === nothing && m[2] === nothing ? parse(Int, m.match) : parse(Float64, m.match)
end

function write_json(io::IO, v)
    if v === nothing
        print(io, "null")
    elseif v isa Bool || v isa Integer
        print(io, v)
    elseif v isa AbstractFloat
        print(io, isfinite(v) ? v : "null")
    elseif v isa AbstractString
        print(io, '"')
        for c in v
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
                print(io, "\\u", string(UInt16(c); base = 16, pad = 4))
            else
                print(io, c)
            end
        end
        print(io, '"')
    elseif v isa AbstractDict
        print(io, '{')
        for (n, (k, x)) in enumerate(pairs(v))
            n > 1 && print(io, ',')
            write_json(io, string(k))
            print(io, ':')
            write_json(io, x)
        end
        print(io, '}')
    elseif v isa Union{AbstractVector,Tuple}
        print(io, '[')
        for (n, x) in enumerate(v)
            n > 1 && print(io, ',')
            write_json(io, x)
        end
        print(io, ']')
    else
        write_json(io, string(v))
    end
end

json(v) = sprint(write_json, v)

# ── MCP over stdio ────────────────────────────────────────────────────────────

const OUT_LOCK = ReentrantLock()

function send(out::IO, msg)
    lock(OUT_LOCK) do
        println(out, json(msg))
        flush(out)
    end
end

"""The reply to one JSON-RPC message, or `nothing` for a notification."""
function respond(msg::AbstractDict)
    haskey(msg, "id") || return nothing
    id = msg["id"]
    method = get(msg, "method", "")
    result = if method == "initialize"
        params = get(msg, "params", nothing)
        asked = params isa AbstractDict ? get(params, "protocolVersion", "") : ""
        Dict{String,Any}(
            "protocolVersion" => asked in SUPPORTED_PROTOCOLS ? asked : first(SUPPORTED_PROTOCOLS),
            "capabilities" => Dict("experimental" => Dict("claude/channel" => Dict{String,Any}())),
            "serverInfo" => Dict("name" => SERVER_NAME, "version" => "1.0.0"),
            "instructions" => INSTRUCTIONS,
        )
    elseif method == "ping"
        Dict{String,Any}()
    else
        # Includes `server/discover`, a newer protocol's probe: answering "not found" makes
        # the client fall back to `initialize`, the handshake channels are delivered on.
        return Dict("jsonrpc" => "2.0", "id" => id,
                    "error" => Dict("code" => -32601, "message" => "Method not found: $method"))
    end
    return Dict("jsonrpc" => "2.0", "id" => id, "result" => result)
end

"""Forward every finished event file in `dir`, oldest first, and delete it."""
function drain_events(out::IO, dir::AbstractString)
    names = try
        sort!(filter(f -> endswith(f, ".json") && f != "bridge.json" && !startswith(f, "."),
                     readdir(dir)))
    catch
        return
    end
    for f in names
        path = joinpath(dir, f)
        params = try
            parse_json(read(path, String))
        catch
            nothing
        end
        rm(path; force = true)
        params isa AbstractDict || continue
        send(out, Dict("jsonrpc" => "2.0", "method" => "notifications/claude/channel",
                       "params" => params))
    end
end

"""The Claude Code process: `CLAUDE_PID`, which it sets for what it launches, else our parent."""
function client_pid()
    pid = tryparse(Int, get(ENV, "CLAUDE_PID", ""))
    pid === nothing || return pid
    Sys.iswindows() && error("CLAUDE_PID is not set; start this from Claude Code")
    return Int(ccall(:getppid, Cint, ()))
end

"""Whether process `pid` exists (Unix; always true elsewhere, where nothing is removed)."""
pid_alive(pid::Integer) =
    !Sys.isunix() || ccall(:kill, Cint, (Cint, Cint), pid, 0) == 0 || Libc.errno() == 1   # EPERM: exists

"""Remove registrations left by bridges that were killed before they could clean up."""
function remove_stale_registrations(root::AbstractString)
    for d in (isdir(root) ? readdir(root; join = true) : String[])
        reg = joinpath(d, "bridge.json")
        isfile(reg) || continue
        m = match(r"\"bridge_pid\"\s*:\s*(\d+)", read(reg, String))
        m === nothing && continue
        pid_alive(parse(Int, m[1])) || rm(d; recursive = true, force = true)
    end
end

function main(args = ARGS; input::IO = stdin, out::IO = stdout)
    root = isempty(args) ? joinpath(homedir(), ".cache", "kaimon", "channels") : args[1]
    try
        remove_stale_registrations(root)
    catch
    end
    dir = joinpath(root, string(client_pid()))
    mkpath(dir)
    write(joinpath(dir, "bridge.json"),
          json(Dict("bridge_pid" => getpid(),
                    "session_id" => get(ENV, "CLAUDE_CODE_SESSION_ID", ""),
                    "started" => time())))
    cleanup() = try; rm(dir; recursive = true, force = true); catch; end
    atexit(cleanup)

    ready = Base.Event()   # set once the client has finished the handshake
    watcher = @async begin
        wait(ready)
        while true
            drain_events(out, dir)
            try
                watch_folder(dir, 60)
            catch
                sleep(1.0)
            end
        end
    end

    while !eof(input)
        line = readline(input)
        isempty(strip(line)) && continue
        msg = try
            parse_json(line)
        catch
            continue
        end
        msg isa AbstractDict || continue
        get(msg, "method", "") == "notifications/initialized" && notify(ready)
        reply = respond(msg)
        reply === nothing || send(out, reply)
    end
    cleanup()
    return nothing
end

end # module KaimonChannel

if abspath(PROGRAM_FILE) == @__FILE__
    KaimonChannel.main()
end
