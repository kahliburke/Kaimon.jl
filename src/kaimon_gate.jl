# ─────────────────────────────────────────────────────────────────────────────
# Kaimon · dynamic tool registry, gate-mode globals, execute_via_gate  (relocated from Kaimon.jl; part of the Kaimon module)
# ─────────────────────────────────────────────────────────────────────────────

const TOOL_REGISTRY_LOCK = ReentrantLock()

"""
    _register_dynamic_tools!(tools::Vector{MCPTool})

Register tools into the global registry at runtime. Updates both `ALL_TOOLS[]`
and `SERVER[].tools`. Sends `tools/list_changed` notification.
Thread-safe.
"""
function _register_dynamic_tools!(tools::Vector{MCPTool})
    lock(TOOL_REGISTRY_LOCK) do
        for tool in tools
            if ALL_TOOLS[] !== nothing
                push!(ALL_TOOLS[], tool)
            end
            server = SERVER[]
            if server !== nothing
                server.tools[tool.id] = tool
                server.name_to_id[tool.name] = tool.id
            end
        end
    end
    _notify_tools_changed()
end

"""
    _unregister_dynamic_tools!(prefix::String)

Remove all tools whose name starts with `prefix` from the global registry.
Sends `tools/list_changed` notification. Thread-safe.
"""
function _unregister_dynamic_tools!(prefix::String)
    removed = false
    lock(TOOL_REGISTRY_LOCK) do
        if ALL_TOOLS[] !== nothing
            before = length(ALL_TOOLS[])
            filter!(t -> !startswith(t.name, prefix), ALL_TOOLS[])
            removed = length(ALL_TOOLS[]) < before
        end
        server = SERVER[]
        if server !== nothing
            for (id, tool) in collect(server.tools)
                if startswith(tool.name, prefix)
                    delete!(server.tools, id)
                    delete!(server.name_to_id, tool.name)
                    removed = true
                end
            end
        end
    end
    removed && _notify_tools_changed()
end

"""
    _notify_tools_changed()

Push a `notifications/tools/list_changed` notification to the pending queue
so MCP clients re-fetch the tool list on the next SSE response.
"""
function _notify_tools_changed()
    _queue_notification!(Dict{String,Any}(
        "jsonrpc" => "2.0",
        "method" => "notifications/tools/list_changed",
    ))
end

# ── Restart holds for an extension's tools ───────────────────────────────────
# Restarting an extension to pick up a code change is the common move while developing one, and
# it almost always brings back the same tools. Withdrawing them and re-announcing them makes the
# tool list look unstable to a client, which may then decline to re-adopt tools it saw disappear.
# So a restart WE initiated keeps the tools advertised and swaps the handlers underneath.
#
# Two durations, because they answer different questions. The hold is how long the tools stay
# advertised: it has to cover a restart that recompiles, hence tens of seconds. The park is how
# long a single call waits for the extension before telling the agent to retry, kept shorter so a
# request isn't held open for the whole compile.

const TOOL_HOLD_DEFAULT = 45.0
const TOOL_PARK_DEFAULT = 40.0

"""Absolute ceiling on re-arming a restart hold. Reached only when an extension comes up without
re-registering its tools, or never comes up at all."""
const _EXT_REREGISTER_CAP = Ref{Float64}(600.0)

"""Positive seconds from env `var`, else `config.json`'s `key`, else `default`. Mirrors
`elicitation_timeout()`: read on use, so a config edit applies without a restart."""
function _seconds_setting(var::String, key::String, default::Float64)
    env = tryparse(Float64, strip(get(ENV, var, "")))
    (env !== nothing && env > 0) && return env
    try
        path = get_global_config_path()
        if isfile(path)
            data = JSON.parse(read(path, String); dicttype = Dict{String,Any})
            v = get(data, key, nothing)
            (v isa Real && v > 0) && return Float64(v)
        end
    catch
    end
    return default
end

"""
    tool_hold_seconds() -> Float64

How long a restarting extension's tools stay advertised, sized for a restart that recompiles.
Resolution: env `KAIMON_TOOL_HOLD_SECONDS` > `config.json` `"extension_tool_hold_seconds"` >
$(TOOL_HOLD_DEFAULT).
"""
tool_hold_seconds() =
    _seconds_setting("KAIMON_TOOL_HOLD_SECONDS", "extension_tool_hold_seconds", TOOL_HOLD_DEFAULT)

"""
    tool_park_seconds() -> Float64

How long one call to a held tool waits before asking the agent to retry. Kept under
`tool_hold_seconds()` so a request isn't held open for a whole compile. Resolution: env
`KAIMON_TOOL_PARK_SECONDS` > `config.json` `"extension_tool_park_seconds"` >
$(TOOL_PARK_DEFAULT).
"""
tool_park_seconds() =
    _seconds_setting("KAIMON_TOOL_PARK_SECONDS", "extension_tool_park_seconds", TOOL_PARK_DEFAULT)

const _TOOL_HOLD = Dict{String,Float64}()   # tool-name prefix => deadline
const _TOOL_HOLD_LOCK = ReentrantLock()

"""
    hold_tools!(prefix; seconds=TOOL_HOLD_SECONDS[])

Keep `prefix`'s tools advertised while its extension restarts, so neither the withdrawal nor the
re-announcement reaches the client.
"""
function hold_tools!(prefix::AbstractString; seconds::Real = tool_hold_seconds())
    lock(_TOOL_HOLD_LOCK) do
        _TOOL_HOLD[String(prefix)] = time() + Float64(seconds)
    end
    return nothing
end

"""Whether `prefix` is inside an unexpired hold. Expired entries are dropped as they are seen,
so a restart that never completes stops masking the tools' absence."""
function tools_held(prefix::AbstractString)
    lock(_TOOL_HOLD_LOCK) do
        deadline = get(_TOOL_HOLD, String(prefix), nothing)
        deadline === nothing && return false
        if time() >= deadline
            delete!(_TOOL_HOLD, String(prefix))
            return false
        end
        return true
    end
end

"""Drop `prefix`'s hold, which also wakes anything parked on it."""
release_tools_hold!(prefix::AbstractString) =
    lock(_TOOL_HOLD_LOCK) do
        delete!(_TOOL_HOLD, String(prefix))
        nothing
    end

"""The held prefix covering tool `name` (`"slate.open"` → `"slate."`), or `""` when none is."""
function held_prefix_for(name::AbstractString)
    s = String(name)
    i = findfirst('.', s)
    i === nothing && return ""
    p = s[1:i]
    return tools_held(p) ? p : ""
end

"""
    await_tools!(prefix) -> Bool

Park until `prefix`'s extension re-registers. `true` when it came back and the call can be
forwarded, `false` when the caller should ask the agent to retry. Waits at most
`TOOL_PARK_SECONDS[]`, and never past the hold's own deadline.
"""
function await_tools!(prefix::AbstractString)
    deadline = lock(_TOOL_HOLD_LOCK) do
        get(_TOOL_HOLD, String(prefix), nothing)
    end
    deadline === nothing && return true
    remaining = min(deadline - time(), tool_park_seconds())
    remaining <= 0 && return false
    return timedwait(() -> !tools_held(prefix), remaining; pollint = 0.05) === :ok
end

"""
    park_for_held_tool(name) -> String

Park a call to `name` while its extension restarts. Returns `""` when the call may proceed (the
extension is back, or its tools were never held), otherwise a message to hand the agent.

Re-resolve the tool AFTER this returns: a restart replaces the handler, and one looked up
beforehand still points at the session that went away.
"""
function park_for_held_tool(name::AbstractString)
    prefix = held_prefix_for(name)
    isempty(prefix) && return ""
    await_tools!(prefix) && return ""
    ns = chop(prefix)   # drop the trailing '.'
    return "Extension `$ns` is restarting and hasn't finished within " *
           "$(round(Int, tool_park_seconds()))s, so `$name` can't run yet. Its tools are still " *
           "listed and will answer once it is up; nothing is wrong with your call or the " *
           "connection. Retry in a few seconds."
end

"""
    supervise_tool_hold!(prefix, status; cap, pollint) -> Symbol

Re-arm `prefix`'s hold until its extension re-registers its tools, which releases the hold.
Returns `:released` when it came back, or `:withdrawn` after taking the tools out of the registry
because it did not.

The window is re-armed rather than set once because a restart that recompiles can outlast any
fixed duration, and a window that lapses mid-restart is worse than either outcome it sits
between: the previous handlers stay listed and answer from the session that went away. `status`
is polled so a crashed extension stops the wait early.
"""
function supervise_tool_hold!(prefix::AbstractString, status;
                              cap::Real = _EXT_REREGISTER_CAP[], pollint::Real = 1.0)
    deadline = time() + Float64(cap)
    while time() < deadline
        tools_held(prefix) || return :released
        status() === :crashed && break
        hold_tools!(prefix)
        sleep(pollint)
    end
    tools_held(prefix) || return :released
    release_tools_hold!(prefix)
    _unregister_dynamic_tools!(prefix)
    return :withdrawn
end

"""
    _replace_dynamic_tools!(prefix::String, tools::Vector{MCPTool}) -> Bool

Swap the tools under `prefix` for `tools` in place, and report whether the advertised SET of
names changed. Handlers are replaced either way, so a reloaded extension's new code takes
effect even when its tool names are identical. Only a changed set needs
`tools/list_changed`, and withholding it in the common case is what keeps the list stable.
"""
function _replace_dynamic_tools!(prefix::String, tools::Vector{MCPTool})
    lock(TOOL_REGISTRY_LOCK) do
        old_names = Set{String}()
        if ALL_TOOLS[] !== nothing
            for t in ALL_TOOLS[]
                startswith(t.name, prefix) && push!(old_names, t.name)
            end
            filter!(t -> !startswith(t.name, prefix), ALL_TOOLS[])
            append!(ALL_TOOLS[], tools)
        end
        server = SERVER[]
        if server !== nothing
            for (id, t) in collect(server.tools)
                if startswith(t.name, prefix)
                    delete!(server.tools, id)
                    delete!(server.name_to_id, t.name)
                end
            end
            for t in tools
                server.tools[t.id] = t
                server.name_to_id[t.name] = t.id
            end
        end
        return old_names != Set(t.name for t in tools)
    end
end

# ── Gate mode globals ──────────────────────────────────────────────────────
# When running in TUI server mode, tool calls route through the gate client
# instead of executing in-process.

const GATE_MODE = Ref{Bool}(false)
const GATE_CONN_MGR = Ref{Union{Nothing,ConnectionManager}}(nothing)
# Caller-less fallback ONLY (REPL/self tool calls with no Mcp-Session-Id). Each
# AGENT's default lives per-session on `MCPSession.target_julia_session_id` (set by
# `_bind_caller_session!`) so concurrent agents don't clobber a shared global — see
# `_last_session_project_path`.
const _LAST_SESSION_KEY = Ref{String}("")
# Workspace root captured from a client's MCP `roots` (mcp_session_id => abs path),
# so an agent's default search scopes to its project even before it touches a gate.
const _SESSION_WORKSPACE_ROOT = Dict{String,String}()
const _SESSION_WORKSPACE_ROOT_LOCK = ReentrantLock()

# mcp_session_id => the Kaimon-owned agent_id that owns this MCP connection, learned
# from the agent's own token, which a spawned agent's generated MCP config carries.
# Lets tool dispatch tag extension calls (slate_*, …) with their owning agent so an
# extension can tell a built-in agent's calls from an external client's.
const _SESSION_AGENT_ID = Dict{String,String}()
const _SESSION_AGENT_ID_LOCK = ReentrantLock()

"""The live MCP server listening port, set by `start!`. 0 until the server is up."""
const MCP_SERVER_PORT = Ref{Int}(0)

"""The MCP caller (agent) id for the in-flight tool dispatch, or "" for REPL/self calls."""
_current_mcp_caller() = string(get(task_local_storage(), :mcp_caller, ""))

"""Record that MCP session `sid` is owned by Kaimon agent `agent_id` (from its token)."""
function _set_session_agent_id!(sid::AbstractString, agent_id::AbstractString)
    (isempty(sid) || isempty(agent_id)) && return nothing
    lock(_SESSION_AGENT_ID_LOCK) do
        _SESSION_AGENT_ID[String(sid)] = String(agent_id)
    end
    return nothing
end

"""The Kaimon agent_id owning MCP session `sid`, or "" if none."""
_session_agent_id(sid::AbstractString) =
    lock(_SESSION_AGENT_ID_LOCK) do
        get(_SESSION_AGENT_ID, String(sid), "")
    end

"""The MCP sessions bound to Kaimon agent `agent_id`, sorted."""
_agent_session_ids(agent_id::AbstractString) =
    lock(_SESSION_AGENT_ID_LOCK) do
        sort!([sid for (sid, a) in _SESSION_AGENT_ID if a == agent_id])
    end

# ── Tools allowed per request ────────────────────────────────────────────────────────────────────
# A service that puts Kaimon behind it (offering a few of its tools to its own users, say) names,
# on each request, the tools that request's caller may use: `X-Kaimon-Allowed-Tools`,
# comma-separated, in the dotted (`notes.search`) or underscore spelling. The list belongs to the
# request, not its session, so each tool call is judged by its own request's header whatever else
# shares the session. The service in front must strip any copy a client sends. With
# `KAIMON_RESTRICTED=1`, a request with no list, from a session no agent owns, may use nothing.

"Parse an `X-Kaimon-Allowed-Tools` header value (`nothing`: the request sent none)."
_parse_allowed_tools(h) =
    h === nothing ? nothing : String[strip(t) for t in split(h, ',') if !isempty(strip(t))]

"""
Record the list of the request being handled, for this task. Set on every request, with `nothing`
when it named none: a keep-alive connection serves its requests one after another on one task.
"""
_set_request_allowed!(list::Union{Nothing,Vector{String}}) = task_local_storage(:mcp_allowed_tools, list)

"Whether this Kaimon serves only the tools each request names (see `_allowed_tools`)."
_restricted() = get(ENV, "KAIMON_RESTRICTED", "") == "1"

"""
The tools the request being handled may use, or `nothing` for no limit beyond the server's own. A
restricted Kaimon gives a request with no list, from a session (`sid`) no agent owns, an empty one.
"""
function _allowed_tools(sid::AbstractString)
    list = get(task_local_storage(), :mcp_allowed_tools, nothing)
    list === nothing && _restricted() && isempty(_session_agent_id(sid)) && return String[]
    return list
end

"Whether `list` names `tool`, in either spelling."
_allowed_by(list::AbstractVector{<:AbstractString}, tool::AbstractString) =
    (t = replace(String(tool), '.' => '_'); any(e -> replace(e, '.' => '_') == t, list))

"""The Kaimon agent_id for the in-flight tool dispatch, or "" for external/self calls."""
_current_mcp_agent_id() = string(get(task_local_storage(), :mcp_agent_id, ""))

"""Bind the calling agent's MCP session to a gate session key, so its later
collection/search defaults resolve to that gate's project. No-op for caller-less
(REPL/self) calls. Both the agent's explicit `ses=` (via `_resolve_gate_conn`) and
the `roots` auto-match flow through here."""
function _bind_caller_session!(gate_key::AbstractString)
    caller = _current_mcp_caller()
    isempty(caller) && return
    lock(STANDALONE_SESSIONS_LOCK) do
        s = get(STANDALONE_SESSIONS, caller, nothing)
        s === nothing || (s.target_julia_session_id = String(gate_key))
    end
    # Persist the bound gate's project so a reconnect to a restarted server can
    # reassociate this MCP session id with its project — even when MCP roots were
    # never captured (they arrive via an async roots/list over the SSE stream).
    mgr = GATE_CONN_MGR[]
    if mgr !== nothing
        conn = get_connection_by_key(mgr, String(gate_key))
        if conn !== nothing && !isempty(conn.project_path)
            try; _persist_session_project!(caller, conn.project_path); catch; end
        end
    end
    return nothing
end

"""The connected session `caller` is bound to, or `nothing` (no caller, no binding, or the
bound session is gone)."""
function _caller_bound_conn(mgr, caller::AbstractString)
    isempty(caller) && return nothing
    key = lock(STANDALONE_SESSIONS_LOCK) do
        s = get(STANDALONE_SESSIONS, String(caller), nothing)
        s === nothing ? "" : something(s.target_julia_session_id, "")
    end
    isempty(key) && return nothing
    return get_connection_by_key(mgr, key)
end

"""Project path for the calling agent's default session. Resolution order:
1. explicit/auto binding on the caller's MCP session (`target_julia_session_id`),
2. workspace root captured from the caller's MCP `roots`,
3. caller-less legacy global (REPL/self only)."""
function _last_session_project_path()
    mgr = GATE_CONN_MGR[]
    caller = _current_mcp_caller()
    if !isempty(caller)
        bound = lock(STANDALONE_SESSIONS_LOCK) do
            s = get(STANDALONE_SESSIONS, caller, nothing)
            s === nothing ? nothing : s.target_julia_session_id
        end
        if bound !== nothing && !isempty(bound) && mgr !== nothing
            conn = get_connection_by_key(mgr, bound)
            conn === nothing || return conn.project_path
        end
        wr = lock(_SESSION_WORKSPACE_ROOT_LOCK) do
            get(_SESSION_WORKSPACE_ROOT, caller, "")
        end
        isempty(wr) || return wr
        # In-memory root missing — the bound gate may have died (step 1 fell through) or the
        # caller reconnected/was restored onto a session whose in-memory root wasn't
        # repopulated (`_ensure_session_binding!` early-returns when a stale target is still
        # set). Fall back to the caller's OWN persisted project (recorded when it bound to a
        # gate), then its persisted MCP workspace root — its real project, not a guess.
        # Without this, grep_code/search_code silently scope to the server's cwd.
        pp = _persisted_session_project(caller)
        pp === nothing || return pp
        pr = _persisted_workspace_root(caller)
        pr === nothing || return pr
    end
    key = _LAST_SESSION_KEY[]
    if !isempty(key) && mgr !== nothing
        conn = get_connection_by_key(mgr, key)
        conn === nothing || return conn.project_path
    end
    return ""
end

"""Convert a `file://` root URI to a local path (percent-decoded), or `nothing`."""
function _root_uri_to_path(uri)
    uri isa AbstractString || return nothing
    s = String(uri)
    startswith(s, "file://") || return nothing
    s = s[length("file://")+1:end]
    s = replace(s, r"%([0-9A-Fa-f]{2})" => m -> string(Char(parse(UInt8, m[2:end], base = 16))))
    return isempty(s) ? nothing : s
end

"""Match a captured workspace root to a connected gate and bind the caller to it
(longest project_path that is `root` or an ancestor of it wins; among equals, the caller's
own private session). Sessions another agent started privately are never picked."""
function _bind_caller_to_project!(caller::AbstractString, project_path::AbstractString)
    mgr = GATE_CONN_MGR[]
    mgr === nothing && return
    proj = rstrip(String(project_path), '/')
    best = nothing
    best_rank = (0, false)
    for c in connected_sessions(mgr)
        isempty(c.project_path) && continue
        key = short_key(c)
        private_to_other(key, caller) && continue
        cp = rstrip(c.project_path, '/')
        if cp == proj || startswith(proj, cp * "/")
            rank = (length(cp), session_owner(key) == caller)
            if best === nothing || rank > best_rank
                best, best_rank = c, rank
            end
        end
    end
    best === nothing && return
    lock(STANDALONE_SESSIONS_LOCK) do
        s = get(STANDALONE_SESSIONS, String(caller), nothing)
        s === nothing || (s.target_julia_session_id = short_key(best))
    end
    @debug "Auto-bound agent to gate via MCP roots" caller gate = short_key(best) project =
        best.project_path
    return nothing
end

"""Request the client's MCP `roots` and auto-bind this agent to the matching gate.
Spawned when the agent's GET SSE receive stream opens; best-effort (no-op if the
client returns no roots or none match a connected gate)."""
function _capture_roots!(session_id::AbstractString)
    res = request_roots(session_id)
    res isa AbstractDict || return
    roots = get(res, "roots", nothing)
    (roots isa AbstractVector && !isempty(roots)) || return
    for r in roots
        uri = r isa AbstractDict ? get(r, "uri", nothing) : nothing
        path = _root_uri_to_path(uri)
        path === nothing && continue
        lock(_SESSION_WORKSPACE_ROOT_LOCK) do
            get!(_SESSION_WORKSPACE_ROOT, String(session_id), path)
        end
        _persist_workspace_root!(session_id, path)  # survive server restart
        _bind_caller_to_project!(session_id, path)
        break  # first usable root is the workspace; refine later if multi-root matters
    end
    return nothing
end

"""Re-establish a restored session's agent→gate binding from its persisted MCP
workspace root, so the binding survives a server restart without the agent
reconnecting (we restore sessions from persistence rather than re-initialize).
Fast no-op once the session is already bound in memory."""
function _ensure_session_binding!(session)
    tj = session.target_julia_session_id
    (tj === nothing || isempty(tj)) || return  # already bound this process-life
    root = lock(_SESSION_WORKSPACE_ROOT_LOCK) do
        get(_SESSION_WORKSPACE_ROOT, session.id, "")
    end
    if isempty(root)
        # Prefer the persisted resolved project (recorded on gate bind — reliable),
        # else the roots-derived workspace root (async, often absent).
        pr = something(
            _persisted_session_project(session.id),
            _persisted_workspace_root(session.id),
            Some(nothing),
        )
        pr === nothing && return
        root = pr
        lock(_SESSION_WORKSPACE_ROOT_LOCK) do
            _SESSION_WORKSPACE_ROOT[session.id] = root
        end
    end
    _bind_caller_to_project!(session.id, root)  # no-op until the gate reconnects
    return nothing
end
const TUI_MODEL = Ref{Any}(nothing)
const TUI_LAST_FRAME = Ref{String}("")

# ── Debug consent coordination ────────────────────────────────────────────
# MCP tool writes a request, TUI reads it and shows consent prompt.
# Response channel carries :approved or :denied back to the MCP tool.

const _DEBUG_CONTINUE_REQUEST = Ref{Any}(nothing)   # (session_key::String, action::Symbol)
const _DEBUG_CONTINUE_RESPONSE = Ref{Any}(nothing)   # Channel{Symbol} — :approved or :denied

"""
    _resolve_gate_conn(session) -> (conn, error_string)

Resolve a gate connection from the session key. Returns (conn, nothing) on success,
or (nothing, error_message) on failure.
"""
function _resolve_gate_conn(session::String; allow_stalled::Bool = false)
    mgr = GATE_CONN_MGR[]
    if mgr === nothing
        return (nothing, "ERROR: Gate mode active but no ConnectionManager configured")
    end

    conn = if isempty(session)
        # No `ses`: the caller's bound session (set by its `ses=`, its start_session, or
        # its workspace root), else the only connected session — but never a session
        # another agent started privately.
        caller = _current_mcp_caller()
        bound = _caller_bound_conn(mgr, caller)
        if bound !== nothing
            bound
        else
            conns = [c for c in connected_sessions(mgr) if !private_to_other(short_key(c), caller)]
            length(conns) == 1 ? conns[1] : nothing
        end
    else
        get_connection_by_key(mgr, session)
    end
    if conn === nothing
        # If an explicit key resolved to nothing only because it names an extension
        # runtime, say so plainly instead of the generic "no match" — extensions are
        # deliberately not addressable (their runtime isn't a REPL; eval there is
        # invisible), so an agent that lands on one via `ses=` or a project auto-match
        # needs to know to start a real REPL for the project instead.
        if !isempty(session)
            ext = get_connection_by_key(mgr, session; include_extensions = true)
            if ext !== nothing && is_extension(ext)
                ns = isempty(ext.namespace) ? ext.display_name : ext.namespace
                return (
                    nothing,
                    "ERROR: '$(session)' is the '$ns' extension's internal runtime, not a REPL. " *
                    "Extensions serve tools; they are not addressable sessions and eval there is " *
                    "invisible. To run code for this project, start a REPL with " *
                    "start_session(project_path=\"$(ext.project_path)\") and target that.",
                )
            end
        end
        available =
            join(["$(short_key(c)) ($(c.name))" for c in connected_sessions(mgr)], ", ")
        if isempty(available)
            return (
                nothing,
                "ERROR: No REPL sessions connected. Start one yourself with " *
                "start_session(project_path=\"/abs/path\") — call start_session() with no args to " *
                "list allowed projects. (Or start a gate manually in a Julia REPL: " *
                "`using KaimonGate; KaimonGate.serve()`, or `Gate.serve()` in a full Kaimon session.)",
            )
        end
        return (
            nothing,
            "ERROR: No session matched '$(session)'. Available: $available. " *
            "If the project you need isn't listed, start it with start_session(project_path=…).",
        )
    end

    # Default-session tracking: caller-less global fallback + per-agent binding, so
    # the `ses=` an agent targets becomes ITS default without clobbering other agents.
    _LAST_SESSION_KEY[] = short_key(conn)
    _bind_caller_session!(short_key(conn))

    # Stalled sessions: return a status message instead of letting tools timeout.
    # Callers managing the session lifecycle (manage_repl) pass allow_stalled=true
    # so they can restart or force-evict a stalled/dead session.
    if conn.status == :stalled && !allow_stalled
        ago = round(Int, Dates.value(now() - conn.last_seen) / 1000)
        dname = isempty(conn.display_name) ? conn.name : conn.display_name
        diag_str = if conn.diagnostics !== nothing
            d = conn.diagnostics
            activity = _diagnose_activity(d)
            "\nProcess stats: $(round(d.rss_mb; digits=1)) MB RSS, $(round(d.cpu_pct; digits=1))% CPU — $activity."
        else
            ""
        end
        return (
            nothing,
            "Session '$dname' ($(short_key(conn))) is stalled — last seen $(ago)s ago.$diag_str\n" *
            "A backtrace was sent to the session's terminal. " *
            "Try again shortly or use manage_repl to restart it.",
        )
    end

    return (conn, nothing)
end

"""
    connect_tcp_to_active_manager(host, port; name="remote") -> REPLConnection

Connect to a TCP gate at `host:port` using the active ConnectionManager.
Used by the REST API endpoint to allow browser-driven gate connections.
Throws if no ConnectionManager is available or connection fails.
"""
function connect_tcp_to_active_manager(host::String, port::Int; name::String = "remote",
                                       server_key::String = "")
    mgr = GATE_CONN_MGR[]
    if mgr === nothing
        error("No ConnectionManager available — gate services not running")
    end
    return connect_tcp!(mgr, host, port; name = name, server_key = server_key)
end

"""
    _prepare_gate_code(code, quiet) -> (cleaned_code, show_return_value, was_stripped)

Apply print stripping (see print_strip.jl) and quiet-mode semicolons to code before
sending it to the gate.
"""
function _prepare_gate_code(code::String, quiet::Bool)
    cleaned_code, stripped = strip_agent_output(code; quiet = quiet)
    was_stripped = Ref(stripped)

    show_return_value = !quiet && !REPL.ends_with_semicolon(code)
    if quiet && !REPL.ends_with_semicolon(cleaned_code)
        cleaned_code = cleaned_code * ";"
    end

    return (cleaned_code, show_return_value, was_stripped)
end

"""
    _reconcile_stale_jobs!(conn_mgr)

Check the database for background jobs stuck in 'running' status and try to
retrieve their results from the gate session's result cache. Called once on
TUI startup after sessions have had time to connect.
"""
function _reconcile_stale_jobs!(conn_mgr)
    conn_mgr === nothing && return
    running_jobs = Database.list_jobs(; status="running", limit=50)
    isempty(running_jobs) && return
    _push_log!(:info, "Reconciling $(length(running_jobs)) stale background job(s)")

    for job in running_jobs
        eval_id = get(job, "eval_id", "")
        session_key = get(job, "session_key", "")
        isempty(eval_id) || isempty(session_key) && continue

        conn = get_connection_by_key(conn_mgr, session_key)
        if conn === nothing
            # Session not connected — mark as lost if old enough
            started = get(job, "started_at", 0.0)
            if started > 0 && time() - started > 3600  # 1 hour
                Database.update_job!(eval_id; status="lost", finished_at=time())
                _push_log!(:warn, "Job $eval_id marked as lost (session gone)")
            end
            continue
        end

        # Try to retrieve cached result from the gate
        try
            result = _req_send_recv(conn,
                (type = :get_job_result, eval_id = eval_id);
                caller_timeout = 5.0)
            if result.ok && get(result.response, :type, :error) == :job_result
                data = get(result.response, :data, "")
                if !isempty(data)
                    # Deserialize and format the result
                    response = try
                        _safe_deserialize(data; label = "job_result")
                    catch
                        (stdout="", stderr="", value_repr=data, exception=nothing, backtrace=nothing)
                    end
                    formatted = _format_gate_response(response, true, false, Ref(false), 6000)
                    preview = hasproperty(response, :value_repr) ? string(response.value_repr) : ""
                    status = isequal(get(job, "cancelled", 0), 1) ? "cancelled" :
                             (hasproperty(response, :exception) && response.exception !== nothing ? "failed" : "completed")
                    Database.update_job!(eval_id;
                        status=status, result=formatted,
                        result_preview=first(preview, 500), finished_at=time())
                    _push_log!(:info, "Job $eval_id reconciled: $status")
                end
            end
        catch e
            @debug "Failed to reconcile job $eval_id" exception=e
        end
    end
end

"""Format a gate eval response into the final result string."""
function _format_gate_response(
    response,
    show_return_value::Bool,
    quiet::Bool,
    was_stripped::Ref{Bool},
    max_output::Int,
)
    captured = ""
    if hasproperty(response, :stdout) && hasproperty(response, :stderr)
        captured = string(response.stdout) * string(response.stderr)
    end

    result_str = ""
    if hasproperty(response, :exception) && response.exception !== nothing
        result_str = "ERROR: " * string(response.exception)
    elseif show_return_value && hasproperty(response, :value_repr)
        result_str = string(response.value_repr)
    end

    has_error = hasproperty(response, :exception) && response.exception !== nothing
    result = if quiet && !has_error
        ""
    else
        captured * result_str
    end

    if was_stripped[]
        result *= "\n\n" * print_strip_note()
    end

    if length(result) > max_output
        original_length = length(result)
        result = truncate_output(result, max_output, nothing)
        result *= "\n\n⚠️  Output truncated ($max_output of $original_length chars shown)."
    end

    # Surface concurrency: when this eval ran alongside others (the gate now runs
    # up to KAIMON_GATE_EVAL_CONCURRENCY evals at once), note it at the very top so
    # the agent knows shared REPL state may have changed under it. Prepended AFTER
    # truncation so it's never cut.
    concurrent = hasproperty(response, :concurrent) ? response.concurrent : 0
    queued = hasproperty(response, :queued) ? response.queued : 0
    if concurrent > 0
        note = "⚙ Ran alongside $concurrent concurrent eval$(concurrent == 1 ? "" : "s")"
        queued > 0 && (note *= " ($queued queued)")
        note *= " on this gate — shared REPL state may have changed concurrently.\n\n"
        result = note * result
    end

    return result
end

# Seconds a foreground eval may run before it's promoted to a background job. Resolved as
# env (KAIMON_GATE_PROMOTE_AFTER) > persisted preference (Config tab) > 30s default. A value
# ≤ 0 DISABLES promotion, so the eval stays in the foreground until it finishes — for long
# scripts that end by opening a GUI or returning a value the user needs to see inline (#59).
function _promote_after()::Float64
    v = tryparse(Float64, get(ENV, "KAIMON_GATE_PROMOTE_AFTER", ""))
    v === nothing && (v = get_gate_promote_after_preference())
    return v <= 0 ? Inf : v
end

"""
    execute_via_gate_streaming(code; quiet=true, silent=false, max_output=6000, session="", on_progress=nothing)

Execute code on a remote REPL via the gate client using async eval with streaming output.
The `on_progress` callback receives `(message::String)` for each output chunk, enabling
upstream callers (e.g. SSE progress notifications) to forward incremental output.
"""
function execute_via_gate_streaming(
    code::String;
    quiet::Bool = true,
    silent::Bool = false,
    max_output::Int = 6000,
    session::String = "",
    main_thread::Bool = false,
    on_progress::Union{Function,Nothing} = nothing,
)
    conn, err = _resolve_gate_conn(session)
    err !== nothing && return err

    # Warn agent if session is paused at a breakpoint — eval will block or fail
    if conn.debug_paused
        dname = isempty(conn.display_name) ? conn.name : conn.display_name
        return "⏸ Session '$dname' is paused at an @infiltrate breakpoint. " *
               "The REPL cannot evaluate new code while paused.\n\n" *
               "Use debug_ctrl(action=\"status\") to see where it's paused, " *
               "debug_eval(expression=\"...\") to evaluate in the breakpoint scope, " *
               "or debug_ctrl(action=\"continue\") to resume execution first."
    end

    cleaned_code, show_return_value, was_stripped = _prepare_gate_code(code, quiet)

    # Generate eval_id for tracking
    eval_id = bytes2hex(rand(UInt8, 4))  # 8 hex chars
    mgr = GATE_CONN_MGR[]
    # The MCP session that started this eval. Read here: the task that collects a promoted
    # job's result is spawned, and spawned tasks don't inherit task-local storage.
    caller = _current_mcp_caller()

    # Record eval start
    if mgr !== nothing
        _record_eval_start!(mgr, eval_id, short_key(conn), code)
    end

    # Stream eval_id as first progress message
    if on_progress !== nothing
        try
            on_progress("[eval_id:$eval_id]")
        catch
        end
    end

    # Use async eval with streaming — on_output forwards chunks to on_progress
    on_output = if on_progress !== nothing
        (channel, data) -> begin
            try
                on_progress("[$channel] $data")
            catch
            end
        end
    else
        nothing
    end

    # Run eval in a background task so we can promote to a job if it takes too long.
    # Threshold is configurable (KAIMON_GATE_PROMOTE_AFTER); Inf ⇒ never promote (#59).
    promotion_threshold = _promote_after()
    result_channel = Channel{Any}(1)

    eval_task = Threads.@spawn begin
        response = eval_remote_async(
            conn,
            cleaned_code;
            display_code = code,
            on_output = on_output,
            request_id = eval_id,
            main_thread = main_thread,
        )
        try; put!(result_channel, response); catch; end
    end

    # Wait for the result, but promote to background job if too slow
    response = nothing
    deadline = time() + promotion_threshold
    while time() < deadline
        if isready(result_channel)
            response = take!(result_channel)
            break
        end
        sleep(0.1)
    end

    if response === nothing
        # Eval still running — promote to background job
        promoted_at = time()
        job_started = promoted_at       # when the eval began; the record's time when there is one
        if mgr !== nothing
            lock(mgr.eval_history_lock) do
                for r in mgr.eval_history
                    if r.eval_id == eval_id
                        r.status = :promoted
                        r.promoted = true
                        job_started = r.started_at
                        break
                    end
                end
            end
        end

        # Persist to database so job survives TUI restarts
        Database.persist_job!(eval_id, short_key(conn), code,
            mgr !== nothing ? mgr.eval_history[end].started_at : time(), promoted_at)

        # Push activity event and inflight entry so promotion is visible in the TUI
        dname = isempty(conn.display_name) ? conn.name : conn.display_name
        code_preview = length(code) > 60 ? first(code, 60) * "..." : code
        job_inflight_id = _push_inflight_start!("⏳ job:$eval_id", code_preview, short_key(conn))
        _push_inflight_progress!(job_inflight_id, "running in background")
        _register_job_inflight!(eval_id, job_inflight_id)

        # Background task to collect the result when it completes
        Threads.@spawn begin
            try
                res = if isready(result_channel)
                    take!(result_channel)
                else
                    wait(eval_task)
                    isready(result_channel) ? take!(result_channel) : nothing
                end
                if res !== nothing
                    # A pending cancel request makes the terminal status
                    # 'cancelled' (with the result), not completed/failed.
                    status = _job_terminal_status(mgr, eval_id,
                        hasproperty(res, :exception) && res.exception !== nothing)
                    icon = status == :completed ? "✓" : status == :cancelled ? "⊘" : "✗"
                    formatted = _format_gate_response(res, show_return_value, quiet, was_stripped, max_output)
                    preview = if hasproperty(res, :value_repr)
                        string(res.value_repr)
                    elseif hasproperty(res, :exception) && res.exception !== nothing
                        string(res.exception)
                    else
                        ""
                    end
                    mgr !== nothing && _record_eval_done!(mgr, eval_id, status, preview; full_result = formatted)
                    Database.update_job!(eval_id;
                        status = string(status),
                        result = formatted,
                        result_preview = preview,
                        finished_at = time())
                    elapsed = round(time() - promoted_at, digits=1)
                    _push_job_progress!(eval_id,
                        "$(icon) $status after $(elapsed)s")
                    _finish_job_inflight!(eval_id)
                    # A stop the user asked for is its own outcome, not a failure.
                    kind = status == :completed ? :job_completed :
                           status == :cancelled ? :job_cancelled : :job_failed
                    _push_activity!(kind,
                        "ex", dname,
                        "$(icon) Job $eval_id $status after $(elapsed)s";
                        # A requested stop is not a failure; the kind carries it.
                        success = status != :failed)
                    notify_eval_finished(caller, eval_id, status, dname, time() - job_started, preview;
                                         session_key = short_key(conn))
                end
            catch e
                err_msg = sprint(showerror, e)
                status = _job_terminal_status(mgr, eval_id, true)
                mgr !== nothing && _record_eval_done!(mgr, eval_id, status, err_msg)
                Database.update_job!(eval_id;
                    status = string(status), result = err_msg,
                    result_preview = first(err_msg, 500), finished_at = time())
                _finish_job_inflight!(eval_id)
                _push_activity!(status == :cancelled ? :job_cancelled : :job_failed,
                    "ex", dname,
                    "$(status == :cancelled ? "⊘" : "✗") Job $eval_id $(status): $(first(err_msg, 80))";
                    success = status != :failed)
                notify_eval_finished(caller, eval_id, status, dname,
                                     time() - job_started, err_msg; session_key = short_key(conn))
            end
        end

        started_at = lock(mgr.eval_history_lock) do
            for r in mgr.eval_history
                r.eval_id == eval_id && return r.started_at
            end
            return time()
        end
        elapsed = round(time() - started_at, digits=1)
        return "⏳ Computation promoted to background job after $(elapsed)s.\n" *
               "Job ID: $eval_id\n" *
               "Session: $(isempty(conn.display_name) ? conn.name : conn.display_name)\n" *
               "Code: $(first(code, 80))$(length(code) > 80 ? "..." : "")\n\n" *
               "Use `check_eval(eval_id=\"$eval_id\")` to check status and retrieve the result.\n" *
               (job_notices_enabled(caller) ? job_notice_hint(caller) :
                "Wait at least 30s before checking. Do NOT poll rapidly.") * "\n" *
               "Use `cancel_eval(eval_id=\"$eval_id\")` to cancel if needed."
    end

    # Eval completed within threshold — normal path
    # Record eval completion
    if mgr !== nothing
        status = if hasproperty(response, :exception) && response.exception !== nothing
            if contains(string(response.exception), "timed out")
                :timeout
            else
                :failed
            end
        else
            :completed
        end
        preview = if hasproperty(response, :value_repr)
            string(response.value_repr)
        elseif hasproperty(response, :exception) && response.exception !== nothing
            string(response.exception)
        else
            ""
        end
        _record_eval_done!(mgr, eval_id, status, preview)
    end

    result = _format_gate_response(
        response,
        show_return_value,
        quiet,
        was_stripped,
        max_output,
    )

    return result
end

"""
    execute_via_gate(code; quiet=true, max_output=6000)

Execute code on a remote REPL via the gate client. Used when GATE_MODE is
active (TUI server process). Falls back to in-process eval if no gate is
connected.

Delegates to `execute_via_gate_streaming` with async eval for robustness
(avoids blocking the REQ socket during long evals).
"""
function execute_via_gate(
    code::String;
    quiet::Bool = true,
    silent::Bool = false,
    max_output::Int = 6000,
    session::String = "",
)
    return execute_via_gate_streaming(
        code;
        quiet = quiet,
        silent = silent,
        max_output = max_output,
        session = session,
        on_progress = nothing,
    )
end

# ============================================================================
# Tool Configuration Management
# ============================================================================

