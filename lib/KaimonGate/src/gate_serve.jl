# ─────────────────────────────────────────────────────────────────────────────
# KaimonGate · serve / stop / restart lifecycle  (split from gate.jl; part of the KaimonGate module)
# ─────────────────────────────────────────────────────────────────────────────

# ── Public API ────────────────────────────────────────────────────────────────

"""
    serve(; session_id=nothing, force=false, tools=GateTool[], namespace="", allow_mirror=true, allow_restart=true)

Start the eval gate. Binds a ZMQ REP socket on an IPC endpoint and
listens for eval requests from the Kaimon TUI server.

Non-blocking — returns immediately. The gate runs in a background task.
The session name is derived automatically from the active project path.

Skips registration for non-interactive processes (no TTY). Use `force=true`
to override the TTY check.

# Arguments
- `session_id::Union{String,Nothing}`: Reuse a session ID (e.g. after exec restart)
- `force::Bool`: Skip the TTY gate (for non-interactive processes that want a gate)
- `tools::Vector{GateTool}`: Session-scoped tools to expose via MCP. Registration on an
  already-running gate is ADDITIVE: a tool with a name already registered replaces that
  one, and every other tool already on the gate survives. This is what lets a session have
  several independent registrants, a host, a worker, and any package extension that
  registers on load, none of which can see the others.
- `namespace::String`: Stable prefix for tool names. Auto-derived from project basename
  if empty. Use explicit namespaces for multi-instance workflows:
  ```julia
  serve(tools=tools, namespace="todo_dev")    # branch A
  serve(tools=tools, namespace="todo_main")   # branch B
  ```
- `mode::Symbol`: Transport mode — `:ipc` (default, local Unix socket) or
  `:tcp` (network-accessible, for remote debugging).
- `host::String`: Bind address for TCP mode (default `"127.0.0.1"`, localhost only).
  Use `"0.0.0.0"` to accept connections from remote machines (no auth — use with care).
- `port::Int`: Port for TCP mode (default `0` = ephemeral, ZMQ picks a free port).
  Both REP and PUB sockets support this. Use a fixed port for predictable endpoints.
- `discoverable::Bool`: Whether to advertise this gate in the local discovery registry
  (default `true`). When `false`, the gate serves normally but writes no metadata file, so
  the Kaimon TUI / MCP server won't list it or import its tools — for embedded/private gates
  that clients reach via explicit endpoints (e.g. TachiRei atoms, reached on demand by id).
  IPC only; TCP gates are never file-discovered (they're connected via `connect_tcp!`).
- `owner_wake::Bool`: Event-driven request loop (default `false`). The loop parks until a
  request arrives or a reply is queued and sends each reply at once, instead of noticing
  queued replies on a short receive timeout. Lowers the latency of sequential requests.

# Example
```julia
using KaimonGate
KaimonGate.serve()

# With custom tools
KaimonGate.serve(tools=[GateTool("send_key", my_key_handler)])

# TCP mode for remote debugging (e.g. from a model server)
KaimonGate.serve(mode=:tcp, port=9876, force=true)
```

# Environment variables
These override the keyword defaults when set:
- `KAIMON_GATE_MODE`: `"ipc"` or `"tcp"` (default: `"ipc"`)
- `KAIMON_GATE_HOST`: Bind address for TCP (default: `"127.0.0.1"`)
- `KAIMON_GATE_PORT`: Port for TCP (default: `"0"` = ephemeral)
- `KAIMON_GATE_STREAM_PORT`: PUB stream port for TCP (default: `"0"` = ephemeral).
  Use a fixed port when tunneling so the client can connect to a known port.
- `KAIMON_GATE_OWNER_WAKE`: `"1"` or `"0"` for `owner_wake`.
"""
function serve(;
    session_id::Union{String,Nothing} = nothing,
    force::Union{Bool,Nothing} = nothing,
    tools::Vector{GateTool} = GateTool[],
    namespace::String = "",
    allow_mirror::Bool = true,
    allow_restart::Bool = true,
    spawned_by::String = "user",
    on_shutdown::Any = nothing,
    infiltrator::Bool = true,
    mode::Union{Symbol,Nothing} = nothing,
    host::Union{String,Nothing} = nothing,
    port::Union{Int,Nothing} = nothing,
    stream_port::Union{Int,Nothing} = nothing,
    curve::Union{Bool,Nothing} = nothing,
    server_secret::Union{String,Nothing} = nothing,
    allow_any::Union{Bool,Nothing} = nothing,
    allowed_clients::Union{Vector{String},Nothing} = nothing,
    discoverable::Bool = true,
    owner_wake::Union{Bool,Nothing} = nothing,
)
    # Resolve defaults: explicit kwargs > env vars > kaimon.toml [gate] > defaults
    toml = _load_gate_config()

    if mode === nothing
        env_mode = get(ENV, "KAIMON_GATE_MODE", "")
        has_env_port = haskey(ENV, "KAIMON_GATE_PORT") || haskey(ENV, "KAIMON_GATE_STREAM_PORT")
        toml_mode = get(toml, "mode", "")
        has_toml_port = haskey(toml, "port") || haskey(toml, "stream_port")
        mode = if !isempty(env_mode)
            Symbol(env_mode)
        elseif has_env_port
            :tcp
        elseif toml_mode == "tcp" || has_toml_port
            :tcp
        else
            :ipc
        end
    end
    if host === nothing
        env_host = get(ENV, "KAIMON_GATE_HOST", "")
        host = !isempty(env_host) ? env_host :
            get(toml, "host", "127.0.0.1")
    end
    if port === nothing
        env_port = get(ENV, "KAIMON_GATE_PORT", "")
        port = !isempty(env_port) ? parse(Int, env_port) :
            Int(get(toml, "port", 0))
    end
    if stream_port === nothing
        env_sp = get(ENV, "KAIMON_GATE_STREAM_PORT", "")
        stream_port = !isempty(env_sp) ? parse(Int, env_sp) :
            Int(get(toml, "stream_port", 0))
    end
    if force === nothing
        force = Bool(get(toml, "force", false))
    end
    # CURVE (opt-in TCP encryption + auth). server_secret defaults to nothing here
    # and is resolved (env > persisted keypair) inside _resolve_server_keypair.
    _truthy(s) = lowercase(strip(s)) in ("1", "true", "yes", "on")
    if curve === nothing
        env_curve = get(ENV, "KAIMON_GATE_CURVE", "")
        curve = !isempty(env_curve) ? _truthy(env_curve) : Bool(get(toml, "curve", false))
    end
    if allow_any === nothing
        env_aa = get(ENV, "KAIMON_GATE_CURVE_ALLOW_ANY", "")
        allow_any = !isempty(env_aa) ? _truthy(env_aa) : Bool(get(toml, "curve_allow_any", false))
    end
    if allowed_clients === nothing
        env_allow = get(ENV, "KAIMON_GATE_CURVE_ALLOW", "")
        allowed_clients = isempty(env_allow) ? String[] :
            String[String(strip(x)) for x in split(env_allow, ",") if !isempty(strip(x))]
    end
    if owner_wake === nothing
        env_ow = get(ENV, "KAIMON_GATE_OWNER_WAKE", "")
        owner_wake = !isempty(env_ow) ? _truthy(env_ow) : Bool(get(toml, "owner_wake", false))
    end
    _OWNER_WAKE_ON[] = owner_wake

    mode in (:ipc, :tcp) || throw(ArgumentError("mode must be :ipc or :tcp, got :$mode"))
    _serve(;
        name = basename(dirname(something(Base.active_project(), "julia"))),
        session_id,
        force,
        tools,
        namespace,
        allow_mirror,
        allow_restart,
        spawned_by,
        on_shutdown,
        infiltrator,
        mode,
        host,
        port,
        stream_port,
        curve,
        server_secret,
        allow_any,
        allowed_clients,
        discoverable,
    )
end

function _serve(;
    name::String,
    session_id::Union{String,Nothing},
    force::Bool = false,
    tools::Vector{GateTool} = GateTool[],
    namespace::String = "",
    allow_mirror::Bool = true,
    allow_restart::Bool = true,
    spawned_by::String = "user",
    on_shutdown::Any = nothing,
    infiltrator::Bool = true,
    mode::Symbol = :ipc,
    host::String = "127.0.0.1",
    port::Int = 9876,
    stream_port::Int = 0,
    curve::Bool = false,
    server_secret::Union{String,Nothing} = nothing,
    allow_any::Bool = false,
    allowed_clients::Vector{String} = String[],
    discoverable::Bool = true,
)
    # Capture original argv for restart replay (once, on first call)
    _capture_original_argv()

    # Interactive gate: skip scripts, -e commands, precompilation, workers, etc.
    # TCP mode always forces — it's designed for non-interactive processes (model servers).
    if !force && mode != :tcp && !isinteractive()
        @debug "Skipping gate: non-interactive session"
        return nothing
    end

    # A gate the caller asked to be LOCAL (IPC). On Windows we bind it over TCP (no IPC
    # transport), but it stays a local, tokenless, file-discoverable gate — as opposed to
    # an EXPLICIT `mode=:tcp`, which is a remote gate connected via `connect_tcp!` and not
    # file-advertised. Captured before the coercion below so the metadata gate can tell
    # the two apart.
    local_gate = (mode === :ipc)

    # ZMQ has no IPC transport on Windows (`bind` throws "Protocol not supported"). Coerce
    # IPC → TCP for the actual bind, AFTER the interactive-skip check above so skip
    # semantics are unchanged. The ephemeral TCP port is recorded in the session metadata,
    # so discovery/reconnect works the same as an IPC socket path does elsewhere.
    # `_NO_IPC_TRANSPORT` is the platform flag (overridable in tests).
    if _NO_IPC_TRANSPORT[] && mode === :ipc
        @debug "KaimonGate: IPC unsupported on Windows — binding TCP instead"
        mode = :tcp
    end
    # Remember whether this TCP gate is a coerced-local one (vs an explicit remote gate),
    # so restart can reproduce the coercion instead of pinning it to mode=:tcp (which would
    # drop discovery metadata and orphan the restarted session).
    local_tcp_coerced = local_gate && mode === :tcp

    # Restart gate: if KAIMON_RESTART_SESSION is set the current process was
    # launched by _exec_restart.  Any serve() call — whether from startup.jl,
    # app code (force=true), or our injected -e fallback — picks up the
    # session_id so the TUI can reconnect to the same session.
    if session_id === nothing
        restart_sid = get(ENV, "KAIMON_RESTART_SESSION", "")
        if !isempty(restart_sid)
            session_id = pop!(ENV, "KAIMON_RESTART_SESSION")
        end
    end

    # Whether the CALLER named a namespace, captured before the auto-derive below fills one
    # in. A late registrant joining a running gate must not rename the incumbent tools at the
    # MCP layer, and after auto-derivation `namespace` is never empty, so the distinction
    # cannot be recovered further down.
    namespace_given = !isempty(namespace)

    # Auto-derive namespace from project basename if not specified
    if isempty(namespace)
        project = something(Base.active_project(), "julia")
        namespace = lowercase(replace(basename(dirname(project)), r"[^a-zA-Z0-9]" => "_"))
    end

    if _running()
        if session_id !== nothing && session_id != _session_id()
            # Restart with a specific session_id (e.g. _exec_restart) —
            # stop the gate started by startup.jl and continue below
            # to rebind with the requested session_id.
            old_task = _gate_task()
            _cleanup()
            # Wait for old message loop task to finish so its `finally`
            # block doesn't race with the new gate we're about to create.
            if old_task !== nothing && !istaskdone(old_task)
                try
                    wait(old_task)
                catch
                end
            end
        elseif !isempty(tools)
            # Gate already running — MERGE tools by name; the TUI health checker
            # picks up changes via pong and sends tools/list_changed.
            #
            # Registration is ADDITIVE because a session has more than one registrant and
            # none of them can see the others. A gate host registers its own tools at boot,
            # a notebook worker registers the tools its host drives it through, and any
            # package extension loaded into the session registers on `__init__`. Under
            # wholesale replacement whichever call ran last silently won, and the loser was
            # not a missing feature but a broken session: a `using SomePackage` that fires an
            # extension's `serve(tools = ...)` used to drop the worker's own tools, so the
            # host could no longer talk to the process at all. An extension cannot merge from
            # its side, because it has no way to read what is already registered.
            #
            # Same name replaces, so re-registering is still how a registrant updates its own
            # tools; everything else survives. Order is stable: incumbents keep their
            # positions and genuinely new tools append.
            merged = copy(_session_tools())
            added = 0
            for t in tools
                idx = findfirst(x -> x.name == t.name, merged)
                if idx === nothing
                    push!(merged, t)
                    added += 1
                else
                    merged[idx] = t
                end
            end
            _session_tools!(merged)
            # Only an EXPLICIT namespace re-labels a running gate. An auto-derived one says
            # nothing the gate does not already know, and adopting it would rename every
            # incumbent tool at the MCP layer on behalf of a caller that never asked.
            namespace_given && (_session_namespace!(namespace))
            if !allow_mirror
                _allow_mirror!(false)
                _mirror_repl!(false)
            end
            @info "Registered $(length(tools)) tool(s) on running gate ($added new, \
                   $(length(merged)) total; session=$(_session_id()))"
            return _session_id()
        else
            # Same session already running (e.g. startup.jl created the gate,
            # then our injected -e fallback fires).  Update mutable options so
            # allow_mirror / allow_restart from the original session are
            # restored; namespace is auto-derived so it will match already.
            _allow_mirror!(allow_mirror)
            _allow_restart!(allow_restart)
            return _session_id()
        end
    end

    # namespace / allow_mirror / allow_restart are already locals here and go straight into
    # the session below; only the fields whose call sites have not migrated keep a Ref.

    # Ensure socket directory exists
    sock_dir()  # ensure it exists (mkpath is inside)

    # Generate or reuse session ID
    sid = session_id !== nothing ? session_id : string(Base.UUID(rand(UInt128)))
    # Checked here rather than at each bind so an over-long cache dir fails before
    # any socket exists, not between the two. Mode is already Windows-coerced.
    mode === :ipc && _check_ipc_path_length(sid)
    start_time = time()
    mirror_repl = if allow_mirror
        try
            _MIRROR_PREF_PROVIDER[]()
        catch
            false
        end
    else
        false
    end

    # Create ZMQ context and sockets. The request socket is a ROUTER (protocol
    # v2): a single client DEALER multiplexes concurrent requests onto it, demuxed
    # by correlation id. Replaces the old REP, which forced strict request/reply
    # alternation and drove per-request ephemeral REQ churn on the client.
    ctx = Context()
    # libzmq background I/O threads (default 1) — set before any socket is created.
    # More can raise throughput when one I/O thread saturates (KAIMON_ZMQ_IO_THREADS).
    let n = tryparse(Int, get(ENV, "KAIMON_ZMQ_IO_THREADS", ""))
        n === nothing || n < 1 || (try; ctx.io_threads = n; catch; end)
    end
    socket = _zmq_socket(ctx, ROUTER)

    # Set auth token for TCP mode.
    # Priority: KAIMON_GATE_TOKEN env var > host-provided token > none.
    # Standalone there's no host token, so the gate is open unless the env var is
    # set; full Kaimon injects a token derived from its security config via
    # set_auth_token_provider!.
    auth_token = ""
    if mode == :tcp
        env_token = get(ENV, "KAIMON_GATE_TOKEN", "")
        if !isempty(env_token)
            auth_token = env_token
        else
            # Host-provided token (Kaimon derives it from its security config).
            # Standalone the default provider returns "" — no auth, same as :lax.
            try
                tok = Base.invokelatest(_AUTH_TOKEN_PROVIDER[])
                isempty(tok) || (auth_token = tok)
            catch
                # No provider/config — no auth (same as lax)
            end
        end
    end

    # CURVE (opt-in, TCP only): make the REP socket a CURVE server. Unless
    # allow_any, also start a ZAP handler (one per context, covers PUB too) and
    # set ZAP_DOMAIN so libzmq enforces the client allow-list (fail-closed: an
    # empty authorized_clients list rejects everyone). Apply before bind.
    curve_on = mode == :tcp && curve
    curve_server_public, curve_server_secret = "", ""
    zap_socket, zap_task = nothing, nothing
    # Assigned while the sockets open below, read after.
    tcp_host, tcp_port, tcp_stream_port = "127.0.0.1", 0, 0   # unused by an IPC gate
    local endpoint, stream_endpoint
    pub_socket, mpath = nothing, nothing
    try
        if curve_on
            curve_server_public, curve_server_secret = _resolve_server_keypair(server_secret)
            for ck in allowed_clients
                isempty(ck) || authorize_client!(ck)
            end
            # Started before the session exists, so it hands its handles back for the session
            # below to hold; closing that socket is what stops it.
            allow_any || ((zap_socket, zap_task) = _start_zap_handler!(ctx; allow_any = false))
        end
        # Shared with _ensure_router!, so a supervisor rebind replays exactly this. The secret is
        # passed rather than read from the session: this runs before the session is built, and
        # the ZAP handler above must already be up before any CURVE socket binds.
        _configure_router_socket!(socket; curve = curve_on, allow_any,
                                  server_secret = curve_server_secret)

        # Bind endpoint — IPC (local socket file) or TCP (network port)
        # TCP mode supports port=0 for ephemeral port assignment (ZMQ picks a free port).
        if mode == :tcp
            bind(socket, "tcp://$(host):$(port)")
            endpoint = rstrip(ZMQ._get_last_endpoint(socket), '\0')
            # Keep the RESOLVED settings for restart replay and for a supervisor rebind: a gate
            # asked for port 0 must come back on the port it actually got, not on 0.
            tcp_host = host
            m = match(r":(\d+)$", endpoint)
            tcp_port = m !== nothing ? parse(Int, m.captures[1]) : port
        else
            sock_path = joinpath(sock_dir(),"$(sid).sock")
            endpoint = "ipc://$(sock_path)"
            bind(socket, endpoint)
        end

        # Create XPUB socket for streaming stdout/stderr to TUI. XPUB is wire-
        # compatible with SUB clients but also delivers subscription events, which the
        # broadcaster turns into per-topic presence (see _stream_broadcaster).
        # sndhwm=0: unlimited send buffer — never drop messages under load.
        # linger=0: close() returns immediately.
        # rcvtimeo=0: non-blocking subscription recv (the owner polls events first).
        pub_socket = _zmq_socket(ctx, XPUB)
        pub_socket.sndhwm = 0
        pub_socket.linger = 0
        pub_socket.rcvtimeo = 0
        # XPUB_VERBOSER: deliver EVERY subscribe/unsubscribe (not just 0->1/1->0) so
        # we can count subscribers per topic.
        _setsockopt_int(pub_socket, _ZMQ_XPUB_VERBOSER, 1)
        # TCP keepalive: detect dead viewers so libzmq emits their unsubscribe and the
        # count self-corrects on ungraceful disconnects (IPC detects peer-close already).
        if mode == :tcp
            _setsockopt_int(pub_socket, _ZMQ_TCP_KEEPALIVE, 1)
            _setsockopt_int(pub_socket, _ZMQ_TCP_KEEPALIVE_IDLE, 30)
            _setsockopt_int(pub_socket, _ZMQ_TCP_KEEPALIVE_INTVL, 5)
            _setsockopt_int(pub_socket, _ZMQ_TCP_KEEPALIVE_CNT, 3)
        end
        # CURVE: same server treatment as the REP socket (ZAP handler already running).
        if curve_on
            make_curve_server!(pub_socket, curve_server_secret)
            allow_any || _setsockopt_str(pub_socket, _ZMQ_ZAP_DOMAIN, _ZAP_DOMAIN)
        end
        if mode == :tcp
            bind(pub_socket, "tcp://$(host):$(stream_port)")
            stream_endpoint = rstrip(ZMQ._get_last_endpoint(pub_socket), '\0')
            m = match(r":(\d+)$", stream_endpoint)
            tcp_stream_port = m !== nothing ? parse(Int, m.captures[1]) : stream_port
        else
            stream_endpoint = "ipc://$(joinpath(sock_dir(),"$(sid)-stream.sock"))"
            bind(pub_socket, stream_endpoint)
        end

        # Write metadata file for session discovery. Written for every LOCAL gate: real IPC
        # gates, and Windows gates that were coerced IPC → TCP (`local_gate`) — the server
        # finds those by file and connects to the recorded `tcp://127.0.0.1:<port>` exactly as
        # it would an IPC socket path (see `discover_sessions`). Without this a Windows gate
        # advertises nothing and is never discovered — the extension/session startup then times
        # out. An EXPLICIT `mode=:tcp` gate is remote (connected via connect_tcp!) and writes no
        # file. `discoverable=false` serves the gate but keeps it out of the registry entirely
        # (embedded/private gates reached via explicit endpoints).
        if discoverable && (mode != :tcp || local_gate)
            mpath = write_metadata(sid, name, endpoint, stream_endpoint; spawned_by, mode)
            # Diagnostic: confirms serve() reached the advertise step and WHERE it wrote — so a
            # "never connected" failure can be split into "gate never advertised" vs "advertised
            # but the server didn't discover it". For a SPAWNED gate (server session / extension)
            # this lands in that process's captured log where it's wanted; for a user's own
            # interactive gate (spawned_by == "user") it's just REPL noise, so drop it to @debug.
            _adv = "Kaimon gate advertised for discovery at $endpoint (mode=$mode, metadata: $mpath)"
            spawned_by == "user" ? (@debug _adv) : (@info _adv)
        end

        # Start message loop on an interactive thread so it stays scheduled even
        # when the main thread is busy executing REPL code.
        # Async handlers (eval_async, tool_call_async) use Threads.@spawn to run
        # on the default thread pool, keeping this interactive thread free to
        # answer pings during CPU-intensive operations.
        # Everything above has resolved this gate's identity, so gather it into one session.
        # Built here, before any task spawns, so the tasks see a complete session. Call sites are
        # migrating onto it field by field; until they all have, the module Refs are kept in step
        # and remain the source of truth.
        _SESSION[] = GateSession(;
            id = sid, namespace = namespace, mode = mode,
            tcp_host = tcp_host, tcp_port = tcp_port,
            tcp_stream_port = tcp_stream_port, auth_token = auth_token,
            local_tcp_coerced = local_tcp_coerced, allow_mirror = allow_mirror,
            allow_restart = allow_restart, mirror_repl = mirror_repl,
            start_time = start_time,
            context = ctx, socket = socket,
            stream_socket = pub_socket, stream_endpoint = stream_endpoint,
            curve_enabled = curve_on, curve_allow_any = allow_any,
            curve_server_secret = curve_server_secret,
            curve_server_public = curve_server_public,
            zap_socket = zap_socket, zap_task = zap_task,
            on_shutdown = on_shutdown, tools = tools,
            running = true,
        )
    catch
        # No session holds these yet, and the ZAP handler runs until its socket is closed.
        mpath === nothing || rm(mpath; force = true)
        _abandon_serve!(ctx, (socket, pub_socket, zap_socket), zap_task)
        rethrow()
    end

    # Register cleanup
    atexit(() -> _stop(; exiting = true))
    _running!(true)
    # Broadcaster owns the XPUB stream socket (send + subscription recv). Runs on
    # :interactive so it stays scheduled alongside the message loop.
    _stream_task!(Threads.@spawn :interactive begin
        try
            _stream_broadcaster(pub_socket)
        catch e
            if _running()
                @warn "Kaimon gate stream broadcaster exited while the gate is running" exception = (e, catch_backtrace())
            else
                @debug "Stream broadcaster exited" exception = e
            end
        end
    end)
    local this_task
    this_task = Threads.@spawn :interactive begin
        try
            _supervise_message_loop(socket)
        catch e
            # message_loop faults are handled inside the supervisor; this is the
            # supervisor itself failing.
            @error "Kaimon gate supervisor task exited" exception = (e, catch_backtrace())
        finally
            if _shutting_down()
                # Remote shutdown: run optional cleanup hook, then exit
                _shutting_down!(false)
                hook = _on_shutdown()
                if hook !== nothing
                    try
                        ch = Channel{Nothing}(1)
                        @async begin
                            try
                                Base.invokelatest(hook)
                            catch e
                                @debug "on_shutdown hook error" exception = e
                            finally
                                put!(ch, nothing)
                            end
                        end
                        # Wait up to 5s for the hook to complete
                        timer = Timer(5.0)
                        @async begin
                            wait(timer)
                            isready(ch) || put!(ch, nothing)
                        end
                        take!(ch)
                        close(timer)
                    catch
                    end
                end
                _cleanup()
                exit(0)
            end
            # Otherwise don't call _cleanup() here — stop() owns cleanup
            # via atexit. With Threads.@spawn :interactive, this finally
            # block can race with stop() during Julia shutdown, causing
            # double-cleanup of ZMQ resources and intermittent segfaults.
        end
    end
    _gate_task!(this_task)

    _start_revise_watcher()

    # Install Infiltrator hook if available — makes @infiltrate route through
    # the gate's breakpoint protocol instead of opening an interactive prompt.
    if infiltrator
        try
            _install_infiltrator_hook!()
        catch
            # Infiltrator not loaded yet — will be picked up by package callback below.
        end
        # Register a package-load callback so the hook installs as soon as Infiltrator
        # gets loaded (e.g. via `using GateToolTest` from the REPL).
        push!(Base.package_callbacks, function (pkgid)
            _running() || return
            _INFILTRATOR_HOOKED[] && return
            _INFILTRATOR_DISABLED[] && return
            pkgid.name == "Infiltrator" || return
            try
                _install_infiltrator_hook!()
            catch
            end
        end)
    end

    # Override Profile peek report to write to a file instead of stderr.
    # When SIGINFO/SIGUSR1 fires, the C runtime prints a small message to
    # stderr, but the bulk profile output goes through this Julia function.
    # Writing to a file avoids filling the PTY buffer and deadlocking.
    _install_peek_report_override(sid)

    emoticon = try
        _PERSONALITY_PROVIDER[]()
    catch
        "⚡"
    end
    print("  $emoticon ")
    printstyled("Kaimon gate "; color = :green, bold = true)
    printstyled("listening"; color = :green)
    printstyled(" ($name)\n"; color = :light_black)
    let (kg_ver, kg_dir) = _build_info()
        printstyled("  KaimonGate v$kg_ver"; color = :light_black)
        kg_dir === nothing || printstyled(" — $kg_dir"; color = :light_black)
        # Under the full Kaimon CLI, the host injects its own version via the
        # provider hook. Surface it only when it differs from KaimonGate's own
        # (standalone they're the same, so nothing extra is shown).
        host_ver = try
            string(Base.invokelatest(_VERSION_PROVIDER[]))
        catch
            kg_ver
        end
        host_ver == kg_ver || printstyled(" (Kaimon v$host_ver)"; color = :light_black)
        print("\n")
    end
    if mode == :tcp
        printstyled("  TCP mode: "; color = :light_black)
        printstyled("$endpoint"; color = :cyan)
        printstyled(" (PUB: $stream_endpoint)\n"; color = :light_black)
        if !isempty(_auth_token())
            printstyled("  Auth token: "; color = :light_black)
            printstyled("$(_auth_token())\n"; color = :yellow)
        else
            printstyled("  Auth: "; color = :light_black)
            printstyled("none (lax mode)\n"; color = :yellow)
        end
        if _curve_enabled()
            printstyled("  🔒 CURVE: "; color = :light_black)
            printstyled("on"; color = :green)
            printstyled(_curve_allow_any() ? " (pin-only)" : " (allow-list)";
                        color = :light_black)
            printstyled("\n  Server key: "; color = :light_black)
            printstyled("$(_curve_server_public())\n"; color = :cyan)
        end
    end
    if _mirror_repl()
        printstyled("  host REPL mirroring enabled\n"; color = :light_black)
    end

    return sid
end

# ── Control-plane supervision ─────────────────────────────────────────────────
# The ROUTER owner loop is the gate's whole control plane. If it exits while the
# gate is running, Kaimon gets no pong and every tool call fails with "Gate not
# connected" while the process, the bound socket and _running() all look healthy.
# It used to be spawned once with its exit swallowed at @debug, so one EINTR
# silenced a gate for the rest of the process.

_gate_should_run() = _running() && !_shutting_down() && !_restarting()

# sleep(s) that returns early when the gate is asked to stop, so a backoff never
# holds up stop()/restart(), which wait on the gate task.
function _sleep_while_running(s::Real)
    deadline = time() + s
    while _gate_should_run() && time() < deadline
        sleep(clamp(deadline - time(), 0.001, 0.05))
    end
    return nothing
end

"""
    _supervise_message_loop(socket)

Run `message_loop` for as long as the gate should be running. It returns normally
only once `_running()` is false; any other exit is logged and the loop is respawned
after a backoff, on a rebound ROUTER if the old one is dead (`_ensure_router!`).
`stop()`, `restart()`, `:shutdown` and `:restart` clear the lifecycle flags
first, so they exit here quietly.
"""
function _supervise_message_loop(socket::ZMQ.Socket)
    backoff = 0.1
    while _gate_should_run()
        t0 = time()
        err = nothing
        try
            message_loop(socket)
        catch e
            err = (e, catch_backtrace())
        end
        if !_gate_should_run()
            err === nothing || @debug "Kaimon gate message loop error during shutdown" exception = err
            break
        end
        # A healthy stretch before the fault resets the backoff.
        time() - t0 > 60.0 && (backoff = 0.1)
        uptime_s = round(time() - t0; digits = 1)
        if err === nothing
            @warn "Kaimon gate message loop returned while the gate is running; respawning" uptime_s backoff_s = backoff
        else
            @error "Kaimon gate message loop died; respawning" exception = err uptime_s backoff_s = backoff
        end
        _sleep_while_running(backoff)
        backoff = min(backoff * 2, 5.0)
        _gate_should_run() || break
        socket = try
            _ensure_router!(socket)
        catch e
            # Context gone or bind failed: keep the old handle, probe again next pass.
            @error "Kaimon gate could not rebind its ROUTER socket; will retry" exception = (e, catch_backtrace())
            socket
        end
    end
    return nothing
end

"""
    _configure_router_socket!(socket; curve, allow_any)

Per-socket options for the request ROUTER, applied by `serve` and replayed by
`_ensure_router!` on a rebind. No `rcvtimeo`: `message_loop` bounds each receive
itself (`_recv_within`, see `_GATE_RCVTIMEO_BUSY`/`_IDLE`) so it cycles back to
drain `_gate_outbox()` and re-check `_running()`; `linger = 0` so `close()` does
not block; the CURVE server role reuses the context-wide keypair and ZAP handler
`serve` set up.
"""
function _configure_router_socket!(socket::ZMQ.Socket; curve::Bool, allow_any::Bool,
                                   server_secret::AbstractString)
    socket.linger = 0
    if curve
        make_curve_server!(socket, server_secret)
        allow_any || _setsockopt_str(socket, _ZMQ_ZAP_DOMAIN, _ZAP_DOMAIN)
    end
    return socket
end

"""
    _ensure_router!(sock) -> ZMQ.Socket

Return a usable ROUTER on the gate's endpoint: `sock` itself if it is open and
answers a `getsockopt`, otherwise a fresh socket configured and bound in its place
(the IPC path is unlinked first, as `serve(force=true)` does). The client's DEALER
reconnects on its own. Throws if the context is gone or the bind fails; the
supervisor logs that and retries.
"""
function _ensure_router!(sock::ZMQ.Socket)
    alive = isopen(sock) && (try; sock.events; true; catch; false; end)
    alive && return sock
    try; close(sock); catch; end
    ctx = _gate_context()
    ctx === nothing && error("gate ZMQ context is gone; cannot rebind the ROUTER")
    new = _zmq_socket(ctx, ROUTER)
    _configure_router_socket!(new; curve = _curve_enabled(), allow_any = _curve_allow_any(),
                              server_secret = _curve_server_secret())
    endpoint = if _mode() == :tcp
        "tcp://$(_tcp_host()):$(_tcp_port())"
    else
        sock_path = joinpath(sock_dir(), "$(_session_id()).sock")
        rm(sock_path; force = true)
        "ipc://$(sock_path)"
    end
    bind(new, endpoint)
    _gate_socket!(new)
    @warn "Kaimon gate ROUTER socket was dead; rebound" endpoint
    return new
end

"""
    stop()

Stop the eval gate, clean up socket and metadata files.
"""
stop() = _stop()

# `exiting`: called from the process's `atexit`. That runs inside libuv's own loop, so nothing
# here may wait on libuv: the context is left to the OS (see `_cleanup`) and nothing is printed,
# since a write to a pipe waits for libuv to complete it.
function _stop(; exiting::Bool = false)
    if !_running()
        return
    end

    _running!(false)

    # Wait for task to finish
    task = _gate_task()
    if task !== nothing && !istaskdone(task)
        try
            wait(task)
        catch
        end
    end

    _cleanup(; exiting)
    # Restore Infiltrator's normal prompt so @infiltrate works locally after
    # stop() instead of routing to the now-dead gate and hanging (#34).
    try
        uninstall_infiltrator_hook!()
    catch
    end
    exiting && return
    printstyled("  Kaimon gate "; color = :yellow, bold = true)
    printstyled("stopped\n"; color = :yellow)
end

"""
    restart(; then = "")

Restart the Julia session, preserving the Kaimon session ID so the TUI
reconnects automatically.  Equivalent to what the agent's `manage_repl` tool
does, but callable directly from your REPL.

Uses `execvp` to replace the current process image — same PID, fresh Julia
state.  Your startup.jl runs again and `KaimonGate.serve()` reconnects with the
same session key.  On Windows, which has no `execvp`, the fresh process runs on
the same console with a new PID, and the old one waits, idle, for it to exit.

`then` is Julia code the fresh process runs once the gate is serving, on the main thread:
what brings an app back up after its own restart (a window opened again, say).
"""
function restart(; then::AbstractString = "")
    isempty(then) ? delete!(ENV, "KAIMON_RESTART_THEN") : (ENV["KAIMON_RESTART_THEN"] = String(then))
    _running() || error("Gate is not running")
    _allow_restart() || error("Restart is disabled for this session (allow_restart=false)")
    sid  = _session_id()
    # The replay configuration has to be taken BEFORE teardown, because _cleanup resets the
    # very fields _exec_restart needs (mode, host, port, namespace, the allow_* flags). Holding
    # the session keeps them: _cleanup nils _SESSION, but this reference stays live.
    snap = _SESSION[]
    name = basename(dirname(something(Base.active_project(), "julia")))
    proj = dirname(something(Base.active_project(), "."))

    # Tell the message-loop's finally block to skip cleanup — we handle it here.
    _restarting!(true)
    _running!(false)

    # Wait for the message-loop task to exit before tearing down sockets,
    # same as stop() does.
    task = _gate_task()
    if task !== nothing && !istaskdone(task)
        try
            wait(task)
        catch
        end
    end

    _restarting!(false)
    # Best-effort cleanup — never let a teardown hiccup abort the restart.
    try
        _cleanup()
    catch e
        @warn "Restart cleanup failed; proceeding to exec anyway" exception = (e, catch_backtrace())
    end
    _exec_restart(name, sid, proj, snap)
end

"""
    _abandon_serve!(ctx, sockets, zap_task)

Close what a `serve` that failed partway had opened, and wait for its ZAP handler to see its
socket closed. A process building a package image waits on every open handle, so a handler left
running would hold it forever.
"""
function _abandon_serve!(ctx::ZMQ.Context, sockets, zap_task)
    for s in sockets
        s === nothing || (try; close(s); catch; end)
    end
    zap_task === nothing || timedwait(() -> istaskdone(zap_task), 5.0)
    try; close(ctx); catch; end
    return nothing
end

function _cleanup(; exiting::Bool = false)
    # Restore the original stdout/stderr (uninstall the capture mux) so a stopped
    # gate leaves the process's streams as it found them.
    _restore_capture!()
    # The Revise watcher exits at its next poll, once _running() is false.
    _revise_watcher_task!(nothing)

    # Stop the stream broadcaster and wait for it to release the XPUB BEFORE any
    # socket close below — a concurrent close+recv corrupts the heap (#51 class).
    # It exits once _running() is false (set by every caller before _cleanup).
    stask = _stream_task()
    if stask !== nothing && !istaskdone(stask)
        # The broadcaster now BLOCKS on the outbox (event-driven, no spin), so a
        # bare _running()=false won't wake it — nudge with the wake sentinel so its
        # `take!` returns and it observes the flag (else we'd wait a full sub-poll
        # interval for the liveness tick).
        try; put!(_stream_outbox(), _STREAM_WAKE); catch; end
        try; wait(stask); catch; end
    end
    _stream_task!(nothing)

    # IPC mode: don't explicitly close ZMQ sockets/context — GC finalizers handle
    # it. Explicit close during atexit was causing intermittent segfaults in LLVM's
    # JIT compiler on Julia 1.12.5.
    # TCP mode: must close explicitly so the port is released immediately. Without
    # this, restarting a TCP gate on the same port fails until GC runs. This is safe
    # because TCP stop is user-initiated (not atexit).
    if _mode() == :tcp
        for s in (_gate_socket(), _stream_socket(), _zap_socket())
            s === nothing || (try; close(s); catch; end)
        end
        # Not at process exit: there `zmq_ctx_term` can block for good (it runs inside libuv's
        # own loop and waits on libzmq's reaper), and the process releases the context anyway.
        ctx = _gate_context()
        if ctx !== nothing && !exiting
            try; close(ctx); catch; end
        end
    end
    # Drain any undelivered worker replies and reset the worker counter so a
    # restart (same process, fresh serve()) starts with an empty channel.
    # The outbox and the worker counter used to be drained here so a same-process restart
    # started clean. They are session fields now, so the next serve() builds new ones and
    # dropping this session takes these with it.

    # The publish queue goes with the session too. The presence table does not — it is
    # module-level, so the counts for the socket we just closed have to be cleared by hand.
    lock(_STREAM_SUBS_LOCK) do
        empty!(_STREAM_SUBS)
        empty!(_ON_STREAM_SUBSCRIBE)
        empty!(_ON_STREAM_UNSUBSCRIBE)
    end


    # Remove files
    cleanup_files(_session_id())

    _running!(false)
    _restarting!(false)
    _shutting_down!(false)

    # Dropping the session IS the teardown: every field goes with it, including the outbox,
    # the in-flight count and the subscriber table, which the resets above had to clear by
    # hand and which a same-process restart used to inherit. The named resets remain only
    # while call sites still read the module Refs.
    _SESSION[] = nothing
end

"""
    status()

Print current gate status.
"""
function status()
    if _running()
        uptime = time() - _start_time()
        mins = round(Int, uptime / 60)
        sock = _gate_socket()
        rep_ep = sock !== nothing ? rstrip(ZMQ._get_last_endpoint(sock), '\0') : "unknown"
        println("Gate: running")
        println("  Session:   $(_session_id())")
        println("  Namespace: $(_session_namespace())")
        println("  Uptime:    $(mins)m")
        println("  PID:       $(getpid())")
        println("  ROUTER:    $rep_ep")
        println("  PUB:       $(_stream_endpoint())")
        println("  Mirror:    $(_mirror_repl())")
        println("  Tools:     $(length(_session_tools()))")
        println("  Pings:     $(_ping_count())$(  _last_ping_time() > 0 ? " (last $(round(Int, time() - _last_ping_time()))s ago)" : "")")
        println("  Messages:  $(_msg_count())")
        if _mode() == :tcp
            auth = isempty(_auth_token()) ? "none (lax)" : "token"
            println("  Auth:      $auth")
        end
    else
        println("Gate: not running")
    end
end

"""
    KaimonGate.progress(message::String)

Send a progress update from a long-running GateTool handler. The message is
streamed to the MCP client as an SSE progress notification.

Only works when called from within a GateTool handler invoked via the async
path. No-op otherwise.
"""
# Track last stderr output length for \r overwrite
const _STDERR_LAST_LEN = Ref{Int}(0)
const _STDERR_LAST_KIND = Ref{Symbol}(:none)  # :progress, :stash, :none

function _stderr_overwrite!(line::String, kind::Symbol)
    # If same kind as last output, overwrite with \r; otherwise newline first
    if _STDERR_LAST_KIND[] == kind && _STDERR_LAST_LEN[] > 0
        print(stderr, "\r")
        # Clear previous line if new one is shorter
        if length(line) < _STDERR_LAST_LEN[]
            print(stderr, " " ^ _STDERR_LAST_LEN[])
            print(stderr, "\r")
        end
    elseif _STDERR_LAST_KIND[] != :none && _STDERR_LAST_LEN[] > 0
        println(stderr)  # newline to preserve previous different-kind output
    end
    print(stderr, line)
    flush(stderr)
    _STDERR_LAST_LEN[] = length(line)
    _STDERR_LAST_KIND[] = kind
end

"""Finish the current stderr overwrite line (newline + reset)."""
function _stderr_finish!()
    if _STDERR_LAST_LEN[] > 0
        println(stderr)
        _STDERR_LAST_LEN[] = 0
        _STDERR_LAST_KIND[] = :none
    end
end

"""
    progress(message::String)

Stream a real-time progress update to the agent from inside a running eval or
`GateTool` handler. The message is delivered as an MCP `notifications/progress`
event (and echoed in the host REPL), which also keeps long-running HTTP requests
from timing out.

Only has an effect while running inside a gate request (it keys off the current
request via task-local storage); outside one it's a no-op.

```julia
function analyze(passes::Int)
    for i in 1:passes
        KaimonGate.progress("pass \$i/\$passes complete")
        # ...
    end
end
```
"""
function progress(message::String)
    rid = get(task_local_storage(), :gate_request_id, nothing)
    rid === nothing && return
    _publish_stream("tool_progress", message; request_id = string(rid))
    try
        ts = Dates.format(Dates.now(), "HH:MM:SS")
        line = "[$ts] ⏳ $message"
        _stderr_overwrite!(line, :progress)
    catch
    end
end

"""
    current_caller() -> Union{String,Nothing}

Identity of the agent that invoked the currently-running `GateTool` handler:
the caller's MCP session id (`Mcp-Session-Id`), threaded through the gate as the
request's `:caller` field and scoped to the dispatch via task-local storage.

Returns `nothing` when there is no caller (a self/nested call, or code run
outside a tool dispatch). Mirrors the `:gate_request_id` idiom used by
[`progress`](@ref)/[`is_cancelled`](@ref).

A tool can use this to key per-agent state (e.g. KaimonSlate's cooperative-edit
lock) to the implicit caller session rather than a model-threaded token.
"""
current_caller() = let v = get(task_local_storage(), :gate_caller, ""); isempty(v) ? nothing : v end

"""
    current_agent_id() -> Union{String,Nothing}

The id of the Kaimon-owned agent (`agent_open`) that invoked the currently-running
`GateTool` handler, or `nothing` for an external MCP client or a self/nested call.
Threaded through the gate as the request's `:agent_id` field (populated only when the
caller's MCP session carries the `X-Kaimon-Agent-Id` header its generated config sets).

A tool can use this to distinguish a built-in agent's calls from an external client's
(e.g. KaimonSlate suppressing its own relay envelopes for built-in agent calls, which
Kaimon already streams).
"""
current_agent_id() = let v = get(task_local_storage(), :gate_agent_id, ""); isempty(v) ? nothing : v end

"""
    caller_gets_notices() -> Bool

Whether the agent that invoked the running `GateTool` handler receives [`notify_caller`](@ref)
notices. A tool that hands back a job id can then tell that agent it will hear when the job
ends instead of asking it to poll. `false` outside a tool dispatch.
"""
caller_gets_notices() = get(task_local_storage(), :gate_caller_notices, false) === true

"""
    notify_caller(caller, content; meta...) -> Nothing

Send a short notice to the agent session `caller` (a [`current_caller`](@ref) value), for
example that a background job a tool handed back as a job id has finished. Kaimon passes it to
the session's job-notice bridge when it has one and drops it otherwise, so a tool can call this
unconditionally, including with a `nothing` caller (a call that did not come from an agent).
`meta` becomes the notice's attributes: give `kind` (the tool), `id` (the job)
and `status`.

Capture the caller inside the tool handler, before spawning the work: task-local storage is
not inherited by spawned tasks, so `current_caller()` is `nothing` there.
"""
notify_caller(::Nothing, content::AbstractString; meta...) = nothing
function notify_caller(caller::AbstractString, content::AbstractString; meta...)
    isempty(caller) && return nothing
    _publish_stream("caller_notice", (caller = String(caller), content = String(content),
                                      meta = Dict{String,String}(string(k) => string(v) for (k, v) in meta)))
    return nothing
end

