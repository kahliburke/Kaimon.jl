# ── Test Output Parser ────────────────────────────────────────────────────────
# Incremental line-by-line state machine for parsing Julia Test.jl and ReTest
# output into structured results. Used by the test runner subprocess reader.

using Dates

# ── Data Structures ──────────────────────────────────────────────────────────

@enum TestStatus TEST_PASS TEST_FAIL TEST_ERROR TEST_BROKEN TEST_SKIP

mutable struct TestResult
    name::String
    status::TestStatus
    pass_count::Int
    fail_count::Int
    error_count::Int
    total_count::Int
    depth::Int   # nesting level in testset hierarchy
    block::Int   # which summary block (Test.jl table / ReTest module) this row belongs to
end

# Back-compat constructor: callers that don't track a block (e.g. tests, the marker path)
# default it to 0.
TestResult(name, status, pass, fail, err, total, depth) =
    TestResult(name, status, pass, fail, err, total, depth, 0)

mutable struct TestFailure
    file::String
    line::Int
    expression::String
    evaluated::String    # "Evaluated: 1 == 2"
    testset::String
    backtrace::String    # captured stack trace lines
    exception::String    # actual exception type+message for an errored test (vs a failed @test)
end

# Back-compat constructor: callers predating the `exception` field default it to empty.
TestFailure(file, line, expression, evaluated, testset, backtrace) =
    TestFailure(file, line, expression, evaluated, testset, backtrace, "")

@enum TestRunStatus RUN_RUNNING RUN_PASSED RUN_FAILED RUN_ERROR RUN_CANCELLED

mutable struct TestRun
    id::Int
    project_path::String
    started_at::DateTime
    finished_at::Union{DateTime,Nothing}
    reader_done::Bool
    status::TestRunStatus
    pattern::String
    results::Vector{TestResult}
    failures::Vector{TestFailure}
    raw_output::Vector{String}    # all stdout lines
    total_pass::Int
    total_fail::Int
    total_error::Int
    total_tests::Int
    pid::Int                      # test subprocess PID
    process::Union{Base.Process,Nothing}
    coverage::Bool                # recorded because it dominates runtime, so duration
                                  # estimates must key on it alongside the pattern
    julia_version::String         # Julia the suite actually ran on — reported, because a run
                                  # on a different Julia than the developer uses resolves the
                                  # test environment differently and must never be invisible
    manifest_name::String         # manifest Julia read (`Manifest-v1.12.toml`), or `extras-built`/`extras-reused`
    env_error::String             # test environment could not be resolved; the suite never ran
    julia_requested::String       # `[launch] julia_version` the project asked for, if any.
                                  # Compared against what actually ran, so a substituted Julia
                                  # is reported here rather than only in the server log
    profile::String               # `[test.profiles.<name>]` the run used; "" for the defaults
end

function TestRun(;
    id::Int = 0,
    project_path::String = "",
    pattern::String = "",
    coverage::Bool = false,
    profile::String = "",
)
    return TestRun(
        id,
        project_path,
        now(),
        nothing,
        false,
        RUN_RUNNING,
        pattern,
        TestResult[],
        TestFailure[],
        String[],
        0,
        0,
        0,
        0,
        0,
        nothing,
        coverage,
        "",
        "",
        "",
        "",
        profile,
    )
end

# ── Parser State ─────────────────────────────────────────────────────────────
# The parser accumulates multi-line failure blocks before emitting a TestFailure.

mutable struct _ParserState
    in_failure_block::Bool
    failure_file::String
    failure_line::Int
    failure_expression::String
    failure_evaluated::String
    failure_testset::String
    failure_backtrace_lines::Vector{String}
    in_error_block::Bool       # the current block is an ERROR (capture exception text), not a @test Fail
    failure_exception::String  # accumulated exception type+message lines (errors only)
    in_summary::Bool          # inside "Test Summary:" table
    summary_header::String    # header row of summary table (RAW line — column positions preserved)
    retest_mode::Bool         # current summary table is ReTest's (non-contiguous, blank columns)
    current_testset::String   # last seen testset name for context
    has_testset_done::Bool    # true if we've seen TESTSET_DONE lines (skip summary parsing)
    # Current summary block: one Test.jl table or one ReTest module. Each parsed row is
    # tagged with it; totals are then the per-block sum of the SHALLOWEST rows (whose
    # counts are cumulative over their children) — never relying on a depth-0 aggregate
    # row existing, which ReTest omits for some modules but not others within one run.
    block_id::Int
end

_ParserState() = _ParserState(
    false, "", 0, "", "", "", String[], false, "",
    false, "", false, "", false,
    0,
)

# Global parser state per TestRun (keyed by run id)
const _PARSER_STATES = Dict{Int,_ParserState}()

"""
    parse_test_line!(run::TestRun, line::String) -> Bool

Parse a single line of test output and update the TestRun accordingly.
Returns `true` if the line was meaningful (failure, summary, etc.), `false` otherwise.

Never throws — parsing errors are silently ignored and raw output is always captured.
"""
# Strip ANSI escape codes from a string
const _ANSI_RE_PARSER =
    r"\e(?:\[[?=>!]?[0-9;:]*[A-Za-z@~]|\][^\x07]*\x07|\([A-Za-z0-9]|[A-Za-z0-9=<>])"
_strip_ansi(s::String) = replace(s, _ANSI_RE_PARSER => "")

function parse_test_line!(run::TestRun, line::String)::Bool
    # Always capture raw output regardless of parse success
    push!(run.raw_output, line)

    try
        # Strip ANSI color codes before parsing (Pkg.test output may contain them)
        clean_line = _strip_ansi(line)
        return _parse_test_line_inner!(run, clean_line)
    catch
        # Parsing error — silently ignore. The raw output is already captured
        # and the agent will get it if structured parsing fails entirely.
        return false
    end
end

"""Inner parse logic, separated so parse_test_line! can catch errors."""
function _parse_test_line_inner!(run::TestRun, line::String)::Bool
    state = get!(_PARSER_STATES, run.id) do
        _ParserState()
    end

    # ── Structured status lines from our runner script ───────────────────
    if startswith(line, "TEST_RUNNER:")
        state.in_summary = false
        return _parse_runner_line!(run, state, line)
    end

    # ── Failure block detection ──────────────────────────────────────────
    # Julia Test.jl failure format:
    #   Test Failed at /path/to/file.jl:123
    #     Expression: ...
    #     Evaluated: ...
    m_fail = match(r"Test Failed at (.+):(\d+)$", line)
    if m_fail !== nothing
        # Flush any previous failure block
        _flush_failure!(run, state)
        state.in_failure_block = true
        state.in_error_block = false
        state.failure_file = m_fail.captures[1]
        state.failure_line = parse(Int, m_fail.captures[2])
        state.failure_expression = ""
        state.failure_evaluated = ""
        state.failure_exception = ""
        state.failure_testset = state.current_testset
        empty!(state.failure_backtrace_lines)
        return true
    end

    # Accumulate failure / error block lines
    if state.in_failure_block
        stripped = lstrip(line)
        if startswith(stripped, "Expression:")
            state.failure_expression = strip(stripped[length("Expression:")+1:end])
            return true
        elseif startswith(stripped, "Evaluated:")
            state.failure_evaluated = strip(stripped[length("Evaluated:")+1:end])
            return true
        elseif startswith(stripped, "Test threw exception") ||
               startswith(stripped, "Got exception outside of a @test")
            # Error-block preamble line — consume; the real exception message follows.
            return true
        elseif startswith(stripped, "Stacktrace:") || startswith(stripped, "[")
            push!(state.failure_backtrace_lines, line)
            return true
        elseif !isempty(state.failure_backtrace_lines) && (
            startswith(stripped, "@") || startswith(stripped, "[") || startswith(line, " ")
        )
            push!(state.failure_backtrace_lines, line)
            return true
        elseif state.in_error_block &&
               isempty(state.failure_backtrace_lines) &&
               !isempty(stripped)
            # Lines between "Expression:" and "Stacktrace:" in an error block are the
            # ACTUAL exception type + message (e.g. "UndefVarError: `x` not defined")
            # plus any continuation (world-age hints, etc.). Surface these instead of a
            # generic "error happened" placeholder.
            state.failure_exception = isempty(state.failure_exception) ?
                strip(stripped) : state.failure_exception * "\n" * strip(stripped)
            return true
        else
            # End of failure block
            _flush_failure!(run, state)
        end
    end

    # ── Error block detection ────────────────────────────────────────────
    # "Test threw exception" or "Error During Test at"
    m_err = match(r"Error During Test at (.+):(\d+)$", line)
    if m_err !== nothing
        _flush_failure!(run, state)
        state.in_failure_block = true
        state.in_error_block = true
        state.failure_file = m_err.captures[1]
        state.failure_line = parse(Int, m_err.captures[2])
        # Leave expression empty — the real "Expression:" line fills it, and the actual
        # exception text is captured separately (no generic "Error during test" filler).
        state.failure_expression = ""
        state.failure_evaluated = ""
        state.failure_exception = ""
        state.failure_testset = state.current_testset
        empty!(state.failure_backtrace_lines)
        return true
    end

    # ── Test Summary table ───────────────────────────────────────────────
    if contains(line, "Test Summary:")
        _flush_failure!(run, state)
        state.block_id += 1   # each Test.jl summary table is its own block
        state.in_summary = true
        state.retest_mode = false
        # The "Test Summary:" line often contains the header columns after |
        # e.g. "Test Summary:  | Pass  Fail  Error  Total"
        if contains(line, "|")
            state.summary_header = line
        else
            state.summary_header = ""
        end
        return true
    end

    # ── ReTest summary header detection ──────────────────────────────────
    # ReTest prints a bare column-name header (no pipe, no "Test Summary:" prefix)
    # before each testset block — and the columns VARY: a clean block shows only
    # "Pass", a block with failures adds "Fail"/"Total". Re-detect it even while
    # already in_summary and UPDATE the header. (Previously this only fired when NOT
    # in_summary, so the second header fell through to the end-of-summary path and
    # the failing rows + final aggregate were dropped → "Fail: 0" on a failing run.)
    # With its stats on, ReTest follows the column names with `|  Time / Compile / GC |…`.
    let retest_header = match(
            r"^\s+(Pass|Fail|Error|Broken|Total)(\s+(Pass|Fail|Error|Broken|Total))*\s*(\|.*)?$",
            line,
        )
        if retest_header !== nothing
            _flush_failure!(run, state)
            # NOTE: do NOT start a new block here — ReTest reprints this column header
            # WITHIN a module when the columns change (clean → failing), so it recurs
            # inside one block. Blocks advance on module headers ("Main.X:") only.
            state.in_summary = true
            state.retest_mode = true
            # Keep the RAW header line — its column character positions are matched
            # against the data rows' numbers (right-edge alignment).
            state.summary_header = line
            return true
        end
    end

    if state.in_summary
        return _parse_summary_line!(run, state, line)
    end

    # ── Track current testset name ───────────────────────────────────────
    m_testset = match(r"^(\s*)Test set:\s*(.+)", line)
    if m_testset !== nothing
        state.current_testset = strip(m_testset.captures[2])
        return true
    end

    return false
end

"""Flush a pending failure block into run.failures."""
function _flush_failure!(run::TestRun, state::_ParserState)
    if state.in_failure_block && (
        !isempty(state.failure_file) ||
        !isempty(state.failure_expression) ||
        !isempty(state.failure_exception)
    )
        push!(
            run.failures,
            TestFailure(
                state.failure_file,
                state.failure_line,
                state.failure_expression,
                state.failure_evaluated,
                state.failure_testset,
                join(state.failure_backtrace_lines, "\n"),
                state.failure_exception,
            ),
        )
    end
    state.in_failure_block = false
    state.in_error_block = false
    state.failure_file = ""
    state.failure_line = 0
    state.failure_expression = ""
    state.failure_evaluated = ""
    state.failure_exception = ""
    empty!(state.failure_backtrace_lines)
end

"""Parse structured lines from our runner script (TEST_RUNNER: prefix)."""
function _parse_runner_line!(run::TestRun, state::_ParserState, line::String)::Bool
    payload = strip(line[length("TEST_RUNNER:")+1:end])

    if startswith(payload, "START")
        run.status = RUN_RUNNING
        return true
    elseif startswith(payload, "ENV_ERROR")
        # One marker per line of the resolver's explanation — reassembled whole, since the
        # constraint that actually failed is on the last line.
        msg = strip(payload[length("ENV_ERROR")+1:end])
        run.env_error = isempty(run.env_error) ? String(msg) : run.env_error * "\n" * msg
        return true
    elseif startswith(payload, "ENV ")
        kv = _parse_kv(payload)
        run.julia_version = get(kv, "julia", "")
        run.manifest_name = get(kv, "manifest", "")
        return true
    elseif startswith(payload, "TESTSET_START")
        name_idx = findfirst("name=", payload)
        if name_idx !== nothing
            state.current_testset = strip(payload[last(name_idx)+1:end])
        end
        return true
    elseif startswith(payload, "TESTSET_DONE")
        state.has_testset_done = true
        kv = _parse_kv(payload)
        # name= is emitted last to allow spaces in testset names.
        # Extract everything after " name=" rather than using _parse_kv.
        name_idx = findfirst(" name=", payload)
        name = if name_idx !== nothing
            strip(payload[last(name_idx)+1:end])
        else
            get(kv, "name", "")
        end
        pass = tryparse(Int, get(kv, "pass", "0"))
        fail = tryparse(Int, get(kv, "fail", "0"))
        err = tryparse(Int, get(kv, "error", "0"))
        total = tryparse(Int, get(kv, "total", "0"))
        depth = tryparse(Int, get(kv, "depth", "0"))
        status = if (something(fail, 0) > 0 || something(err, 0) > 0)
            TEST_FAIL
        else
            TEST_PASS
        end
        push!(
            run.results,
            TestResult(
                name,
                status,
                something(pass, 0),
                something(fail, 0),
                something(err, 0),
                something(total, 0),
                something(depth, 0),
            ),
        )
        # Accumulate totals only from depth-0 (root) results. Each depth-0
        # result already includes cumulative counts from its children, so we
        # never sum non-root results. With multiple depth-0 testsets (no wrapper
        # @testset), we += to capture all of them.
        if something(depth, 0) == 0
            run.total_pass += something(pass, 0)
            run.total_fail += something(fail, 0)
            run.total_error += something(err, 0)
            run.total_tests += something(total, 0)
        end
        return true
    elseif startswith(payload, "DONE")
        kv = _parse_kv(payload)
        status_str = get(kv, "status", "passed")
        run.status = if status_str == "passed"
            RUN_PASSED
        elseif status_str == "failed"
            RUN_FAILED
        else
            RUN_ERROR
        end
        run.finished_at = now()
        _flush_failure!(run, state)
        # Clean up parser state
        delete!(_PARSER_STATES, run.id)
        return true
    end
    return false
end

"""Recompute run totals from the parsed summary-table results. A block's grand total is
the sum of its SHALLOWEST rows (cumulative over their children); totals sum that across
blocks. This avoids both double-counting (parent + child) and the ReTest case where some
modules print a depth-0 aggregate row and others don't. Idempotent — safe to call after
every parsed row, so totals are correct even without an end-of-run marker."""
function _recompute_totals!(run::TestRun)
    min_depth = Dict{Int,Int}()
    for r in run.results
        min_depth[r.block] = haskey(min_depth, r.block) ?
            min(min_depth[r.block], r.depth) : r.depth
    end
    p = f = e = t = 0
    for r in run.results
        if r.depth == min_depth[r.block]
            p += r.pass_count
            f += r.fail_count
            e += r.error_count
            t += r.total_count
        end
    end
    run.total_pass = p
    run.total_fail = f
    run.total_error = e
    run.total_tests = t
end

"""Right-edge character position of each known column label in a summary header line,
in header order. Summary tables are ASCII, so a byte offset is the character column."""
function _header_column_edges(header::AbstractString)::Vector{Tuple{Symbol,Int}}
    edges = Tuple{Symbol,Int}[]
    for m in eachmatch(r"Passed|Pass|Failed|Fail|Errors|Error|Broken|Total"i, header)
        name = lowercase(m.match)
        sym = startswith(name, "pass") ? :pass :
              startswith(name, "fail") ? :fail :
              startswith(name, "error") ? :error :
              name == "broken" ? :broken : :total
        push!(edges, (sym, m.offset + length(m.match) - 1))
    end
    return edges
end

"""The column whose right edge is closest to `redge` (a data number's right-edge
column). Right-edge alignment is how Test.jl/ReTest lay out their numeric columns."""
function _nearest_column(edges::Vector{Tuple{Symbol,Int}}, redge::Int)::Symbol
    best = :none
    bestd = typemax(Int)
    for (sym, e) in edges
        d = abs(e - redge)
        if d < bestd
            bestd = d
            best = sym
        end
    end
    return best
end

"""
Parse a Test Summary table line.

Test.jl format uses a single `|` to separate the testset name from the numbers:
```
Test Summary:       | Pass  Fail  Error  Total
  My Tests          |   10     2      1     13
    SubTest A       |    5     1      0      6
```

The numbers are space-aligned columns (not pipe-separated).
We parse the header to determine column name→position mapping, then extract
numbers from the data rows by matching column positions.
"""
function _parse_summary_line!(run::TestRun, state::_ParserState, line::String)::Bool
    stripped = strip(line)

    # If we already have structured TESTSET_DONE results, skip summary parsing
    # but still consume lines until end of summary block to avoid mis-parsing.
    if state.has_testset_done
        if isempty(stripped)
            state.in_summary = false
        end
        return true
    end

    # ReTest's summary is NOT contiguous: a failing run interleaves the failure detail
    # before the final "Main…|" aggregate, and a pattern-filtered run can interleave
    # Pkg/test stdout (e.g. "Activating new project…") between the header and its rows.
    # Keep a ReTest summary open across blanks and unrecognized lines so those trailing
    # rows still parse (otherwise the totals — or a filtered single testset — are lost).
    # Test.jl tables are contiguous, so they keep the original end-on-blank behavior.
    retest_mode = state.retest_mode

    # Detect header row (contains column names like "Pass", "Fail", etc.)
    if isempty(state.summary_header) && contains(line, "|")
        state.summary_header = line
        return true
    end

    # Empty or separator line ends a Test.jl summary; a ReTest summary stays open.
    if isempty(stripped) || all(c -> c in ('-', '=', ' ', '─', '━'), stripped)
        (isempty(stripped) && !retest_mode) && (state.in_summary = false)
        return true
    end

    # Parse data rows
    if contains(line, "|")
        pipe_pos = findfirst('|', line)
        pipe_pos === nothing && return false

        name_section = line[1:prevind(line, pipe_pos)]
        name_part = strip(name_section)
        # the counts end at the next `|`; ReTest's time and allocation columns follow it
        values_part = line[nextind(line, pipe_pos):end]
        next_pipe = findfirst('|', values_part)
        next_pipe === nothing || (values_part = values_part[1:prevind(values_part, next_pipe)])

        # Calculate depth from leading whitespace in the name section
        leading = length(name_section) - length(lstrip(name_section))
        depth = div(leading, 2)  # normalize to levels

        # Extract all integers from the values section
        nums = Int[]
        for m in eachmatch(r"\d+", values_part)
            push!(nums, parse(Int, m.match))
        end

        pass = 0
        fail = 0
        err = 0
        broken = 0
        total = 0

        # Map each number to a column by RIGHT-EDGE character position. ReTest omits
        # zero columns ANYWHERE — leading, middle, or trailing (e.g. a row with only
        # Pass and Total prints two numbers, the Error column left blank). Count-based
        # alignment mis-reads such rows (reading a Pass count as Error); right-edge
        # matching against the header is robust because Test.jl/ReTest right-align both
        # the header labels and the data numbers to the same column edges.
        col_edges = _header_column_edges(state.summary_header)
        if !isempty(col_edges)
            for m in eachmatch(r"\d+", values_part)
                redge = pipe_pos + m.offset + length(m.match) - 1
                col = _nearest_column(col_edges, redge)
                val = parse(Int, m.match)
                col === :pass && (pass = val)
                col === :fail && (fail = val)
                col === :error && (err = val)
                col === :broken && (broken = val)
                col === :total && (total = val)
            end
        else
            # No recognizable header — positional fallback: Pass, Fail, Error, Total
            length(nums) >= 1 && (pass = nums[1])
            length(nums) >= 2 && (fail = nums[2])
            length(nums) >= 3 && (err = nums[3])
            length(nums) >= 4 && (total = nums[4])
        end

        if total == 0
            total = pass + fail + err + broken
        end

        status = (fail > 0 || err > 0) ? TEST_FAIL : TEST_PASS

        push!(run.results, TestResult(name_part, status, pass, fail, err, total, depth, state.block_id))

        # Totals = per-block sum of the shallowest rows (cumulative over their children).
        # Recompute from results so it stays correct mid-stream, with no end-of-run marker.
        _recompute_totals!(run)

        return true
    end

    # ReTest module header line: "Main.ModuleName:" (no pipe, ends with colon).
    # Each module is an independent block, so advance the block id.
    if match(r"^[A-Za-z_][\w.]*:\s*$", stripped) !== nothing
        state.block_id += 1
        return true  # skip module header, stay in summary mode
    end

    # Non-pipe line while in summary. For ReTest, skip interleaved noise (Pkg
    # "Activating…", test prints, the trailing ERROR line) and stay open — the run's
    # TEST_RUNNER markers reset summary state. For Test.jl, this ends the summary.
    retest_mode && return true
    state.in_summary = false
    return false
end

# The runner reports a project without test/Project.toml by how its [extras]/[targets] env
# was obtained; anything else is the manifest file it read.
const _EXTRAS_ENV_LABELS = Dict(
    "extras-built" => "env from [extras]/[targets], built for this run and kept for the next",
    "extras-reused" => "env from [extras]/[targets], reused (rebuilt when Project.toml changes)",
    "extras-temp" => "temporary env from [extras]/[targets]",
)
_manifest_label(name::AbstractString) = get(_EXTRAS_ENV_LABELS, name, name)

"""Parse key=value pairs from a structured line."""
function _parse_kv(line::AbstractString)::Dict{String,String}
    d = Dict{String,String}()
    for m in eachmatch(r"(\w+)=(\S+)", line)
        d[m.captures[1]] = m.captures[2]
    end
    return d
end

"""
    _runner_error_report(raw_output) -> (message, first_error)

When `runtests.jl` threw outside any testset, the runner reports the exception as
`TEST_RUNNER: ERROR` lines; `message` is that text. `first_error` is the first block the
output began with `ERROR:` after the last testset event and before that report, which is
where a failed precompile worker prints the actual error and its location. Both are empty
when the suite did not stop on such an error.
"""
function _runner_error_report(raw_output::Vector{String}; max_block::Int = 25)
    marker = "TEST_RUNNER: ERROR"
    message = String[]
    first_marker = 0
    for (i, line) in enumerate(raw_output)
        startswith(line, marker) || continue
        first_marker == 0 && (first_marker = i)
        push!(message, lstrip(line[ncodeunits(marker)+1:end]))
    end
    first_marker == 0 && return (message, String[])

    last_testset = something(
        findlast(l -> startswith(l, "TEST_RUNNER: TESTSET_"), view(raw_output, 1:first_marker)),
        0,
    )
    window = view(raw_output, last_testset+1:first_marker-1)
    start = findfirst(l -> startswith(_strip_ansi(l), "ERROR:"), window)
    start === nothing && return (message, String[])
    block = [_strip_ansi(l) for l in window[start:end] if !startswith(l, "TEST_RUNNER:")]
    if length(block) > max_block
        n = length(block) - max_block
        block = push!(block[1:max_block], "… ($n more lines)")
    end
    return (message, block)
end

"""
    format_test_summary(run::TestRun) -> String

Format a completed TestRun into a focused summary for the agent.
Only includes pass/fail counts and failure details — no raw output dump.
"""
function format_test_summary(run::TestRun)::String
    buf = IOBuffer()

    # Status line
    status_str = if run.status == RUN_PASSED
        "PASSED"
    elseif run.status == RUN_FAILED
        "FAILED"
    elseif run.status == RUN_ERROR
        "ERROR"
    elseif run.status == RUN_CANCELLED
        "CANCELLED"
    else
        "RUNNING"
    end

    project_name = basename(run.project_path)
    println(buf, "Test Results: $project_name — $status_str")
    println(buf, "="^60)

    # Counts
    duration = if run.finished_at !== nothing
        dt = Dates.value(run.finished_at - run.started_at) / 1000.0
        "$(round(dt, digits=1))s"
    else
        "running"
    end
    println(
        buf,
        "Pass: $(run.total_pass) | Fail: $(run.total_fail) | Error: $(run.total_error) | Total: $(run.total_tests) | Duration: $duration",
    )

    isempty(run.profile) || println(buf, "Profile: $(run.profile)")

    if !isempty(run.julia_version)
        line = "Julia: $(run.julia_version)"
        isempty(run.manifest_name) || (line *= " | Manifest: $(_manifest_label(run.manifest_name))")
        println(buf, line)
    end

    # A project that asked for a Julia it did not get must say so HERE. The server log also
    # records it, but this summary is what the user and the agent actually read, and a version
    # mismatch makes failures look like real test failures. Reported whether or not the install
    # prompt could be delivered, so it never depends on elicitation working.
    ran_on = isempty(run.julia_version) ? nothing : tryparse(VersionNumber, run.julia_version)
    if !isempty(run.julia_requested) && ran_on !== nothing &&
       !julia_version_matches(run.julia_requested, ran_on)
        println(buf)
        println(buf, "WARNING: version mismatch — this project requests Julia " *
                     "$(run.julia_requested), but the suite ran on $(run.julia_version).")
        println(buf, "  Treat failures as suspect until the requested Julia is used. " *
                     "Install it with: juliaup add $(run.julia_requested)")
    end

    # Lead with this: the suite never ran, so every count above is zero for a reason that has
    # nothing to do with the tests.
    if !isempty(run.env_error)
        println(buf)
        println(buf, "Test environment could not be resolved — the suite did not run:")
        println(buf, "-"^60)
        println(buf, run.env_error)
    end

    # The suite stopped on an exception outside any testset: a package that failed to load
    # or precompile, or a throw at the top level of runtests.jl. Shown whether or not some
    # testsets ran first, since the counts alone cannot explain it.
    err_message, err_block = _runner_error_report(run.raw_output)
    if !isempty(err_message)
        println(buf)
        println(buf, "The suite stopped on an error outside any testset:")
        println(buf, "-"^60)
        foreach(l -> println(buf, l), err_message)
        if !isempty(err_block)
            println(buf)
            println(buf, "First error in the output:")
            println(buf, "-"^60)
            foreach(l -> println(buf, l), err_block)
        end
    end

    # Testset breakdown — show all failing testsets, summarise passing ones.
    # Never dump every passing testset in a large suite.
    if !isempty(run.results)
        failing = filter(r -> r.fail_count > 0 || r.error_count > 0, run.results)
        passing = filter(r -> r.fail_count == 0 && r.error_count == 0, run.results)

        if !isempty(failing)
            println(buf)
            println(buf, "Failed testsets:")
            for r in failing
                indent = "  "^(r.depth + 1)
                counts = "$(r.fail_count) fail"
                r.error_count > 0 && (counts *= ", $(r.error_count) error")
                r.pass_count > 0  && (counts *= ", $(r.pass_count) pass")
                println(buf, "$(indent)[X] $(r.name): $counts")
            end
        end

        if !isempty(passing)
            # Only show top-level passing testsets (depth 0); skip leaf noise.
            top = filter(r -> r.depth == 0, passing)
            println(buf)
            if isempty(top)
                println(buf, "$(length(passing)) passing testsets (all nested)")
            else
                shown = first(top, 10)
                println(buf, "Passing testsets ($(length(top)) top-level):")
                for r in shown
                    println(buf, "  [.] $(r.name): $(r.pass_count) pass")
                end
                if length(top) > 10
                    println(buf, "  ... ($(length(top) - 10) more)")
                end
            end
        end
    end

    # Failure details — tiered to stay token-efficient at scale:
    #   Tier 1 (first 3):  expression + evaluated, no backtrace
    #   Tier 2 (next 10):  location + expression only
    #   Tier 3 (beyond):   counts grouped by testset
    if !isempty(run.failures)
        println(buf)
        println(buf, "Failures ($(length(run.failures)) total):")
        println(buf, "-"^60)

        n = length(run.failures)
        tier1 = first(run.failures, 3)
        tier2 = n >= 4 ? run.failures[4:min(8, n)] : TestFailure[]
        tier3 = n > 8 ? run.failures[9:end] : TestFailure[]

        for (i, f) in enumerate(tier1)
            println(buf, "  $i) $(f.file):$(f.line)")
            !isempty(f.testset)    && println(buf, "     Testset:    $(f.testset)")
            !isempty(f.expression) && println(buf, "     Expression: $(f.expression)")
            !isempty(f.evaluated)  && println(buf, "     Evaluated:  $(f.evaluated)")
            if !isempty(f.exception)
                exlines = split(f.exception, '\n')
                println(buf, "     Error:      $(exlines[1])")
                for el in exlines[2:end]
                    println(buf, "                 $el")
                end
            end
            println(buf)
        end

        if !isempty(tier2)
            println(buf, "  Further failures (location + the error / expression):")
            for (i, f) in enumerate(tier2)
                loc = "$(f.file):$(f.line)"
                # Prefer the real exception message for an errored test; fall back to the expression.
                detail = !isempty(f.exception) ? "  " * first(split(f.exception, '\n')) :
                         (isempty(f.expression) ? "" : "  $(f.expression)")
                println(buf, "    $(i + 3)) $loc$detail")
            end
            println(buf)
        end

        if !isempty(tier3)
            println(buf, "  Remaining $(length(tier3)) failures by testset:")
            by_testset = Dict{String,Int}()
            for f in tier3
                key = isempty(f.testset) ? "(unknown)" : f.testset
                by_testset[key] = get(by_testset, key, 0) + 1
            end
            for (ts, n) in sort(collect(by_testset); by = last, rev = true)
                println(buf, "    $n × $ts")
            end
            println(buf)
        end
    end

    # If parsing yielded no structured results and no failures, fall back to
    # showing the tail of raw output so the agent always has something useful.
    # Filter to lines likely to be meaningful (errors, TEST_RUNNER: markers, non-blank).
    if isempty(run.results) && isempty(run.failures) && isempty(err_message) &&
       !isempty(run.raw_output)
        meaningful = filter(run.raw_output) do line
            stripped = strip(line)
            !isempty(stripped) &&
                !all(c -> c == '─' || c == '═' || c == '-' || c == '=', stripped)
        end
        tail = last(meaningful, 20)
        if !isempty(tail)
            println(buf)
            println(buf, "Output (last $(length(tail)) lines):")
            println(buf, "-"^60)
            for line in tail
                println(buf, line)
            end
        end
    end

    return String(take!(buf))
end
