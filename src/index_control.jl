# ── Indexing control: pause and concurrency ──────────────────────────────────
# Every path that builds or syncs a project's index (the startup sync, syncs triggered by
# connects and file changes, the periodic headless sync, the index tools and the Collection
# Manager) takes one of a few slots, so only that many projects embed at once. A pause holds
# syncs that haven't started and stops running ones between chunks; resuming continues them
# where they stopped. Search embeds its query outside both, so it never waits on indexing.

const _INDEX_CONCURRENCY = _env_setting("KAIMON_INDEX_CONCURRENCY", 2)
const _INDEX_START_PAUSED = _env_setting("KAIMON_INDEX_PAUSED", false)

const _INDEX_PAUSED = Threads.Atomic{Bool}(false)
const _INDEX_PAUSE_COND = Threads.Condition()
const _INDEX_SLOTS = Ref{Union{Base.Semaphore,Nothing}}(nothing)
const _INDEX_SLOTS_LOCK = ReentrantLock()
const _INDEX_ACTIVE = Threads.Atomic{Int}(0)    # syncs holding a slot
const _INDEX_WAITING = Threads.Atomic{Int}(0)   # syncs waiting for a slot or for a resume

"""Whether indexing is paused."""
indexing_paused() = _INDEX_PAUSED[]

"""
    pause_indexing!()

Hold all indexing: syncs that haven't started wait, and running ones stop before their next
chunk. Search is unaffected. Lasts until [`resume_indexing!`](@ref) or the server stops.
"""
function pause_indexing!()
    lock(_INDEX_PAUSE_COND) do
        _INDEX_PAUSED[] = true
    end
    return nothing
end

"""Resume indexing paused by [`pause_indexing!`](@ref); held syncs continue where they stopped."""
function resume_indexing!()
    lock(_INDEX_PAUSE_COND) do
        _INDEX_PAUSED[] = false
        notify(_INDEX_PAUSE_COND)
    end
    return nothing
end

"""
Block the calling task while indexing is paused, then throw [`IndexCancelled`](@ref) if the
calling sync has been cancelled (which also ends the wait). Syncs call this between files and
chunks.
"""
function wait_while_paused()
    if _INDEX_PAUSED[]
        lock(_INDEX_PAUSE_COND) do
            while _INDEX_PAUSED[] && !_index_job_cancelled()
                wait(_INDEX_PAUSE_COND)
            end
        end
    end
    _index_job_cancelled() && throw(IndexCancelled(_current_index_job().name))
    return nothing
end

"Thrown inside a sync cancelled with [`cancel_index_jobs!`](@ref)."
struct IndexCancelled <: Exception
    name::String
end
Base.showerror(io::IO, e::IndexCancelled) = print(io, "indexing of ", e.name, " was cancelled")

"""The number of projects that may index at once (`KAIMON_INDEX_CONCURRENCY`, at least 1)."""
index_concurrency() = max(1, _INDEX_CONCURRENCY[])

function _index_slots()
    s = _INDEX_SLOTS[]
    s === nothing || return s
    lock(_INDEX_SLOTS_LOCK) do
        _INDEX_SLOTS[] === nothing && (_INDEX_SLOTS[] = Base.Semaphore(index_concurrency()))
        _INDEX_SLOTS[]
    end
end

# ── Running syncs ───────────────────────────────────────────────────────────
# Each sync holding a slot has a record of what it is doing, for the Search tab and the
# qdrant_indexing tool. The sync's task finds its own record in task-local storage, so the
# indexer reports progress with `index_progress!` without passing it down.

mutable struct IndexJob
    name::String
    phase::String
    done::Int
    total::Int
    const started::Float64
end

const _INDEX_JOBS = IndexJob[]
const _INDEX_JOBS_LOCK = ReentrantLock()

"""
    index_progress!(phase; done=0, total=0)

Record what the calling sync is doing (`phase`, and `done` of `total` files when it counts).
Does nothing outside [`with_index_slot`](@ref).
"""
function index_progress!(phase::AbstractString; done::Integer = 0, total::Integer = 0)
    job = get(task_local_storage(), :kaimon_index_job, nothing)
    job === nothing && return nothing
    job.phase = String(phase)
    job.done = done
    job.total = total
    return nothing
end

"""
    with_index_slot(f; name="")

Run `f` once indexing isn't paused and one of the [`index_concurrency`](@ref) slots is free.
While it runs, the sync shows as `name` in [`indexing_status`](@ref).
"""
function with_index_slot(f; name::AbstractString = "")
    slots = _index_slots()
    Threads.atomic_add!(_INDEX_WAITING, 1)
    acquired = false
    try
        wait_while_paused()
        Base.acquire(slots)
        acquired = true
    finally
        Threads.atomic_sub!(_INDEX_WAITING, 1)
    end
    Threads.atomic_add!(_INDEX_ACTIVE, 1)
    job = IndexJob(isempty(name) ? "index" : String(name), "starting", 0, 0, time())
    lock(() -> push!(_INDEX_JOBS, job), _INDEX_JOBS_LOCK)
    try
        return task_local_storage(f, :kaimon_index_job, job)
    finally
        lock(_INDEX_JOBS_LOCK) do
            filter!(j -> j !== job, _INDEX_JOBS)
            delete!(_CANCELLED_INDEX_JOBS, job)
        end
        Threads.atomic_sub!(_INDEX_ACTIVE, 1)
        acquired && Base.release(slots)
    end
end

const _CANCELLED_INDEX_JOBS = Base.IdSet{IndexJob}()

_current_index_job() = get(task_local_storage(), :kaimon_index_job, nothing)

"Whether the sync running on this task has been cancelled."
function _index_job_cancelled()
    job = _current_index_job()
    job === nothing && return false
    return lock(() -> job in _CANCELLED_INDEX_JOBS, _INDEX_JOBS_LOCK)
end

"""
    cancel_index_jobs!(name; wait=0) -> Int

Cancel the running syncs shown as `name`: each stops at its next file or chunk, paused or not,
with [`IndexCancelled`](@ref). With `wait > 0`, return once they have stopped or after `wait`
seconds. Returns how many were running. A sync still waiting for a slot is not affected.
"""
function cancel_index_jobs!(name::AbstractString; wait::Real = 0)
    running(j) = j.name == name
    n = lock(_INDEX_JOBS_LOCK) do
        jobs = filter(running, _INDEX_JOBS)
        foreach(j -> push!(_CANCELLED_INDEX_JOBS, j), jobs)
        length(jobs)
    end
    n == 0 && return 0
    lock(() -> notify(_INDEX_PAUSE_COND), _INDEX_PAUSE_COND)
    deadline = time() + wait
    while time() < deadline && lock(() -> any(running, _INDEX_JOBS), _INDEX_JOBS_LOCK)
        sleep(0.1)
    end
    return n
end

"""
    indexing_status() -> NamedTuple

`paused`, `active` (syncs holding a slot, stopped between chunks when paused), `waiting`
(syncs queued for a slot or a resume), `concurrency`, and `jobs`: the running syncs, oldest
first, each with `name`, `phase`, `done`, `total` and `elapsed` seconds.
"""
function indexing_status()
    now_t = time()
    jobs = lock(_INDEX_JOBS_LOCK) do
        [(name = j.name, phase = j.phase, done = j.done, total = j.total,
          elapsed = now_t - j.started) for j in _INDEX_JOBS]
    end
    return (paused = indexing_paused(), active = _INDEX_ACTIVE[], waiting = _INDEX_WAITING[],
            concurrency = index_concurrency(), jobs = jobs)
end

"""What a running sync is doing, e.g. `embedding 34/120 files`."""
index_job_phase(j) = j.total > 0 ? "$(j.phase) $(j.done)/$(j.total) files" : j.phase

"""Elapsed seconds as `45s`, `2m10s` or `1h05m`."""
function _elapsed_label(s::Real)
    s = round(Int, s)
    s < 60 && return "$(s)s"
    s < 3600 && return "$(s ÷ 60)m$(lpad(s % 60, 2, '0'))s"
    return "$(s ÷ 3600)h$(lpad((s % 3600) ÷ 60, 2, '0'))m"
end

"""[`indexing_status_text`](@ref) followed by a line for each running sync."""
function indexing_report(s = indexing_status())
    lines = [indexing_status_text(s)]
    for j in s.jobs
        push!(lines, "  $(j.name): $(index_job_phase(j)), $(_elapsed_label(j.elapsed))")
    end
    return join(lines, "\n")
end

"""The reply an index or sync request gets while indexing is paused, else `nothing`."""
_paused_refusal() = indexing_paused() ?
    "⏸ Indexing is paused. Resume it with qdrant_indexing(action=\"resume\") or [P] on the TUI Search tab." :
    nothing

"""A one-line description of [`indexing_status`](@ref)."""
function indexing_status_text(s = indexing_status())
    busy = s.active + s.waiting
    queue = s.waiting > 0 ? ", $(s.waiting) waiting" : ""
    if s.paused
        busy == 0 ? "Indexing paused." :
            "Indexing paused: $(s.active) sync$(s.active == 1 ? "" : "s") held mid-run$queue."
    else
        busy == 0 ? "Indexing idle (up to $(s.concurrency) projects at a time)." :
            "Indexing $(s.active) of up to $(s.concurrency) projects$queue."
    end
end

# ── Reindex after file changes: quiet period and maximum wait ────────────────
# A session reports each save. Its project is reindexed once its files have been quiet for
# `quiet` seconds, or `max_wait` seconds after the first unsynced change when edits never stop
# (0: no cap). Kept in search.json under "auto_reindex"; the environment variables override it.
# Cached because the TUI checks it every frame; `set_reindex_timing!` updates both.

const REINDEX_QUIET_DEFAULT = 30
const REINDEX_MAX_WAIT_DEFAULT = 300
const REINDEX_QUIET_STEPS = [5, 10, 15, 30, 60, 120, 300]
const REINDEX_MAX_WAIT_STEPS = [60, 120, 300, 600, 1800, 0]   # 0 = no cap
const _REINDEX_TIMING = Ref{Union{Nothing,@NamedTuple{quiet::Int, max_wait::Int}}}(nothing)

_reindex_quiet_env() = !isempty(strip(get(ENV, "KAIMON_REINDEX_QUIET", "")))
_reindex_max_wait_env() = !isempty(strip(get(ENV, "KAIMON_REINDEX_MAX_WAIT", "")))

function _load_reindex_timing()
    quiet = _setting_int(search_setting("auto_reindex", "quiet_seconds", "KAIMON_REINDEX_QUIET",
                                        REINDEX_QUIET_DEFAULT), REINDEX_QUIET_DEFAULT)
    max_wait = _setting_int(search_setting("auto_reindex", "max_wait_seconds", "KAIMON_REINDEX_MAX_WAIT",
                                           REINDEX_MAX_WAIT_DEFAULT), REINDEX_MAX_WAIT_DEFAULT)
    return (quiet = max(1, quiet), max_wait = max(0, max_wait))
end

"""
    reindex_timing() -> (quiet, max_wait)

Seconds without a file change before a project is reindexed (`auto_reindex.quiet_seconds`,
`KAIMON_REINDEX_QUIET`, default 30), and the longest a change waits while edits continue
(`auto_reindex.max_wait_seconds`, `KAIMON_REINDEX_MAX_WAIT`, default 300; 0 for no cap).
"""
function reindex_timing()
    t = _REINDEX_TIMING[]
    t === nothing || return t
    return _REINDEX_TIMING[] = _load_reindex_timing()
end

"""Read the reindex timing again from search.json and the environment."""
reload_reindex_timing!() = (_REINDEX_TIMING[] = _load_reindex_timing())

"""
    set_reindex_timing!(; quiet, max_wait)

Save the given values to search.json and use them from now on. A value whose environment variable
is set is saved but the environment still decides it.
"""
function set_reindex_timing!(; quiet::Union{Int,Nothing} = nothing, max_wait::Union{Int,Nothing} = nothing)
    config = load_search_config()
    sec = get(config, "auto_reindex", nothing)
    sec isa AbstractDict || (sec = Dict{String,Any}())
    quiet === nothing || (sec["quiet_seconds"] = max(1, quiet))
    max_wait === nothing || (sec["max_wait_seconds"] = max(0, max_wait))
    config["auto_reindex"] = sec
    save_search_config(config)
    return reload_reindex_timing!()
end

"""
    reindex_due(now_t, last_change, first_change; quiet, max_wait) -> Bool

Whether a project with unsynced changes should be reindexed now.
"""
reindex_due(now_t::Real, last_change::Real, first_change::Real; quiet::Real, max_wait::Real) =
    now_t - last_change >= quiet || (max_wait > 0 && now_t - first_change >= max_wait)

"""
    _step_setting(steps, current, dir) -> Int

The next value in `steps` after `current` (`dir = 1`) or before it (`dir = -1`), wrapping at
the ends. A `current` that isn't a step moves to the nearest step in that direction. `0` in the
steps means "off" and sorts last.
"""
function _step_setting(steps::Vector{Int}, current::Int, dir::Int)
    key(v) = v == 0 ? typemax(Int) : v
    i = findfirst(==(current), steps)
    if i === nothing
        k = key(current)
        i = dir > 0 ? findfirst(v -> key(v) > k, steps) : findlast(v -> key(v) < k, steps)
        return steps[something(i, dir > 0 ? 1 : length(steps))]
    end
    return steps[mod1(i + dir, length(steps))]
end

"""Seconds as a short label: `45s`, `5m`, `90s`, `off` for 0."""
function _duration_label(s::Int)
    s == 0 && return "off"
    s >= 60 && s % 60 == 0 && return "$(s ÷ 60)m"
    return "$(s)s"
end
