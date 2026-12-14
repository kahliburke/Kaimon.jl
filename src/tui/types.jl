# ── TUI Types & Model ────────────────────────────────────────────────────────

struct ServerLogEntry
    timestamp::DateTime
    level::Symbol      # :debug, :info, :warn, :error
    message::String
end

struct ActivityEvent
    timestamp::DateTime
    kind::Symbol         # :tool_start, :tool_done, :stdout, :stderr
    tool_name::String    # tool name for tool events, "" for stream
    session_name::String # gate session name
    data::String         # output text for stream, time_str for tool_done
    success::Bool        # meaningful only for :tool_done
end

# ── Tool Call Results (inspectable) ──────────────────────────────────────
# Full tool call records with args + output for the Activity tab detail panel.

struct ToolCallResult
    timestamp::DateTime
    tool_name::String
    args_json::String      # JSON-encoded tool arguments
    result_text::String    # full result returned by tool handler
    duration_str::String   # "125ms" or "1.2s"
    success::Bool
    session_key::String    # 8-char short key for session routing ("" if none)
    eval_id::String        # eval ID for ex() calls ("" for other tools)
end
ToolCallResult(ts, tn, aj, rt, ds, s, sk) = ToolCallResult(ts, tn, aj, rt, ds, s, sk, "")

# ── In-Flight Tool Calls (live progress) ─────────────────────────────────────
# Tracks tool calls that are currently executing, displayed at the top of the
# Activity tab with a live elapsed timer.

mutable struct InFlightToolCall
    id::Int                  # unique monotonic ID for pairing start/done
    timestamp::Float64       # time() when started (for elapsed calculation)
    timestamp_dt::DateTime   # DateTime for display
    tool_name::String
    args_json::String
    session_key::String
    last_progress::String    # most recent progress message
    progress_lines::Vector{String}  # all progress lines for detail view
end

# ── Data types ────────────────────────────────────────────────────────────────

# Modal flow states
@enum ConfigFlow begin
    FLOW_IDLE
    # Auto-background threshold (#59)
    FLOW_PROMOTE_AFTER          # choose preset / Never / Custom
    FLOW_PROMOTE_AFTER_CUSTOM   # TextInput for custom seconds
    # Project onboarding (always project-scoped)
    FLOW_ONBOARD_PATH          # TextInput for project path
    FLOW_ONBOARD_CONFIRM       # Modal confirmation
    FLOW_ONBOARD_RESULT        # Success/failure feedback
    # MCP client / system config
    FLOW_CLIENT_SELECT         # Choose client
    FLOW_CLIENT_CONFIRM        # Modal confirmation
    FLOW_CLIENT_RESULT         # Success/failure feedback
    # Allowed projects (agent-spawnable sessions)
    FLOW_PROJECT_ADD_PATH      # TextInput for project path
    FLOW_PROJECT_ADD_CONFIRM   # Modal confirmation
    FLOW_PROJECT_ADD_RESULT    # Success/failure feedback
    FLOW_PROJECT_REMOVE_CONFIRM # Modal confirmation for removal
    FLOW_PROJECT_REMOVE_RESULT  # Success/failure feedback
    # Launch config editing
    FLOW_PROJECT_EDIT_LAUNCH    # Edit launch config for selected project

    FLOW_TCP_GATE_ADD           # TextInput for host:port
    FLOW_TCP_GATE_ADD_RESULT    # Success/failure feedback
    FLOW_QDRANT_PREFIX          # TextInput for qdrant prefix
    FLOW_QDRANT_PREFIX_RESULT   # Success/failure feedback
end

# Stress test state machine
@enum StressState STRESS_IDLE STRESS_RUNNING STRESS_COMPLETE STRESS_ERROR

# ── Per-session ECG state ─────────────────────────────────────────────────────

@kwdef mutable struct ECGState
    trace::Vector{Float64} = fill(0.5, 240)
    pending_blips::Int = 0
    inject_countdown::Int = 0
    last_ping::DateTime = DateTime(0)
end

# ── Tab indices ───────────────────────────────────────────────────────────────
const TAB_SERVER     = 1
const TAB_SESSIONS   = 2
const TAB_ACTIVITY   = 3
const TAB_SEARCH     = 4
const TAB_TESTS      = 5
const TAB_CONFIG     = 6
const TAB_DEBUG      = 7
const TAB_EXTENSIONS = 8
const TAB_AGENTS     = 9
const TAB_ADVANCED   = 10

# ── Model ─────────────────────────────────────────────────────────────────────

@kwdef mutable struct KaimonModel <: Model
    quit::Bool = false
    shutting_down::Bool = false
    quit_confirm::Bool = false
    quit_confirm_modal::Any = nothing  # Modal instance
    tick::Int = 0

    # Tabs: 1=Server, 2=Sessions, 3=Activity, 4=Config
    tab_bar::TabBar = TabBar(
        Vector{Span}[
            [Span("1", tstyle(:warning)), Span(" Server", tstyle(:text))],
            [Span("2", tstyle(:warning)), Span(" Sessions", tstyle(:text))],
            [Span("3", tstyle(:warning)), Span(" Activity", tstyle(:text))],
            [Span("4", tstyle(:warning)), Span(" Search", tstyle(:text))],
            [Span("5", tstyle(:warning)), Span(" Tests", tstyle(:text))],
            [Span("6", tstyle(:warning)), Span(" Config", tstyle(:text))],
            [Span("7", tstyle(:warning)), Span(" Debug", tstyle(:text))],
            [Span("8", tstyle(:warning)), Span(" Extensions", tstyle(:text))],
            [Span("9", tstyle(:warning)), Span(" Agents", tstyle(:text))],
            [Span("0", tstyle(:warning)), Span(" Advanced", tstyle(:text))],
        ];
        tab_style = TabBarStyle(decoration = BoxTabs(box=BOX_ROUNDED)),
    )
    _tab_theme_accent::Any = nothing  # tracks theme accent for tab color regeneration

    # REPL connections (managed by ConnectionManager)
    conn_mgr::Union{ConnectionManager,Nothing} = nothing
    selected_connection::Int = 1
    sessions_table::Union{DataTable,Nothing} = nothing  # DataTable for REPL sessions list
    _sessions_table_hash::UInt64 = UInt64(0)
    clients_table::Union{DataTable,Nothing} = nothing   # DataTable for MCP clients list
    _clients_table_hash::UInt64 = UInt64(0)
    sessions_detail_scroll::Int = 0     # vertical scroll offset for the detail pane
    sessions_detail_max_scroll::Int = 0 # updated each frame by view_sessions
    _sessions_detail_area::Rect = Rect() # cached for mouse hit-testing

    # CURVE key-management modal (Sessions tab) — opened with [k]
    curve_modal::Symbol = :none          # :none | :main | :add_client | :confirm
    curve_modal_section::Int = 1         # 1=Authorized clients, 2=Pinned servers
    curve_modal_sel::Int = 1             # selected row within the active section
    curve_client_input::Any = nothing    # TextInput for a pubkey to authorize
    curve_confirm_action::Symbol = :none # :revoke | :unpin | :repin — pending confirm
    curve_confirm_arg::String = ""       # the key/host:port the confirm acts on
    curve_confirm_key::String = ""       # new server key (for :repin after SSH verify)
    curve_authorized::Vector{String} = String[]                       # cached allow-list
    curve_pins::Vector{Tuple{String,String}} = Tuple{String,String}[] # cached pins
    curve_client_pub::String = ""        # this instance's client pubkey (cached)
    curve_server_pub::String = ""        # this instance's server pubkey (cached)
    curve_modal_msg::String = ""         # transient status line

    # Agents tab (tab 9): Kaimon-owned AI agent sessions monitor
    agentmon_selected::Int = 1            # selected agent in the list
    agentmon_scroll::Int = 0              # scroll offset in the events detail pane
    agentmon_layout::ResizableLayout = ResizableLayout(Horizontal, [Percent(40), Fill()])
    agentmon_history_open::Bool = false   # full-screen transcript overlay
    agentmon_history_id::String = ""
    agentmon_history_pane::Any = nothing  # MarkdownPane for the full transcript (owns scroll)
    agentmon_list::Any = nothing          # stored SelectableList (mouse hit-testing)
    agentmon_event_sel::Int = 0           # selected event row in the feed (0 = none)
    agentmon_feed_area::Rect = Rect()     # feed content rect (click → event index)
    agentmon_feed_off::Int = 0            # feed scroll offset at last render
    agentmon_popup::Any = nothing         # frozen event NamedTuple while popup open
    agentmon_popup_pane::Any = nothing    # MarkdownPane for the popup body (owns scroll)

    # Session terminal (PTY console for agent-spawned sessions)
    session_terminal_open::Bool = false
    session_terminal::Any = nothing        # Union{TerminalWidget, Nothing}
    session_terminal_key::String = ""      # session key of the displayed terminal

    # Session tab layouts (resizable)
    sessions_layout::ResizableLayout = ResizableLayout(Horizontal, [Percent(45), Fill()])
    sessions_left_layout::ResizableLayout = ResizableLayout(Vertical, [Fill(), Percent(40)])

    # Server tab layout (resizable)
    server_layout::ResizableLayout = ResizableLayout(Vertical, [Fixed(4), Fill()])

    # Config tab layouts (resizable)
    config_layout::ResizableLayout = ResizableLayout(Horizontal, [Percent(50), Fill()])
    config_left_layout::ResizableLayout = ResizableLayout(Vertical, [Fixed(7), Fill()])
    config_right_layout::ResizableLayout = ResizableLayout(Vertical, [Percent(45), Fill()])
    config_bottom_layout::ResizableLayout = ResizableLayout(Horizontal, [Percent(55), Fill()])
    _config_actions_area::Rect = Rect()  # cached for mouse click detection

    # Activity feed — unified timeline of tool calls + streaming output
    activity_feed::Vector{ActivityEvent} = ActivityEvent[]
    tool_call_history::Vector{Float64} = zeros(120)  # calls per frame, last 120 frames

    # Tool call results — inspectable from Activity tab
    tool_results::Vector{ToolCallResult} = ToolCallResult[]
    selected_result::Int = 0       # 0 = none, 1+ = index into tool_results (newest-first)
    result_scroll::Int = 0         # vertical scroll in detail panel
    activity_layout::ResizableLayout = ResizableLayout(Vertical, [Percent(35), Fill()])
    activity_filter::String = ""   # "" = all, or session_key to filter by
    activity_filter_open::Bool = false
    activity_filter_selected::Int = 0  # 0 = "All", 1+ = index into session list
    result_word_wrap::Bool = true   # word wrap in detail panel
    detail_paragraph::Union{Paragraph,Nothing} = nothing  # cached for scroll state
    _detail_for_result::Int = -1   # which selected_result the paragraph was built for
    _detail_result_resolved::Bool = false  # detail shows a promoted ex's finished result (not the placeholder)
    activity_table::Union{DataTable,Nothing} = nothing  # DataTable for tool call list
    _activity_table_hash::UInt64 = UInt64(0)
    _activity_detail_area::Rect = Rect()   # cached inner area of detail pane

    # In-flight tool calls — currently executing, shown at top of Activity list
    inflight_calls::Vector{InFlightToolCall} = InFlightToolCall[]
    selected_inflight::Int = 0     # 0 = none selected, 1+ = index into inflight_calls (newest-first)
    activity_follow::Bool = true   # follow mode: auto-select newest entry each frame

    # Server state
    server_port::Int = 2828
    server_running::Bool = false
    server_started::Bool = false   # true once we've attempted to start
    mcp_server::Any = nothing      # MCPServer reference
    server_log::Vector{ServerLogEntry} = ServerLogEntry[]

    # Status
    total_tool_calls::Int = 0
    start_time::Float64 = time()
    personality_icon::String = load_personality()

    # Backtrace capture
    backtrace_collecting::Bool = false
    backtrace_modal::Any = nothing          # Modal while collecting
    backtrace_viewer::Any = nothing         # ScrollPane showing result
    backtrace_result::Union{String,Nothing} = nothing  # raw trace text for saving
    backtrace_conn_name::String = ""

    # Config flow state machine
    config_flow::ConfigFlow = FLOW_IDLE
    path_input::Any = nothing              # TextInput widget, created on demand
    flow_selected::Int = 1                 # Selection index in flow lists
    flow_modal_selected::Symbol = :cancel  # For Modal confirm/cancel

    # Onboarding state
    onboard_path::String = ""

    # Client config state
    client_target::Symbol = :claude
    client_scope::Symbol = :user
    gate_mirror_repl::Bool = false
    gate_promote_after::Float64 = 30.0  # auto-background threshold, seconds (0 = never; #59)
    editor::String = "vscode"  # Configured editor for file:line links

    # Flow result
    flow_message::String = ""
    flow_success::Bool = false

    # Client detection (populated async on tab switch)
    client_statuses::Vector{Pair{String,Bool}} = Pair{String,Bool}[]

    # Async task queue (Tachikoma pattern)
    _task_queue::TaskQueue = TaskQueue()

    # Database & analytics
    db_initialized::Bool = false
    activity_mode::Symbol = :live    # :live (current view) or :analytics (DB summary)
    analytics_cache::Any = nothing   # cached query results (NamedTuple or nothing)
    analytics_last_refresh::Float64 = 0.0

    # Dynamic health gauge timestamps
    last_tool_success::Float64 = 0.0    # time() of last successful tool call
    last_tool_error::Float64 = 0.0      # time() of last failed tool call

    # ECG heartbeat trace — per-session keyed by session_id prefix
    ecg_states::Dict{String,ECGState} = Dict{String,ECGState}()

    # Session reaping (wall-clock based, fps-independent)
    _last_reap_time::Float64 = time()

    # Background reindex: project_path → timestamp of last files_changed notification
    _reindex_pending::Dict{String,Float64} = Dict{String,Float64}()
    _reindex_first_seen::Dict{String,Float64} = Dict{String,Float64}()

    # Auto-index: tracks sessions that have already been auto-indexed on connect
    _auto_indexed_sessions::Set{String} = Set{String}()


    # Server log scroll pane
    log_pane::Union{ScrollPane,Nothing} = nothing
    log_word_wrap::Bool = false
    _log_pane_synced::Int = 0   # server_log entries already in the pane; -1 = rebuild (front dropped)
    _log_pane_width::Int = 0    # last-known render width for word wrap rebuilds

    # Pane focus — which pane has keyboard focus on each tab
    # Tab 1: 1=status, 2=log | Tab 2: 1=gates, 2=agents, 3=detail
    # Tab 3: 1=list, 2=detail | Tab 4: 1=server, 2=actions, 3=clients
    # Tab 5: 1=form, 2=output | Tab 6: 1=runs list, 2=results
    # Tab 7: 1=form, 2=horde, 3=output | Tab 8: 1=list, 2=detail
    focused_pane::Dict{Int,Int} = Dict(
        TAB_SERVER => 2, TAB_SESSIONS => 1, TAB_ACTIVITY => 1,
        TAB_SEARCH => 1, TAB_TESTS => 1, TAB_CONFIG => 1,
        TAB_DEBUG => 2, TAB_EXTENSIONS => 1, TAB_ADVANCED => 1,
    )

    # ── Tests tab (tab 6) ──
    test_runs::Vector{TestRun} = TestRun[]
    selected_test_run::Int = 0             # 0 = none, 1+ = index into test_runs
    tests_layout::ResizableLayout = ResizableLayout(Vertical, [Percent(30), Fill()])
    tests_table::Union{DataTable,Nothing} = nothing
    _tests_table_hash::UInt64 = UInt64(0)
    test_view_mode::Symbol = :results      # :results or :output (raw)
    test_follow::Bool = true               # follow mode: auto-select newest run
    test_output_pane::Union{ScrollPane,Nothing} = nothing
    _test_output_synced::Int = 0           # raw_output lines pushed to scroll pane
    test_results_pane::Union{ScrollPane,Nothing} = nothing
    _test_tree_root::Union{TreeNode,Nothing} = nothing
    _test_tree_flat::Vector{Any} = Any[]   # Vector{TreeFlatRow} (avoid import dep)
    _test_tree_selected::Int = 1           # selected row in flat view
    _test_tree_synced::Int = 0             # raw_output length when tree was last built
    test_session_picker_open::Bool = false
    test_session_picker_items::Vector{@NamedTuple{label::String, project_path::String, profile::String}} =
        @NamedTuple{label::String, project_path::String, profile::String}[]
    test_session_picker_selected::Int = 1
    test_status_msg::String = ""           # shown in the empty-runs pane on error

    # ── Advanced tab (stress test, tab 9) ──
    stress_state::StressState = STRESS_IDLE
    stress_code::String = "sleep(3); 42"
    stress_tool::String = ""            # MCP tool name; empty = "ex" (eval path)
    stress_tool_args::String = "{}"     # JSON args for gate tool (used when stress_tool != "ex")
    stress_scenario_idx::Int = 0        # 0 = custom, 1..N = STRESS_SCENARIOS preset
    stress_agents::String = "5"
    stress_stagger::String = "0.0"
    stress_timeout::String = "30"
    stress_session_idx::Int = 1         # selected session index
    stress_field_idx::Int = 1           # which form field has focus (1-8, 8=Run)
    stress_editing::Bool = false        # true when a form field is in edit mode
    stress_code_area::Any = nothing     # TextArea widget, created on demand
    stress_modal::Symbol = :none        # :none, :scenario, :session, :tool
    stress_modal_sel::Int = 1           # highlighted item in list modals
    stress_modal_scroll::Int = 0        # scroll offset in list modals
    stress_modal_tool_field::Int = 1    # 1=name, 2=args (within tool modal)
    stress_tool_name_input::Any = nothing   # TextInput for tool modal name field
    stress_tool_args_input::Any = nothing   # TextInput for tool modal args field
    stress_output::Vector{String} = String[]
    stress_output_lock::ReentrantLock = ReentrantLock()
    stress_scroll_pane::Union{ScrollPane,Nothing} = nothing
    stress_horde_scroll::Int = 0        # vertical scroll offset for agent horde
    _stress_horde_area::Rect = Rect()   # cached for mouse scroll hit-testing
    stress_process::Any = nothing       # process handle for kill
    stress_result_file::String = ""     # path to written results
    advanced_layout::ResizableLayout = ResizableLayout(Vertical, [Fixed(16), Fill()])

    # ── Search tab (tab 7) ──
    search_layout::ResizableLayout =
        ResizableLayout(Vertical, [Fixed(7), Fixed(3), Fill()])
    search_qdrant_up::Bool = false
    search_embedder_up::Bool = false
    search_embedding_backend::Symbol = :ollama   # from the health check (render stays syscall-free)
    search_embedding_where::String = ""         # the backend's address or model directory, for display
    search_model_available::Bool = false
    # Managed-Qdrant display state, refreshed by the health check so the render
    # loop doesn't do per-frame syscalls (and demos/tests can set it directly).
    search_managed_qdrant_enabled::Bool = false   # policy is not :off
    search_managed_qdrant_installed::Bool = false # binary present in the service env
    search_managed_qdrant_running::Bool = false   # a Kaimon-managed instance is live
    search_managed_qdrant_starting::Bool = false  # this process is starting it
    search_collection_count::Int = 0
    search_health_last_check::Float64 = 0.0       # when the last health check was started
    # Re-checks health while the Search tab is shown, so a service that comes up or goes down
    # on its own (managed Qdrant starting in the background) is reflected without input.
    _search_health_timer::Union{CancelToken,Nothing} = nothing
    _search_health_running::Bool = false   # a health check task is in flight
    _search_health_again::Bool = false     # a check was requested while one was in flight
    search_collections::Vector{String} = String[]
    search_selected_collection::Int = 1
    search_query_input::Any = nothing       # TextInput, created lazily
    search_query_editing::Bool = false
    search_results::Vector{Dict} = Dict[]
    search_results_pane::Union{ScrollPane,Nothing} = nothing
    search_collection_picker_open::Bool = false  # popup collection selector
    search_collection_picker_offset::Int = 0     # first row shown in the picker (0-based)
    search_collection_delete_confirm::Bool = false  # confirm delete in picker
    search_chunk_type::String = "all"       # "all" / "definitions" / "windows"
    search_result_count::Int = 10
    search_embedding_model::String = DEFAULT_EMBEDDING_MODEL

    # ── Search config panel ──
    search_config_open::Bool = false
    search_config_selected::Int = 1                    # cursor in model list
    search_config_models::Vector{
        @NamedTuple{name::String, dims::Int, ctx::Int, installed::Bool}
    } = @NamedTuple{name::String, dims::Int, ctx::Int, installed::Bool}[]
    search_config_custom_input::Any = nothing            # TextInput for custom model name
    search_config_custom_editing::Bool = false          # true when editing custom model field
    search_config_remove_confirm::String = ""           # model awaiting a second [x] to remove
    search_config_col_info::Dict = Dict()              # cached collection_info result
    search_dimension_mismatch::Bool = false             # auto-detected dimension mismatch
    search_delete_confirm::Bool = false                 # delete confirmation state
    search_detail_open::Bool = false                    # collection detail overlay open
    search_detail_info::Dict = Dict()                   # cached collection_info for detail view
    search_detail_index_state::Dict = Dict()            # cached index state for detail view
    search_detail_project_path::String = ""             # resolved project path for detail view

    # ── Collection Manager modal ──
    search_manage_open::Bool = false
    search_manage_selected::Int = 1
    search_manage_table::Union{DataTable,Nothing} = nothing  # DataTable for entries list
    _search_manage_table_synced::Int = 0  # entries count when table was last built
    _search_manage_table_sel::Int = 0     # selected index when table was last built
    search_manage_entries::Vector{
        @NamedTuple{
            label::String,
            project_path::String,
            collection::String,
            session_id::String,
            status::Symbol,
        }
    } = @NamedTuple{
        label::String,
        project_path::String,
        collection::String,
        session_id::String,
        status::Symbol,
    }[]
    search_manage_col_info::Dict{String,Dict} = Dict{String,Dict}()       # collection → Qdrant info
    search_manage_stale::Dict{String,Int} = Dict{String,Int}()            # collection → stale file count
    search_manage_op_status::Dict{String,String} = Dict{String,String}()  # collection → "Indexing..." etc.
    search_manage_confirm::Symbol = :none  # :none, :delete, :reindex

    # Collection Manager: add external project flow
    search_manage_adding::Bool = false
    search_manage_add_phase::Int = 1     # 1=path input, 2=edit config before confirm
    search_manage_path_input::Any = nothing  # TextInput
    search_manage_configuring::Bool = false
    search_manage_config_field::Int = 1  # 1=dirs, 2=exts, 3=auto-detect, 4=save, 5=cancel
    search_manage_config_dirs::String = ""
    search_manage_config_exts::String = ""
    search_manage_config_exclude::String = ""
    search_manage_dirs_input::Any = nothing      # TextInput for dirs
    search_manage_exts_input::Any = nothing      # TextInput for extensions
    search_manage_exclude_input::Any = nothing   # TextInput for exclude dirs
    search_manage_config_path::String = ""   # project path being configured (add flow)
    search_manage_detected::@NamedTuple{
        type::String,
        dirs::Vector{String},
        extensions::Vector{String},
        git_aware::Bool,
    } = (type = "", dirs = String[], extensions = String[], git_aware = false)

    # ── Debug tab (tab 7) ──
    debug_state::Symbol = :idle           # :idle, :paused
    debug_session_key::String = ""        # which gate session is paused
    debug_file::String = ""
    debug_line::Int = 0
    debug_locals::Vector{@NamedTuple{name::String, type::String, value::String}} =
        @NamedTuple{name::String, type::String, value::String}[]
    debug_history::Vector{@NamedTuple{source::Symbol, code::String, result::String}} =
        @NamedTuple{source::Symbol, code::String, result::String}[]  # :agent or :user
    debug_locals_pane::Union{ScrollPane,Nothing} = nothing
    debug_console_pane::Union{ScrollPane,Nothing} = nothing
    debug_input::Any = nothing            # TextInput for infil> prompt
    debug_input_editing::Bool = false
    debug_user_interacted::Bool = false          # user typed in console this session
    debug_agent_continue_pending::Bool = false  # agent requested continue
    debug_console_wrap::Bool = true       # word wrap in console pane
    debug_cmd_history::Vector{String} = String[]   # command history for up/down
    debug_cmd_history_idx::Int = 0        # 0 = not browsing, 1 = most recent
    _debug_consent_modal::Any = nothing  # Modal instance for agent consent
    debug_layout::ResizableLayout = ResizableLayout(Vertical, [Percent(40), Fill()])
    _debug_locals_synced::Int = 0         # for incremental pane sync
    _debug_history_synced::Int = 0

    # ── Allowed projects (Config tab) ──
    project_entries::Vector{ProjectEntry} = ProjectEntry[]
    selected_project::Int = 1
    project_path_input::Any = nothing  # TextInput for adding projects

    # Launch config editing
    launch_config_inputs::Dict{Symbol,Any} = Dict{Symbol,Any}()  # TextInput widgets per LAUNCH_CONFIG_FIELDS (Bool for toggle rows)
    launch_config_selected::Int = 1  # which field is focused (1-4)

    # ── TCP Gates (Config tab) ──
    tcp_gate_entries::Vector{TCPGateEntry} = TCPGateEntry[]
    selected_tcp_gate::Int = 1
    tcp_gate_input::Any = nothing       # TextInput for host:port
    tcp_gate_name_input::Any = nothing  # TextInput for display name
    tcp_gate_token_input::Any = nothing # TextInput for auth token
    tcp_gate_stream_port_input::Any = nothing  # TextInput for PUB stream port
    qdrant_prefix_input::Any = nothing         # TextInput for qdrant prefix
    promote_after_input::Any = nothing         # TextInput for custom auto-background seconds
    _tcp_gate_field::Int = 1            # 1=host:port, 2=name, 3=token, 4=stream_port

    # ── Extensions tab (tab 8) ──
    ext_selected::Int = 1                 # selected extension in list
    ext_detail_scroll::Int = 0            # scroll offset in detail pane
    extensions_layout::ResizableLayout = ResizableLayout(Horizontal, [Percent(40), Fill()])

    # Extension flow (add/remove)
    ext_flow::Symbol = :idle              # :idle, :add_path, :add_confirm, :add_result, :remove_confirm, :remove_result
    ext_path_input::Any = nothing         # TextInput for path entry
    ext_flow_message::String = ""
    ext_flow_success::Bool = false

    # Extension detail view (Enter to expand)
    ext_detail_open::Bool = false
    ext_detail_pane::Union{ScrollPane,Nothing} = nothing

    # Extension two-pane detail (right side ScrollPane)
    ext_detail_side_pane::Union{ScrollPane,Nothing} = nothing
    _ext_detail_side_synced::UInt64 = UInt64(0)  # hash for rebuild detection

    # Extension TUI panel (overlay from tui_file)
    ext_panel::Any = nothing  # Union{ActiveExtPanel, Nothing}

    # ── Code staleness (Revise reload) ──
    _code_stale::Bool = false
    _code_last_check::Float64 = 0.0
    _code_last_revise::Float64 = time()  # treat startup as "fresh"
    _revise_polling::Bool = false         # true when Revise auto-poll is active
    _revise_mod::Any = nothing            # Revise module ref for pre_render! hook
    _restart_requested::Bool = false      # unused, kept for struct stability
    _render_mode::Bool = false            # true during asset generation — disables all side effects
end

# Number of focusable panes per tab
# Tab order: 1=Server 2=Sessions 3=Activity 4=Search 5=Tests 6=Config 7=Debug 8=Extensions 9=Advanced
const _PANE_COUNTS = Dict(
    TAB_SERVER => 2, TAB_SESSIONS => 3, TAB_ACTIVITY => 2,
    TAB_SEARCH => 3, TAB_TESTS => 2, TAB_CONFIG => 5,
    TAB_DEBUG => 2, TAB_EXTENSIONS => 2, TAB_AGENTS => 2, TAB_ADVANCED => 3,
)

"""Return the border style for a pane — highlighted if focused."""
function _pane_border(m::KaimonModel, tab::Int, pane::Int)
    focused = get(m.focused_pane, tab, 1) == pane
    focused ? tstyle(:accent) : tstyle(:border)
end

"""Return the title style for a pane — highlighted if focused."""
function _pane_title(m::KaimonModel, tab::Int, pane::Int)
    focused = get(m.focused_pane, tab, 1) == pane
    focused ? tstyle(:accent, bold = true) : tstyle(:text_dim)
end
