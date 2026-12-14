# ── Test Runner ───────────────────────────────────────────────────────────────
# Spawns an ephemeral Julia subprocess to run tests with the correct test
# environment, streams output, and parses it into structured TestRun results.
# Follows the stress_test.jl pattern: script-to-tempfile → spawn → read stdout.

using Dates

# ── Thread-safe TUI buffer for test updates ──────────────────────────────────

const _TUI_TEST_BUFFER = Tuple{Symbol,TestRun}[]  # (:update/:done, run)
const _TUI_TEST_LOCK = ReentrantLock()
const _TEST_RUN_COUNTER = Ref{Int}(0)

"""Push a test run update to the TUI buffer."""
function _push_test_update!(kind::Symbol, run::TestRun)
    lock(_TUI_TEST_LOCK) do
        push!(_TUI_TEST_BUFFER, (kind, run))
    end
end

"""Drain test updates into the model's test_runs vector."""
function _drain_test_updates!(test_runs::Vector{TestRun})
    lock(_TUI_TEST_LOCK) do
        for (kind, run) in _TUI_TEST_BUFFER
            # Find existing run by id
            idx = findfirst(r -> r.id == run.id, test_runs)
            if idx !== nothing
                test_runs[idx] = run
            else
                push!(test_runs, run)
            end
        end
        empty!(_TUI_TEST_BUFFER)
    end
end

# ── Embedded runner script ───────────────────────────────────────────────────
# This script runs in a fresh Julia subprocess. It:
# 1. Activates the test environment correctly
# 2. Runs runtests.jl
# 3. Prints structured status lines to stdout

const _TEST_RUNNER_TEMPLATE = abspath(joinpath(@__DIR__, "..", "templates", "test-runner.jl.tmpl"))

"""Write the test runner script to a temp file. Returns the path.
Reads from the template file each time so edits are picked up without restart."""
function _write_test_runner_script()::String
    path = joinpath(tempdir(), "kaimon_test_runner_$(getpid()).jl")
    write(path, read(_TEST_RUNNER_TEMPLATE, String))
    return path
end

# ── Live-run registry, duration estimation, backgrounding threshold ──────────
#
# A backgrounded run outlives the tool call that started it, so the agent gets a handle
# (the TestRun id) and comes back for the result. These are the process-local runs that a
# handle resolves against; completed runs also land in the analytics DB, but the in-memory
# copy is what still holds the formatted output and failure detail.

const _LIVE_TEST_RUNS = Dict{Int,TestRun}()
const _LIVE_TEST_RUNS_LOCK = ReentrantLock()
const _LIVE_TEST_RUNS_MAX = 32

"""Track a run so `check_tests` can find it by id. Evicts the oldest finished runs."""
function _register_live_run!(run::TestRun)
    lock(_LIVE_TEST_RUNS_LOCK) do
        _LIVE_TEST_RUNS[run.id] = run
        over = length(_LIVE_TEST_RUNS) - _LIVE_TEST_RUNS_MAX
        if over > 0
            finished = sort!([k for (k, r) in _LIVE_TEST_RUNS if r.status != RUN_RUNNING])
            for k in finished[1:min(over, length(finished))]
                delete!(_LIVE_TEST_RUNS, k)
            end
        end
    end
    return run
end

"""The tracked run with this id, or `nothing`."""
get_live_test_run(id::Integer) =
    lock(_LIVE_TEST_RUNS_LOCK) do
        get(_LIVE_TEST_RUNS, Int(id), nothing)
    end

"""Tracked runs still executing, oldest first."""
running_test_runs() =
    lock(_LIVE_TEST_RUNS_LOCK) do
        sort!([r for r in values(_LIVE_TEST_RUNS) if r.status == RUN_RUNNING]; by = r -> r.id)
    end

"""
    find_running_test_run(project_path, pattern, coverage, profile="") -> Union{TestRun,Nothing}

An in-flight run of this exact invocation, or `nothing`. Used to hand back an existing run
rather than spawning a duplicate that would just contend for the same cores.
"""
function find_running_test_run(
    project_path::String,
    pattern::String,
    coverage::Bool,
    profile::String = "",
)::Union{TestRun,Nothing}
    for r in running_test_runs()
        r.project_path == project_path && r.pattern == pattern && r.coverage == coverage &&
            r.profile == profile && return r
    end
    return nothing
end

"""
    test_concurrency() -> Int

Concurrent test runs allowed per project. Env (`KAIMON_TEST_CONCURRENCY`) > persisted
preference > 1.
"""
function test_concurrency()::Int
    v = tryparse(Int, get(ENV, "KAIMON_TEST_CONCURRENCY", ""))
    v === nothing && (v = get_test_concurrency_preference())
    return max(1, v)
end

"""In-flight runs for a project, oldest first."""
project_test_runs(project_path::String) =
    filter(r -> r.project_path == project_path, running_test_runs())

"""
    test_promote_after() -> Float64

Seconds a test run may hold the foreground before it's backgrounded. Resolved as env
(`KAIMON_TEST_PROMOTE_AFTER`) > persisted preference > 30s default; `<= 0` disables
backgrounding entirely, mirroring `_promote_after` for evals.
"""
function test_promote_after()::Float64
    v = tryparse(Float64, get(ENV, "KAIMON_TEST_PROMOTE_AFTER", ""))
    v === nothing && (v = get_test_promote_after_preference())
    return v <= 0 ? Inf : v
end

"""
    estimate_test_duration(project_path, pattern, coverage, profile="") -> Union{Float64,Nothing}

Median duration in seconds of recent runs of this exact invocation, or `nothing` when
there's no history for it.

The match is deliberately exact. Falling back to project-wide history would estimate a fast
subset from full-suite runs and background it for no reason, so an unseen pattern counts as
unknown — the caller then runs it in the foreground and promotes on the clock, which records
a duration and makes the next run predictable.

Median rather than mean, so one pathological run (a hang, a cold cache) doesn't skew it.
"""
function estimate_test_duration(
    project_path::String,
    pattern::String,
    coverage::Bool,
    profile::String = "",
)::Union{Float64,Nothing}
    # Estimation is an optimisation, so a DB problem must not fail the test run — but log
    # it rather than swallowing it silently, or a broken query looks like "no history".
    durations = try
        Database.get_test_run_durations(project_path, pattern, coverage; profile)
    catch e
        @debug "Test duration lookup failed" exception = (e, catch_backtrace())
        Float64[]
    end
    isempty(durations) && return nothing
    return _median(durations) / 1000.0
end

"""Median of a non-empty vector (avoids a Statistics dependency for one call)."""
function _median(xs::Vector{Float64})
    s = sort(xs)
    n = length(s)
    return isodd(n) ? s[(n + 1) ÷ 2] : (s[n ÷ 2] + s[n ÷ 2 + 1]) / 2
end

"""Lowercase name for a run status (`passed`, not `RUN_PASSED`) — used in the DB rows and
in anything an agent reads."""
test_status_label(status::TestRunStatus) =
    status == RUN_PASSED ? "passed" :
    status == RUN_FAILED ? "failed" :
    status == RUN_ERROR ? "error" :
    status == RUN_CANCELLED ? "cancelled" : "running"

"""Human-readable duration: `45s`, `2m30s`."""
function format_duration(secs::Real)
    s = max(0, round(Int, secs))
    s < 60 && return "$(s)s"
    m, r = divrem(s, 60)
    return r == 0 ? "$(m)m" : "$(m)m$(r)s"
end

"""
    spawn_test_run(project_path::String; pattern="", verbose=1, coverage=false, profile=TestProfile()) -> TestRun

Spawn a Julia subprocess to run tests for the given project, launched with `profile` (the
project's `[test]` defaults unless a named profile is passed).
Returns a TestRun immediately with status=RUN_RUNNING.
A background task reads stdout line-by-line and updates the TestRun.
"""
function spawn_test_run(
    project_path::String;
    pattern::String = "",
    verbose::Int = 1,
    coverage::Bool = false,
    profile::TestProfile = first(load_test_profiles(project_path)),
)::TestRun
    run_id = lock(_TUI_TEST_LOCK) do
        _TEST_RUN_COUNTER[] += 1
        _TEST_RUN_COUNTER[]
    end

    run = TestRun(;
        id = run_id,
        project_path = project_path,
        pattern = pattern,
        coverage = coverage,
        profile = profile.name,
    )
    _register_live_run!(run)

    script_path = _write_test_runner_script()

    # Run the suite under the project's OWN launch recipe, not whichever Julia happens to be
    # running Kaimon — a project that pins a Julia (or ships a sysimage built against its deps)
    # means it for its tests too, and testing on a different Julia than the project's sessions
    # use leaves the two resolving one test environment incompatibly.
    lc = _resolve_launch_config(project_path)
    julia_exe = _launch_julia_exe(lc)
    sysimage = _resolve_sysimage(lc, project_path)
    sysimage_flag = isempty(sysimage) ? `` : `--sysimage=$sysimage`
    # Recorded so the summary can compare what the project asked for against what actually ran.
    # An explicit julia_bin is the user overriding the version request on purpose, so it is not
    # reported as a mismatch.
    run.julia_requested = isempty(lc.julia_bin) ? lc.julia_version : ""

    # Clean subprocess: no --project (script manages its own env via Pkg.activate),
    # and clear JULIA_LOAD_PATH so the subprocess gets default LOAD_PATH
    # (the Kaimon process sets JULIA_LOAD_PATH which would override everything).
    # setenv replaces the full environment (addenv only merges, so inherited vars leak).
    env = Dict(k => v for (k, v) in ENV)
    delete!(env, "JULIA_LOAD_PATH")
    delete!(env, "JULIA_PROJECT")
    # Where a project without test/Project.toml keeps the env built from its [extras]/[targets].
    get!(env, "KAIMON_TEST_ENV_CACHE", joinpath(kaimon_cache_dir(), "test-envs"))
    apply_test_profile_env!(env, profile)
    # So a suite or a wrapper script can tell it is running under Kaimon, and as which run.
    env["KAIMON_TEST_RUN_ID"] = string(run_id)
    env["KAIMON_TEST_PROFILE"] = profile.name
    profile_flags = test_profile_flags(profile)
    # `--code-coverage=@<project>` makes the subprocess emit <file>.jl.<pid>.cov files on exit for
    # code under the project only (the suite runs in-process via include); `user` would also
    # instrument every dependency and leave .cov files in their installed sources. Julia matches
    # `@<path>` so that a project under a symlink (macOS's /tmp is one) gets no coverage at all,
    # whichever way the path is written, so such a project falls back to `user`.
    # _collect_coverage reads and removes the files afterward.
    cov_flag = if !coverage
        ``
    else
        p = abspath(project_path)
        realpath(p) == p ? `--code-coverage=@$p` : `--code-coverage=user`
    end
    # `stdin = devnull` is required, not tidiness. Left inherited, the suite gets whatever Kaimon
    # has on fd 0, which under the TUI is the user's controlling terminal. A suite that reads it,
    # or puts it in raw mode, is doing so from a background process group, and the kernel answers
    # with SIGTTIN/SIGTTOU: the whole group STOPS. The run then sits at 0% CPU forever, at the
    # same test every time, with no output and nothing to say why. A test subprocess has no
    # business on the user's terminal in any case.
    #
    # stdout and stderr share one pipe. A precompile worker's error, the runner's backtrace,
    # and anything logged through `@error`/`@warn` arrive on stderr, and they are often the
    # only account of why a run failed.
    cmd = pipeline(
        setenv(
            `$julia_exe --startup-file=no $sysimage_flag $cov_flag $profile_flags $script_path $project_path $pattern $verbose $(profile.args)`,
            env,
        );
        stdin = devnull,
    )

    try
        out = Pipe()
        process = Base.run(pipeline(cmd; stdout = out, stderr = out); wait = false)
        close(out.in)
        run.process = process
        run.pid = getpid(process)

        # Background task to read the merged output line-by-line
        Threads.@spawn begin
            try
                while !eof(out)
                    line = readline(out; keep = false)
                    isempty(line) && continue

                    parse_test_line!(run, line)

                    # Push to activity feed for real-time visibility
                    project_name = basename(run.project_path)
                    _push_activity!(:test_output, "run_tests", project_name, line)

                    # Push update to TUI buffer
                    _push_test_update!(:update, run)
                end

                # Wait for process to finish
                try
                    wait(process)
                catch
                end

                # If we never got a DONE line from the script, set status from exit code
                if run.status == RUN_RUNNING
                    exit_code = process.exitcode
                    if exit_code == 0
                        run.status = RUN_PASSED
                    else
                        run.status = RUN_FAILED
                    end
                    run.finished_at = now()
                end

                # Parse any remaining failure blocks and summary from raw output
                # (the Test Summary may have been printed but not caught by structured lines)
                _parse_raw_summary!(run)

                # When a run produced results but no headline totals (e.g. a pattern-filtered
                # run with only nested testsets and no depth-0 aggregate), derive totals from
                # the SHALLOWEST results — their counts are cumulative over their children, so
                # summing only those avoids double-counting parent + child.
                if run.total_pass == 0 && run.total_fail == 0 && run.total_error == 0 &&
                   !isempty(run.results)
                    mind = minimum(r.depth for r in run.results)
                    roots = filter(r -> r.depth == mind, run.results)
                    run.total_pass = sum(r.pass_count for r in roots)
                    run.total_fail = sum(r.fail_count for r in roots)
                    run.total_error = sum(r.error_count for r in roots)
                    run.total_tests = sum(r.total_count for r in roots)
                end

            catch e
                if !(e isa EOFError)
                    run.status = RUN_ERROR
                    run.finished_at = now()
                    push!(run.raw_output, "ERROR: $(sprint(showerror, e))")
                end
            finally
                # Under the same lock `notify_when_test_run_done!` checks it with, so a caller
                # registering as the run ends is either seen here or told it already ended.
                lock(() -> (run.reader_done = true), _TEST_RUN_CALLERS_LOCK)
                _push_test_update!(:done, run)
                test_run_finished!(run)
                # Persist to database
                _persist_test_run!(run)
            end
        end

    catch e
        run.status = RUN_ERROR
        run.finished_at = now()
        push!(
            run.raw_output,
            "ERROR: Failed to spawn test process: $(sprint(showerror, e))",
        )
        run.reader_done = true
        _push_test_update!(:done, run)
    end

    return run
end

"""
Parse the raw output for Test Summary if we didn't get structured TESTSET_DONE lines.
This handles the case where tests used standard Test.jl without our instrumentation.
Never throws — failures are silently ignored.
"""
function _parse_raw_summary!(run::TestRun)
    try
        # If we already have structured results, skip
        !isempty(run.results) && return

        # Re-parse all raw output through the parser (idempotent for already-parsed lines)
        temp_run = TestRun(; id = -1, project_path = run.project_path)
        for line in run.raw_output
            parse_test_line!(temp_run, line)
        end

        # Copy parsed results if we found any
        if !isempty(temp_run.results)
            append!(run.results, temp_run.results)
            run.total_pass = max(run.total_pass, temp_run.total_pass)
            run.total_fail = max(run.total_fail, temp_run.total_fail)
            run.total_error = max(run.total_error, temp_run.total_error)
            run.total_tests = max(run.total_tests, temp_run.total_tests)
        end
        if !isempty(temp_run.failures)
            append!(run.failures, temp_run.failures)
        end

        # Clean up temp parser state
        delete!(_PARSER_STATES, -1)
    catch
        # Parsing failed — raw output is still available for display
        delete!(_PARSER_STATES, -1)
    end
end

"""
    _collect_coverage(project_path) -> String

Summarize the `.cov` files the run produced under the project's `src/`, then delete every
`.cov` file in the project (`src/` and `test/` alike). Counting is CoverageTools', the same
LocalCoverage and Coverage.jl report: Julia writes a count only for code it compiled, so the
lines of a function no test called, and of a file no test loaded, are read from the source
and count as not covered. Several `.cov` files for one source (e.g. TestItemRunner worker
processes) are summed. Returns the overall line coverage and the least-covered files.
"""
function _collect_coverage(project_path::String)::String
    src_root = isdir(joinpath(project_path, "src")) ? joinpath(project_path, "src") : project_path
    produced = any(walkdir(src_root)) do (_, _, files)
        any(f -> endswith(f, ".cov"), files)
    end
    # CoverageTools logs a line per file it reads and removes; that belongs to the run, not Kaimon's log.
    quiet(f) = Base.CoreLogging.with_logger(f, Base.CoreLogging.NullLogger())
    fcs = produced ? quiet(() -> CoverageTools.process_folder(src_root)) : CoverageTools.FileCoverage[]
    try
        quiet(() -> CoverageTools.clean_folder(project_path))
    catch e
        @debug "Removing .cov files failed" exception = e
    end
    produced || return "Coverage: no .cov data was produced (no instrumented src/ code ran)."

    rows = Tuple{String,Int,Int}[]   # (source, covered, coverable)
    for fc in fcs
        covered, coverable = CoverageTools.get_summary(fc)
        coverable > 0 && push!(rows, (fc.filename, covered, coverable))
    end
    total_covered, total_coverable = CoverageTools.get_summary(fcs)
    total_coverable == 0 && return "Coverage: no executable lines were tracked."

    pct(c, t) = t == 0 ? 0.0 : round(100 * c / t; digits = 1)
    io = IOBuffer()
    println(io, "Coverage: $total_covered/$total_coverable lines ($(pct(total_covered, total_coverable))%)  ",
        "[as LocalCoverage/Coverage.jl count it: uncalled functions and unloaded files count as not covered]")
    sort!(rows; by = r -> r[2] / max(1, r[3]))   # least-covered first
    for (src, cov, cab) in first(rows, 15)
        rel = try; relpath(src, project_path); catch; src; end
        println(io, "  $rel: $cov/$cab ($(pct(cov, cab))%)")
    end
    length(rows) > 15 && println(io, "  … ($(length(rows) - 15) more files)")
    return String(take!(io))
end

"""
    cancel_test_run!(run) -> Bool

Stop a run's subprocess, and report whether the process is actually gone.
"""
function cancel_test_run!(run::TestRun)
    p = run.process
    # Nothing live to signal: already finished, or never had a process. Report it as gone.
    (run.status == RUN_RUNNING && p !== nothing) || return true
    gone = false
    # SIGTERM first so the suite can unwind, then SIGKILL, which cannot be declined. A suite
    # wedged in a native call or on a stuck socket will sit on SIGTERM indefinitely, and a run
    # marked cancelled while its process lives keeps the sockets and temporary paths that the
    # next run needs — so what gets reported is whether the process actually went, not whether
    # a signal was sent.
    for sig in (15, 9)
        try
            kill(p, sig)
        catch e
            @debug "Signalling the test subprocess failed" signal = sig exception = e
        end
        if timedwait(() -> !process_running(p), 3.0) === :ok
            gone = true
            break
        end
    end
    run.status = RUN_CANCELLED
    run.finished_at = now()
    _push_test_update!(:done, run)
    return gone
end

"""Persist a completed test run to the database (delegates the atomic write to
`Database.record_test_run!`; this just maps the `TestRun` into plain row data)."""
function _persist_test_run!(run::TestRun)
    fmt(t) = Dates.format(t, dateformat"yyyy-mm-dd HH:MM:SS")
    duration_ms = run.finished_at !== nothing ?
        Float64(Dates.value(run.finished_at - run.started_at)) : 0.0
    status_str = test_status_label(run.status)
    summary = format_test_summary(run)
    summary_short = String(first(summary, 500))

    try
        Database.record_test_run!(
            (project_path = run.project_path,
             started_at = fmt(run.started_at),
             finished_at = run.finished_at !== nothing ? fmt(run.finished_at) : nothing,
             status = status_str, pattern = run.pattern,
             total_pass = run.total_pass, total_fail = run.total_fail,
             total_error = run.total_error, total_tests = run.total_tests,
             duration_ms = duration_ms, summary = summary_short, coverage = run.coverage,
             profile = run.profile),
            [(name = r.name, depth = r.depth, pass_count = r.pass_count, fail_count = r.fail_count,
              error_count = r.error_count, total_count = r.total_count) for r in run.results],
            [(file = f.file, line = f.line, expression = f.expression, evaluated = f.evaluated,
              testset = f.testset, backtrace = f.backtrace) for f in run.failures],
        )
    catch e
        @debug "Failed to persist test run" exception = (e, catch_backtrace())
    end
end
