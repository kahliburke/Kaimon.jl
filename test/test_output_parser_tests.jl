using ReTest
using Kaimon:
    TestRun,
    TestResult,
    TestFailure,
    TestStatus,
    TestRunStatus,
    TEST_PASS,
    TEST_FAIL,
    TEST_ERROR,
    TEST_BROKEN,
    TEST_SKIP,
    RUN_RUNNING,
    RUN_PASSED,
    RUN_FAILED,
    RUN_ERROR,
    RUN_CANCELLED,
    parse_test_line!,
    format_test_summary,
    _PARSER_STATES

@testset "Test Output Parser" begin

    @testset "Basic failure detection" begin
        run = TestRun(; id = 100, project_path = "/tmp/test_project")

        # Simulate a Test.jl failure block
        parse_test_line!(run, "Test Failed at /tmp/test_project/test/runtests.jl:42")
        parse_test_line!(run, "  Expression: x == 2")
        parse_test_line!(run, "  Evaluated: 1 == 2")
        # Trigger flush by sending a non-failure line
        parse_test_line!(run, "")

        @test length(run.failures) == 1
        f = run.failures[1]
        @test f.file == "/tmp/test_project/test/runtests.jl"
        @test f.line == 42
        @test f.expression == "x == 2"
        @test f.evaluated == "1 == 2"

        # Clean up parser state
        delete!(_PARSER_STATES, 100)
    end

    @testset "Error during test surfaces the real exception" begin
        run = TestRun(; id = 101, project_path = "/tmp/test_project")

        # A real Test.jl "Error During Test" block: the actual exception type+message
        # sits between "Expression:" and "Stacktrace:" and must be captured — NOT replaced
        # with a generic "Error during test" placeholder.
        parse_test_line!(run, "Error During Test at /tmp/test_project/test/runtests.jl:55")
        parse_test_line!(run, "  Test threw exception")
        parse_test_line!(run, "  Expression: foo(x)")
        parse_test_line!(run, "  UndefVarError: `bar` not defined in `Main`")
        parse_test_line!(run, "  The binding may be too new.")
        parse_test_line!(run, "  Stacktrace:")
        parse_test_line!(run, "   [1] foo(x) @ Main ./file.jl:1")
        parse_test_line!(run, "")

        @test length(run.failures) == 1
        f = run.failures[1]
        @test f.file == "/tmp/test_project/test/runtests.jl"
        @test f.line == 55
        @test f.expression == "foo(x)"                 # the real Expression line, not a placeholder
        @test f.expression != "Error during test"      # the old generic message is gone
        @test occursin("UndefVarError: `bar` not defined", f.exception)
        @test occursin("binding may be too new", f.exception)  # continuation lines captured too
        @test !occursin("Stacktrace", f.exception)      # stops before the backtrace

        # format_test_summary must surface the captured exception.
        run.status = RUN_FAILED
        summary = format_test_summary(run)
        @test occursin("UndefVarError: `bar` not defined", summary)

        delete!(_PARSER_STATES, 101)
    end

    @testset "ReTest blank-middle column + multi-module totals (regression)" begin
        # ReTest omits ZERO columns anywhere — a row with Pass+Total but a blank Error
        # column used to be mis-read (the Pass count counted as Error → phantom errors).
        # And totals only summed depth-0 rows, but ReTest prints a depth-0 aggregate for
        # SOME modules and not others within one run, so an entire module (and its error)
        # was dropped → headline "Error: 0" on a genuinely erroring run. Right-edge column
        # mapping + per-block (per-module) shallowest-row totals fix both. Fixture verified
        # against the real KaimonSlate ReTest output.
        run = TestRun(; id = 112, project_path = "/tmp/test_project")
        for line in [
            "            Pass",                  # module A header (clean: Pass only)
            "Main.A:",
            "  a1      |    10",                 # depth 1
            "Main.A    |    10",                 # depth-0 aggregate present for A
            "            Pass   Error   Total",  # module B header (has Error column)
            "Main.B:",
            "  outer   |    20       1      21", # depth 1 — B's root (no depth-0 aggregate)
            "    blank |     5               5", # depth 2, BLANK Error column → must be 0, not 5
            "    errd  |     0       1       1", # depth 2, the one real error
        ]
            parse_test_line!(run, line)
        end

        # The blank-Error row is a pass, not a phantom error.
        ib = findfirst(r -> r.name == "blank", run.results)
        @test ib !== nothing
        @test run.results[ib].pass_count == 5
        @test run.results[ib].error_count == 0

        # Totals: A's depth-0 aggregate (10) + B's shallowest row "outer" (20 pass, 1 error,
        # cumulative over its children) — never double-counting parent + children.
        @test run.total_pass == 30
        @test run.total_error == 1
        @test run.total_fail == 0
        @test run.total_tests == 31

        delete!(_PARSER_STATES, 112)
    end

    @testset "Test Summary table parsing" begin
        run = TestRun(; id = 102, project_path = "/tmp/test_project")

        # Simulate a typical Test.jl summary (top-level has no indent)
        lines = [
            "Test Summary: | Pass  Fail  Error  Total",
            "My Tests      |   10     2      1     13",
            "  SubTest A   |    5     1      0      6",
            "  SubTest B   |    5     1      1      7",
            "",
        ]
        for line in lines
            parse_test_line!(run, line)
        end

        @test length(run.results) >= 1
        # Top-level result (no indent = depth 0)
        top = run.results[1]
        @test top.name == "My Tests"
        @test top.pass_count == 10
        @test top.fail_count == 2
        @test top.error_count == 1
        @test top.total_count == 13
        @test top.status == TEST_FAIL

        # Subtests at depth 1
        @test length(run.results) >= 2
        @test run.results[2].name == "SubTest A"
        @test run.results[2].depth == 1

        # Totals should be from depth=0
        @test run.total_pass == 10
        @test run.total_fail == 2

        delete!(_PARSER_STATES, 102)
    end

    @testset "Summary row whose name ends in a multi-byte character" begin
        run = TestRun(; id = 103, project_path = "/tmp/test_project")
        for line in ["Test Summary: | Pass  Total", "limits → ∞| 4      4", ""]
            parse_test_line!(run, line)
        end
        @test length(run.results) == 1
        @test run.results[1].name == "limits → ∞"
        @test run.results[1].pass_count == 4
        delete!(_PARSER_STATES, 103)
    end

    @testset "Structured runner lines" begin
        run = TestRun(; id = 103, project_path = "/tmp/test_project")

        parse_test_line!(run, "TEST_RUNNER: START project=test_project")
        @test run.status == RUN_RUNNING

        parse_test_line!(
            run,
            "TEST_RUNNER: TESTSET_DONE pass=5 fail=0 error=0 total=5 depth=0 name=Core",
        )
        @test length(run.results) == 1
        @test run.results[1].name == "Core"
        @test run.results[1].pass_count == 5
        @test run.total_pass == 5

        parse_test_line!(
            run,
            "TEST_RUNNER: TESTSET_DONE pass=3 fail=1 error=0 total=4 depth=0 name=Utils",
        )
        @test length(run.results) == 2
        @test run.total_pass == 8
        @test run.total_fail == 1

        parse_test_line!(run, "TEST_RUNNER: DONE status=failed")
        @test run.status == RUN_FAILED
        @test run.finished_at !== nothing

        # Parser state should be cleaned up
        @test !haskey(_PARSER_STATES, 103)
    end

    @testset "format_test_summary" begin
        run = TestRun(; id = 104, project_path = "/tmp/my_project")
        run.status = RUN_FAILED
        run.finished_at = run.started_at + Dates.Millisecond(2500)
        run.total_pass = 10
        run.total_fail = 2
        run.total_error = 0
        run.total_tests = 12

        push!(run.results, TestResult("Core", TEST_PASS, 8, 0, 0, 8, 0))
        push!(run.results, TestResult("Utils", TEST_FAIL, 2, 2, 0, 4, 0))

        push!(
            run.failures,
            TestFailure("test/utils_test.jl", 42, "x == 2", "1 == 2", "Utils", ""),
        )

        summary = format_test_summary(run)
        @test contains(summary, "FAILED")
        @test contains(summary, "my_project")
        @test contains(summary, "Pass: 10")
        @test contains(summary, "Fail: 2")
        @test contains(summary, "utils_test.jl:42")
        @test contains(summary, "x == 2")

        delete!(_PARSER_STATES, 104)
    end

    @testset "Multiple failures" begin
        run = TestRun(; id = 105, project_path = "/tmp/test_project")

        # First failure
        parse_test_line!(run, "Test Failed at /tmp/a.jl:10")
        parse_test_line!(run, "  Expression: a == b")
        parse_test_line!(run, "  Evaluated: 1 == 2")

        # Second failure (flush first by starting a new one)
        parse_test_line!(run, "Test Failed at /tmp/b.jl:20")
        parse_test_line!(run, "  Expression: c == d")
        parse_test_line!(run, "  Evaluated: 3 == 4")

        # Flush second
        parse_test_line!(run, "")

        @test length(run.failures) == 2
        @test run.failures[1].file == "/tmp/a.jl"
        @test run.failures[1].line == 10
        @test run.failures[2].file == "/tmp/b.jl"
        @test run.failures[2].line == 20

        delete!(_PARSER_STATES, 105)
    end

    @testset "Raw output is always captured" begin
        run = TestRun(; id = 106, project_path = "/tmp/test_project")

        parse_test_line!(run, "some random output")
        parse_test_line!(run, "another line")
        parse_test_line!(run, "Test Failed at /tmp/x.jl:1")

        @test length(run.raw_output) == 3
        @test run.raw_output[1] == "some random output"

        delete!(_PARSER_STATES, 106)
    end

    @testset "Error recovery — parser never throws" begin
        run = TestRun(; id = 107, project_path = "/tmp/test_project")

        # Feed lines that might trip up parsing — none should throw
        weird_lines = [
            "",
            "  ",
            "|||||",
            "Test Summary: |",
            "| just pipes |",
            "Test Failed at",               # malformed — no :line
            "Test Failed at :notanumber",    # malformed line number
            "Error During Test at",          # malformed
            "TEST_RUNNER: GARBAGE garbage=",
            "\xff\xfe invalid utf-ish",
            "a"^10000,                     # very long line
        ]

        for line in weird_lines
            # Should never throw
            result = parse_test_line!(run, line)
            @test result isa Bool
        end

        # Raw output should still have everything
        @test length(run.raw_output) == length(weird_lines)

        delete!(_PARSER_STATES, 107)
    end

    @testset "format_test_summary falls back to raw output" begin
        run = TestRun(; id = 108, project_path = "/tmp/my_project")
        run.status = RUN_FAILED
        run.finished_at = run.started_at + Dates.Millisecond(1000)
        # No structured results or failures — just raw output
        push!(run.raw_output, "Loading project...")
        push!(run.raw_output, "ERROR: SomeError()")
        push!(run.raw_output, "Stacktrace:")
        push!(run.raw_output, "  [1] runtests.jl:42")

        summary = format_test_summary(run)
        @test contains(summary, "FAILED")
        @test contains(summary, "Output (last")
        @test contains(summary, "SomeError")

        delete!(_PARSER_STATES, 108)
    end

    @testset "ReTest multi-table failing summary (regression)" begin
        # Ground truth captured from a failing `retest(ARGS...)` run (see
        # /tmp/TestFrameworkLab lab). ReTest emits a bare column header that VARIES
        # per testset (just "Pass" for a clean block, "Pass Fail Total" once a block
        # fails) and prints the failure detail BETWEEN the per-testset rows and the
        # final "Main…|" grand-total row. The parser used to exit summary mode on the
        # second header and on the blank lines, dropping the failing rows and the
        # authoritative aggregate → headline "Fail: 0" on a genuinely failing run.
        run = TestRun(; id = 109, project_path = "/tmp/test_project")
        for line in [
            "            Pass  ",
            "Main:  ",
            "  alpha |      1  ",
            "            Pass    Fail   Total",
            "  beta  |              1       1",
            "",
            "beta: Test Failed at /tmp/test_project/test/runtests.jl:7",
            "  Expression: mul2(2, 3) == 999",
            "   Evaluated: 6 == 999",
            "",
            "",
            "Main    |      1       1       2",
        ]
            parse_test_line!(run, line)
        end

        # Totals come from the depth-0 "Main" aggregate, not the indented per-set rows.
        @test run.total_pass == 1
        @test run.total_fail == 1
        @test run.total_tests == 2
        # The interleaved failure block is still captured.
        @test length(run.failures) == 1
        @test run.failures[1].expression == "mul2(2, 3) == 999"
        @test run.failures[1].evaluated == "6 == 999"

        # The failing per-testset row has a BLANK Pass column (0 passes); numbers must
        # right-align so Fail isn't mis-read as Pass.
        beta = findfirst(r -> r.name == "beta", run.results)
        @test beta !== nothing
        @test run.results[beta].pass_count == 0
        @test run.results[beta].fail_count == 1

        delete!(_PARSER_STATES, 109)
    end

    @testset "ReTest pattern-filtered single testset with interrupting noise" begin
        # A pattern-filtered ReTest run shows only a nested testset (no depth-0
        # aggregate), and stdout from the test itself (e.g. a Pkg.activate) can break
        # the summary block. The indented row must still be parsed so the runner's
        # results-fallback can total it; previously it was dropped → "Pass: 0".
        run = TestRun(; id = 111, project_path = "/tmp/test_project")
        for line in [
            "                      Pass  ",
            "Main.MyTests:",
            "  Activating new project at `/tmp/whatever`",
            "  Filtered Set     |     13  ",
        ]
            parse_test_line!(run, line)
        end
        i = findfirst(r -> r.name == "Filtered Set", run.results)
        @test i !== nothing
        @test run.results[i].pass_count == 13

        delete!(_PARSER_STATES, 111)
    end

    @testset "ReTest summary with its time and allocation columns" begin
        # ReTest's stats columns follow the counts after a `|`, in the header and in each row;
        # their figures are not counts.
        run = TestRun(; id = 112, project_path = "/tmp/test_project")
        for line in [
            "                                            Pass  Fail  |  Time / Compile / GC |   Alloc   ΔRSS |",
            "the system's output, moved once it held |     16        |   0.35s  66.5%       |   23.7M        |",
            "a second one                            |      3     1  |  12.04s   2.1%  0.5% |    1.2G  40.1M |",
        ]
            parse_test_line!(run, line)
        end
        i = findfirst(r -> r.name == "the system's output, moved once it held", run.results)
        @test i !== nothing && run.results[i].pass_count == 16 && run.results[i].total_count == 16
        j = findfirst(r -> r.name == "a second one", run.results)
        @test j !== nothing && run.results[j].pass_count == 3 && run.results[j].fail_count == 1
        @test run.total_pass == 19 && run.total_fail == 1

        delete!(_PARSER_STATES, 112)
    end

    @testset "ReTest passing summary still parses (no regression)" begin
        run = TestRun(; id = 110, project_path = "/tmp/test_project")
        for line in [
            "            Pass  ",
            "Main:  ",
            "  alpha |      2  ",
            "  beta  |      2  ",
            "Main    |      4  ",
        ]
            parse_test_line!(run, line)
        end
        @test run.total_pass == 4
        @test run.total_fail == 0
        @test run.total_tests == 4

        delete!(_PARSER_STATES, 110)
    end

    @testset "ENV marker records the Julia and manifest the suite ran on" begin
        run = TestRun(; id = 120, project_path = "/tmp/p")

        @test parse_test_line!(run, "TEST_RUNNER: ENV julia=1.12.7 manifest=Manifest-v1.12.toml")
        @test run.julia_version == "1.12.7"
        @test run.manifest_name == "Manifest-v1.12.toml"

        # A run on a Julia other than the developer's resolves the test environment
        # differently, so the summary always says which one it was.
        summary = format_test_summary(run)
        @test occursin("Julia: 1.12.7", summary)
        @test occursin("Manifest: Manifest-v1.12.toml", summary)

        # The legacy [extras]/[targets] path says how it got its env, in words.
        run2 = TestRun(; id = 121, project_path = "/tmp/p")
        parse_test_line!(run2, "TEST_RUNNER: ENV julia=1.13.0 manifest=extras-reused")
        @test run2.manifest_name == "extras-reused"
        @test occursin("Manifest: env from [extras]/[targets], reused", format_test_summary(run2))

        delete!(_PARSER_STATES, 120)
        delete!(_PARSER_STATES, 121)
    end

    @testset "a substituted Julia is reported in the summary, not just the server log" begin
        run = TestRun(; id = 123, project_path = "/tmp/p")
        run.julia_requested = "1.11.4"     # what [launch] julia_version asked for
        parse_test_line!(run, "TEST_RUNNER: ENV julia=1.12.7 manifest=Manifest-v1.12.toml")

        # Whether or not an install prompt could be delivered, the result says the suite ran on
        # the wrong Julia — otherwise a version mismatch reads as a real test failure.
        summary = format_test_summary(run)
        @test occursin("version mismatch", summary)
        @test occursin("1.11.4", summary)
        @test occursin("1.12.7", summary)
        @test occursin("juliaup add 1.11.4", summary)

        # Honored request → no warning. A series request matches any patch in it.
        ok = TestRun(; id = 124, project_path = "/tmp/p")
        ok.julia_requested = "1.12"
        parse_test_line!(ok, "TEST_RUNNER: ENV julia=1.12.7 manifest=Manifest-v1.12.toml")
        @test !occursin("version mismatch", format_test_summary(ok))

        # No request → nothing to compare, so no warning.
        none = TestRun(; id = 125, project_path = "/tmp/p")
        parse_test_line!(none, "TEST_RUNNER: ENV julia=1.12.7 manifest=Manifest-v1.12.toml")
        @test !occursin("version mismatch", format_test_summary(none))

        for id in (123, 124, 125)
            delete!(_PARSER_STATES, id)
        end
    end

    @testset "ENV_ERROR reassembles the resolver's explanation and leads the summary" begin
        run = TestRun(; id = 122, project_path = "/tmp/p")
        parse_test_line!(run, "TEST_RUNNER: ENV julia=1.12.7 manifest=Manifest-v1.12.toml")

        # One marker per line, because the resolver explains itself as a tree — and names the
        # constraint that actually failed on the LAST line, which truncation would remove.
        parse_test_line!(run, "TEST_RUNNER: ENV_ERROR resolve failed:")
        parse_test_line!(run, "TEST_RUNNER: ENV_ERROR Unsatisfiable requirements detected for package Tachikoma [468859d6]:")
        parse_test_line!(run, "TEST_RUNNER: ENV_ERROR  ├─possible versions are: 1.0.0 - 2.7.0 or uninstalled")
        parse_test_line!(run, "TEST_RUNNER: ENV_ERROR  └─restricted to versions 2.6.1 by an explicit requirement — no versions left")
        parse_test_line!(run, "TEST_RUNNER: DONE status=error")

        @test run.status == RUN_ERROR
        @test occursin("Unsatisfiable requirements", run.env_error)
        @test occursin("2.6.1 by an explicit requirement", run.env_error)
        @test count(==('\n'), run.env_error) == 3   # four lines, joined

        # Zero tests here means the suite never ran, not that it passed with nothing to do.
        summary = format_test_summary(run)
        @test occursin("could not be resolved", summary)
        @test occursin("2.6.1 by an explicit requirement", summary)

        delete!(_PARSER_STATES, 122)
    end

    @testset "a precompile failure shows the worker's error, not only the runner's" begin
        run = TestRun(; id = 126, project_path = "/tmp/p")
        lines = [
            "TEST_RUNNER: START project=p",
            "TEST_RUNNER: ENV julia=1.13.4 manifest=extras-reused",
            "ERROR: LoadError: UndefVarError: `missing_fn` not defined in `P`",
            "Stacktrace:",
            "  [1] top-level scope",
            "    @ /tmp/p/src/helpers.jl:2",
            "  1 dependency had output during precompilation:",
            "TEST_RUNNER: ERROR LoadError: The following 1 package failed to precompile:",
            "TEST_RUNNER: ERROR P ",
            "TEST_RUNNER: ERROR Failed to precompile P to \"/x\" (ProcessExited(1)).",
            "Stacktrace:",
            " [1] include(fname::String)",
            "TEST_RUNNER: DONE status=failed",
        ]
        foreach(l -> parse_test_line!(run, l), lines)

        summary = format_test_summary(run)
        @test occursin("stopped on an error outside any testset", summary)
        @test occursin("Failed to precompile P", summary)
        @test occursin("UndefVarError: `missing_fn`", summary)
        @test occursin("/tmp/p/src/helpers.jl:2", summary)
        # The runner's own backtrace stays in the raw output only.
        @test !occursin("include(fname::String)", summary)
        @test !occursin("Output (last", summary)

        delete!(_PARSER_STATES, 126)
    end

    @testset "an error after some testsets ran is still reported" begin
        run = TestRun(; id = 127, project_path = "/tmp/p")
        lines = [
            "TEST_RUNNER: START project=p",
            "TEST_RUNNER: TESTSET_START name=first",
            "ERROR: printed by a passing test on purpose",
            "TEST_RUNNER: TESTSET_DONE pass=3 fail=0 error=0 total=3 depth=0 name=first",
            "TEST_RUNNER: ERROR LoadError: SystemError: opening file \"/tmp/p/test/second.jl\": No such file or directory",
            "TEST_RUNNER: ERROR in expression starting at /tmp/p/test/runtests.jl:5",
            "TEST_RUNNER: DONE status=failed",
        ]
        foreach(l -> parse_test_line!(run, l), lines)

        summary = format_test_summary(run)
        @test occursin("Passing testsets", summary)
        @test occursin("second.jl\": No such file", summary)
        @test occursin("runtests.jl:5", summary)
        # Output from before the last testset event belongs to the tests, not to the error.
        @test !occursin("printed by a passing test", summary)
        @test !occursin("First error in the output", summary)

        delete!(_PARSER_STATES, 127)
    end
end
