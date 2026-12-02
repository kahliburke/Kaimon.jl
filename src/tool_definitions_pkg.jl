# ─────────────────────────────────────────────────────────────────────────────
# Kaimon MCP tools · packages, tests, extensions, stress test  (split from tool_definitions.jl)
# ─────────────────────────────────────────────────────────────────────────────

# Package management tools
pkg_add_tool = @mcp_tool(
    :pkg_add,
    "Add Julia packages to the current environment (modifies Project.toml).",
    Dict(
        "type" => "object",
        "properties" => Dict(
            "packages" => Dict(
                "type" => "array",
                "description" => "Array of package names to add",
                "items" => Dict("type" => "string"),
            ),
            "session" => Dict(
                "type" => "string",
                "description" => "Session key (8-char ID from ping or start_session). Defaults to the session you're bound to (marked in ping), else the only connected session.",
            ),
        ),
        "required" => ["packages"],
    ),
    args ->
        pkg_operation_tool("add", "Added", args; session = get(args, "session", ""))
)

pkg_rm_tool = @mcp_tool(
    :pkg_rm,
    "Remove Julia packages from the current environment.",
    Dict(
        "type" => "object",
        "properties" => Dict(
            "packages" => Dict(
                "type" => "array",
                "description" => "Array of package names to remove",
                "items" => Dict("type" => "string"),
            ),
            "session" => Dict(
                "type" => "string",
                "description" => "Session key (8-char ID from ping or start_session). Defaults to the session you're bound to (marked in ping), else the only connected session.",
            ),
        ),
        "required" => ["packages"],
    ),
    args ->
        pkg_operation_tool("rm", "Removed", args; session = get(args, "session", ""))
)

"""
    _project_has_retest(project_path::String) -> Bool

Check whether a project has ReTest as a dependency by reading its TOML files.
Checks both `test/Project.toml` (test-specific deps) and `Project.toml` (extras).
"""
function _project_has_retest(project_path::String)::Bool
    for toml_path in [
        joinpath(project_path, "test", "Project.toml"),
        joinpath(project_path, "Project.toml"),
    ]
        isfile(toml_path) || continue
        try
            toml = TOML.parsefile(toml_path)
            for key in ("deps", "extras")
                haskey(get(toml, key, Dict()), "ReTest") && return true
            end
        catch
        end
    end
    return false
end

"""
    _pattern_likely_honored(project_path::String) -> Bool

Best-effort check for whether a `pattern=` will actually filter this project's tests.
Kaimon forwards the pattern through `ARGS`, so only a `runtests.jl` that reads `ARGS`
can honor it — the ReTest `retest(ARGS...)` convention, or any script that consults
`ARGS`. Plain `Test.jl`, `SafeTestsets`, and `TestItemRunner` ignore `ARGS` (so a
`retest()` with no args, or a bare `@testset` suite, runs everything regardless of the
pattern). We key off the actual mechanism (a literal `ARGS` reference) rather than a
ReTest *dependency*, since a project can depend on ReTest yet not forward the pattern.
"""
function _pattern_likely_honored(project_path::String)::Bool
    runtests = joinpath(project_path, "test", "runtests.jl")
    isfile(runtests) || return false
    try
        return occursin(r"\bARGS\b", read(runtests, String))
    catch
        return false
    end
end

run_tests_tool = @mcp_tool(
    :run_tests,
    """Run tests and optionally generate coverage reports.

Spawns a subprocess with correct test environment. Streams results in real-time.

Pattern filtering is forwarded via ARGS, so it only applies to suites whose
runtests.jl reads ARGS — the ReTest `retest(ARGS...)` convention. Plain Test.jl,
SafeTestsets, and TestItemRunner ignore it (the whole suite runs); when a pattern
can't be applied you get an explicit warning rather than a silently-unfiltered run.

`profile` selects a `[test.profiles.<name>]` table from the project's kaimon.toml: the
environment variables, threads, Julia flags and runtests.jl ARGS for that kind of run
(a GPU backend, a test group). Without it the run uses the `[test]` defaults. Profiles
are defined by the project, never passed per call.

Provide either `project_path` (absolute path to the project) or `session`
(gate session key) to identify the project. If neither is given and only
one session is connected, that session's project is used. A `project_path`
with no connected session must be in the allowed projects list, as for
start_session; the user is asked otherwise.""",
    Dict(
        "type" => "object",
        "properties" => Dict(
            "pattern" => Dict(
                "type" => "string",
                "description" => "Optional test regex to filter tests (ReTest pattern syntax, e.g., 'security' or 'generate'). Only honored by suites whose runtests.jl forwards ARGS (ReTest's retest(ARGS...)); ignored with a warning by plain Test.jl/SafeTestsets/TestItemRunner. Leave empty to run all tests.",
            ),
            "profile" => Dict(
                "type" => "string",
                "description" => "Name of a test profile from the project's kaimon.toml ([test.profiles.<name>]). An unknown name lists the profiles the project defines.",
            ),
            "coverage" => Dict(
                "type" => "boolean",
                "description" => "Enable coverage collection and reporting (default: false)",
                "default" => false,
            ),
            "verbose" => Dict(
                "type" => "integer",
                "description" => "Enable verbose test output (default: false)",
                "default" => 1,
            ),
            "project_path" => Dict(
                "type" => "string",
                "description" => "Absolute path to the project directory (must contain Project.toml and test/runtests.jl). Use this instead of session if no gate session is running for the project.",
            ),
            "session" => Dict(
                "type" => "string",
                "description" => "Session key (8-char ID). Used to resolve project path from a connected gate session.",
            ),
        ),
        "required" => [],
    ),
    function (args)
        pattern = get(args, "pattern", "")
        profile_name = string(get(args, "profile", ""))
        coverage_enabled = get(args, "coverage", false)
        verbose_arg = get(args, "verbose", 1)
        verbose = verbose_arg isa Int ? verbose_arg : parse(Int, verbose_arg)
        session = get(args, "session", "")
        explicit_path = get(args, "project_path", "")
        on_progress = get(args, "_on_progress", nothing)

        # Normalize pattern
        if pattern == ".*"
            pattern = ""
        end

        # Resolve project path: explicit path > session > single connected session
        project_path = if !isempty(explicit_path)
            isdir(explicit_path) || return "Error: project_path not found: $explicit_path"
            explicit_path
        else
            if !GATE_MODE[]
                return "Error: Provide project_path or start a gate session."
            end
            conn, err = _resolve_gate_conn(session)
            err !== nothing && return err
            conn.project_path
        end
        runtests_path = joinpath(project_path, "test", "runtests.jl")
        if !isfile(runtests_path)
            # Try parent directory (common when project_path is test/ subdir)
            parent = dirname(project_path)
            parent_runtests = joinpath(parent, "test", "runtests.jl")
            if isfile(parent_runtests)
                project_path = parent
                runtests_path = parent_runtests
            else
                return "Error: No test/runtests.jl found in $project_path. Create a test file first."
            end
        end

        # Running a suite runs the project's code, so a path named by the agent needs the same
        # consent as spawning a session there. A project the user already has a session for
        # needs none.
        if !isempty(explicit_path) && !_has_connected_session(project_path)
            refusal = _project_consent_refusal(project_path; doing = "run the tests of",
                                               tool = "run_tests", not_done = "🧪 Tests not started")
            refusal === nothing || return refusal
        end

        profile = resolve_test_profile(project_path, profile_name)
        profile isa String && return "🧪 Tests not started — $profile"

        # The project may request a Julia that isn't installed. Offer to install it before
        # running, so the suite isn't resolved and tested on a Julia the project doesn't
        # support.
        pending_install = _maybe_offer_julia_install(project_path)
        pending_install === nothing || return "🧪 Tests not started — $pending_install"

        # Honesty check: a pattern only filters if runtests.jl forwards ARGS (ReTest's
        # retest(ARGS...) convention). Otherwise it's silently ignored and the whole
        # suite runs — warn rather than imply the run was filtered.
        pattern_ignored = !isempty(pattern) && !_pattern_likely_honored(project_path)

        cov_on = coverage_enabled === true

        # Runs on one project are serialised by default. Overlapping runs are rarely
        # independent — a subset and the full suite share fixtures, temp dirs, ports and
        # whatever global state the suite touches, so concurrency can fail outright or
        # pass misleadingly. Identical re-invocations get the running handle back;
        # different ones are told to wait, because silently returning a run of something
        # else would be worse than saying no.
        existing = find_running_test_run(project_path, pattern, cov_on, profile.name)
        if existing !== nothing
            elapsed = (now() - existing.started_at).value / 1000.0
            return "🧪 Already running as run $(existing.id) ($(format_duration(elapsed))) " *
                   "— check_tests(run_id=$(existing.id)) to collect."
        end
        in_flight = project_test_runs(project_path)
        if length(in_flight) >= test_concurrency()
            other = first(in_flight)
            scope = _run_scope(other.pattern, other.profile)
            elapsed = (now() - other.started_at).value / 1000.0
            return "🧪 Not started — run $(other.id) already in flight for this project " *
                   "($scope, $(format_duration(elapsed))); runs are serialised. " *
                   "check_tests(run_id=$(other.id)) to wait or cancel, or raise " *
                   "KAIMON_TEST_CONCURRENCY."
        end

        # Predict from history for THIS exact invocation. A known-slow run is backgrounded
        # before it starts; an unknown one runs in the foreground and is promoted on the
        # clock, which records a duration so the next one is predictable.
        estimate = estimate_test_duration(project_path, pattern, cov_on, profile.name)
        threshold = test_promote_after()
        background_upfront = estimate !== nothing && estimate > threshold

        on_progress !== nothing &&
            on_progress("Spawning test subprocess for $(basename(project_path))...")

        run = spawn_test_run(project_path; pattern = pattern, verbose = verbose,
                             coverage = cov_on, profile = profile)

        # Push to TUI buffer so the Tests tab picks it up
        _push_test_update!(:update, run)

        if background_upfront
            notify_when_test_run_done!(run, _current_mcp_caller())
            return _backgrounded_message(run, estimate, pattern_ignored, pattern;
                                         upfront = true, caller = _current_mcp_caller())
        end

        # Foreground: stream progress while we wait, and hand back a handle rather than
        # cancelling if the suite outlasts the threshold.
        promote_at = time() + threshold
        while run.status == RUN_RUNNING
            sleep(0.5)
            if on_progress !== nothing
                # total_pass/total_fail are only set when the top-level testset
                # finishes; during the run, accumulate from individual results.
                p = run.total_pass > 0 ? run.total_pass : sum((r.pass_count for r in run.results), init=0)
                f = run.total_fail > 0 ? run.total_fail : sum((r.fail_count for r in run.results), init=0)
                n_sets = length(run.results)
                on_progress(
                    "$p passed, $f failed ($n_sets testsets done)",
                )
            end
            if time() > promote_at
                notify_when_test_run_done!(run, _current_mcp_caller())
                return _backgrounded_message(run, estimate, pattern_ignored, pattern;
                                             upfront = false, caller = _current_mcp_caller())
            end
        end

        return _finish_and_format(run, project_path, pattern, pattern_ignored, cov_on)
    end
)

"""How a run is described to an agent: the pattern (or "full suite") and its profile."""
_run_scope(pattern::AbstractString, profile::AbstractString) =
    (isempty(pattern) ? "full suite" : "\"$pattern\"") *
    (isempty(profile) ? "" : ", profile $profile")

"""Whether a gate session for `project_path` is connected."""
function _has_connected_session(project_path::AbstractString)
    mgr = GATE_CONN_MGR[]
    mgr === nothing && return false
    target = normalize_path(String(project_path))
    return any(c -> !isempty(c.project_path) && normalize_path(c.project_path) == target,
               connected_sessions(mgr))
end

"""Wait out the reader/process, then render the completed run exactly as `run_tests`
always has. Shared with `check_tests` so a finished run reads identically either way."""
function _finish_and_format(
    run::TestRun,
    project_path::String,
    pattern::String,
    pattern_ignored::Bool,
    cov_on::Bool,
)
    # The runner marks status on TEST_RUNNER:DONE before the reader task
    # necessarily finishes parsing the final summary block.
    #
    # Both waits are bounded. A suite that leaks a daemon — a server left listening, say —
    # hands the child's stdout to a grandchild that outlives it, so the pipe never reaches
    # EOF: the reader never finishes and the process never looks done. Status and results
    # are already parsed from the runner's own DONE line, so a collect call formats what it
    # has rather than blocking forever on output nobody is going to send.
    reader_deadline = time() + 5.0
    while !run.reader_done && time() < reader_deadline
        sleep(0.05)
    end
    if run.process !== nothing
        exit_deadline = time() + 5.0
        while !process_exited(run.process) && time() < exit_deadline
            sleep(0.05)
        end
    end
    _parse_raw_summary!(run)

    warning = pattern_ignored ?
        "⚠️  pattern \"$pattern\" was NOT applied — the whole suite ran. Only a " *
        "runtests.jl that reads ARGS (ReTest's `retest(ARGS...)`) filters by " *
        "pattern; Test.jl / SafeTestsets / TestItemRunner ignore it.\n\n" : ""
    coverage = ""
    if cov_on
        cov = try
            _collect_coverage(project_path)
        catch e
            "Coverage: collection failed ($(first(sprint(showerror, e), 120)))."
        end
        coverage = "\n" * cov * "\n"
    end
    return warning * format_test_summary(run) * coverage
end

"""The reply handing an agent a still-running suite: why it backgrounded, how long it's
expected to take, and how to collect the result."""
function _backgrounded_message(
    run::TestRun,
    estimate::Union{Float64,Nothing},
    pattern_ignored::Bool,
    pattern::String;
    upfront::Bool,
    caller::AbstractString = "",
)
    scope = _run_scope(pattern, run.profile)
    when = upfront ? "" : " after $(format_duration(test_promote_after()))"
    eta = estimate === nothing ? "no estimate yet" : "~$(format_duration(estimate))"
    warning = pattern_ignored ? "\n⚠️  pattern \"$pattern\" NOT applied — whole suite running." : ""
    hint = job_notice_hint(caller)
    return "🧪 Backgrounded as run $(run.id)$when — $scope, $eta. " *
           "check_tests(run_id=$(run.id)) to collect." * (isempty(hint) ? "" : " " * hint) * warning
end

check_tests_tool = @mcp_tool(
    :check_tests,
    """Check or cancel a backgrounded test run (the run id comes from run_tests).

While running: a one-line progress summary. Once finished: exactly what run_tests would
have returned, failures included. No arguments lists runs still in flight.""",
    Dict(
        "type" => "object",
        "properties" => Dict(
            "run_id" => Dict(
                "type" => "integer",
                "description" => "The run id reported by run_tests. Omit to list running tests.",
            ),
            "action" => Dict(
                "type" => "string",
                "description" => "'status' (default) or 'cancel' to kill the test subprocess.",
                "enum" => ["status", "cancel"],
            ),
        ),
        "required" => [],
    ),
    function (args)
        run_id = get(args, "run_id", nothing)
        action = String(get(args, "action", "status"))

        if run_id === nothing
            running = running_test_runs()
            isempty(running) && return "No test runs in flight."
            lines = ["Running test suites:"]
            for r in running
                elapsed = (now() - r.started_at).value / 1000.0
                est = estimate_test_duration(r.project_path, r.pattern, r.coverage, r.profile)
                eta = est === nothing ? "" : " of ~$(format_duration(est))"
                scope = _run_scope(r.pattern, r.profile)
                push!(lines,
                    "  id=$(r.id)  $(basename(r.project_path))  $scope  " *
                    "$(format_duration(elapsed))$eta elapsed")
            end
            return join(lines, "\n")
        end

        run = get_live_test_run(Int(run_id))
        run === nothing && return "No test run with id $run_id. It may have been evicted " *
                                  "after completing; check_tests() lists runs in flight."

        if action == "cancel"
            run.status == RUN_RUNNING || return "Run $run_id already finished " *
                                                "($(test_status_label(run.status)))."
            pid = run.pid
            cancel_test_run!(run) && return "Cancelled test run $run_id."
            # Say so plainly. A surviving subprocess still holds the sockets, ports and temp
            # paths the next run wants, and the failures that causes look nothing like their
            # cause, so it must not be reported as a clean cancel.
            return "Test run $run_id is marked cancelled, but its subprocess (PID $pid) did " *
                   "not exit even after SIGKILL. It may still hold sockets and temporary " *
                   "paths a new run needs. Ask the user to check PID $pid before starting " *
                   "another run for this project."
        end

        if run.status == RUN_RUNNING
            elapsed = (now() - run.started_at).value / 1000.0
            est = estimate_test_duration(run.project_path, run.pattern, run.coverage, run.profile)
            p = run.total_pass > 0 ? run.total_pass :
                sum((r.pass_count for r in run.results), init = 0)
            f = run.total_fail > 0 ? run.total_fail :
                sum((r.fail_count for r in run.results), init = 0)
            eta = if est === nothing
                "no estimate yet"
            elseif elapsed > est
                "over the ~$(format_duration(est)) estimate"
            else
                "~$(format_duration(est - elapsed)) remaining of ~$(format_duration(est))"
            end
            notified = lock(() -> get(_TEST_RUN_CALLERS, run.id, ""), _TEST_RUN_CALLERS_LOCK)
            told = !isempty(notified) && notified == _current_mcp_caller() && job_notices_enabled(notified)
            return "Run $run_id still going — $(format_duration(elapsed)) elapsed, $eta. " *
                   "$(length(run.results)) testsets done, $p passed, $f failed." *
                   (told ? " You'll get a kaimon-jobs notice when it finishes; no need to poll." : "")
        end

        # Finished: same output run_tests produces, so the agent handles one shape.
        pattern_ignored = !isempty(run.pattern) && !_pattern_likely_honored(run.project_path)
        return _finish_and_format(run, run.project_path, run.pattern, pattern_ignored,
                                  run.coverage)
    end
)

extension_info_tool = @mcp_tool(
    :extension_info,
    """Get information about loaded Kaimon extensions and their tools.

No arguments: list all extensions with status and tool names.
With name: detailed view of one extension including per-tool documentation and parameter schemas.""",
    Dict(
        "type" => "object",
        "properties" => Dict(
            "name" => Dict(
                "type" => "string",
                "description" => "Extension namespace to get details for. Omit to list all extensions.",
            ),
        ),
        "required" => [],
    ),
    args -> begin
        extensions = get_managed_extensions()
        conn_mgr = GATE_CONN_MGR[]
        name = get(args, "name", nothing)

        if name === nothing
            # List all extensions
            if isempty(extensions)
                return "No extensions configured."
            end

            lines = String[]
            for ext in extensions
                ns = ext.config.manifest.namespace
                desc = ext.config.manifest.description
                status_icon = ext.status == :running ? "●" :
                              ext.status == :crashed ? "●" :
                              "○"

                # Get tool names if connected
                tool_names = String[]
                if conn_mgr !== nothing
                    conn = _find_ext_connection(ext, conn_mgr)
                    if conn !== nothing && !isempty(conn.session_tools)
                        for tool in conn.session_tools
                            push!(tool_names, get(tool, "name", "?"))
                        end
                    end
                end

                line = "$status_icon $ns ($(ext.status))"
                !isempty(desc) && (line *= " — $desc")
                push!(lines, line)
                if !isempty(tool_names)
                    push!(lines, "  Tools: $(join(tool_names, ", "))")
                end
            end
            return join(lines, "\n")
        else
            # Detail view for a specific extension
            idx = findfirst(e -> e.config.manifest.namespace == name, extensions)
            if idx === nothing
                available = join([e.config.manifest.namespace for e in extensions], ", ")
                return "Error: No extension '$(name)' found. Available: $available"
            end

            ext = extensions[idx]
            manifest = ext.config.manifest
            entry = ext.config.entry

            # Status info
            status_icon = ext.status == :running ? "●" :
                          ext.status == :crashed ? "●" :
                          "○"
            pid_str = if ext.process !== nothing && Base.process_running(ext.process)
                string(getpid(ext.process))
            else
                "—"
            end
            uptime_str = ext.status == :running ? format_uptime(time() - ext.started_at) : "—"

            lines = String[]
            push!(lines, "$(manifest.namespace) — $(manifest.module_name)")
            push!(lines, "Status: $status_icon $(ext.status) (PID $pid_str, uptime $uptime_str)")
            !isempty(manifest.description) && push!(lines, "Description: $(manifest.description)")
            push!(lines, "Project: $(entry.project_path)")

            # Tool documentation
            conn = conn_mgr !== nothing ? _find_ext_connection(ext, conn_mgr) : nothing
            if conn !== nothing && !isempty(conn.session_tools)
                tools = conn.session_tools
                push!(lines, "")
                push!(lines, "Tools ($(length(tools))):")

                for tool in tools
                    tname = get(tool, "name", "unknown")
                    tdesc = get(tool, "description", "")
                    targs = get(tool, "arguments", Dict{String,Any}[])

                    # Build signature
                    param_names = String[]
                    for arg in targs
                        push!(param_names, get(arg, "name", "?"))
                    end
                    sig = isempty(param_names) ? "" : "($(join(param_names, ", ")))"

                    push!(lines, "")
                    push!(lines, "  $(manifest.namespace).$tname$sig")

                    # Description (first paragraph only for readability)
                    if !isempty(tdesc)
                        first_para = first(split(tdesc, "\n\n"))
                        push!(lines, "    $first_para")
                    end

                    # Parameters
                    if !isempty(targs)
                        push!(lines, "    Parameters:")
                        for arg in targs
                            arg_name = get(arg, "name", "?")
                            type_meta = get(arg, "type_meta", nothing)
                            arg_type = if type_meta isa Dict
                                get(type_meta, "julia_type", "Any")
                            elseif type_meta isa String
                                type_meta
                            else
                                "Any"
                            end
                            required = get(arg, "required", false)
                            req = required ? " (required)" : ""
                            push!(lines, "      $arg_name: $arg_type$req")
                        end
                    end

                    # Declared silence budget, when the tool set one. Shown because the first
                    # question after a tool times out is "how long was it actually given?" —
                    # otherwise that number lives only in the extension's source.
                    tms = _declared_timeout_ms(tool)
                    tms === nothing ||
                        push!(lines, "    Timeout: $(round(tms / 1000, digits = 1))s of silence " *
                                     "(declared; refreshed by each progress update)")
                end
            elseif conn !== nothing
                push!(lines, "\nTools: (none registered)")
            else
                push!(lines, "\nTools: waiting for gate connection...")
            end

            return join(lines, "\n")
        end
    end
)

manage_extension_tool = @mcp_tool(
    :manage_extension,
    """Manage a configured Kaimon extension's lifecycle — the same controls as the TUI Extensions tab.

Actions (target an extension by its namespace; use extension_info to list them):
- start / stop / restart — control the running process
- enable / disable — whether the extension may run (disable also stops it if running; persisted to extensions.json)
- enable_auto_start / disable_auto_start — whether it auto-starts with Kaimon (persisted)

Returns the extension's resulting {status, enabled, auto_start}.""",
    Dict(
        "type" => "object",
        "properties" => Dict(
            "name" => Dict("type" => "string", "description" => "Extension namespace (see extension_info)."),
            "action" => Dict(
                "type" => "string",
                "enum" => ["start", "stop", "restart", "enable", "disable",
                           "enable_auto_start", "disable_auto_start"],
                "description" => "Lifecycle action to apply.",
            ),
        ),
        "required" => ["name", "action"],
    ),
    args -> begin
        try
            name = String(get(args, "name", ""))
            action = String(get(args, "action", ""))
            exts = get_managed_extensions()
            idx = findfirst(e -> e.config.manifest.namespace == name, exts)
            if idx === nothing
                available = join([e.config.manifest.namespace for e in exts], ", ")
                return "Error: No extension '$name' found. Available: $available"
            end
            ext = exts[idx]
            if action == "start"
                ext.status == :stopped ||
                    return "Extension '$name' is already $(ext.status) (start only applies when stopped)."
                spawn_extension!(ext)
            elseif action == "stop"
                stop_extension!(ext)
            elseif action == "restart"
                restart_extension!(ext)
            elseif action == "enable"
                set_extension_config!(ext; enabled = true)
            elseif action == "disable"
                set_extension_config!(ext; enabled = false)
            elseif action == "enable_auto_start"
                set_extension_config!(ext; auto_start = true)
            elseif action == "disable_auto_start"
                set_extension_config!(ext; auto_start = false)
            else
                return "Error: unknown action '$action'. Use start|stop|restart|enable|disable|enable_auto_start|disable_auto_start."
            end
            JSON.json(Dict(
                "extension" => name,
                "action" => action,
                "status" => string(ext.status),
                "enabled" => ext.config.entry.enabled,
                "auto_start" => ext.config.entry.auto_start,
            ))
        catch e
            "Error managing extension: $(sprint(showerror, e))"
        end
    end
)

stress_test_tool = @mcp_tool(
    :stress_test,
    """Run a stress test by spawning concurrent simulated MCP agents.

Launches N agents that each execute the given Julia code via `ex`, or call an arbitrary
MCP gate tool. Returns per-agent results, timing stats, and success/failure counts.

Use the `scenario` parameter to select a pre-defined test pattern, or specify `tool`
and `tool_args` directly for a custom gate tool call.

# Examples

```julia
{"num_agents": 3, "code": "sleep(1); 42"}
{"num_agents": 10, "code": "sum(1:1000)", "stagger": 0.1}
{"num_agents": 5, "tool": "gatetooltest_jl.run_timed_op", "tool_args": {"steps": 5, "delay_ms": 200}}
{"num_agents": 5, "scenario": "timed_op (5 steps)", "session": "9b2d4532"}
```
""",
    Dict(
        "type" => "object",
        "properties" => Dict(
            "code" => Dict(
                "type" => "string",
                "description" => "Julia code each agent executes via ex (default: \"sleep(1); 42\"). Ignored when `tool` is set.",
            ),
            "tool" => Dict(
                "type" => "string",
                "description" => "MCP tool name to call instead of ex (e.g. \"gatetooltest_jl.run_timed_op\"). Omit to use eval path.",
            ),
            "tool_args" => Dict(
                "type" => "object",
                "description" => "Arguments passed to the gate tool. Used when `tool` is set.",
            ),
            "scenario" => Dict(
                "type" => "string",
                "description" => "Pre-defined scenario name. Sets `tool` and `tool_args` automatically. Run with no args to list available scenarios.",
            ),
            "num_agents" => Dict(
                "type" => "integer",
                "description" => "Number of concurrent agents to spawn, 1-100 (default: 5)",
            ),
            "stagger" => Dict(
                "type" => "number",
                "description" => "Delay in seconds between agent launches (default: 0.0)",
            ),
            "timeout" => Dict(
                "type" => "integer",
                "description" => "Per-agent timeout in seconds (default: 30)",
            ),
            "session" => Dict(
                "type" => "string",
                "description" => "Target session key for eval path (auto-detects if one session connected). Gate tools route via namespace, not session key.",
            ),
        ),
        "required" => [],
    ),
    function (args)
        code = get(args, "code", "sleep(1); 42")
        tool_name = get(args, "tool", "")
        tool_args_val = get(args, "tool_args", nothing)
        tool_args_json = tool_args_val !== nothing ? JSON.json(tool_args_val) : "{}"
        scenario = get(args, "scenario", "")

        num_agents = get(args, "num_agents", 5)
        num_agents isa AbstractString && (num_agents = parse(Int, num_agents))
        stagger = get(args, "stagger", 0.0)
        stagger isa AbstractString && (stagger = parse(Float64, stagger))
        timeout = get(args, "timeout", 30)
        timeout isa AbstractString && (timeout = parse(Int, timeout))
        session = get(args, "session", "")

        on_progress = get(args, "_on_progress", nothing)

        # Resolve scenario preset
        if !isempty(scenario)
            idx = findfirst(s -> s.name == scenario, STRESS_SCENARIOS)
            if idx === nothing
                names = join([s.name for s in STRESS_SCENARIOS], "\n  ")
                return "ERROR: Unknown scenario '$(scenario)'. Available:\n  $names"
            end
            sc = STRESS_SCENARIOS[idx]
            tool_name = sc.tool
            tool_args_json = sc.args_json
            isempty(sc.code) || (code = sc.code)
        end

        # Default tool
        isempty(tool_name) && (tool_name = "ex")

        # Validate
        num_agents = clamp(num_agents, 1, 100)
        stagger = max(0.0, stagger)
        timeout = clamp(timeout, 1, 600)

        # Resolve session (used for ex eval path and for SUMMARY label)
        mgr = GATE_CONN_MGR[]
        if mgr === nothing
            return "ERROR: No ConnectionManager available. Is the TUI running with gate mode enabled?"
        end

        resolved_conn = nothing
        sess_key = if isempty(session)
            conns = connected_sessions(mgr)
            if length(conns) == 0
                return "ERROR: No REPL sessions connected. Start a gate in your Julia REPL:\n  using KaimonGate; KaimonGate.serve()"
            elseif length(conns) == 1
                resolved_conn = conns[1]
                short_key(conns[1])
            else
                # For gate tools (non-ex), session is not required — just use first
                if tool_name != "ex"
                    resolved_conn = conns[1]
                    short_key(conns[1])
                else
                    available = join(["$(short_key(c)) ($(c.name))" for c in conns], ", ")
                    return "ERROR: Multiple sessions connected. Specify `session` parameter. Available: $available"
                end
            end
        else
            conn = get_connection_by_key(mgr, session)
            if conn === nothing
                conns = connected_sessions(mgr)
                available = join(["$(short_key(c)) ($(c.name))" for c in conns], ", ")
                return "ERROR: No session matched '$(session)'. Available: $available. " *
                       "If the project you need isn't listed, start it with start_session(project_path=…)."
            end
            resolved_conn = conn
            short_key(conn)
        end

        # Auto-prepend namespace for scenario/short tool names that lack a '.' prefix
        if tool_name != "ex" && !occursin('.', tool_name) && resolved_conn !== nothing
            ns = resolved_conn.namespace
            isempty(ns) || (tool_name = "$(ns).$(tool_name)")
        end

        port = GATE_PORT[]

        if on_progress !== nothing
            if tool_name == "ex"
                on_progress("Launching stress test: $num_agents agents, code=$(repr(code))")
            else
                on_progress("Launching stress test: $num_agents agents, tool=$tool_name")
            end
        end

        # Write script and spawn subprocess
        script_path = _write_stress_script()
        project_dir = pkgdir(@__MODULE__)
        cmd = `$(Base.julia_cmd()) --startup-file=no --project=$project_dir $script_path $port $sess_key $code $num_agents $stagger $timeout $tool_name $tool_args_json`

        output_lines = String[]
        t_start = time()

        try
            process = open(cmd, "r")
            while !eof(process)
                line = readline(process; keep = false)
                isempty(line) && continue
                push!(output_lines, line)
                on_progress !== nothing && on_progress(line)
            end
            try
                wait(process)
            catch
            end
        catch e
            push!(output_lines, "ERROR agent=0 elapsed=0.0 message=$(sprint(showerror, e))")
        end

        total_wall_time = time() - t_start

        # Write results file
        result_file = _write_stress_results_to_file(
            output_lines,
            tool_name == "ex" ? code : tool_name,
            sess_key,
            num_agents,
            stagger,
            timeout,
        )

        # Parse and format summary
        agents = _parse_stress_results(output_lines)
        return _format_stress_summary(
            agents,
            code,
            sess_key,
            num_agents,
            Float64(stagger),
            timeout,
            total_wall_time,
            result_file;
            tool_name = tool_name,
            tool_args_json = tool_args_json,
        )
    end
)

