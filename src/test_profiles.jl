# ── Test profiles ─────────────────────────────────────────────────────────────
# How a project's test subprocess is launched beyond the project's launch recipe: environment
# variables, threads, Julia flags and extra ARGS for runtests.jl. Declared in the project's own
# `kaimon.toml`, so an agent selects a profile by name and never writes environment or flags
# itself. A profile in the repo carries the same trust as the runtests.jl it configures.

"""
    TestProfile

Launch settings for one kind of test run. `name` is `""` for the project's defaults (the
`[test]` table), which every run starts from.

- `env`: variables set in the subprocess, overriding Kaimon's own environment.
- `unset_env`: variables removed from the subprocess environment.
- `threads`: the `--threads` value. Empty leaves Julia's default.
- `flags`: extra Julia command-line flags.
- `args`: extra `ARGS` for runtests.jl, after the pattern when one is given.
"""
struct TestProfile
    name::String
    env::Dict{String,String}
    unset_env::Vector{String}
    threads::String
    flags::Vector{String}
    args::Vector{String}
end

TestProfile(name::AbstractString = "") =
    TestProfile(String(name), Dict{String,String}(), String[], "", String[], String[])

_string_list(v) = v isa AbstractVector ? String[string(x) for x in v] :
                  v === nothing ? String[] : String[string(v)]

function _parse_test_profile(name::AbstractString, raw::AbstractDict)::TestProfile
    TestProfile(
        String(name),
        _parse_env(get(raw, "env", nothing)),
        _string_list(get(raw, "unset_env", nothing)),
        string(get(raw, "threads", "")),
        _string_list(get(raw, "flags", nothing)),
        _string_list(get(raw, "args", nothing)),
    )
end

"""
    overlay_test_profile(base, p) -> TestProfile

`p` over the project defaults `base`: `env` merges per variable, `unset_env` accumulates, and
`threads`, `flags` and `args` are replaced when `p` sets them. A variable `p` unsets is also
dropped from the defaults' `env`, so a profile can remove what `[test]` sets.
"""
function overlay_test_profile(base::TestProfile, p::TestProfile)
    pick(o, b) = isempty(o) ? b : o
    inherited = filter(kv -> !(first(kv) in p.unset_env), base.env)
    TestProfile(
        p.name,
        merge(inherited, p.env),
        unique!(vcat(base.unset_env, p.unset_env)),
        pick(p.threads, base.threads),
        pick(p.flags, base.flags),
        pick(p.args, base.args),
    )
end

"""
    load_test_profiles(project_path) -> (defaults::TestProfile, profiles::Dict{String,TestProfile})

Read `[test]` and its `[test.profiles.<name>]` tables from the project's `kaimon.toml`.

```toml
[test]
env = { JULIA_NUM_PRECOMPILE_TASKS = "4" }   # every run

[test.profiles.gpu]
env = { MYPKG_GPU = "rocm" }
unset_env = ["HSA_OVERRIDE_GFX_VERSION"]
threads = "8"
flags = ["--check-bounds=yes"]
args = ["gpu"]
```
"""
function load_test_profiles(project_path::AbstractString)
    defaults = TestProfile()
    profiles = Dict{String,TestProfile}()
    path = joinpath(String(project_path), "kaimon.toml")
    isfile(path) || return defaults, profiles
    raw = try
        get(TOML.parsefile(path), "test", nothing)
    catch e
        @warn "Failed to parse [test] from $path" exception = e
        return defaults, profiles
    end
    raw isa AbstractDict || return defaults, profiles
    defaults = _parse_test_profile("", raw)
    named = get(raw, "profiles", nothing)
    if named isa AbstractDict
        for (name, p) in named
            p isa AbstractDict || continue
            profiles[String(name)] = overlay_test_profile(defaults, _parse_test_profile(name, p))
        end
    end
    return defaults, profiles
end

"""
    resolve_test_profile(project_path, name) -> Union{TestProfile,String}

The profile a run uses: the named one, or the project's defaults for `name == ""`. An unknown
name returns an error message listing the profiles the project defines.
"""
function resolve_test_profile(project_path::AbstractString, name::AbstractString)
    defaults, profiles = load_test_profiles(project_path)
    isempty(name) && return defaults
    p = get(profiles, String(name), nothing)
    p === nothing || return p
    known = isempty(profiles) ? "it defines none" : "it defines: " * join(sort!(collect(keys(profiles))), ", ")
    return "No test profile \"$name\" in $(joinpath(project_path, "kaimon.toml")) " *
           "([test.profiles.$name]); $known."
end

"""Apply a profile's variables to a subprocess environment."""
function apply_test_profile_env!(env::AbstractDict, p::TestProfile)
    for k in p.unset_env
        delete!(env, k)
    end
    merge!(env, p.env)
    return env
end

"""A profile's Julia flags as a command fragment."""
test_profile_flags(p::TestProfile) =
    Cmd(vcat(isempty(p.threads) ? String[] : ["--threads=$(p.threads)"], p.flags))
