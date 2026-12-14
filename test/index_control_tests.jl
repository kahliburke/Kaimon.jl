using ReTest
using Kaimon

@testset "Indexing pause and concurrency" begin
    # Fresh slots of a known size for these tests; restored afterwards.
    saved_slots = Kaimon._INDEX_SLOTS[]
    Kaimon.resume_indexing!()

    @testset "a pause holds waiting tasks until resumed" begin
        Kaimon.pause_indexing!()
        @test Kaimon.indexing_paused()
        passed = Threads.Atomic{Bool}(false)
        t = @async (Kaimon.wait_while_paused(); passed[] = true)
        yield(); sleep(0.05)
        @test !passed[] && !istaskdone(t)
        Kaimon.resume_indexing!()
        wait(t)
        @test passed[]
        @test !Kaimon.indexing_paused()
        Kaimon.wait_while_paused()   # returns at once when not paused
    end

    @testset "at most the slot count of syncs run at once" begin
        Kaimon._INDEX_SLOTS[] = Base.Semaphore(2)
        running = Threads.Atomic{Int}(0)
        peak = Threads.Atomic{Int}(0)
        gate = Channel{Nothing}(Inf)
        tasks = [@async Kaimon.with_index_slot() do
                     n = Threads.atomic_add!(running, 1) + 1
                     Threads.atomic_max!(peak, n)
                     take!(gate)
                     Threads.atomic_sub!(running, 1)
                 end for _ in 1:5]
        yield(); sleep(0.05)
        s = Kaimon.indexing_status()
        @test s.active == 2 && s.waiting == 3
        @test occursin("Indexing 2 of up to", Kaimon.indexing_status_text(s))
        foreach(_ -> put!(gate, nothing), 1:5)
        foreach(wait, tasks)
        @test peak[] == 2
        @test Kaimon.indexing_status().active == 0
    end

    @testset "a paused queue starts nothing until resumed" begin
        Kaimon._INDEX_SLOTS[] = Base.Semaphore(2)
        Kaimon.pause_indexing!()
        started = Threads.Atomic{Int}(0)
        tasks = [@async Kaimon.with_index_slot(() -> Threads.atomic_add!(started, 1)) for _ in 1:3]
        yield(); sleep(0.05)
        @test started[] == 0
        s = Kaimon.indexing_status()
        @test s.paused && s.waiting == 3
        @test occursin("3 waiting", Kaimon.indexing_status_text(s))
        Kaimon.resume_indexing!()
        foreach(wait, tasks)
        @test started[] == 3
        @test Kaimon.indexing_status().waiting == 0
    end

    @testset "a cancelled sync stops at its next checkpoint, paused or not" begin
        Kaimon._INDEX_SLOTS[] = Base.Semaphore(3)
        steps = Threads.Atomic{Int}(0)
        sync(name) = @async try
            Kaimon.with_index_slot(; name) do
                while true
                    Kaimon.wait_while_paused()
                    Threads.atomic_add!(steps, 1)
                    sleep(0.01)
                end
            end
        catch e
            e
        end
        doomed, other = sync("doomed"), sync("other")
        yield(); sleep(0.05)
        @test Kaimon.cancel_index_jobs!("doomed"; wait = 5) == 1
        @test istaskdone(doomed)
        @test fetch(doomed) isa Kaimon.IndexCancelled
        @test !istaskdone(other)
        @test [j.name for j in Kaimon.indexing_status().jobs] == ["other"]

        # A paused sync is released by the cancel rather than held until a resume.
        Kaimon.pause_indexing!()
        yield(); sleep(0.05)
        @test Kaimon.cancel_index_jobs!("other"; wait = 5) == 1
        @test fetch(other) isa Kaimon.IndexCancelled
        Kaimon.resume_indexing!()
        @test Kaimon.cancel_index_jobs!("nothing running") == 0
        @test isempty(Kaimon._CANCELLED_INDEX_JOBS)
    end

    @testset "running syncs are listed with their phase and progress" begin
        Kaimon._INDEX_SLOTS[] = Base.Semaphore(2)
        gate = Channel{Nothing}(Inf)
        reported = Channel{Nothing}(Inf)
        t = @async Kaimon.with_index_slot(; name = "alpha") do
            Kaimon.index_progress!("embedding"; done = 3, total = 10)
            put!(reported, nothing)
            take!(gate)
        end
        take!(reported)
        s = Kaimon.indexing_status()
        @test length(s.jobs) == 1
        j = only(s.jobs)
        @test j.name == "alpha" && j.done == 3 && j.total == 10
        @test Kaimon.index_job_phase(j) == "embedding 3/10 files"
        report = Kaimon.indexing_report(s)
        @test occursin("alpha: embedding 3/10 files", report)
        @test occursin("alpha", Kaimon.qdrant_indexing_tool.handler(Dict{String,Any}()))
        put!(gate, nothing)
        wait(t)
        @test isempty(Kaimon.indexing_status().jobs)
        Kaimon.index_progress!("outside a slot")    # no sync to update: does nothing
        @test Kaimon._elapsed_label(45) == "45s"
        @test Kaimon._elapsed_label(130) == "2m10s"
        @test Kaimon._elapsed_label(3900) == "1h05m"
    end

    @testset "a project is queued once until its sync ends" begin
        p = "/tmp/kaimon-claim-test-$(getpid())"
        @test Kaimon._claim_reindex!(p)
        @test !Kaimon._claim_reindex!(p)
        lock(() -> delete!(Kaimon._REINDEX_IN_PROGRESS, p), Kaimon._REINDEX_LOCK)
        @test Kaimon._claim_reindex!(p)
        lock(() -> delete!(Kaimon._REINDEX_IN_PROGRESS, p), Kaimon._REINDEX_LOCK)
    end

    @testset "qdrant_indexing pauses, and index requests are refused while paused" begin
        call(args) = Kaimon.qdrant_indexing_tool.handler(args)
        @test occursin("Indexing paused", call(Dict("action" => "pause")))
        @test occursin("Indexing paused", call(Dict{String,Any}()))
        @test occursin("Indexing is paused", Kaimon.qdrant_sync_index_tool.handler(Dict{String,Any}()))
        @test occursin("Indexing is paused", Kaimon.qdrant_index_project_tool.handler(Dict{String,Any}()))
        @test occursin("idle", call(Dict("action" => "resume")))
        @test Kaimon._paused_refusal() === nothing
        @test startswith(call(Dict("action" => "stop")), "Error")
    end

    Kaimon.resume_indexing!()
    Kaimon._INDEX_SLOTS[] = saved_slots
end
