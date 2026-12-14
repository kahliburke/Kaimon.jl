# A gate exits promptly on SIGTERM, from both message-loop modes, idle or with a request still
# running. The exit runs the gate's `atexit` cleanup inside libuv's own loop, where nothing may
# wait on libuv; a regression there shows as a process that never exits.

using Test
using KaimonGate, Serialization, Sockets

const KG = KaimonGate
const ZMQ = KG.ZMQ
include("child_julia.jl")

_free_port() = (s = Sockets.listen(Sockets.localhost, 0); p = Int(getsockname(s)[2]); close(s); p)

function _ping(d)
    io = IOBuffer(); serialize(io, (type = :ping,))
    ZMQ.send(d, UInt8[0x01]; more = true); ZMQ.send(d, take!(io))
    parts = [KG._recv_within(d, 5.0)]
    while d.rcvmore; push!(parts, KG._zmq_recv(d)); end
    return deserialize(IOBuffer(parts[end])).type === :pong
end

# A regression keeps the process alive indefinitely, while a loaded CI runner can take several
# seconds to run the exit hooks, so the limit is generous. The in-flight eval outlasts it, so an
# exit that waits for the eval still fails.
const EXIT_LIMIT = 30.0
const INFLIGHT_EVAL = "sleep(120); 1"

"""
Spawn a TCP gate, exercise it, SIGTERM it. Returns `(; stage, seconds, log)`: `stage` is
`:exited`, `:no_boot` (no pong before the boot deadline) or `:no_exit` (still running
`EXIT_LIMIT` seconds after SIGTERM); `log` is the gate's stderr.
"""
function _sigterm_exit(; owner_wake::Bool, inflight::Bool)
    port, stream_port = _free_port(), _free_port()
    boot = """
    using KaimonGate
    KaimonGate.serve(mode = :tcp, host = "127.0.0.1", port = $port, stream_port = $stream_port,
                     force = true, allow_mirror = false, spawned_by = "test")
    t = KaimonGate._gate_task(); t === nothing ? (while true; sleep(3600); end) : wait(t)
    """
    env = copy(ENV)
    env["KAIMON_GATE_MIRROR_REPL"] = "0"; env["JULIA_PROJECT"] = ""
    env["KAIMON_GATE_OWNER_WAKE"] = owner_wake ? "1" : "0"
    errlog = tempname()
    p = run(pipeline(Cmd(`$(child_julia()) -t 2,1 -e $boot`; env);
                     stdout = devnull, stderr = errlog); wait = false)
    ctx = ZMQ.Context()
    d = ZMQ.Socket(ctx, ZMQ.DEALER); d.linger = 0
    ZMQ.connect(d, "tcp://127.0.0.1:$port")
    result(stage, seconds = NaN) =
        (; stage, seconds, log = isfile(errlog) ? read(errlog, String) : "")
    try
        up = false
        deadline = time() + 120
        while !up && time() < deadline && !process_exited(p)
            up = try _ping(d) catch; false end
        end
        up || return result(:no_boot)
        for _ in 1:20; _ping(d); end
        if inflight
            io = IOBuffer(); serialize(io, (type = :eval, code = INFLIGHT_EVAL))
            ZMQ.send(d, UInt8[0x02]; more = true); ZMQ.send(d, take!(io))
            sleep(1.0)
        end
        kill(p)
        t0 = time()
        while !process_exited(p) && time() - t0 < EXIT_LIMIT
            sleep(0.05)
        end
        return process_exited(p) ? result(:exited, time() - t0) : result(:no_exit)
    finally
        process_exited(p) || kill(p, 9)
        close(d); close(ctx)
        rm(errlog; force = true)
    end
end

@testset "gate exits on SIGTERM" begin
    if Sys.iswindows()
        @test_skip "SIGTERM is TerminateProcess on Windows; there is no atexit path to test"
    else
        for owner_wake in (false, true), inflight in (false, true)
            r = _sigterm_exit(; owner_wake, inflight)
            if r.stage !== :exited
                @info "SIGTERM case failed" owner_wake inflight r.stage gate_stderr = Text(r.log)
            end
            # The case is part of the compared value so a failure names it.
            @test (; owner_wake, inflight, stage = r.stage) == (; owner_wake, inflight, stage = :exited)
        end
    end
end
