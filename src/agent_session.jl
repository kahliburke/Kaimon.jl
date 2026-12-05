# ── Agent Session Manager ─────────────────────────────────────────────────────
# Kaimon-owned AI agent sessions: spawn/own a `claude` process (via an AgentBackend),
# relay its normalized ACP events onto the gate event bus on channel "agent:<id>",
# and track lifecycle + per-session cost. The natural sibling of a gate REPL session
# and a managed extension. See docs/src/agents.md.
#
# The manager lives in the main Kaimon process (beside the ConnectionManager). Events
# are published on the ConnectionManager's global event PUB (kaimon-events.sock) — the
# same bus extensions already subscribe to — so consumers (KaimonSlate) drain
# "agent:<id>" exactly like any other event topic.

import JSON

"""
    AgentSession

One owned agent process + its event relay. Status FSM:
`:starting → :idle ⇄ :working → :dead`.
"""
mutable struct AgentSession
    id::String
    backend::AgentBackend
    handle::AgentHandle
    cwd::String
    model::String
    status::Symbol
    relay::Task
    created_at::Float64
    last_activity::Float64
    usage::ACP.Usage              # running cost/token total across all turns
    recent::Vector{Any}           # ring buffer of (t,kind,summary) for the TUI monitor
    stream_text::Vector{String}   # assistant-text deltas of the in-flight turn (partial output)
    stream_think::Vector{String}  # thinking deltas of the in-flight turn (backfills empty thoughts)
    lock::ReentrantLock
end

const AGENT_SESSIONS = Dict{String,AgentSession}()
const AGENT_SESSIONS_LOCK = ReentrantLock()

# ── Synchronous run waiters (agent_run) ───────────────────────────────────────
# A run waiter taps the live relay for one in-flight turn: it accumulates the
# authoritative (non-delta) assistant text and is signalled on TurnEnded. Keyed by
# agent id (one synchronous run per agent at a time), so `agent_run` blocks for a
# turn without a second consumer of the event stream and without an AgentSession
# field. `done` carries the joined text on success, or `:timeout`/`:dead` as a signal.
struct RunWaiter
    buf::Vector{String}
    done::Channel{Any}
end
const AGENT_RUN_WAITERS = Dict{String,RunWaiter}()
const AGENT_RUN_LOCK = ReentrantLock()
_run_waiter(id) = lock(AGENT_RUN_LOCK) do; get(AGENT_RUN_WAITERS, id, nothing); end

_gen_agent_id() = bytes2hex(rand(UInt8, 4))

# ── Open ──────────────────────────────────────────────────────────────────────

"""
    agent_open(; cwd, model, permission_mode, allowed_tools, mcp_config, id) -> String

Spawn and own a new agent. Returns the agent id. Events stream on the gate bus
channel `agent:<id>`.
"""
# The CLI's own file and shell tools. An agent working ON a notebook has better versions of every
# one of these — `slate.read` sees the live cell and its output, `grep` sees the text last written
# to disk — so reaching for these is both a worse answer and how an agent asked to debug one cell
# ends up reading the whole repository.
#
# Enforced twice, because one of the two cannot cover everything. At ask time these are refused
# when the agent requests permission, which it does for writes, shell commands and any path outside
# the session cwd, but not for reading a file inside it. So the list also goes to the agent on
# `session/new` (see `_acp_session_meta`), which removes the tool rather than refusing the call.
#
# Measured under `notebook`: the agent reports having no Read tool at all. It then read the file
# through `grep_code`, which the preset allows on purpose — this redirects an agent onto Kaimon's
# tools, it does not blindfold it. Under `specialist`, whose allowlist is a few named verbs, that
# route is refused too, and so was every other read path tried, including via a subagent.
const AGENT_NATIVE_FILE_TOOLS = ["Bash", "Read", "Write", "Edit", "Glob", "Grep", "NotebookEdit"]

"""
A permission posture as one word → `(permission_mode, allowed, disallowed, dangerous)`, so a
consumer picks a preset per spawn instead of assembling raw flags. The recursion guard (disallowed
`agent_*` tools) stays on regardless.

`disallowed` is the newer half and the reason this is a 4-tuple: a mode like `acceptEdits` says
what to PROMPT for, not what exists, so `lab` auto-approved edits while leaving every native tool
in place — which read as "Kaimon tools only" and was not.
"""
function _permission_preset(p::AbstractString)
    pl = lowercase(p)
    # `lab` drives the lab: Kaimon's tools, plus the ACP fs callbacks so an agent can still read
    # and edit inside its workspace. Those are named explicitly because the fs path now consults
    # the allowlist — before, it consulted nothing, so a specialist restricted to seven tools
    # could read any file on the machine through it.
    # `notebook` is what an agent working on a notebook should be: Kaimon's tools, and not the
    # CLI's own shell and file tools, which duplicate them badly and lead somewhere else.
    # The fs callbacks are left OUT of it deliberately: they are a file tool by another route, and
    # an ACP agent that has them has not been restricted to the slate tools at all.
    pl == "notebook" ? ("acceptEdits", ["mcp__kaimon"], copy(AGENT_NATIVE_FILE_TOOLS), false) :
    # `specialist` is `notebook` without the allowance. A specialist is spawned with an allowlist of
    # a few named tools, and on the CLI path a preset's allowances are UNIONED with it — so allowing
    # `mcp__kaimon` here would widen a debugger from nine verbs to every tool Kaimon has.
    pl == "specialist" ? ("acceptEdits", String[], copy(AGENT_NATIVE_FILE_TOOLS), false) :
    pl == "lab"    ? ("acceptEdits", ["mcp__kaimon", "fs/read_text_file", "fs/write_text_file"],
                      String[], false) :
    pl == "auto"   ? ("auto", String[], String[], false) :         # model classifier self-governs
    pl == "bypass" ? ("bypassPermissions", String[], String[], true) :  # no checks (sandbox only)
                     ("acceptEdits", String[], String[], false)    # "default": edits only
end

"""
    _spawn_denials(disallowed, preset_deny, allowed) -> Vector{String}

The deny list a spawn runs with: the caller's, plus the preset's denials of the CLI's own tools
except those the caller allowed by bare name (case aside: an ACP agent names its tools in lower
case). The preset's denials ride on top of the caller's, never instead, so the recursion guard
(`AGENT_SELF_TOOLS`, in the caller's default) cannot be lifted. A preset's deny half keeps out the
native tools nobody asked for; a native tool the caller allowed explicitly is one it asked for, and
under `specialist` the allowlist is what bounds it. A pattern entry such as `Read(/dir/**)` lifts
nothing: it narrows a tool rather than asking for it.
"""
function _spawn_denials(disallowed::AbstractVector{<:AbstractString}, preset_deny::AbstractVector{<:AbstractString},
                        allowed::AbstractVector{<:AbstractString})
    asked = Set(lowercase(String(t)) for t in allowed)
    return unique(String[disallowed; [t for t in preset_deny if !(lowercase(t) in asked)]])
end

"""Split an optional inline effort suffix off a Claude model string:
`"claude-sonnet-5/high"` → `("claude-sonnet-5", "high")`; `"sonnet"` → `("sonnet", nothing)`.
Claude ids/aliases never contain `/`, so the last `/` (if any) delimits the effort level.
Claude-only — ollama:/vmlx: tags can contain `/`, so callers apply this in the Claude path."""
function _split_model_effort(model::AbstractString)
    occursin('/', model) || return (String(model), nothing)
    base, eff = rsplit(model, '/'; limit = 2)
    return (String(base), isempty(eff) ? nothing : String(eff))
end

"""Generate a temporary MCP config for a spawned agent that points at this Kaimon
server with the agent's own token, so its tool calls (including extension `slate_*` calls) are
attributable to it. The agent is started with
`--strict-mcp-config` (`ClaudeBackend.strict_mcp`), so this is the only MCP server it sees.
Returns the file path, or `nothing` if the server port isn't up yet (the agent then uses its
default config, uncorrelated — except an `only` agent, which gets no MCP servers)."""
function _agent_mcp_config(agent_id::AbstractString)::Union{String,Nothing}
    port = MCP_SERVER_PORT[]
    if port == 0
        # Fallback for a server whose start predates MCP_SERVER_PORT[] (Revise reloads
        # code, not start-time state): the running TUI model carries the live port.
        try
            m = TUI_MODEL[]
            m === nothing || (port = m.server_port)
        catch
        end
    end
    port == 0 && return nothing
    token = agent_token(agent_id)
    isempty(token) && error("agent $agent_id has no token; agent_open registers one before the backend")
    headers = Dict{String,Any}("Authorization" => "Bearer $token")
    cfg = Dict(
        "mcpServers" => Dict(
            "kaimon" => Dict(
                "type" => "http",
                "url" => "http://localhost:$port/mcp",
                "headers" => headers,
            ),
        ),
    )
    try
        dir = joinpath(kaimon_cache_dir(), "agents")
        mkpath(dir)
        path = joinpath(dir, "$(agent_id)-mcp.json")
        write(path, JSON.json(cfg))
        return path
    catch
        return nothing
    end
end

function agent_open(; cwd::String,
                    model::String = "sonnet",   # family alias → the CLI's latest Sonnet
                    permission::String = "default",
                    permission_mode::Union{String,Nothing} = nothing,
                    allowed_tools::Vector{String} = String[],
                    disallowed_tools::Vector{String} = copy(AGENT_SELF_TOOLS),
                    mcp_config::Union{String,Nothing} = nothing,
                    system_prompt::Union{String,Nothing} = nothing,
                    effort::Union{String,Nothing} = nothing,
                    only::Bool = false,
                    confine_write::Vector{String} = String[],
                    confine_allow::Vector{String} = String[],
                    id::Union{String,Nothing} = nothing)
    aid = id === nothing ? _gen_agent_id() : id
    lock(AGENT_SESSIONS_LOCK) do
        existing = get(AGENT_SESSIONS, aid, nothing)
        if existing !== nothing
            # A previously-closed/dead agent is retained for review; reopening the
            # same id (e.g. a notebook reconnecting) replaces it. A live one is an error.
            existing.status === :dead || error("agent id already in use: $aid")
            delete!(AGENT_SESSIONS, aid)
        end
    end

    pmode, pallow, pdeny, dangerous = _permission_preset(permission)
    disallowed_tools = _spawn_denials(disallowed_tools, pdeny, allowed_tools)
    final_mode = permission_mode === nothing ? pmode : permission_mode  # explicit mode overrides preset
    final_allowed = unique(vcat(allowed_tools, pallow))                  # preset composes with explicit allowlist
    # Backend selection by model string — "ollama:<tag>" and "vmlx:<tag>" drive a
    # local model in-process (no CLI, no MCP subprocess) over the Ollama /api/chat
    # wire protocol; vmlx is Ollama-compatible and defaults to its own port (:8000),
    # so no OLLAMA_HOST env hack. Anything else is the claude CLI.
    # A local model's non-empty allowlist is already its whole tool set; an ACP agent's is not, and
    # its preset is what restricts it.
    only && startswith(model, ACP_PREFIX) &&
        error("`only` is not for ACP agents: permission \"specialist\" makes their allowlist the whole tool set")
    # The agent's credential, which every backend's config below carries. Revoked if it never starts.
    register_agent_token!(aid)
    local backend
    handle = try
        backend = if startswith(model, ACP_PREFIX)
            # Any ACP-speaking agent. Tool policy can't ride the protocol, so the
            # preset and the recursion guard are handed to the bridge plugin instead.
            acp_argv, acp_model = _parse_acp_model(model)
            ACPClientBackend(; argv = acp_argv, model = acp_model,
                             permission = permission, permission_mode = final_mode,
                             disallowed_tools = disallowed_tools,
                             # Passed apart rather than merged, so an explicit allowlist can exclude
                             # what the preset would allow. `final_allowed` still governs every
                             # other backend.
                             allowed_tools = allowed_tools, preset_tools = pallow,
                             system_prompt = system_prompt,
                             mcp_servers = _acp_mcp_servers(aid),
                             # The bridge plugin is an opencode plugin. Any other agent ignores it,
                             # so the preset and the recursion guard would enforce nothing; those
                             # agents are governed at the permission branch instead.
                             plugin_dir = _acp_plugin_supported(acp_argv) ? _acp_plugin_dir() : nothing)
        elseif startswith(model, VMLX_PREFIX)
            OllamaBackend(; model = chop(model; head = length(VMLX_PREFIX), tail = 0),
                          host = get(ENV, "VMLX_HOST", "http://127.0.0.1:8000"),
                          label = "vmlx",
                          allowed_tools = final_allowed, disallowed_tools = disallowed_tools,
                          system_prompt = system_prompt)
        elseif startswith(model, OLLAMA_PREFIX)
            OllamaBackend(; model = chop(model; head = length(OLLAMA_PREFIX), tail = 0),
                          allowed_tools = final_allowed, disallowed_tools = disallowed_tools,
                          system_prompt = system_prompt)
        else
            # Optional inline effort suffix, e.g. "claude-sonnet-5/high" or "sonnet/low".
            # An explicit `effort=` arg wins over the suffix.
            base_model, suffix_effort = _split_model_effort(model)
            # No explicit mcp_config → generate one that points at this Kaimon server with
            # this agent's token, so its tool calls are attributable (_agent_mcp_config).
            # Kaimon can only hold an `only` agent to its list when it can tell the agent's calls
            # apart, which takes that token — so an `only` agent never runs on a config without it.
            only && mcp_config !== nothing &&
                error("`only` needs the MCP config Kaimon generates (it identifies the agent's calls); omit mcp_config")
            agent_mcp = mcp_config === nothing ? _agent_mcp_config(aid) : mcp_config
            only && agent_mcp === nothing && any(t -> startswith(t, "mcp__"), final_allowed) &&
                error("`only` agent names MCP tools, but the Kaimon MCP server's port isn't known yet; retry once it is up")
            ClaudeBackend(; model = base_model, permission_mode = final_mode,
                          allowed_tools = final_allowed, disallowed_tools = disallowed_tools,
                          mcp_config = agent_mcp, system_prompt = system_prompt,
                          effort = effort !== nothing ? effort : suffix_effort,
                          dangerously_skip = dangerous, only = only)
        end
        backend_start(backend; cwd = cwd, agent_id = aid,
                      confinement = Confinement(; write = confine_write, allow = confine_allow))
    catch
        revoke_agent_token!(aid)
        rethrow()
    end
    apid = backend_pid(handle)                       # nothing for process-less backends
    apid === nothing || _record_agent_pid!(aid, apid)
    # Start a fresh Kaimon-owned event log for this agent instance.
    try
        p = _event_log_path(aid)
        mkpath(dirname(p))
        write(p, "")
    catch
    end

    s = AgentSession(aid, backend, handle, cwd, model, :starting,
                     Task(() -> nothing), time(), time(), ACP.Usage(), Any[],
                     String[], String[], ReentrantLock())
    s.relay = _start_relay!(s)
    lock(AGENT_SESSIONS_LOCK) do
        AGENT_SESSIONS[aid] = s
    end
    _set_status!(s, :idle)
    _push_log!(:info, "Agent '$aid' opened (model=$model, cwd=$cwd$(apid === nothing ? "" : ", pid=$apid"))")
    aid
end

function _start_relay!(s::AgentSession)
    @async begin
        try
            for ev in events(s.handle)
                # fold lifecycle + cost into session state
                if ev isa ACP.TurnStarted
                    _set_status!(s, :working)
                elseif ev isa ACP.TurnEnded
                    ev.usage === nothing || (s.usage = s.usage + ev.usage)
                    # Feed the turn's token total into the rate governor's tokens/min
                    # budget (§5.5). Guarded — governor accounting must never break the relay.
                    if ev.usage !== nothing
                        try
                            RateGovernor.record_turn_end!(ev.usage.input_tokens + ev.usage.output_tokens)
                        catch
                        end
                    end
                    _set_status!(s, :idle)
                elseif ev isa ACP.UsageUpdated
                    s.usage = s.usage + ev.usage
                elseif ev isa ACP.AgentError
                    # A 429/overloaded signal drives the governor's AIMD decrease + cooldown
                    # (§5.2/§5.3). The error detail reaches us via _map_claude_event's result
                    # branch (commit 33eb0b7).
                    if RateGovernor.is_rate_limited(ev.message)
                        try
                            RateGovernor.note_rate_error!(RateGovernor.retry_after_seconds(ev.message))
                        catch
                        end
                    end
                elseif ev isa ACP.StatusChanged && ev.status === :dead
                    _set_status!(s, :dead)
                end
                s.last_activity = time()
                # Buffer streaming deltas in the session. Deltas aren't persisted, but
                # holding them lets agent_output return partial text mid-turn, and lets us
                # backfill an empty authoritative thought (some models stream thinking via
                # deltas and emit an empty final `thinking` block — only a signature).
                lock(s.lock) do
                    if ev isa ACP.TurnStarted
                        empty!(s.stream_text); empty!(s.stream_think)
                    elseif ev isa ACP.AgentMessageChunk && ev.delta
                        push!(s.stream_text, _txt(ev.content))
                    elseif ev isa ACP.AgentThoughtChunk && ev.delta
                        push!(s.stream_think, _txt(ev.content))
                    end
                end
                # Authoritative thought with empty text: backfill from the streamed
                # thinking, or drop it entirely so the feed/log isn't littered with bare
                # "thought" markers.
                if ev isa ACP.AgentThoughtChunk && !ev.delta && isempty(strip(_txt(ev.content)))
                    buffered = lock(s.lock) do
                        t = join(s.stream_think); empty!(s.stream_think); t
                    end
                    isempty(strip(buffered)) && continue
                    ev = ACP.AgentThoughtChunk(ACP.TextBlock(buffered))
                end
                # Feed a synchronous agent_run() waiter for this agent, if one is
                # parked: accumulate authoritative (non-delta) assistant text, and
                # release the caller on TurnEnded with the joined result.
                let w = _run_waiter(s.id)
                    if w !== nothing
                        if ev isa ACP.AgentMessageChunk && !ev.delta
                            push!(w.buf, _txt(ev.content))
                        elseif ev isa ACP.TurnEnded
                            lock(AGENT_RUN_LOCK) do; delete!(AGENT_RUN_WAITERS, s.id); end
                            try; put!(w.done, join(w.buf, "\n")); catch; end
                        end
                    end
                end
                # Streaming deltas (delta=true) ride the bus for liveness but are NOT
                # persisted to the event log or pushed to the TUI ring buffer — the
                # authoritative delta=false copy covers reload-replay and the monitor.
                # Keeps both compact under thousands of token chunks. See docs/src/agents.md.
                is_delta = ev isa ACP.ToolInputDelta ||
                           ((ev isa ACP.AgentMessageChunk || ev isa ACP.AgentThoughtChunk) && ev.delta)
                is_delta || _push_recent!(s, ev)
                env = ACP.envelope(ev, current_turn(s.handle))
                is_delta || _log_event!(s.id, env)           # Kaimon-owned JSONL (we control the schema)
                # publish the {kind,turn,data} envelope on the bus as a JSON string
                mgr = GATE_CONN_MGR[]
                mgr === nothing ||
                    _republish_event!(mgr, "agent:$(s.id)", JSON.json(env), "agent")
            end
        catch e
            _push_log!(:warn, "Agent '$(s.id)' relay stopped: $(sprint(showerror, e))")
        finally
            _set_status!(s, :dead)
            # Release any parked agent_run() waiter — the stream ended without a
            # TurnEnded (agent died/closed), so signal :dead rather than hang to timeout.
            let w = _run_waiter(s.id)
                if w !== nothing
                    lock(AGENT_RUN_LOCK) do; delete!(AGENT_RUN_WAITERS, s.id); end
                    try; put!(w.done, :dead); catch; end
                end
            end
            _forget_agent_pid!(s.id)
            _prune_dead_agents!()
        end
    end
end

# ── Recent-events ring buffer (read by the TUI Agents tab) ────────────────────

_txt(b::ACP.TextBlock) = b.text
_txt(b::ACP.ImageBlock) = "[image $(b.mime_type)]"
_txt(b) = "[" * string(nameof(typeof(b))) * "]"

_event_summary(e::ACP.AgentMessageChunk) = _txt(e.content)
_event_summary(e::ACP.AgentThoughtChunk) = "💭 " * _txt(e.content)
_event_summary(e::ACP.UserMessageChunk)  = "» " * _txt(e.content)
_event_summary(e::ACP.ToolCallStarted)   = "▶ $(e.call.title) ($(e.call.kind))"
_event_summary(e::ACP.ToolCallUpdated)   = "↳ $(something(e.update.status, :update)) $(e.update.tool_call_id)"
_event_summary(e::ACP.PlanUpdated)       = "plan: $(length(e.entries)) step(s)"
_event_summary(::ACP.UsageUpdated)       = "usage update"
_event_summary(::ACP.TurnStarted)        = "— turn started —"
_event_summary(e::ACP.TurnEnded)         = "— turn ended ($(e.stop_reason)) —"  # cost WIP/zeroed
_event_summary(e::ACP.StatusChanged)     = "status: $(e.status)"
_event_summary(e::ACP.AgentError)        = "error: $(e.message)"
_event_summary(::ACP.PermissionRequested)= "permission requested"
_event_summary(e::ACP.AgentEvent)        = string(ACP.event_kind(e))

# ── Rich per-event detail (shown when a feed row is opened in the monitor) ─────
# `summary` is the one-line the feed renders; `detail` is the full, multi-line body
# (tool input/output, locations) surfaced in the event popup so digging into a row
# shows what the agent actually did. Capped so a giant read/result can't bloat the ring.
const _EVENT_DETAIL_CAP = 8000

_cap_detail(s::AbstractString) =
    length(s) <= _EVENT_DETAIL_CAP ? String(s) : first(s, _EVENT_DETAIL_CAP) * "\n… (truncated)"

# Detail is rendered as PLAIN TEXT in a word-wrapping ScrollPane (not markdown), so a
# line-numbered file read or JSON keeps its line structure instead of being collapsed.
_pretty_json(x) = try; JSON.json(x, 2); catch; string(x); end

_tool_content_text(c::ACP.ContentToolContent) = _txt(c.content)
_tool_content_text(c::ACP.DiffToolContent) =
    (c.old_text === nothing ? "" : "- " * c.old_text * "\n") * "+ " * c.new_text
_tool_content_text(c::ACP.TerminalToolContent) = "terminal " * c.terminal_id
_tool_content_text(::Any) = ""

# tool_call_id for tool events (used to coalesce a streamed call's two announcements)
_event_tcid(::ACP.AgentEvent) = ""
_event_tcid(e::ACP.ToolCallStarted) = e.call.tool_call_id
_event_tcid(e::ACP.ToolCallUpdated) = e.update.tool_call_id

# Full body for the popup. Defaults to the summary; tool events expand to their
# input / output.
_event_detail(ev::ACP.AgentEvent) = _event_summary(ev)

function _event_detail(e::ACP.ToolCallStarted)
    c = e.call
    io = IOBuffer()
    print(io, "▶ ", c.title, " (", c.kind, ")")
    isempty(c.tool_call_id) || print(io, "  ", c.tool_call_id)
    if !isempty(c.locations)
        print(io, "\nlocations:")
        for l in c.locations
            print(io, "\n  • ", l.path, l.line === nothing ? "" : ":" * string(l.line))
        end
    end
    c.raw_input === nothing || print(io, "\n\ninput:\n", _pretty_json(c.raw_input))
    _cap_detail(String(take!(io)))
end

function _event_detail(e::ACP.ToolCallUpdated)
    u = e.update
    io = IOBuffer()
    print(io, "↳ ", something(u.status, :update))
    isempty(u.tool_call_id) || print(io, "  ", u.tool_call_id)
    if u.content !== nothing
        for blk in u.content
            t = _tool_content_text(blk)
            isempty(t) || print(io, "\n\n", t)
        end
    end
    u.raw_output === nothing || print(io, "\n\noutput:\n", _pretty_json(u.raw_output))
    _cap_detail(String(take!(io)))
end

function _push_recent!(s::AgentSession, ev::ACP.AgentEvent)
    kind = ACP.event_kind(ev)
    tcid = _event_tcid(ev)
    entry = (t = time(), kind = kind, summary = _event_summary(ev),
             detail = _event_detail(ev), tcid = tcid)
    lock(s.lock) do
        # A streamed tool call is announced twice (first with no input, then the
        # authoritative copy with full input — same toolCallId). Coalesce them into
        # one feed row, keeping the richer detail, so the popup always has the input.
        if kind === :tool_use && !isempty(tcid)
            i = findlast(e -> get(e, :kind, nothing) === :tool_use &&
                              get(e, :tcid, "") == tcid, s.recent)
            if i !== nothing
                old = s.recent[i]
                detail = length(entry.detail) >= length(old.detail) ? entry.detail : old.detail
                s.recent[i] = (t = old.t, kind = kind, summary = entry.summary,
                               detail = detail, tcid = tcid)
                return
            end
        end
        push!(s.recent, entry)
        n = length(s.recent)
        n > 200 && deleteat!(s.recent, 1:(n - 200))
    end
end

"""Thread-safe snapshot of an agent's recent events (oldest→newest)."""
function agent_recent(id::String)
    s = _get_agent(id)
    s === nothing && return Any[]
    lock(s.lock) do
        copy(s.recent)
    end
end

# ── Kaimon-owned event log ────────────────────────────────────────────────────
# A vendor-neutral, stable-schema JSONL we control (independent of claude's own
# transcript files): one {ts,kind,turn,data} record per normalized event, at
# ~/.cache/kaimon/agents/<id>.events.jsonl. Consumers can tail it instead of (or
# alongside) the live bus, and it survives restarts.

_event_log_path(id::AbstractString) = joinpath(kaimon_cache_dir(), "agents", "$(id).events.jsonl")

function _log_event!(id::AbstractString, env)
    try
        open(_event_log_path(id), "a") do io
            JSON.print(io, (ts = time(), kind = env.kind, turn = env.turn, data = env.data))
            print(io, '\n')
        end
    catch
    end
end

"""Emit a synthetic agent event through the relay's non-delta path — the TUI ring,
the event log, and the bus — for things the backend stream doesn't carry itself
(the user's own prompt; an intentional-shutdown marker)."""
function _emit_agent_event!(s::AgentSession, ev::ACP.AgentEvent)
    _push_recent!(s, ev)
    env = ACP.envelope(ev, current_turn(s.handle))
    _log_event!(s.id, env)
    mgr = GATE_CONN_MGR[]
    mgr === nothing || _republish_event!(mgr, "agent:$(s.id)", JSON.json(env), "agent")
    return nothing
end

"""Surface the user's prompt as a `:user_text` event so the request that drove a
turn shows inline next to the agent's work (backends don't echo it themselves)."""
_emit_user_turn!(s::AgentSession, text::AbstractString) =
    _emit_agent_event!(s, ACP.UserMessageChunk(ACP.TextBlock(String(text))))

function _set_status!(s::AgentSession, status::Symbol)
    s.status === status && return
    s.status = status
    s.last_activity = time()
    status === :dead && revoke_agent_token!(s.id)   # its calls are refused from here on
    # surface the transition on the bus too (consumers may want it without a turn)
    mgr = GATE_CONN_MGR[]
    if mgr !== nothing && status !== :dead   # :dead already arrives via StatusChanged event
        env = ACP.envelope(ACP.StatusChanged(status), current_turn(s.handle))
        _republish_event!(mgr, "agent:$(s.id)", JSON.json(env), "agent")
    end
end

# ── Send / interrupt / close / status ─────────────────────────────────────────

_get_agent(id) = lock(AGENT_SESSIONS_LOCK) do
    get(AGENT_SESSIONS, id, nothing)
end

"""Enqueue a user turn. Returns the turn number."""
function agent_send(id::String, text::AbstractString)
    s = _get_agent(id)
    s === nothing && error("no such agent: $id")
    s.status === :dead && error("agent '$id' is dead")
    _emit_user_turn!(s, text)
    backend_send(s.handle, text)
end

"""
    agent_run(id, text; timeout=600.0) -> String

Send a user turn and BLOCK until the turn ends, returning the agent's assistant
text (authoritative, non-delta blocks joined). The synchronous sibling of
`agent_send` — for callers that want a request/response shape (e.g. Seaworthy's
`:agent` backend) rather than draining the `agent:<id>` event stream themselves.

Events still stream on the bus as usual (this only taps the relay to collect the
reply). Throws on timeout or if the agent dies mid-turn. One synchronous run per
agent at a time.
"""
function agent_run(id::String, text::AbstractString; timeout::Real = 600.0)
    s = _get_agent(id)
    s === nothing && error("no such agent: $id")
    s.status === :dead && error("agent '$id' is dead")
    lock(AGENT_RUN_LOCK) do
        haskey(AGENT_RUN_WAITERS, id) && error("agent '$id' already has a synchronous run in flight")
    end
    w = RunWaiter(String[], Channel{Any}(1))
    lock(AGENT_RUN_LOCK) do; AGENT_RUN_WAITERS[id] = w; end
    timer = nothing
    try
        _emit_user_turn!(s, text)
        backend_send(s.handle, text)                       # the relay tap collects the reply
        timer = Timer(_ -> (try put!(w.done, :timeout); catch; end), float(timeout))
        result = take!(w.done)
        result === :timeout && error("agent '$id' run timed out after $(timeout)s")
        result === :dead && error("agent '$id' died during the turn")
        return String(result)
    finally
        timer === nothing || close(timer)
        lock(AGENT_RUN_LOCK) do; delete!(AGENT_RUN_WAITERS, id); end
        close(w.done)                                      # unblock any late relay put! (it catches)
    end
end

"""Cancel the in-flight turn (best effort)."""
function agent_interrupt(id::String)
    s = _get_agent(id)
    s === nothing && error("no such agent: $id")
    backend_interrupt(s.handle)
end

"""Kill the agent process. The session is retained as `:dead` (greyed-out in the
TUI) for review; it's pruned later or dismissed manually."""
function agent_close(id::String)
    s = _get_agent(id)
    s === nothing && return false
    # Mark the intentional shutdown in the agent's own log/feed (a `status: closed`
    # line) before tearing down — so a normal close is distinguishable from a crash,
    # which leaves no such line. Only for a still-live agent (dismissing an
    # already-dead one shouldn't claim a clean shutdown). Status still goes :dead.
    s.status === :dead || _emit_agent_event!(s, ACP.StatusChanged(:closed))
    backend_close(s.handle)
    rm(confine_tmp(id); force = true, recursive = true)
    _set_status!(s, :dead)
    _forget_agent_pid!(id)
    _prune_dead_agents!()
    _push_log!(:info, "Agent '$id' closed")
    true
end

const MAX_DEAD_AGENTS = 10

"""Cap retained dead/closed agents so the registry can't grow without bound
(oldest dropped first). On-disk event logs persist regardless."""
function _prune_dead_agents!()
    lock(AGENT_SESSIONS_LOCK) do
        dead = [(id, s.last_activity) for (id, s) in AGENT_SESSIONS if s.status === :dead]
        length(dead) <= MAX_DEAD_AGENTS && return
        sort!(dead, by = x -> x[2])
        for (id, _) in dead[1:(length(dead) - MAX_DEAD_AGENTS)]
            delete!(AGENT_SESSIONS, id)
        end
    end
end

"""Remove a dead agent from the registry (TUI dismiss). No-op if still alive."""
function _dismiss_agent!(id::AbstractString)
    lock(AGENT_SESSIONS_LOCK) do
        s = get(AGENT_SESSIONS, id, nothing)
        s !== nothing && s.status === :dead && delete!(AGENT_SESSIONS, id)
    end
end

"""Snapshot of an agent's state (status, model, cwd, activity, running cost)."""
function agent_status(id::String)
    s = _get_agent(id)
    s === nothing && return nothing
    Dict{String,Any}(
        "id" => s.id,
        "status" => string(s.status),
        "model" => s.model,
        "cwd" => s.cwd,
        "turn" => current_turn(s.handle),
        "created_at" => s.created_at,
        "last_activity" => s.last_activity,
        "session_id" => backend_session_id(s.handle),
        "transcript" => _transcript_path(s),       # the backend's own raw record, if it has one
        "event_log" => _event_log_path(s.id),       # Kaimon-owned normalized JSONL
        "usage" => ACP.to_dict(s.usage),
        # Whether a message sent DURING a turn is queued or destroys the reply in progress. A
        # caller that wants to steer an agent mid-turn has to know, and only the agent can say.
        "queues_prompts" => _queues_prompts(s.handle),
    )
end

# Non-ACP backends have no such capability to report, and answering false for them is correct:
# the claude CLI and Ollama paths both take one turn at a time.
_queues_prompts(h) = h isa ACPHandle ? acp_queues_prompts(h) : false

"""
    agent_set_model(id, model) -> Bool

Repoint a live agent at another model, keeping its conversation.

Only backends whose protocol carries a model method can do this. `ClaudeBackend`
binds the model to the process at spawn, so it returns `false` and the caller's
fallback is what it always was: reap the agent and open a new one. Switching
between two different ACP agents is a respawn too — the model moves, the process
can't.
"""
function agent_set_model(id::AbstractString, model::AbstractString)
    s = _get_agent(String(id))
    s === nothing && return false
    h = s.handle
    h isa ACPHandle || return false
    startswith(model, ACP_PREFIX) || return false
    argv, bare = try
        _parse_acp_model(model)
    catch
        return false
    end
    argv == s.backend.argv || return false
    acp_set_model!(h, bare) || return false
    lock(s.lock) do; s.model = String(model); end
    _push_log!(:info, "Agent '$(s.id)' switched to $model")
    true
end

function list_agents()
    lock(AGENT_SESSIONS_LOCK) do
        [agent_status(id) for id in keys(AGENT_SESSIONS)]
    end
end

# ── Agent output (non-blocking read of assembled assistant text) ──────────────
# Reconstructs a turn's assistant text from the Kaimon event log (completed turns)
# or the in-memory stream buffer (the current, still-working turn). Never blocks and
# never touches claude's transcript file. See AGENT_OUTPUT_TOOL_SPEC.md.

_env_text(data) = begin
    c = data isa AbstractDict ? get(data, "content", nothing) : nothing
    c isa AbstractDict ? string(get(c, "text", "")) : ""
end

function _tool_summary(kind::Symbol, data)
    g(d, k, def = "") = d isa AbstractDict ? get(d, k, def) : def
    kind === :tool_use   && return "→ tool: $(g(g(data, "call", Dict()), "title", "?")) ($(g(g(data, "call", Dict()), "kind", "?")))"
    kind === :tool_result && return "← result: $(g(g(data, "update", Dict()), "status", "?"))"
    ""
end

"""
    agent_output(id; turn=nothing, which="last_message", include_tools=false, max_chars=20000) -> Dict

Non-blocking read of a backgrounded agent's assistant output, assembled from the
Kaimon event log (completed turns) and the in-memory stream buffer (the current,
still-working turn). `which` ∈ `"last_message"` (the turn's final assistant text),
`"full_turn"` (all assistant text of the turn), or `"all"` (every turn). Returns
`{agent_id, turn, status, done, which, text, truncated, dropped_chars, usage?}`.
"""
function agent_output(id::AbstractString; turn::Union{Int,Nothing} = nothing,
                      which::AbstractString = "last_message", include_tools::Bool = false,
                      max_chars::Int = 20000)
    s = _get_agent(id)
    logpath = _event_log_path(id)
    (s === nothing && !isfile(logpath)) && error("no such agent: $id")
    status = s === nothing ? "dead" : string(s.status)
    cur = s === nothing ? 0 : current_turn(s.handle)

    records = Tuple{Int,Symbol,Any}[]
    if isfile(logpath)
        for ln in eachline(logpath)
            isempty(strip(ln)) && continue
            rec = try; JSON.parse(ln); catch; continue; end
            push!(records, (Int(get(rec, "turn", 0)), Symbol(get(rec, "kind", "?")), get(rec, "data", Dict())))
        end
    end
    maxlog = isempty(records) ? 0 : maximum(r[1] for r in records)
    target = turn === nothing ? max(cur, maxlog) : turn
    working = s !== nothing && s.status === :working && target >= cur

    function turn_lines(tn::Int)
        out = Tuple{Symbol,String}[]
        for (rt, kind, data) in records
            rt == tn || continue
            if kind === :assistant_text
                t = _env_text(data); isempty(t) || push!(out, (:text, t))
            elseif include_tools && (kind === :tool_use || kind === :tool_result)
                sm = _tool_summary(kind, data); isempty(sm) || push!(out, (kind, sm))
            end
        end
        out
    end
    partial() = lock(s.lock) do; join(s.stream_text); end

    text = if which == "all"
        parts = String[]
        for tn in 1:max(maxlog, cur)
            body = (working && tn == cur) ? partial() :
                   join([t for (_, t) in turn_lines(tn)], "\n\n")
            isempty(strip(body)) || push!(parts, "— turn $tn —\n\n" * body)
        end
        join(parts, "\n\n")
    elseif working && target == cur
        partial()                                   # authoritative copy not logged yet
    elseif which == "full_turn"
        join([t for (_, t) in turn_lines(target)], "\n\n")
    else                                            # last_message
        texts = [t for (k, t) in turn_lines(target) if k === :text]
        isempty(texts) ? "" : last(texts)
    end

    truncated = length(text) > max_chars
    dropped = truncated ? length(text) - max_chars : 0
    truncated && (text = first(text, max_chars))
    out = Dict{String,Any}(
        "agent_id" => id, "turn" => target, "status" => status, "done" => !working,
        "which" => which, "text" => text, "truncated" => truncated, "dropped_chars" => dropped,
    )
    s === nothing || (out["usage"] = ACP.to_dict(s.usage))
    out
end

"""
The raw, backend-specific record of this agent's conversation, or `nothing`.

Per backend, because only the claude CLI keeps the layout this used to assume for everyone: an
ACP agent's session store is its own business and wherever it puts it is not knowable from here,
so the raw record Kaimon can point at is the JSON-RPC wire log it writes itself. Naming a
`~/.claude` path for an opencode agent named a file that does not exist.

`event_log` is the normalized record and is there for every backend; this is the one to read when
the question is what the agent actually sent.
"""
_transcript_path(s::AgentSession) = _backend_transcript(s, s.handle)

_backend_transcript(s::AgentSession, ::AgentHandle) = nothing
_backend_transcript(s::AgentSession, h::ACPHandle) = h.log_file

# claude writes ~/.claude/projects/<munged-cwd>/<sessionId>.jsonl
function _backend_transcript(s::AgentSession, h::ClaudeHandle)
    sid = backend_session_id(h)
    isempty(sid) && return nothing
    # claude munges the *canonical* cwd (symlinks resolved, e.g. /tmp -> /private/tmp)
    canonical = try
        realpath(s.cwd)
    catch
        abspath(s.cwd)
    end
    munged = replace(canonical, r"[/.]" => "-")
    joinpath(homedir(), ".claude", "projects", munged, "$(sid).jsonl")
end

# ── Lifecycle: reaping & shutdown ─────────────────────────────────────────────

_agent_pid_file() = joinpath(kaimon_cache_dir(), "agents", "pids.json")

# Owned agents' processes by agent id: the pid and its `Utils.process_start_id`. The pid alone can
# name an unrelated process by the time a later Kaimon reads the file, after a reboot most of all.
function _read_pid_file()
    f = _agent_pid_file()
    d = Dict{String,Tuple{Int,String}}()
    isfile(f) || return d
    try
        for (k, v) in JSON.parsefile(f)
            v isa AbstractDict || continue   # a bare pid: nothing to identify it by
            d[String(k)] = (Int(v["pid"]), String(v["started"]))
        end
    catch
    end
    return d
end

function _write_pid_file(d::AbstractDict)
    f = _agent_pid_file()
    mkpath(dirname(f))
    entries = Dict(k => Dict("pid" => pid, "started" => started) for (k, (pid, started)) in d)
    try; write(f, JSON.json(entries)); catch; end
end

# An agent whose start can't be read is not recorded, so it is never reaped.
function _record_agent_pid!(id::String, pid::Integer)
    started = Utils.process_start_id(pid)
    started === nothing && return
    d = _read_pid_file(); d[id] = (Int(pid), started); _write_pid_file(d)
end
function _forget_agent_pid!(id::String)
    d = _read_pid_file(); haskey(d, id) || return; delete!(d, id); _write_pid_file(d)
end

"""
    reap_orphan_agents!()

On Kaimon (re)start, kill leftover owned-agent processes from a prior instance
(tracked in the pid file) so we never leak `claude` children across restarts.
"""
function reap_orphan_agents!()
    d = _read_pid_file()
    isempty(d) && return
    for (id, (pid, started)) in d
        Utils.same_process(pid, started) || continue
        _push_log!(:info, "Reaping orphan agent '$id' (pid=$pid)")
        Utils.terminate_process(pid)
        sleep(0.5)
        Utils.same_process(pid, started) && Utils.terminate_process(pid; force = true)
    end
    _write_pid_file(Dict{String,Int}())
end

"""Kill all owned agents. Called from Kaimon shutdown."""
function stop_all_agents!()
    ids = lock(AGENT_SESSIONS_LOCK) do
        collect(keys(AGENT_SESSIONS))
    end
    for id in ids
        try; agent_close(id); catch; end
    end
end
