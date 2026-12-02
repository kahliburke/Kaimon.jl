# ─────────────────────────────────────────────────────────────────────────────
# KaimonGate · metadata · handle_message dispatch · ROUTER message loop  (split from gate.jl; part of the KaimonGate module)
# ─────────────────────────────────────────────────────────────────────────────

# ── Metadata ──────────────────────────────────────────────────────────────────

function _json_value(v)
    v isa Bool && return v ? "true" : "false"
    v isa Number && return string(v)
    # Proper JSON string escaping (via KaimonGate's dependency-free `_json_str`). CRITICAL
    # on Windows: `project_path` is like `C:\Users\…`, and unescaped backslashes make the
    # metadata invalid JSON — the client's `JSON.parsefile` then throws and the session is
    # silently never discovered.
    return _json_str(string(v))
end

function write_metadata(
    session_id::AbstractString,
    name::AbstractString,
    endpoint::AbstractString,
    stream_endpoint::AbstractString = "";
    spawned_by::AbstractString = "user",
    mode::Symbol = :ipc,
)
    meta_path = joinpath(sock_dir(),"$(session_id).json")
    meta = Dict{String,Any}(
        "session_id" => session_id,
        "name" => name,
        "pid" => getpid(),
        "machine" => machine_id(),
        "julia_version" => string(VERSION),
        "project_path" => dirname(Base.active_project()),
        "endpoint" => endpoint,
        "stream_endpoint" => stream_endpoint,
        "started_at" => string(now()),
        "spawned_by" => spawned_by,
        "mode" => string(mode),
    )
    open(meta_path, "w") do io
        # Simple JSON without dependency — just key-value pairs
        print(io, "{\n")
        pairs = collect(meta)
        for (i, (k, v)) in enumerate(pairs)
            print(io, "  \"$k\": $(_json_value(v))")
            i < length(pairs) && print(io, ",")
            print(io, "\n")
        end
        print(io, "}\n")
    end

    return meta_path
end

function cleanup_files(session_id::String)
    # Always clean up the metadata JSON. Socket files only exist in IPC mode.
    for ext in [".sock", "-stream.sock", ".json"]
        path = joinpath(sock_dir(),"$(session_id)$(ext)")
        isfile(path) && rm(path; force = true)
    end
end

# ── Message loop ──────────────────────────────────────────────────────────────

"""
Serialize a result NamedTuple to bytes for PUB transport.
"""
function _serialize_result(result)::String
    io = IOBuffer()
    serialize(io, result)
    return String(take!(io))
end

# Convert a NUL-terminated UTF-16 (wide) string at `p` into a Julia String. Windows APIs
# (GetCommandLineW / CommandLineToArgvW) return wide strings; `transcode` does UTF-16→UTF-8.
function _utf16_ptr_to_string(p::Ptr{UInt16})
    p == C_NULL && return ""
    len = 0
    while unsafe_load(p, len + 1) != 0x0000
        len += 1
    end
    units = Vector{UInt16}(undef, len)
    @inbounds for i in 1:len
        units[i] = unsafe_load(p, i)
    end
    return transcode(String, units)
end

"""
    _capture_original_argv()

Capture the original process argv once, for replay on restart.
"""
function _capture_original_argv()
    !isempty(_ORIGINAL_ARGV[]) && return
    try
        if Sys.isapple()
            argc_ptr = ccall(:_NSGetArgc, Ptr{Cint}, ())
            argv_ptr = ccall(:_NSGetArgv, Ptr{Ptr{Ptr{UInt8}}}, ())
            argc = unsafe_load(argc_ptr)
            argv_p = unsafe_load(argv_ptr)
            _ORIGINAL_ARGV[] = [unsafe_string(unsafe_load(argv_p, i)) for i = 1:argc]
        elseif Sys.islinux()
            parts = split(read("/proc/self/cmdline", String), '\0'; keepempty = false)
            _ORIGINAL_ARGV[] = String.(parts)
        elseif Sys.iswindows()
            # No argc/argv globals on Windows — recover argv from the OS command line via
            # GetCommandLineW → CommandLineToArgvW (which the C runtime itself uses). Without
            # this _ORIGINAL_ARGV stays empty and restart loses the launch flags + can't detect
            # an app/-e launch, falling back to a reconstructed command.
            p_cmd = ccall((:GetCommandLineW, "kernel32"), Ptr{UInt16}, ())
            argc = Ref{Cint}(0)
            p_argv = ccall((:CommandLineToArgvW, "shell32"), Ptr{Ptr{UInt16}},
                           (Ptr{UInt16}, Ptr{Cint}), p_cmd, argc)
            if p_argv != C_NULL
                try
                    _ORIGINAL_ARGV[] =
                        String[_utf16_ptr_to_string(unsafe_load(p_argv, i)) for i in 1:argc[]]
                finally
                    ccall((:LocalFree, "kernel32"), Ptr{Cvoid}, (Ptr{Cvoid},), p_argv)
                end
            end
        end
    catch e
        @debug "Failed to capture original argv" exception = e
    end
end

# Julia flags that take a value as a SEPARATE following token (`-t 4`, `--sysimage x.so`).
# Two consumers, and both are wrong without the full set:
#   * `_should_replay_argv` must not mistake such a value for a positional script — a flag
#     whose value is a path (`--sysimage`, `--machine-file`) otherwise looks exactly like a
#     `julia foo.jl` launch, sending restart down the verbatim-replay branch, where a plain
#     REPL is re-exec'd with no serve() call and the session never comes back.
#   * `_base_julia_args` must fuse flag+value into one token so the value isn't re-parsed as
#     a positional on restart.
const _VALUE_FLAGS = Set([
    "-t", "--threads",
    "-C", "--cpu-target",
    "-J", "--sysimage",
    "-O", "--optimize",
    "-L", "--load",
    "-p", "--procs",
    "-g", "--debug-info",
    "--gcthreads", "--heap-size-hint", "--machine-file", "--project", "--bind-to",
])

# Flags that carry user code/startup work which a restart must re-run verbatim.
const _USER_CODE_FLAGS = Set(["-e", "--eval", "-E", "--print", "-L", "--load"])

"""
    _should_replay_argv()

Check if the original process was started with user-provided code that should be replayed
on restart: a `-e`/`-L` (not our own restart code) or a script file.
"""
function _should_replay_argv()
    argv = _ORIGINAL_ARGV[]
    isempty(argv) && return false
    i = 2   # skip argv[1] (julia binary)
    while i <= length(argv)
        arg = argv[i]
        if arg in _USER_CODE_FLAGS && i < length(argv)
            # Our own injected restart serve() → not user code; keep scanning
            occursin("Gate.serve(session_id=", argv[i+1]) || return true
            i += 2
            continue
        end
        # Combined forms: --eval=..., --load=...
        for f in ("--eval=", "--print=", "--load=")
            startswith(arg, f) &&
                (occursin("Gate.serve(session_id=", arg) || return true)
        end
        if startswith(arg, "-")
            # A value-taking flag consumes the next token, so it is never a script path
            i += (arg in _VALUE_FLAGS && i < length(argv)) ? 2 : 1
            continue
        end
        # A bare positional that exists on disk — a `julia script.jl` launch
        isfile(arg) && return true
        i += 1
    end
    return false
end

"""
    _base_julia_args() -> Vector{String}

Return the Julia binary + original launch flags, stripping only the arguments
that `_exec_restart` will inject itself: `-e`/`--eval` (+ value), `--project`
(+ value), and `-i`.  Everything else — `-t`, `--heap-size-hint`, `--gcthreads`,
`-O`, custom sysimage flags, etc. — is preserved verbatim from `_ORIGINAL_ARGV[]`.

Falls back to `Base.julia_cmd().exec` if `_ORIGINAL_ARGV[]` was not captured
(non-macOS/non-Linux or capture failed).
"""
function _base_julia_args()::Vector{String}
    orig = _ORIGINAL_ARGV[]
    isempty(orig) && return Base.julia_cmd().exec

    result = [orig[1]]   # preserve exact Julia binary path
    i = 2
    while i <= length(orig)
        arg = orig[i]
        # Strip flags whose values we inject ourselves
        if arg in ("-e", "--eval", "--project")
            i += 2   # skip flag + separate value
            continue
        end
        if startswith(arg, "--eval=") || startswith(arg, "--project=")
            i += 1   # skip combined form
            continue
        end
        # Strip bare -i (we add our own); leave e.g. --inline alone
        if arg == "-i"
            i += 1
            continue
        end
        # Combine short flags with their separate value into one token
        # so the value isn't mistaken for a positional arg on restart
        if arg in _VALUE_FLAGS && i < length(orig) && !startswith(orig[i+1], "-")
            if startswith(arg, "--")
                push!(result, "$(arg)=$(orig[i+1])")
            else
                push!(result, "$(arg)$(orig[i+1])")
            end
            i += 2
            continue
        end
        push!(result, arg)
        i += 1
    end
    return result
end

# The `mode=:tcp, host, port, …` kwargs to replay on restart so the gate rebinds the SAME
# endpoint a client is connected to. Only for an EXPLICIT remote TCP gate. A gate coerced
# IPC→TCP on Windows (`coerced`) must instead restart as a plain :ipc gate (empty kwargs)
# so it re-coerces, binds a fresh ephemeral port, and re-writes discovery metadata — else
# the restarted gate advertises nothing and is never rediscovered (orphaned session).
function _restart_tcp_kwargs(mode::Symbol, coerced::Bool, host::AbstractString,
                             port::Integer, stream_port::Integer,
                             curve_enabled::Bool, curve_allow_any::Bool)
    (mode == :tcp && !coerced) || return ""
    base = ", mode=:tcp, host=$(repr(String(host))), port=$port, stream_port=$stream_port"
    # CURVE: replay the flag; the server secret + allow-list persist on disk (curve/ dir)
    # so the gate rebinds with the same identity.
    curve_kw = curve_enabled ?
        ", curve=true" * (curve_allow_any ? ", allow_any=true" : "") : ""
    return base * curve_kw
end

"""
    _restart_serve_code(serve_args) -> String

The `-e` code a restarted plain REPL session runs: the restart preamble serving with `serve_args`,
then what `restart(; then)` asked for (`KAIMON_RESTART_THEN`), taken out of the environment first so
a later restart does not run it again.
"""
function _restart_serve_code(serve_args::AbstractString)
    _restart_then(_RESTART_CODE_BUILDER[](serve_args))
end

"""
    _restart_then(code) -> String

`code` followed by what `restart(; then)` asked for (`KAIMON_RESTART_THEN`), taken out of the
environment first so a later restart does not run it again; `code` alone when nothing was asked.
"""
function _restart_then(code::AbstractString)
    then = get(ENV, "KAIMON_RESTART_THEN", "")
    # a replayed command line carries the code an earlier restart asked for: dropped, so each restart runs only its own
    i = findfirst(_THEN_MARK, code); base = i === nothing ? String(code) : String(code[1:prevind(code, first(i))])
    isempty(then) ? base : base * _THEN_MARK * then
end

"What separates a restart's code from what `restart(; then)` asked to run after it."
const _THEN_MARK = "\ndelete!(ENV, \"KAIMON_RESTART_THEN\")\n"

"""
    _replay_with_then(argv) -> Vector{String}

A replayed command line with `restart(; then)`'s code run after the last code it evaluates (its
last `-e`/`--eval`). A command line evaluating none (a script, a TUI) is replayed as it was.
"""
function _replay_with_then(argv::Vector{String})
    out = copy(argv)
    for i in length(out):-1:1
        a = out[i]
        if (a == "-e" || a == "--eval") && i < length(out)
            out[i + 1] = _restart_then(out[i + 1]); return out
        elseif startswith(a, "--eval=")
            out[i] = "--eval=" * _restart_then(a[8:end]); return out
        end
    end
    out
end

"""
    _exec_restart(name, session_id, project_path, snap)

Replace this process with a fresh gate that reconstructs the same session.

`snap` is the `GateSession` as it was BEFORE teardown. Both callers run `_cleanup()` first, so
reading the live module state here would see it already reset — the gate would replay no
endpoint at all and an explicit TCP gate would come back as a plain IPC one on a different
port, with its namespace and its `allow_*` options dropped. `nothing` is tolerated (no gate
was running) and falls back to the defaults.
"""
function _exec_restart(name::String, session_id::String, project_path::String,
                       snap::Union{GateSession,Nothing} = nothing)
    # Signal to all serve() callers in the new process (startup.jl, app code,
    # or our injected -e fallback) that this is a restart and they should
    # reuse this session_id so the TUI reconnects to the same session.
    ENV["KAIMON_RESTART_SESSION"] = session_id

    args = if _should_replay_argv()
        # Replay original argv exactly — the app code (e.g. GateToolTest.run()
        # or bin/kaimon) will call serve(force=true) itself; the env var carries
        # the session_id through. Don't inject -i: it would initialize a REPL
        # backend that conflicts with TUI terminal handling.
        _replay_with_then(_ORIGINAL_ARGV[])
    else
        # Plain REPL session — reconstruct from the original argv, preserving
        # all launch flags (-t, --heap-size-hint, --gcthreads, -O, etc.), then
        # inject our own --project / -i / -e serve(...).
        julia_args = _base_julia_args()
        ns      = snap === nothing ? ""   : snap.namespace
        mirror  = snap === nothing ? true : snap.allow_mirror
        restart = snap === nothing ? true : snap.allow_restart
        mode    = snap === nothing ? :ipc : snap.mode
        ns_kwarg      = isempty(ns) ? "" : ", namespace=$(repr(ns))"
        mirror_kwarg  = mirror  ? "" : ", allow_mirror=false"
        restart_kwarg = restart ? "" : ", allow_restart=false"
        tcp_kwargs = snap === nothing ? "" :
            _restart_tcp_kwargs(mode, snap.local_tcp_coerced, snap.tcp_host,
                snap.tcp_port, snap.tcp_stream_port,
                snap.curve_enabled, snap.curve_allow_any)
        # The injected -e code runs after startup.jl.  If startup.jl already
        # called serve() and picked up KAIMON_RESTART_SESSION, the gate
        # will already be running with the correct session_id; our serve() call
        # becomes a no-op that updates mutable options (mirror, restart flag).
        # If startup.jl didn't call serve, this creates the gate from scratch.
        serve_args = "session_id=$(repr(session_id))$ns_kwarg$mirror_kwarg$restart_kwarg$tcp_kwargs"
        vcat(julia_args, ["--project=$project_path", "-i", "-e", _restart_serve_code(serve_args)])
    end

    # Restore terminal state and stdio fds before execvp. Tachikoma's
    # with_terminal() has the TUI in alt screen/raw mode and stdout/stderr
    # redirected to pipes. prepare_for_exec!() restores everything at the
    # OS fd level so the new process gets clean TTY IO.
    # Use the host-injected Tachikoma hook; nothing when running standalone.
    try
        T = _TACHIKOMA[]
        if T !== nothing
            if isdefined(T, :prepare_for_exec!)
                Base.invokelatest(getfield(T, :prepare_for_exec!))
            end
        end
    catch
    end

    # Clear the terminal so the restarted session starts with a clean screen.
    # prepare_for_exec!() has already restored the TTY to cooked mode.
    print(stdout, "\e[H\e[2J")
    flush(stdout)

    # execvp replaces the process image — same PID, same terminal
    argv = map(String, args)

    Sys.iswindows() && _windows_restart(argv)

    ptrs = Ptr{UInt8}[pointer(s) for s in argv]
    push!(ptrs, Ptr{UInt8}(0))  # NULL terminator
    GC.@preserve argv ccall(:execvp, Cint, (Cstring, Ptr{Ptr{UInt8}}), argv[1], ptrs)
    err = Base.Libc.errno()           # read at once: the logger below can overwrite it

    # If we reach here, execvp failed — fall back to exit
    @error "execvp failed, falling back to exit" errno = err
    exit(1)
end

"""
    _windows_restart(argv)

Windows has no `execvp`, so run the fresh process on this console and keep this one alive,
but off the console, until it exits; then exit with its code. The fresh process re-registers
under the same session id (`KAIMON_RESTART_SESSION` is inherited) with a new PID.

It cannot be detached: a detached process has no console, so its REPL reads end of file at
once and the process exits. And this process cannot exit first: libuv puts the processes it
starts in a job that is closed, killing them, when this process exits.
"""
function _windows_restart(argv::Vector{String})
    proc = try
        run(Cmd(argv); wait = false)   # inherits this process's stdin, stdout and stderr
    catch e
        @error "Windows restart: spawn failed" exception = e
        exit(1)
    end
    # Leave the console to the fresh process: stop reading its input here, and ignore the
    # Ctrl-C the console sends every process attached to it. The second is set after the
    # spawn because a child inherits it.
    try
        Base.stop_reading(stdin)
    catch
    end
    ccall((:SetConsoleCtrlHandler, "kernel32"), stdcall, Cint, (Ptr{Cvoid}, Cint), C_NULL, 1)
    while true
        try
            wait(proc)
            break
        catch e
            e isa InterruptException || break
        end
    end
    # A Windows exit status can exceed Int32 as a signed value; exit takes its low 32 bits.
    exit(process_exited(proc) ? proc.exitcode % Int32 : Int32(1))
end

"Whether `a` and `b` are equal, taking as long whatever they are (a token compared with `!=` leaks how much of it matched)."
_same_secret(a::AbstractString, b::AbstractString) =
    ncodeunits(a) == ncodeunits(b) && foldl(|, (x ⊻ y for (x, y) in zip(codeunits(a), codeunits(b))); init = 0x00) == 0x00

function handle_message(request::NamedTuple)
    # TCP auth: reject unauthenticated requests when a token is set
    if _mode() == :tcp && !isempty(_auth_token())
        token = get(request, :token, "")
        if !(token isa AbstractString) || !_same_secret(token, _auth_token())
            return (type = :error, message = "Authentication required")
        end
    end

    msg_type = get(request, :type, :unknown)
    _msg_count!(_msg_count() + 1)

    if msg_type == :eval
        code = get(request, :code, "")
        display_code = get(request, :display_code, code)
        result = gate_eval(code; display_code = display_code)
        return result
    elseif msg_type == :eval_async
        code = get(request, :code, "")
        display_code = get(request, :display_code, code)
        request_id = get(request, :request_id, "")
        main_thread = get(request, :main_thread, false)
        # Run eval on a spawned thread so the interactive message loop stays
        # responsive to pings during CPU-intensive evals.
        # When main_thread=true, spawn on :interactive so gate_eval routes
        # through REPL.call_on_backend (thread 1) — required for GLMakie/GLFW.
        function _do_async_eval()
            try
                task_local_storage(:gate_request_id, request_id)
                result = gate_eval(code; display_code = display_code)
                try
                    serialized = _serialize_result(result)
                    # Cache result so TUI can retrieve it after a restart
                    lock(_COMPLETED_RESULTS_LOCK) do
                        _COMPLETED_RESULTS[request_id] = Vector{UInt8}(serialized)
                        # Trim to max size
                        while length(_COMPLETED_RESULTS) > _COMPLETED_RESULTS_MAX
                            delete!(_COMPLETED_RESULTS, first(keys(_COMPLETED_RESULTS)))
                        end
                    end
                    _stderr_finish!()  # finalize any \r-overwritten progress/stash lines
                    _publish_stream("eval_complete", serialized; request_id)
                catch pub_err
                    # Serialization of result failed — send a plain-text fallback
                    @error "Failed to serialize eval result" exception = pub_err
                    fallback = (
                        stdout = "",
                        stderr = "",
                        value_repr = "(result could not be serialized: $(sprint(showerror, pub_err)))",
                        exception = nothing,
                        backtrace = nothing,
                    )
                    _publish_stream("eval_complete", _serialize_result(fallback); request_id)
                end
            catch e
                error_result = (
                    stdout = "",
                    stderr = "",
                    value_repr = "",
                    exception = sprint(showerror, e, catch_backtrace()),
                    backtrace = nothing,
                )
                _publish_stream("eval_error", _serialize_result(error_result); request_id)
            end
        end
        if main_thread
            Threads.@spawn :interactive _do_async_eval()
        else
            Threads.@spawn _do_async_eval()
        end
        return (type = :accepted, request_id = request_id)
    elseif msg_type == :set_option
        key = string(get(request, :key, ""))
        value = get(request, :value, nothing)
        return _set_option!(key, value)
    elseif msg_type == :get_options
        return _current_options()
    elseif msg_type == :set_tty
        path = string(get(request, :path, ""))
        isempty(path) && return (type = :error, message = "path required")
        return set_tty!(path)
    elseif msg_type == :ping
        _ping_count!(_ping_count() + 1)
        _last_ping_time!(time())
        _kv = try; _VERSION_PROVIDER[](); catch; "unknown"; end
        return (
            type = :pong,
            pid = getpid(),
            machine = machine_id(),   # whether `pid` is one the client can look up
            uptime = time() - _start_time(),
            julia_version = string(VERSION),
            protocol_version = PROTOCOL_VERSION,
            kaimon_version = _kv,
            project_path = dirname(Base.active_project()),
            label = get(ENV, "KAIMON_SESSION_LABEL", ""),   # client-provided display label (e.g. a notebook filename)
            tools = [_reflect_tool(t) for t in _session_tools()],
            namespace = _session_namespace(),
            allow_restart = _allow_restart(),
            allow_mirror = _allow_mirror(),
            mirror_repl = _mirror_repl(),
            stream_endpoint = _stream_endpoint(),
            server_pubkey = _curve_server_public(),
        )
    elseif msg_type == :tool_call
        tool_name = string(get(request, :name, ""))
        raw_args = get(request, :arguments, Dict{String,Any}())
        # Convert to Dict{String,Any} whether args come as NamedTuple or Dict
        tool_args = if raw_args isa Dict
            Dict{String,Any}(string(k) => v for (k, v) in raw_args)
        else
            Dict{String,Any}(string(k) => v for (k, v) in pairs(raw_args))
        end
        idx = findfirst(t -> t.name == tool_name, _session_tools())
        if idx === nothing
            return (type = :error, message = "Unknown session tool: $tool_name")
        end
        tool = _session_tools()[idx]
        # Caller identity = the invoking agent's Mcp-Session-Id (empty for a
        # self/nested call). MUST use the SCOPED task_local_storage(key, val) do…
        # form: this sync path may run on the long-lived message-loop task, so a
        # bare 2-arg setter would leak the caller into the next request handled on
        # that task. Scoping clears it on return. current_caller() reads :gate_caller.
        caller = string(get(request, :caller, ""))
        agent_id = string(get(request, :agent_id, ""))
        notices = get(request, :notices, false) === true
        _t0 = time()
        try
            result = task_local_storage(:gate_caller, caller) do
                task_local_storage(:gate_agent_id, agent_id) do
                    task_local_storage(:gate_caller_notices, notices) do
                        _dispatch_tool_call(tool.handler, tool_args)
                    end
                end
            end
            _notify_tool_observers(tool.name, tool_args, true, result, time() - _t0)
            return (type = :result, value = result)
        catch e
            _notify_tool_observers(tool.name, tool_args, false, sprint(showerror, e), time() - _t0)
            return (type = :error, message = sprint(showerror, e))
        end
    elseif msg_type == :tool_call_async
        tool_name = string(get(request, :name, ""))
        raw_args = get(request, :arguments, Dict{String,Any}())
        tool_args = if raw_args isa Dict
            Dict{String,Any}(string(k) => v for (k, v) in raw_args)
        else
            Dict{String,Any}(string(k) => v for (k, v) in pairs(raw_args))
        end
        request_id = string(get(request, :request_id, ""))

        idx = findfirst(t -> t.name == tool_name, _session_tools())
        if idx === nothing
            return (type = :error, message = "Unknown session tool: $tool_name")
        end
        tool = _session_tools()[idx]
        # Caller identity = the invoking agent's Mcp-Session-Id (read before the
        # spawn so the captured `request` value is used). This path spawns a fresh
        # task per call, so the bare 2-arg setter below is already naturally scoped.
        caller = string(get(request, :caller, ""))
        agent_id = string(get(request, :agent_id, ""))
        notices = get(request, :notices, false) === true

        # Run tool handler on a default-pool thread so the interactive message
        # loop stays responsive to pings during CPU-intensive tool calls.
        Threads.@spawn begin
            try
                # Make progress function available via task-local storage
                task_local_storage(:gate_request_id, request_id)
                task_local_storage(:gate_progress, true)
                task_local_storage(:gate_caller, caller)
                task_local_storage(:gate_agent_id, agent_id)
                task_local_storage(:gate_caller_notices, notices)

                _t0 = time()
                result = try
                    r = _dispatch_tool_call(tool.handler, tool_args; tool_name = tool.name)
                    _notify_tool_observers(tool.name, tool_args, true, r, time() - _t0)
                    r
                catch e
                    _notify_tool_observers(tool.name, tool_args, false, sprint(showerror, e),
                                           time() - _t0)
                    rethrow()
                end
                _stderr_finish!()
                _publish_stream("tool_complete", string(result); request_id)
            catch e
                # A parameter mismatch is a usage mistake, not a runtime fault — publish the
                # concise explanation alone. Genuine errors keep their backtrace for debugging.
                _publish_stream(
                    "tool_error",
                    e isa ToolArgumentError ? e.msg : sprint(showerror, e, catch_backtrace());
                    request_id,
                )
            end
        end

        return (type = :accepted, request_id = request_id)
    elseif msg_type == :list_tools
        tool_meta = [_reflect_tool(t) for t in _session_tools()]
        return (type = :tools, tools = tool_meta)
    elseif msg_type == :shutdown
        _shutting_down!(true)
        _running!(false)
        return (type = :ok, message = "shutting down")
    elseif msg_type == :restart
        # Save metadata before cleanup
        old_name = string(get(request, :name, "julia"))
        old_session_id = _session_id()
        old_project = dirname(Base.active_project())
        # Taken before the _cleanup below, which resets the fields the replay needs.
        old_session = _SESSION[]

        # Signal the message-loop task's `finally` block to skip _cleanup().
        # We need the ZMQ sockets to stay open for ~0.3 s so the :ok reply
        # above actually reaches the client before we tear down the process.
        _restarting!(true)
        _running!(false)

        @async begin
            sleep(0.3)  # Let ZMQ reply flush through IPC buffer
            _restarting!(false)
            # Cleanup is BEST-EFFORT: a teardown hiccup (e.g. the broadcaster
            # wait under a busy/loaded process) must NOT abort the restart —
            # otherwise we'd drop the user to a shell instead of relaunching.
            # Always proceed to exec; _exec_restart has its own execvp fallback.
            try
                _cleanup()  # Close sockets, remove metadata files
            catch e
                @warn "Restart cleanup failed; proceeding to exec anyway" exception = (e, catch_backtrace())
            end
            try
                _exec_restart(old_name, old_session_id, old_project, old_session)
            catch e
                # execvp setup failed before the process could be replaced. Do NOT
                # exit(1) — that drops to a shell. Leave the (now gate-less) REPL
                # alive so the user can recover (e.g. call serve() again).
                @error "Restart exec failed; session left running without a gate — call KaimonGate.serve() to recover" exception = (e, catch_backtrace())
            end
        end

        return (type = :ok, message = "restarting via exec")
    # ── Debug Protocol ──────────────────────────────────────────────────────
    elseif msg_type == :debug_status
        paused = _DEBUG_PAUSED[]
        if paused !== nothing
            return (type = :debug_status, is_paused = true, paused...)
        else
            return (type = :debug_status, is_paused = false)
        end

    elseif msg_type == :debug_eval
        eval_ch = _DEBUG_EVAL_CH[]
        eval_ch === nothing &&
            return (type = :error, message = "Not paused at a breakpoint")
        code = string(get(request, :code, ""))
        result_ch = Channel{Any}(1)
        put!(eval_ch, code => result_ch)
        result = take!(result_ch)
        # Publish so TUI can show agent evals in console
        src = get(request, :source, :agent)
        _publish_stream("debug_eval", _serialize_result((source = src, code = code, result = result)))
        return (type = :debug_eval_result, result = result)

    elseif msg_type == :debug_continue
        resume_ch = _DEBUG_RESUME_CH[]
        resume_ch === nothing &&
            return (type = :error, message = "Not paused at a breakpoint")
        put!(resume_ch, :continue)
        return (type = :ok, message = "Execution resumed")

    elseif msg_type == :get_job_result
        eid = string(get(request, :eval_id, ""))
        cached = lock(_COMPLETED_RESULTS_LOCK) do
            get(_COMPLETED_RESULTS, eid, nothing)
        end
        if cached !== nothing
            return (type = :job_result, eval_id = eid, data = String(cached))
        else
            return (type = :not_found, eval_id = eid)
        end

    elseif msg_type == :cancel_job
        eid = string(get(request, :eval_id, ""))
        if !isempty(eid)
            cancel_job!(eid)
            return (type = :ok, message = "Job $eid marked for cancellation")
        end
        return (type = :error, message = "Missing eval_id")

    else
        return (type = :error, message = "unknown request type: $msg_type")
    end
end

# ── Multipart framing (ZMQ.jl 1.5 has no multipart helper) ────────────────────
# A DEALER→ROUTER message arrives as [identity, corr_id, payload]; the reply is
# sent with the same identity envelope and corr_id echoed back. recv the first
# frame within `timeout_s`, then the rest atomically while `rcvmore`.
function _recv_multipart(sock::ZMQ.Socket, timeout_s::Real)
    parts = Vector{UInt8}[_recv_within(sock, timeout_s)]   # may throw ZMQ.TimeoutError
    while sock.rcvmore
        push!(parts, _zmq_recv(sock))
    end
    return parts
end

"""
    _recv_request(sock, timeout_s) -> (parts, user)

One request's frames, and the ZAP user id of the connection it came on (`owner`, `peer:<id>`, or
`""` without CURVE), read from libzmq's metadata on the payload frame before anything is decoded.
"""
function _recv_request(sock::ZMQ.Socket, timeout_s::Real)
    _await_socket(_zmq_readable, sock, timeout_s) || throw(ZMQ.TimeoutError(repr(sock), Float64(timeout_s)))
    parts = Vector{UInt8}[]
    user = ""
    while true
        bytes, user = _recv_frame_from(sock)
        push!(parts, bytes)
        sock.rcvmore || break
    end
    return parts, user
end

# A `zmq_msg_t` is allocated here and closed before returning, so no `ZMQ.Message` is left for a
# finalizer to close on whichever thread the GC runs it (which can crash a thread mid-computation).
const _MSG_T_BYTES = 64

"One frame's bytes and the ZAP user id of its connection (`\"\"` with none). Call when `sock` is readable."
function _recv_frame_from(sock::ZMQ.Socket)
    m = Libc.malloc(_MSG_T_BYTES)
    m == C_NULL && throw(OutOfMemoryError())
    try
        ccall((:zmq_msg_init, ZMQ.lib.libzmq), Cint, (Ptr{Cvoid},), m)
        while true
            rc = ccall((:zmq_msg_recv, ZMQ.lib.libzmq), Cint, (Ptr{Cvoid}, Ptr{Cvoid}, Cint), m, sock, 0)
            rc >= 0 && break
            Libc.errno() == Libc.EINTR && continue
            throw(ZMQ.StateError(unsafe_string(ZMQ.lib.zmq_strerror(Libc.errno()))))
        end
        n = ccall((:zmq_msg_size, ZMQ.lib.libzmq), Csize_t, (Ptr{Cvoid},), m)
        p = ccall((:zmq_msg_data, ZMQ.lib.libzmq), Ptr{UInt8}, (Ptr{Cvoid},), m)
        bytes = copy(unsafe_wrap(Array, p, n))
        u = ccall((:zmq_msg_gets, ZMQ.lib.libzmq), Ptr{Cchar}, (Ptr{Cvoid}, Cstring), m, "User-Id")
        return bytes, u == C_NULL ? "" : unsafe_string(u)
    finally
        ccall((:zmq_msg_close, ZMQ.lib.libzmq), Cint, (Ptr{Cvoid},), m)
        Libc.free(m)
    end
end

function _send_multipart(sock::ZMQ.Socket, parts::Vector{Vector{UInt8}})
    n = length(parts)
    for (i, p) in enumerate(parts)
        send(sock, p; more = (i < n))
    end
end

# Drain whatever replies are ready onto the ROUTER (owner-only socket access).
function _drain_gate_outbox!(socket::ZMQ.Socket)
    while isready(_gate_outbox())
        (identity, corr_id, reply) = take!(_gate_outbox())
        try
            _send_multipart(socket, Vector{UInt8}[identity, corr_id, reply])
        catch
            # ROUTER drops replies to vanished peers (timed-out/gone clients) —
            # expected; nothing else can be done with this reply.
            _running() || break
        end
    end
end

# Where request tasks start. By default every request runs on a `:default`-pool task (the default
# lane), and at most `_GATE_MAX_WORKERS` of those run at once. A host process can install a router
# that sends some requests to threads of its own, e.g. a notebook worker serving status and UI
# requests from dedicated pools so they still answer while user code saturates `:default`.
const _REQUEST_ROUTER = Ref{Any}(nothing)

"""
    set_request_router!(router)

Install `router(request)` to choose where each incoming request runs. It returns `nothing` for the
default lane (a `:default`-pool task, counted against the in-flight cap `KAIMON_GATE_MAX_WORKERS`),
or a function `spawn(run)` that starts `run()` on a task of its choosing and returns without
waiting. Routed requests are not counted against the cap, so they are still read and served while
default-lane requests are backed up. `nothing` removes the router.
"""
set_request_router!(router) = (_REQUEST_ROUTER[] = router; nothing)

# The router's spawner for `request`, or `nothing` for the default lane.
function _request_spawner(request)
    router = _REQUEST_ROUTER[]
    router === nothing && return nothing
    try
        # Latest world: a router installed after the loop started is newer than the loop's world.
        return Base.invokelatest(router, request)
    catch e
        @warn "Kaimon gate request router failed; using the default lane" exception = e maxlog = 5
        return nothing
    end
end

function _start_request(identity::Vector{UInt8}, corr_id::Vector{UInt8}, request, spawner)
    Threads.atomic_add!(_gate_inflight(), 1)
    if spawner !== nothing
        try
            Base.invokelatest(spawner, () -> _serve_request(identity, corr_id, request, false))
            return nothing
        catch e
            # A broken spawner must not drop the request.
            @warn "Kaimon gate request spawner failed; using the default lane" exception = e maxlog = 5
        end
    end
    Threads.atomic_add!(_gate_default_inflight(), 1)
    Threads.@spawn _serve_request(identity, corr_id, request, true)
    return nothing
end

# A message from another person's hub (protocol v3), answered on a task of its own: its bytes go to the
# host's peer handler as text, and the handler's text is the reply. Nothing here deserializes them.
function _start_peer_request(identity::Vector{UInt8}, corr_id::Vector{UInt8}, payload::Vector{UInt8}, peer::String)
    Threads.atomic_add!(_gate_inflight(), 1)
    Threads.@spawn try
        f = _PEER_HANDLER[]
        text = String(copy(payload))
        reply = if f === nothing
            "{\"error\":\"This gate serves no one else's hub\"}"
        elseif !isvalid(text)
            "{\"error\":\"A request is UTF-8 text\"}"
        else
            try
                r = Base.invokelatest(f, peer, text)
                r isa AbstractString ? String(r) : "{\"error\":\"The peer handler gave no text\"}"
            catch e
                @debug "peer handler failed" peer exception = e
                "{\"error\":\"The request failed\"}"
            end
        end
        put!(_gate_outbox(), (identity, corr_id, Vector{UInt8}(codeunits(reply))))
    finally
        Threads.atomic_sub!(_gate_inflight(), 1)
        _gate_wake!()
    end
    return nothing
end

# Run one request to completion on its own task and hand the reply to the outbox.
# Never touches the socket. invokelatest so handle_message (and the session tools
# it calls) runs in the latest world age — required for tools whose types were
# defined after the gate loop started.
function _serve_request(identity::Vector{UInt8}, corr_id::Vector{UInt8}, request,
                        default_lane::Bool = true)
    # Release the slot in a `finally`: a throw after handle_message used to leak
    # it for the life of the process, and _GATE_MAX_WORKERS leaked slots stop
    # intake entirely.
    try
        reply = try
            Base.invokelatest(handle_message, request)
        catch e
            (type = :error, message = sprint(showerror, e))
        end
        io = IOBuffer()
        try
            serialize(io, reply)
        catch e
            # Still reply, or the client waits out its deadline for nothing.
            io = IOBuffer()
            serialize(io, (type = :error,
                           message = "reply not serializable: $(sprint(showerror, e))"))
        end
        put!(_gate_outbox(), (identity, corr_id, take!(io)))
    finally
        default_lane && Threads.atomic_sub!(_gate_default_inflight(), 1)
        Threads.atomic_sub!(_gate_inflight(), 1)
        _gate_wake!()   # an OwnerWake loop sends the reply now (no-op when it polls)
    end
    return nothing
end

# ── ZMQ error classification for the owner loop ───────────────────────────────
# ZMQ.jl raises StateError for every recv errno other than EAGAIN, carrying only
# the strerror text. EINTR (a signal landed during the recv) is transient and the
# socket is fine; ETERM and ENOTSOCK mean it will never deliver again. Build the
# comparison text with the same zmq_strerror ZMQ.jl used, so it matches.
_zmq_errno_msg(errno::Integer) = unsafe_string(ZMQ.lib.zmq_strerror(Cint(errno)))

"""
    _zmq_error_disposition(e::ZMQ.StateError) -> :retry | :restart

`:retry` for EINTR (reissue on the same socket); `:restart` for ETERM, ENOTSOCK
and anything unrecognised (hand the loop to `_supervise_message_loop`, which
probes the socket, rebinds it if dead and respawns the loop).
"""
function _zmq_error_disposition(e::ZMQ.StateError)
    msg = String(e.msg)
    if msg == _zmq_errno_msg(Base.Libc.EINTR) || occursin("Interrupted system call", msg)
        return :retry
    end
    return :restart
end

function message_loop(socket::ZMQ.Socket)
    # Adaptive recv timeout: short while a worker reply may be pending (so it
    # flushes within a few ms), long when idle (so the gate doesn't busy-poll).
    # See _GATE_RCVTIMEO_BUSY/_IDLE for why (the 200ms drag-lag fix).
    # With `serve(; owner_wake = true)` it parks on an `OwnerWake` instead and a request task
    # wakes it once its reply is queued (`_gate_wake!`).
    wake = _owner_wake_enabled() ? OwnerWake(socket) : nothing
    _GATE_WAKE[] = wake
    # Default-lane requests received while that lane was at the cap, oldest first.
    deferred = Tuple{Vector{UInt8},Vector{UInt8},Any}[]
    try
    while _running()
        try
            # 1. flush any ready worker replies first (owner-only socket access)
            _drain_gate_outbox!(socket)

            # 2. start deferred default-lane requests as slots free up
            while !isempty(deferred) && _gate_default_inflight()[] < _GATE_MAX_WORKERS[]
                (d_identity, d_corr_id, d_request) = popfirst!(deferred)
                _start_request(d_identity, d_corr_id, d_request, nothing)
            end

            # 2a. backpressure: with a full backlog of deferred requests, stop reading and
            #     let the ROUTER queue the rest. Short of that, keep reading even while the
            #     default lane is at the cap, so routed requests (status, cancel) get through.
            if length(deferred) >= _GATE_MAX_DEFERRED[]
                wake === nothing ? sleep(0.005) : await_work!(wake)
                continue
            end

            received = if wake === nothing
                # 2b. pick recv timeout: poll fast while a reply may be in flight (a
                #     worker running, or one already queued between drain and now) or a
                #     deferred request is waiting for a slot, else wait long.
                timeout_ms = (_gate_inflight()[] > 0 || !isempty(deferred) || isready(_gate_outbox())) ?
                             _GATE_RCVTIMEO_BUSY[] : _GATE_RCVTIMEO_IDLE[]

                # 3. recv one request — [identity, corr_id, payload] — within that timeout
                _recv_request(socket, timeout_ms / 1000)
            else
                # 2b/3. nothing to read: park until a request arrives or a reply is queued;
                #       readable, so the recv returns at once
                if !_zmq_readable(socket)
                    park!(wake)
                    continue
                end
                _recv_request(socket, 1.0)
            end
            (parts, user) = received
            length(parts) >= 3 || continue
            identity = parts[1]
            corr_id = parts[2]
            payload = parts[end]

            # Another person's hub (protocol v3): never deserialized; its text goes to the peer handler.
            if startswith(user, "peer:")
                _start_peer_request(identity, corr_id, payload, user[6:end])
                continue
            end

            request = try
                deserialize(IOBuffer(payload))
            catch
                io = IOBuffer()
                serialize(io, (type = :error, message = "malformed request"))
                put!(_gate_outbox(), (identity, corr_id, take!(io)))
                continue
            end

            # 4. hand off to a worker — DO NOT run inline (a slow sync eval or a
            #    blocked debug_eval must not stall intake / pings).
            spawner = _request_spawner(request)
            if spawner === nothing && _gate_default_inflight()[] >= _GATE_MAX_WORKERS[]
                push!(deferred, (identity, corr_id, request))
            else
                _start_request(identity, corr_id, request, spawner)
            end
        catch e
            _running() || break   # clean shutdown
            # Timeout is expected — just loop to check _running() and drain outbox.
            e isa ZMQ.TimeoutError && continue
            if e isa ZMQ.StateError
                if _zmq_error_disposition(e) === :retry
                    # EINTR: a signal (SIGCHLD from a child, SIGUSR1 from a backtrace
                    # request) landed during the recv. The socket is fine.
                    @debug "Kaimon gate message loop: transient ZMQ error, retrying" exception = e
                    continue
                end
                # The socket or context is unusable: rethrow to the supervisor, which
                # rebinds and respawns. A `break` here left the gate bound and
                # _running() but deaf for the rest of the process.
                @warn "Kaimon gate ROUTER socket unusable; leaving message_loop for the supervisor" exception = e
                rethrow()
            end
            if e isa EOFError
                @warn "Kaimon gate message loop hit EOF; leaving message_loop for the supervisor" exception = e
                rethrow()
            end
            @warn "Kaimon gate message loop error (continuing)" exception = (e, catch_backtrace()) maxlog = 20
        end
    end
    finally
        if wake !== nothing
            _GATE_WAKE[] === wake && (_GATE_WAKE[] = nothing)
            close(wake)
        end
    end

    # Final bounded drain so in-flight replies (notably the :shutdown / :restart
    # :ok that the client is still waiting on) get flushed before teardown. The
    # :restart handler then sleeps 0.3s before execvp, so the reply lands.
    # `yield`, not `sleep`: at exit this runs inside libuv's loop, where a timer never fires.
    deadline = time() + 1.0
    while (isready(_gate_outbox()) || _gate_inflight()[] > 0) && time() < deadline
        try
            _drain_gate_outbox!(socket)
        catch
            break
        end
        yield()
    end
end

