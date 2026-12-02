using ReTest
using Kaimon
using Kaimon.Database

@testset "Test Profiles" begin
    function _profile_project(toml::AbstractString = "")
        dir = mktempdir()
        mkpath(joinpath(dir, "src"))
        mkpath(joinpath(dir, "test"))
        write(joinpath(dir, "src", "Prof.jl"), "module Prof end\n")
        write(joinpath(dir, "Project.toml"), """
        name = "Prof"
        uuid = "aaaaaaaa-bbbb-cccc-dddd-000000000119"
        version = "0.1.0"

        [extras]
        Test = "8dfed614-e22c-5e08-85e1-65c5234f0b40"

        [targets]
        test = ["Test"]
        """)
        isempty(toml) || write(joinpath(dir, "kaimon.toml"), toml)
        return dir
    end

    toml = """
    [test]
    env = { SHARED = "base", OVERRIDDEN = "base" }
    unset_env = ["DROP_ALWAYS"]
    threads = "2"

    [test.profiles.gpu]
    env = { OVERRIDDEN = "gpu", BACKEND = "rocm" }
    unset_env = ["HSA_OVERRIDE_GFX_VERSION"]
    flags = ["--check-bounds=yes"]
    args = ["gpu"]

    [test.profiles.quick]
    threads = 1
    unset_env = ["SHARED"]
    """

    @testset "a named profile overlays the [test] defaults" begin
        dir = _profile_project(toml)
        defaults, profiles = Kaimon.load_test_profiles(dir)
        @test defaults.name == ""
        @test defaults.env == Dict("SHARED" => "base", "OVERRIDDEN" => "base")
        @test defaults.threads == "2"
        @test sort(collect(keys(profiles))) == ["gpu", "quick"]

        gpu = profiles["gpu"]
        @test gpu.env == Dict("SHARED" => "base", "OVERRIDDEN" => "gpu", "BACKEND" => "rocm")
        @test gpu.unset_env == ["DROP_ALWAYS", "HSA_OVERRIDE_GFX_VERSION"]
        @test gpu.threads == "2"                       # inherited
        @test gpu.args == ["gpu"]
        @test profiles["quick"].threads == "1"          # a TOML integer reads as its text
        # A profile can remove a variable the defaults set.
        @test !haskey(profiles["quick"].env, "SHARED")
        @test profiles["quick"].env["OVERRIDDEN"] == "base"

        plain = Kaimon.resolve_test_profile(dir, "")
        @test plain.name == "" && plain.env == defaults.env && plain.threads == "2"
        @test Kaimon.resolve_test_profile(dir, "gpu").name == "gpu"
        msg = Kaimon.resolve_test_profile(dir, "cuda")
        @test msg isa String
        @test occursin("No test profile \"cuda\"", msg)
        @test occursin("gpu, quick", msg)

        # No kaimon.toml: the defaults are empty, and any name is unknown.
        bare = _profile_project()
        d, p = Kaimon.load_test_profiles(bare)
        @test isempty(d.env) && isempty(d.threads) && isempty(p)
        @test occursin("defines none", Kaimon.resolve_test_profile(bare, "gpu"))
    end

    @testset "the Tests tab offers each session's profiles" begin
        dir = _profile_project(toml)
        bare = _profile_project()
        conns = [(name = "a", display_name = "Alpha", project_path = dir),
                 (name = "b", display_name = "", project_path = bare)]
        items = Kaimon._test_run_choices(conns)
        @test [i.label for i in items] == ["Alpha", "Alpha · gpu", "Alpha · quick", "b"]
        @test [i.profile for i in items] == ["", "gpu", "quick", ""]
        @test all(i -> i.project_path == dir, items[1:3])
    end

    @testset "a profile's environment and flags" begin
        gpu = Kaimon.resolve_test_profile(_profile_project(toml), "gpu")
        env = Dict("HSA_OVERRIDE_GFX_VERSION" => "10.3.0", "DROP_ALWAYS" => "x",
                   "OVERRIDDEN" => "server", "KEEP" => "1")
        Kaimon.apply_test_profile_env!(env, gpu)
        @test !haskey(env, "HSA_OVERRIDE_GFX_VERSION") && !haskey(env, "DROP_ALWAYS")
        @test env["OVERRIDDEN"] == "gpu"               # a profile overrides Kaimon's own value
        @test env["KEEP"] == "1"
        @test collect(Kaimon.test_profile_flags(gpu)) == ["--threads=2", "--check-bounds=yes"]
        @test isempty(collect(Kaimon.test_profile_flags(Kaimon.TestProfile())))
    end

    @testset "the profile is part of a run's identity" begin
        Database.init_db!(tempname() * ".db")
        proj = "/tmp/profproj"
        rec(profile, ms) = Database.record_test_run!(
            (project_path = proj, started_at = "2026-12-02 10:00:00",
             finished_at = "2026-12-02 10:01:00", status = "passed", pattern = "",
             total_pass = 1, total_fail = 0, total_error = 0, total_tests = 1,
             duration_ms = ms, summary = "", coverage = false, profile = profile),
            NamedTuple[], NamedTuple[])
        rec("", 10_000.0)
        rec("gpu", 600_000.0)
        @test Kaimon.estimate_test_duration(proj, "", false) ≈ 10.0
        @test Kaimon.estimate_test_duration(proj, "", false, "gpu") ≈ 600.0
        @test Kaimon.estimate_test_duration(proj, "", false, "quick") === nothing

        run = Kaimon.TestRun(; id = -119, project_path = proj, profile = "gpu")
        Kaimon._register_live_run!(run)
        try
            @test Kaimon.find_running_test_run(proj, "", false, "gpu") === run
            @test Kaimon.find_running_test_run(proj, "", false) === nothing
        finally
            run.status = Kaimon.RUN_PASSED
        end
        @test Kaimon._run_scope("", "gpu") == "full suite, profile gpu"
        @test Kaimon._run_scope("io", "") == "\"io\""
    end

    @testset "run_tests asks before running an unlisted project's tests" begin
        dir = _profile_project(toml)
        write(joinpath(dir, "test", "runtests.jl"), "error(\"must not run\")\n")
        withenv("XDG_CONFIG_HOME" => mktempdir()) do
            # Not in the allowed list, no connected session, and no client to ask.
            resp = Kaimon.run_tests_tool.handler(Dict("project_path" => dir))
            @test occursin("isn't in the allowed list", resp)

            # Allowed: it gets as far as resolving the profile.
            Kaimon.allow_project!(dir)
            resp = Kaimon.run_tests_tool.handler(Dict("project_path" => dir, "profile" => "cuda"))
            @test occursin("No test profile \"cuda\"", resp)
        end
    end

    @testset "a profile reaches the test subprocess" begin
        if get(ENV, "CI", "") == "true"
            @test_skip "profile spawn (spawns a sub-subprocess; skipped in CI)"
        else
            dir = _profile_project(toml)
            out = joinpath(dir, "seen.txt")
            write(joinpath(dir, "test", "runtests.jl"), """
            using Test
            open($(repr(out)), "w") do io
                for k in ("SHARED", "OVERRIDDEN", "BACKEND", "HSA_OVERRIDE_GFX_VERSION",
                          "KAIMON_TEST_PROFILE", "KAIMON_TEST_RUN_ID")
                    println(io, k, "=", get(ENV, k, "<unset>"))
                end
                println(io, "ARGS=", join(ARGS, ","))
                println(io, "threads=", Threads.nthreads())
            end
            @testset "profiled" begin
                @test true
            end
            """)
            profile = Kaimon.resolve_test_profile(dir, "gpu")
            run = withenv("HSA_OVERRIDE_GFX_VERSION" => "10.3.0") do
                Kaimon.spawn_test_run(dir; pattern = "profiled", profile)
            end
            deadline = time() + 300
            while (!run.reader_done || run.status == Kaimon.RUN_RUNNING) && time() < deadline
                sleep(0.25)
            end
            @test run.status == Kaimon.RUN_PASSED
            @test run.profile == "gpu"
            @test occursin("Profile: gpu", Kaimon.format_test_summary(run))
            seen = Dict(split(l, "="; limit = 2) for l in readlines(out))
            @test seen["SHARED"] == "base"
            @test seen["OVERRIDDEN"] == "gpu"
            @test seen["BACKEND"] == "rocm"
            @test seen["HSA_OVERRIDE_GFX_VERSION"] == "<unset>"
            @test seen["KAIMON_TEST_PROFILE"] == "gpu"
            @test seen["KAIMON_TEST_RUN_ID"] == string(run.id)
            @test seen["ARGS"] == "profiled,gpu"
            @test seen["threads"] == "2"
        end
    end
end
