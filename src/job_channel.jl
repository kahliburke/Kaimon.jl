# ── Job-finished notices for Claude Code channels ─────────────────────────────
#
# A promoted `ex` or a backgrounded `run_tests` returns a handle and keeps running. This file
# tells the agent that started it when it ends, through a Claude Code channel: a stdio MCP
# server (`bin/kaimon_channel.jl`) that Claude Code launches and that pushes
# `notifications/claude/channel` into that session.
#
# Kaimon has to know which Claude Code session a job belongs to. Claude Code doesn't send its
# session id to an HTTP MCP server, but the process holding the connection to Kaimon is the
# Claude Code process itself, the same one that launched the bridge. So:
#
#   - each MCP session records the pid of the local process on the other end of its TCP
#     connection (`note_session_client!`, once per session);
#   - a bridge registers by creating `<cache>/channels/<claude pid>/` with a `bridge.json`;
#   - a finished job writes an event file into its caller's directory, if a live bridge is
#     registered there. The bridge forwards it and deletes it.
#
# Nothing is written for a caller that has no bridge, and a client on another machine never
# gets one: channels are local by construction.

"""Where bridges register and receive events: `<cache>/channels/<claude pid>/`."""
job_channel_root() = joinpath(kaimon_cache_dir(), "channels")

# MCP session id → pid of the local client process holding its connection.
const _SESSION_CLIENT_PID = Dict{String,Int}()
# MCP session id → time of the last lookup attempt, so a session whose client can't be
# resolved (remote, or a platform without a lookup) costs one attempt a minute, not one per request.
const _SESSION_CLIENT_TRIED = Dict{String,Float64}()
const _SESSION_CLIENT_LOCK = ReentrantLock()
const _CLIENT_RETRY_SECS = 60.0

"""The pid of the local client process behind MCP session `sid`, or `nothing`."""
session_client_pid(sid::AbstractString) =
    lock(() -> get(_SESSION_CLIENT_PID, String(sid), nothing), _SESSION_CLIENT_LOCK)

"""
    note_session_client!(sid, http)

Record the pid of the process on the other end of `http`'s connection for MCP session `sid`.
Runs for every request but does the lookup once per session (retried at most once a minute
while it fails), off the request path.
"""
function note_session_client!(sid::AbstractString, http)
    sid = String(sid)
    now_t = time()
    proceed = lock(_SESSION_CLIENT_LOCK) do
        haskey(_SESSION_CLIENT_PID, sid) && return false
        now_t - get(_SESSION_CLIENT_TRIED, sid, -Inf) < _CLIENT_RETRY_SECS && return false
        _SESSION_CLIENT_TRIED[sid] = now_t
        return true
    end
    proceed || return nothing
    addr = try
        HTTP.peeraddr(http)
    catch
        nothing
    end
    addr === nothing && return nothing
    host, port = _split_host_port(string(addr))
    (port === nothing || !_is_loopback(host)) && return nothing
    server_port = MCP_SERVER_PORT[]
    Threads.@spawn try
        pid = client_pid_for_connection(port, server_port)
        pid === nothing || lock(_SESSION_CLIENT_LOCK) do
            _SESSION_CLIENT_PID[sid] = pid
            delete!(_SESSION_CLIENT_TRIED, sid)
        end
    catch e
        @debug "Client pid lookup failed" sid exception = e
    end
    return nothing
end

"""Split `"ip:port"` or `"[v6]:port"` into the host (brackets removed) and the port."""
function _split_host_port(s::AbstractString)
    i = findlast(':', s)
    i === nothing && return (String(s), nothing)
    host = strip(s[1:prevind(s, i)], ['[', ']'])
    return (String(host), tryparse(Int, s[nextind(s, i):end]))
end

_is_loopback(host::AbstractString) =
    startswith(host, "127.") || host == "::1" || host == "::ffff:127.0.0.1" || host == "localhost"

"""
    client_pid_for_connection(client_port, server_port) -> Union{Int,Nothing}

The pid of the local process whose TCP socket has local port `client_port` and is connected to
`server_port`: `lsof` on macOS, `/proc` on Linux, `GetExtendedTcpTable` on Windows. `nothing`
when not found.
"""
function client_pid_for_connection(client_port::Integer, server_port::Integer)
    if Sys.iswindows()
        for af in (_AF_INET, _AF_INET6)
            table = _windows_tcp_table(af)
            table === nothing && continue
            pid = _pid_from_tcp_table(table, af, client_port, server_port; exclude = getpid())
            pid === nothing || return pid
        end
        return nothing
    elseif Sys.isapple()
        lsof = Sys.which("lsof")
        lsof === nothing && isfile("/usr/sbin/lsof") && (lsof = "/usr/sbin/lsof")
        lsof === nothing && return nothing
        out = try
            read(pipeline(`$lsof -nP -iTCP:$client_port -sTCP:ESTABLISHED -Fpn`; stderr = devnull), String)
        catch
            return nothing   # lsof exits 1 when nothing matches
        end
        return _pid_from_lsof(out, client_port, server_port; exclude = getpid())
    elseif Sys.islinux()
        inode = nothing
        for f in ("/proc/net/tcp", "/proc/net/tcp6")
            isfile(f) || continue
            inode = _inode_from_proc_net_tcp(read(f, String), client_port, server_port)
            inode === nothing || break
        end
        inode === nothing && return nothing
        return _pid_owning_socket(inode; exclude = getpid())
    end
    return nothing
end

"""
Parse `lsof -Fpn` output (`p<pid>` then `n<local>-><remote>` lines) for the process whose
socket runs from local port `client_port` to remote port `server_port`.
"""
function _pid_from_lsof(out::AbstractString, client_port::Integer, server_port::Integer;
                        exclude::Integer = -1)
    pid = nothing
    for line in eachline(IOBuffer(out))
        isempty(line) && continue
        if line[1] == 'p'
            pid = tryparse(Int, line[2:end])
        elseif line[1] == 'n' && pid !== nothing && pid != exclude
            ends = split(line[2:end], "->")
            length(ends) == 2 || continue
            _split_host_port(ends[1])[2] == client_port &&
                _split_host_port(ends[2])[2] == server_port && return pid
        end
    end
    return nothing
end

"""
The socket inode in `/proc/net/tcp{,6}` text whose local port is `client_port` and whose remote
port is `server_port`.
"""
function _inode_from_proc_net_tcp(text::AbstractString, client_port::Integer, server_port::Integer)
    for line in Iterators.drop(eachline(IOBuffer(text)), 1)
        fs = split(line)
        length(fs) >= 10 || continue
        lp = tryparse(Int, last(split(fs[2], ':')); base = 16)
        rp = tryparse(Int, last(split(fs[3], ':')); base = 16)
        lp == client_port && rp == server_port && return String(fs[10])
    end
    return nothing
end

const _AF_INET = 2
const _AF_INET6 = 23
const _TCP_TABLE_OWNER_PID_CONNECTIONS = 4

"""This machine's connected TCP sockets of family `af`, with owning pids, as the raw
`MIB_TCPTABLE_OWNER_PID` / `MIB_TCP6TABLE_OWNER_PID` bytes. Windows only."""
function _windows_tcp_table(af::Integer)
    size = Ref{UInt32}(0)
    for _ in 1:3   # the table can grow between the size query and the read
        buf = Vector{UInt8}(undef, max(size[], 4))
        rc = ccall((:GetExtendedTcpTable, "iphlpapi"), stdcall, UInt32,
                   (Ptr{UInt8}, Ref{UInt32}, Cint, UInt32, Cint, UInt32),
                   buf, size, 0, af, _TCP_TABLE_OWNER_PID_CONNECTIONS, 0)
        rc == 0 && return buf
        rc == 122 || return nothing   # anything but ERROR_INSUFFICIENT_BUFFER
    end
    return nothing
end

"""
Find, in a `GetExtendedTcpTable` result, the owner of the connection from local port
`client_port` to remote port `server_port`. Rows follow a 4-byte entry count; ports are the
first two bytes of their field, in network byte order.
"""
function _pid_from_tcp_table(buf::AbstractVector{UInt8}, af::Integer, client_port::Integer,
                             server_port::Integer; exclude::Integer = -1)
    length(buf) < 4 && return nothing
    u32(o) = ltoh(reinterpret(UInt32, buf[o+1:o+4])[1])
    port(o) = (Int(buf[o+1]) << 8) | Int(buf[o+2])
    # MIB_TCPROW_OWNER_PID: state, local addr, local port, remote addr, remote port, pid.
    # MIB_TCP6ROW_OWNER_PID: local addr[16], scope, local port, remote addr[16], scope,
    # remote port, state, pid.
    rowsize, lport, rport, pidoff = af == _AF_INET6 ? (56, 20, 44, 52) : (24, 8, 16, 20)
    n = u32(0)
    for i in 0:Int(n)-1
        base = 4 + i * rowsize
        base + rowsize > length(buf) && break
        port(base + lport) == client_port && port(base + rport) == server_port || continue
        pid = Int(u32(base + pidoff))
        pid == exclude || return pid
    end
    return nothing
end

"""The pid with an open fd on `socket:[inode]`, scanning this account's processes."""
function _pid_owning_socket(inode::AbstractString; exclude::Integer = -1)
    target = "socket:[$inode]"
    for d in readdir("/proc")
        pid = tryparse(Int, d)
        (pid === nothing || pid == exclude) && continue
        fddir = "/proc/$d/fd"
        fds = try
            readdir(fddir)
        catch
            continue   # another account's process, or it exited
        end
        for fd in fds
            link = try
                readlink(joinpath(fddir, fd))
            catch
                continue
            end
            link == target && return pid
        end
    end
    return nothing
end

# ── Bridge registration and events ────────────────────────────────────────────

"""
The event directory of a live bridge for client `pid`, or `nothing`. A bridge writes
`bridge.json` with its own pid; a directory left by a bridge that died is ignored.
"""
function job_channel_dir(pid::Integer)
    dir = joinpath(job_channel_root(), string(pid))
    reg = joinpath(dir, "bridge.json")
    isfile(reg) || return nothing
    bridge_pid = try
        m = match(r"\"bridge_pid\"\s*:\s*(\d+)", read(reg, String))
        m === nothing ? nothing : parse(Int, m[1])
    catch
        nothing
    end
    (bridge_pid === nothing || !Utils.process_running(bridge_pid)) && return nothing
    return dir
end

"""
    notify_job_channel(caller, content; meta...) -> Bool

Hand a finished-job notice to the Claude Code session behind MCP session `caller`, through
its channel bridge. `meta` values become attributes of the `<channel>` tag, so its keys must
be identifiers. Returns whether an event was written; a caller with no bridge is not an error.
A written notice is listed in the TUI's Activity tab under `session_key`, the gate session the
job ran on ("" for Kaimon itself).
"""
function notify_job_channel(caller::AbstractString, content::AbstractString;
                            session_key::AbstractString = "", meta...)
    isempty(caller) && return false
    pid = session_client_pid(caller)
    pid === nothing && return false
    dir = job_channel_dir(pid)
    dir === nothing && return false
    event = Dict{String,Any}(
        "content" => String(content),
        "meta" => Dict{String,String}(string(k) => string(v) for (k, v) in meta),
    )
    # Written under a dotted name and renamed, so the bridge never reads a partial file.
    name = string(round(Int, time() * 1000), "-", bytes2hex(rand(UInt8, 4)), ".json")
    tmp = joinpath(dir, "." * name)
    try
        write(tmp, JSON.json(event))
        mv(tmp, joinpath(dir, name); force = true)
        _record_notice(pid, content, event["meta"], session_key)
        return true
    catch e
        @debug "Writing a job-channel event failed" dir exception = e
        rm(tmp; force = true)
        return false
    end
end

"""
    job_notices_enabled(caller) -> Bool

Whether MCP session `caller` has a job-notice bridge, so a job it starts tells it when it
finishes and it need not poll.
"""
function job_notices_enabled(caller::AbstractString)
    isempty(caller) && return false
    pid = session_client_pid(caller)
    return pid !== nothing && job_channel_dir(pid) !== nothing
end

"""What to tell an agent about collecting a job it just started: a session with a notice
bridge is told it will hear when the job ends, so it doesn't poll. "" otherwise."""
job_notice_hint(caller::AbstractString) =
    job_notices_enabled(caller) ?
    "You'll get a kaimon-jobs notice when it finishes, so there is no need to poll; collect it then." : ""

# Job statuses a notice reports for a job that did not succeed.
const _UNSUCCESSFUL_JOB_STATUSES = ("error", "errored", "failed", "cancelled", "timeout")

"""List a delivered notice in the Activity tab, marked with the job's outcome."""
function _record_notice(pid::Integer, content::AbstractString, meta::AbstractDict, session_key)
    args = merge(Dict{String,Any}(meta), Dict{String,Any}("to" => "client pid $pid"))
    ok = !(lowercase(get(meta, "status", "")) in _UNSUCCESSFUL_JOB_STATUSES)
    try
        _push_tool_result!(ToolCallResult(now(), "notice", JSON.json(args), String(content), "",
                                          ok, String(session_key)))
    catch e
        @debug "Listing a job notice failed" exception = e
    end
    return nothing
end

"""Shorten `s` to `n` characters on one line, for a notice."""
function _notice_excerpt(s::AbstractString, n::Integer = 300)
    t = strip(replace(s, r"\s*\n\s*" => " ⏎ "))
    return length(t) <= n ? String(t) : first(t, n) * "…"
end

"""Tell the caller that promoted `ex` job `eval_id` ended. Never throws: it runs inside the
task that records the job's outcome."""
function notify_eval_finished(caller::AbstractString, eval_id::AbstractString, status::Symbol,
                              session_name::AbstractString, elapsed::Real, preview::AbstractString;
                              session_key::AbstractString = "")
    isempty(caller) && return false
    try
        body = "Background ex job $eval_id on $session_name $status after $(round(elapsed; digits = 1))s."
        if !isempty(strip(preview))
            ex = _notice_excerpt(preview)
            body *= " Result: " * ex * (endswith(ex, r"[.…!?]") ? "" : ".")
        end
        body *= " Full output: check_eval(eval_id=\"$eval_id\")."
        return notify_job_channel(caller, body; kind = "ex", id = eval_id, status = status,
                                  session = session_name, session_key = session_key)
    catch e
        @debug "Eval notice failed" eval_id exception = e
        return false
    end
end

# Test runs backgrounded by `run_tests`: run id → the MCP session that started it.
const _TEST_RUN_CALLERS = Dict{Int,String}()
const _TEST_RUN_CALLERS_LOCK = ReentrantLock()

"""
    notify_when_test_run_done!(run, caller)

Send `caller` a notice when backgrounded test `run` finishes; at once if it already has.
"""
function notify_when_test_run_done!(run::TestRun, caller::AbstractString)
    isempty(caller) && return nothing
    done = lock(_TEST_RUN_CALLERS_LOCK) do
        run.reader_done && return true
        _TEST_RUN_CALLERS[run.id] = String(caller)
        return false
    end
    done && _notify_test_run(run, String(caller))
    return nothing
end

"""Called by the run's reader when it finishes: notify whoever backgrounded it."""
function test_run_finished!(run::TestRun)
    caller = lock(() -> pop!(_TEST_RUN_CALLERS, run.id, nothing), _TEST_RUN_CALLERS_LOCK)
    caller === nothing || _notify_test_run(run, caller)
    return nothing
end

function _notify_test_run(run::TestRun, caller::String)
    status = lowercase(replace(string(run.status), "RUN_" => ""))
    scope = isempty(run.pattern) ? "full suite" : "\"$(run.pattern)\""
    fin = something(run.finished_at, now())
    secs = (fin - run.started_at).value / 1000.0
    name = basename(rstrip(run.project_path, ['/', '\\']))
    body = "Background test run $(run.id) ($name, $scope) $status after $(format_duration(secs)): " *
           "$(run.total_pass) passed, $(run.total_fail) failed, $(run.total_error) errored. " *
           "Full report: check_tests(run_id=$(run.id))."
    try
        notify_job_channel(caller, body; kind = "run_tests", id = run.id, status = status,
                           session = name)
    catch e
        @debug "Test-run notice failed" run = run.id exception = e
    end
    return nothing
end

# ── Setup ─────────────────────────────────────────────────────────────────────

"""Path of the channel bridge script shipped with Kaimon."""
job_channel_script() = abspath(joinpath(@__DIR__, "..", "bin", "kaimon_channel.jl"))

"""
    job_channel_mcp_entry() -> Dict

The `.mcp.json` server entry that launches the bridge with this Julia and this Kaimon's
channel directory. The bridge loads no packages, so it starts in well under a second.
"""
job_channel_mcp_entry() = Dict{String,Any}(
    "command" => joinpath(Sys.BINDIR, Base.julia_exename()),
    "args" => String["--startup-file=no", "-O0", "--compile=min", job_channel_script(),
                     job_channel_root()],
)

"""Print setup instructions for the job-finished channel (`kaimon --channel-config`)."""
function print_job_channel_config(io::IO = stdout)
    entry = Dict("mcpServers" => Dict("kaimon-jobs" => job_channel_mcp_entry()))
    println(io, "Add this server to .mcp.json (project) or ~/.claude.json (user):\n")
    println(io, JSON.json(entry, 2))
    println(io, "\nEach Claude Code session then receives a notice when an ex job or a test run")
    println(io, "it backgrounded finishes, as a message on the session's messaging socket.")
    println(io, "To use a channel instead, set KAIMON_CHANNEL_DELIVERY=channel in the entry's")
    println(io, "\"env\" and start Claude Code with:\n")
    println(io, "  claude --dangerously-load-development-channels server:kaimon-jobs\n")
    println(io, "The paths above are this Kaimon install's; rerun `kaimon --channel-config`")
    println(io, "after updating Kaimon.")
end
