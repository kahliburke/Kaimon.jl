using ReTest
using Kaimon

const KG = Kaimon.KaimonGate

# ─────────────────────────────────────────────────────────────────────────────
# Registering tools on an ALREADY-RUNNING gate is additive.
#
# A session has several registrants and none of them can see the others: the host
# registers its own tools at boot, a notebook worker registers the tools its host drives
# it through, and any package extension loaded into the session registers from `__init__`.
# When `serve(tools = ...)` replaced the list outright, whichever call ran last silently
# won and the loser was not a missing feature but a broken session -- a `using SomePkg`
# that fired an extension's registration dropped the worker's own tools, so the host could
# no longer talk to the process at all. An extension cannot merge from its side, because
# it has no way to read what is already registered, so the merge has to live here.
# ─────────────────────────────────────────────────────────────────────────────

"""Run `f` against a gate that BELIEVES it is running, with `tools` already registered.
No socket is bound: `_serve`'s merge branch returns before any transport work, so a session
that says it is running is all the branch needs.

Everything the fixture sets is a session field, so the constructor is the whole setup and
putting the old session back is the whole restore. Calling a setter afterwards would throw
when there was no session to begin with."""
function with_running_gate(f, tools; namespace = "incumbent_ns")
    saved = KG._SESSION[]
    KG._SESSION[] = KG.GateSession(;
        running = true, tools = tools, namespace = namespace, id = "test-session")
    try
        f()
    finally
        KG._SESSION[] = saved
    end
end

toolnames() = [t.name for t in KG._session_tools()]

@testset "tool-call observers" begin

    @testset "an observer sees a call without altering the tool" begin
        # The point of an observer rather than a handler wrapper: a handler's SIGNATURE is its MCP
        # schema (`_reflect_tool` reads it), so wrapping strips a tool's parameters and the agent
        # can no longer call it. Observing has to leave the tool byte-identical.
        seen = Any[]
        KG.unobserve_tools!()
        KG.observe_tools!((name, args, ok, res, secs) -> push!(seen, (name, args, ok, res)))
        tool = KG.GateTool("greet", (name::String; loud::Bool = false) -> loud ? "HI $name" : "hi $name")
        before = KG._reflect_tool(tool)
        with_running_gate([tool]) do
            r = KG.handle_message((type = :tool_call, name = "greet",
                                   arguments = Dict{String,Any}("name" => "ada")))
            @test r.type == :result && r.value == "hi ada"
        end
        @test length(seen) == 1
        @test seen[1][1] == "greet" && seen[1][3] === true && seen[1][4] == "hi ada"
        # The schema is untouched — the property a wrapper would have destroyed.
        @test KG._reflect_tool(tool) == before
        KG.unobserve_tools!()
    end

    @testset "a failing call is observed as a failure" begin
        seen = Any[]
        KG.unobserve_tools!()
        KG.observe_tools!((name, args, ok, res, secs) -> push!(seen, (ok, res)))
        with_running_gate([KG.GateTool("boom", () -> error("nope"))]) do
            KG.handle_message((type = :tool_call, name = "boom", arguments = Dict{String,Any}()))
        end
        @test length(seen) == 1 && seen[1][1] === false && occursin("nope", seen[1][2])
        KG.unobserve_tools!()
    end

    @testset "a throwing observer cannot break the call" begin
        # Observing is diagnostic. If it can take down the tool it is observing, it is a liability.
        KG.unobserve_tools!()
        KG.observe_tools!((args...) -> error("observer is broken"))
        with_running_gate([KG.GateTool("ok_tool", () -> "fine")]) do
            r = KG.handle_message((type = :tool_call, name = "ok_tool", arguments = Dict{String,Any}()))
            @test r.type == :result && r.value == "fine"
        end
        KG.unobserve_tools!()
    end

end

@testset "serve(tools=...) on a running gate merges" begin

    @testset "incumbent tools survive a later registrant" begin
        incumbents = [KG.GateTool("host_a", () -> "a"), KG.GateTool("host_b", () -> "b")]
        with_running_gate(incumbents) do
            KG.serve(force = true, tools = [KG.GateTool("ext_x", () -> "x")])
            # The regression this file exists for: under the old wholesale replacement
            # this was exactly ["ext_x"], and the session's own tools were gone.
            @test toolnames() == ["host_a", "host_b", "ext_x"]
        end
    end

    @testset "a same-named tool is replaced, not duplicated" begin
        old_handler = () -> "old"
        with_running_gate([KG.GateTool("host_a", old_handler), KG.GateTool("host_b", () -> "b")]) do
            new_handler = () -> "new"
            KG.serve(force = true, tools = [KG.GateTool("host_a", new_handler)])
            @test toolnames() == ["host_a", "host_b"]            # no duplicate, order held
            idx = findfirst(t -> t.name == "host_a", KG._session_tools())
            @test KG._session_tools()[idx].handler === new_handler
        end
    end

    @testset "re-registering an identical set is idempotent" begin
        tools = [KG.GateTool("host_a", () -> "a"), KG.GateTool("host_b", () -> "b")]
        with_running_gate(copy(tools)) do
            KG.serve(force = true, tools = tools)
            @test toolnames() == ["host_a", "host_b"]
        end
    end

    @testset "two independent extensions both survive" begin
        with_running_gate([KG.GateTool("host_a", () -> "a")]) do
            KG.serve(force = true, tools = [KG.GateTool("ext_one", () -> 1)])
            KG.serve(force = true, tools = [KG.GateTool("ext_two", () -> 2)])
            # Neither extension can see the other; before the merge the second erased
            # the first, which is the case ReactantNitro's gate extension documents as
            # unfixable from the extension side.
            @test toolnames() == ["host_a", "ext_one", "ext_two"]
        end
    end

    @testset "an auto-derived namespace leaves the incumbent one alone" begin
        with_running_gate([KG.GateTool("host_a", () -> "a")]; namespace = "incumbent_ns") do
            KG.serve(force = true, tools = [KG.GateTool("ext_x", () -> "x")])
            # The caller named no namespace, so `_serve` derived one from the active
            # project. Adopting it would rename every incumbent tool at the MCP layer on
            # behalf of a caller that never asked.
            @test KG._session_namespace() == "incumbent_ns"
        end
    end

    @testset "an explicit namespace still re-labels the gate" begin
        with_running_gate([KG.GateTool("host_a", () -> "a")]; namespace = "incumbent_ns") do
            KG.serve(force = true, tools = [KG.GateTool("ext_x", () -> "x")],
                     namespace = "chosen_ns")
            @test KG._session_namespace() == "chosen_ns"
        end
    end

end

@testset "a tool with a declared schema" begin
    schema = Dict("type" => "object",
                  "properties" => Dict("project" => Dict("type" => "string"),
                                       "n" => Dict("type" => "integer"),
                                       "mode" => Dict("type" => "string", "enum" => ["a", "b"])),
                  "required" => ["project"])
    seen = Ref{Any}(nothing)
    tool = KG.GateTool("proxy", args -> (seen[] = args; "ok"); schema, description = "Forwards a call.")

    @testset "its schema is sent as declared, with arguments for an older server" begin
        meta = KG._reflect_tool(tool)
        @test meta["description"] == "Forwards a call."
        @test meta["input_schema"] == KG._string_keys(schema)
        args = Dict(a["name"] => a for a in meta["arguments"])
        @test args["project"]["required"] && !args["n"]["required"]
        @test args["n"]["type_meta"]["kind"] == "integer"
        @test args["mode"]["type_meta"]["enum_values"] == ["a", "b"]
        @test Kaimon._reflect_to_schema(meta) == KG._string_keys(schema)
    end

    @testset "its handler gets the arguments as they come" begin
        with_running_gate([tool]) do
            r = KG.handle_message((type = :tool_call, name = "proxy",
                                   arguments = Dict{String,Any}("project" => "P", "extra" => 1)))
            @test r.type == :result && r.value == "ok"
        end
        @test seen[] == Dict{String,Any}("project" => "P", "extra" => 1)
    end

    @testset "one handler under two schemas reflects each" begin
        other = KG.GateTool("proxy2", tool.handler; schema = Dict("type" => "object", "properties" => Dict()))
        @test isempty(KG._reflect_tool(other)["arguments"])
        @test length(KG._reflect_tool(tool)["arguments"]) == 3
    end

    @test_throws ArgumentError KG.GateTool("bad", identity; schema = Dict("properties" => [1]))
end

@testset "remove_tools! drops tools by name" begin
    with_running_gate([KG.GateTool("host_a", () -> "a"), KG.GateTool("nb_x", () -> "x"),
                       KG.GateTool("nb_y", () -> "y")]) do
        @test KG.remove_tools!(["nb_x", "nb_y", "absent"]) == 2
        @test toolnames() == ["host_a"]
    end
end
