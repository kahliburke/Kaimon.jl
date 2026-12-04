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

"""Block the calling task while indexing is paused."""
function wait_while_paused()
    _INDEX_PAUSED[] || return nothing
    lock(_INDEX_PAUSE_COND) do
        while _INDEX_PAUSED[]
            wait(_INDEX_PAUSE_COND)
        end
    end
    return nothing
end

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

"""
    with_index_slot(f)

Run `f` once indexing isn't paused and one of the [`index_concurrency`](@ref) slots is free.
"""
function with_index_slot(f)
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
    try
        return f()
    finally
        Threads.atomic_sub!(_INDEX_ACTIVE, 1)
        acquired && Base.release(slots)
    end
end

"""
    indexing_status() -> NamedTuple

`paused`, `active` (syncs holding a slot, stopped between chunks when paused), `waiting`
(syncs queued for a slot or a resume) and `concurrency`.
"""
indexing_status() = (paused = indexing_paused(), active = _INDEX_ACTIVE[],
                     waiting = _INDEX_WAITING[], concurrency = index_concurrency())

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
