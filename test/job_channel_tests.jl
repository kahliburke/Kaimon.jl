using ReTest
using Kaimon
using Dates
using Sockets
using JSON

# Job-finished notices: finding the client process behind an MCP connection, and the
# channel bridge (bin/kaimon_channel.jl) that forwards events into a Claude Code session.
@testset "Job channel" begin

    @testset "host:port parsing" begin
        @test Kaimon._split_host_port("127.0.0.1:2828") == ("127.0.0.1", 2828)
        @test Kaimon._split_host_port("[::1]:51234") == ("::1", 51234)
        @test Kaimon._split_host_port("nohost")[2] === nothing
        @test Kaimon._is_loopback("127.0.0.1")
        @test Kaimon._is_loopback("::1")
        @test !Kaimon._is_loopback("10.0.0.4")
    end

    @testset "lsof output → client pid" begin
        out = """
        p100
        f10
        n127.0.0.1:2828->127.0.0.1:51000
        p200
        f17
        n127.0.0.1:51000->127.0.0.1:2828
        p300
        f4
        n[::1]:51000->[::1]:9999
        """
        @test Kaimon._pid_from_lsof(out, 51000, 2828) == 200
        # The server's own end of the connection is never the answer.
        @test Kaimon._pid_from_lsof(out, 2828, 51000; exclude = 100) === nothing
        @test Kaimon._pid_from_lsof(out, 51000, 9999) == 300
        @test Kaimon._pid_from_lsof(out, 51001, 2828) === nothing
    end

    @testset "/proc/net/tcp → socket inode" begin
        # 51000 = 0xC738, 2828 = 0x0B0C
        text = """
          sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode
           0: 0100007F:0B0C 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 11111 1
           1: 0100007F:0B0C 0100007F:C738 01 00000000:00000000 00:00000000 00000000  1000        0 22222 1
           2: 0100007F:C738 0100007F:0B0C 01 00000000:00000000 00:00000000 00000000  1000        0 33333 1
        """
        @test Kaimon._inode_from_proc_net_tcp(text, 51000, 2828) == "33333"
        @test Kaimon._inode_from_proc_net_tcp(text, 51001, 2828) === nothing
    end

    @testset "GetExtendedTcpTable rows → client pid" begin
        be16(p) = UInt8[p >> 8, p & 0xff, 0, 0]
        le32(x) = reinterpret(UInt8, [htol(UInt32(x))])
        v4row(lp, rp, pid) = vcat(le32(5), le32(0x0100007f), be16(lp), le32(0x0100007f),
                                  be16(rp), le32(pid))
        v4 = vcat(le32(2), v4row(2828, 51000, 100), v4row(51000, 2828, 200))
        @test length(v4) == 4 + 2 * 24
        @test Kaimon._pid_from_tcp_table(v4, Kaimon._AF_INET, 51000, 2828) == 200
        @test Kaimon._pid_from_tcp_table(v4, Kaimon._AF_INET, 2828, 51000; exclude = 100) === nothing
        @test Kaimon._pid_from_tcp_table(v4, Kaimon._AF_INET, 51001, 2828) === nothing

        loop6 = vcat(zeros(UInt8, 15), UInt8[1])
        v6row(lp, rp, pid) = vcat(loop6, le32(0), be16(lp), loop6, le32(0), be16(rp),
                                  le32(5), le32(pid))
        v6 = vcat(le32(1), v6row(51000, 2828, 300))
        @test length(v6) == 4 + 56
        @test Kaimon._pid_from_tcp_table(v6, Kaimon._AF_INET6, 51000, 2828) == 300
        # A truncated table is read only as far as it goes.
        @test Kaimon._pid_from_tcp_table(v6[1:40], Kaimon._AF_INET6, 51000, 2828) === nothing
    end

    if Sys.isapple() || Sys.islinux() || Sys.iswindows()
        @testset "client pid of a live loopback connection" begin
            server = listen(Sockets.localhost, 0)
            port = Int(getsockname(server)[2])
            julia = joinpath(Sys.BINDIR, Base.julia_exename())
            script = "using Sockets; s = connect($port); readline(s)"
            proc = run(pipeline(`$julia --startup-file=no -e $script`; stderr = devnull);
                       wait = false)
            try
                conn = accept(server)
                peer_port = Int(getpeername(conn)[2])
                @test Kaimon.client_pid_for_connection(peer_port, port) == getpid(proc)
                close(conn)
            finally
                kill(proc)
                close(server)
            end
        end
    end

    # ── The bridge, end to end ────────────────────────────────────────────────

    julia = joinpath(Sys.BINDIR, Base.julia_exename())
    fake_client = 4_000_000 + rand(1:99_999)   # stands in for the Claude Code pid
    root = Kaimon.job_channel_root()
    dir = joinpath(root, string(fake_client))

    function readline_within(io, secs)
        t = @async readline(io)
        timedwait(() -> istaskdone(t), secs) == :ok || return nothing
        return fetch(t)
    end

    # A registration left by a bridge that was killed (its pid no longer exists) is removed
    # when the next bridge starts.
    stale = joinpath(root, "123")
    mkpath(stale)
    write(joinpath(stale, "bridge.json"), """{"bridge_pid":$(2^30)}""")

    proc = open(setenv(`$julia --startup-file=no $(Kaimon.job_channel_script()) $root`,
                       merge(Dict(ENV), Dict("CLAUDE_PID" => string(fake_client),
                                             "CLAUDE_CODE_SESSION_ID" => "sess-1",
                                             "KAIMON_CHANNEL_DELIVERY" => "channel"))),
                "r+")
    try
        @testset "bridge registers and answers the handshake" begin
            @test timedwait(() -> isfile(joinpath(dir, "bridge.json")), 30.0) == :ok
            @test Kaimon.job_channel_dir(fake_client) == dir
            Sys.isunix() && @test !isdir(stale)

            # A newer protocol's probe is refused, so the client falls back to initialize.
            println(proc, """{"jsonrpc":"2.0","id":"probe","method":"server/discover","params":{}}""")
            r = JSON.parse(readline_within(proc, 30.0))
            @test r["id"] == "probe" && haskey(r, "error")

            println(proc, """{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"t","version":"0"}}}""")
            r = JSON.parse(readline_within(proc, 30.0))
            @test r["id"] == 0
            @test r["result"]["protocolVersion"] == "2025-11-25"
            @test haskey(r["result"]["capabilities"]["experimental"], "claude/channel")
            println(proc, """{"jsonrpc":"2.0","method":"notifications/initialized"}""")
        end

        @testset "a finished eval reaches the bridge as a channel notification" begin
            sid = "job-channel-test-session"
            lock(() -> (Kaimon._SESSION_CLIENT_PID[sid] = fake_client), Kaimon._SESSION_CLIENT_LOCK)
            @test Kaimon.notify_eval_finished(sid, "abcd1234", :completed, "MyProj", 42.25,
                                              "line one\nline \"two\"")
            line = readline_within(proc, 30.0)
            @test line !== nothing
            n = JSON.parse(line)
            @test n["method"] == "notifications/claude/channel"
            @test n["params"]["meta"]["kind"] == "ex"
            @test n["params"]["meta"]["id"] == "abcd1234"
            @test n["params"]["meta"]["status"] == "completed"
            @test occursin("check_eval(eval_id=\"abcd1234\")", n["params"]["content"])
            @test occursin("line \"two\"", n["params"]["content"])
            # The event file is consumed.
            @test timedwait(() -> !any(f -> f != "bridge.json", readdir(dir)), 10.0) == :ok
        end

        @testset "a backgrounded test run notifies when it finishes" begin
            sid = "job-channel-test-session"
            run = Kaimon.TestRun(; id = 987_654, project_path = "/tmp/SomePkg")
            Kaimon.notify_when_test_run_done!(run, sid)
            run.status = Kaimon.RUN_PASSED
            run.total_pass = 7
            run.finished_at = now()
            run.reader_done = true
            Kaimon.test_run_finished!(run)
            n = JSON.parse(readline_within(proc, 30.0))
            @test n["params"]["meta"]["kind"] == "run_tests"
            @test n["params"]["meta"]["id"] == "987654"
            @test n["params"]["meta"]["status"] == "passed"
            @test occursin("7 passed", n["params"]["content"])

            # Registering after the run already ended notifies at once.
            Kaimon.notify_when_test_run_done!(run, sid)
            n = JSON.parse(readline_within(proc, 30.0))
            @test n["params"]["meta"]["id"] == "987654"
        end

        @testset "a gate tool's notice is passed to its caller's bridge" begin
            sid = "job-channel-test-session"
            gate = (name = "ext-slate", display_name = "slate")
            # The frame KaimonGate.notify_caller publishes.
            data = (caller = sid, content = "Background slate.run job sj4 finished.",
                    meta = Dict("kind" => "slate.run", "id" => "sj4", "status" => "ok"))
            @test Kaimon._forward_caller_notice(gate, data)
            n = JSON.parse(readline_within(proc, 30.0))
            @test n["params"]["meta"]["kind"] == "slate.run"
            @test n["params"]["meta"]["id"] == "sj4"
            @test n["params"]["meta"]["session"] == "slate"
            @test n["params"]["content"] == "Background slate.run job sj4 finished."

            @test !Kaimon._forward_caller_notice(gate, (caller = sid, content = "no meta"))
            @test !Kaimon._forward_caller_notice(gate, "not a notice")
            @test !Kaimon._forward_caller_notice(gate, (caller = "unknown-session", content = "x",
                                                        meta = Dict{String,String}()))
        end

        @testset "a session with a bridge is told not to poll" begin
            sid = "job-channel-test-session"
            @test Kaimon.job_notices_enabled(sid)
            @test occursin("no need to poll", Kaimon.job_notice_hint(sid))
            @test !Kaimon.job_notices_enabled("unknown-session")
            @test Kaimon.job_notice_hint("unknown-session") == ""
            run = Kaimon.TestRun(; id = 55, project_path = "/tmp/P")
            @test occursin("no need to poll",
                           Kaimon._backgrounded_message(run, nothing, false, ""; upfront = true, caller = sid))
            @test !occursin("no need to poll",
                            Kaimon._backgrounded_message(run, nothing, false, ""; upfront = true))
        end

        @testset "a delivered notice is listed in the Activity tab" begin
            sid = "job-channel-test-session"
            lock(() -> empty!(Kaimon._TUI_TOOL_RESULTS_BUFFER), Kaimon._TUI_TOOL_RESULTS_LOCK)
            @test Kaimon.notify_eval_finished(sid, "beef0002", :failed, "P", 2.0, "oops";
                                              session_key = "abcd1234")
            readline_within(proc, 30.0)
            rows = Kaimon.ToolCallResult[]
            @test Kaimon._drain_tool_results!(rows) == 0          # not counted as a tool call
            @test length(rows) == 1
            r = rows[1]
            @test r.tool_name == "notice" && r.session_key == "abcd1234" && !r.success
            @test occursin("beef0002", r.result_text)
            @test occursin("client pid $fake_client", r.args_json)
        end

        @testset "no bridge, no event" begin
            @test !Kaimon.notify_eval_finished("", "x", :completed, "P", 1.0, "")
            @test !Kaimon.notify_eval_finished("unknown-session", "x", :completed, "P", 1.0, "")
        end
    finally
        close(proc.in)
        timedwait(() -> process_exited(proc), 10.0)
        process_exited(proc) || kill(proc)
        delete!(Kaimon._SESSION_CLIENT_PID, "job-channel-test-session")
    end

    @testset "the bridge removes its directory when the client goes away" begin
        @test timedwait(() -> !isdir(dir), 10.0) == :ok
        @test Kaimon.job_channel_dir(fake_client) === nothing
    end

    # With a messaging socket and token from Claude Code, an event goes to the socket instead.
    if Sys.isunix()
        @testset "socket delivery" begin
            sockdir = mktempdir()
            sockpath = joinpath(sockdir, "s.sock")
            server = listen(sockpath)
            client2 = fake_client + 1
            dir2 = joinpath(root, string(client2))
            env = merge(Dict(ENV), Dict("CLAUDE_PID" => string(client2),
                                        "CLAUDE_CODE_MESSAGING_SOCKET" => sockpath,
                                        "CLAUDE_CODE_MESSAGING_TOKEN" => "tok123"))
            delete!(env, "KAIMON_CHANNEL_DELIVERY")
            p2 = open(setenv(`$julia --startup-file=no $(Kaimon.job_channel_script()) $root`, env), "r+")
            try
                @test timedwait(() -> isfile(joinpath(dir2, "bridge.json")), 30.0) == :ok
                println(p2, """{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}""")
                @test readline_within(p2, 30.0) !== nothing
                println(p2, """{"jsonrpc":"2.0","method":"notifications/initialized"}""")
                sid = "job-channel-socket-session"
                lock(() -> (Kaimon._SESSION_CLIENT_PID[sid] = client2), Kaimon._SESSION_CLIENT_LOCK)
                @test Kaimon.notify_eval_finished(sid, "feed0001", :failed, "P", 3.0, "boom")
                conn = accept(server)
                auth = JSON.parse(readline_within(conn, 30.0))
                msg = JSON.parse(readline_within(conn, 30.0))
                @test auth == Dict("type" => "auth", "token" => "tok123")
                @test msg["type"] == "user" && msg["priority"] == "next"
                text = msg["message"]["content"]
                @test startswith(text, "<cross-session-message from-name=\"kaimon-jobs\" from-plugin=\"kaimon\">\n[kaimon-jobs ")
                @test endswith(text, "\n</cross-session-message>")
                @test msg["from_plugin"] == "kaimon"
                @test occursin("id=\"feed0001\"", text) && occursin("status=\"failed\"", text)
                @test occursin("check_eval(eval_id=\"feed0001\")", text)
                close(conn)
            finally
                delete!(Kaimon._SESSION_CLIENT_PID, "job-channel-socket-session")
                close(p2.in)
                timedwait(() -> process_exited(p2), 10.0)
                process_exited(p2) || kill(p2)
                close(server)
                rm(sockdir; recursive = true, force = true)
            end
        end
    end
end
