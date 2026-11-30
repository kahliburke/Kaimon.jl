# A dead embedding backend must not turn every save into a retry storm, and a file
# whose embeddings failed must stay stale so a later sync can finish it. These use
# no Qdrant/Ollama: any attempt to reach them would throw in the isolated test env.

using ReTest
using Kaimon
using Kaimon: _embed_upsert!, _embeddings_complete, _indexing_services_ready
import Test
import Logging

@testset "Embedding backend down" begin
    @testset "save-triggered reindex needs Qdrant, the embedder and its model" begin
        ready = (qdrant_up = true, embedder_up = true, model_available = true)
        @test _indexing_services_ready(ready)
        @test !_indexing_services_ready(merge(ready, (embedder_up = false,)))
        @test !_indexing_services_ready(merge(ready, (model_available = false,)))
        @test !_indexing_services_ready(merge(ready, (qdrant_up = false,)))
    end

    @testset "an unavailable embedder short-circuits before any chunk is attempted" begin
        chunk(line) = Dict(
            "file" => "LimitCycle.jl", "name" => "f", "type" => "function",
            "start_line" => line, "end_line" => line, "text" => "f($line) = $line",
        )
        prepared = Tuple{Dict,String}[(chunk(48), "p1"), (chunk(54), "p2")]

        logger = Test.TestLogger()
        res = Logging.with_logger(logger) do
            _embed_upsert!("LimitCycle.jl", "test", prepared;
                embedding_model = "qwen3-embedding:0.6b", project_path = pwd(),
                embedder_up = false)
        end

        # No connection attempts, no per-chunk warnings — one notice for the file.
        @test res == (written = 0, pending = 2)
        @test count(r -> r.level == Logging.Warn &&
                         occursin("embedding backend unavailable", r.message),
                    logger.logs) == 1
        @test !_embeddings_complete(res)                  # caller must not stamp this file indexed
    end

    @testset "a file with no pending vectors is complete" begin
        @test _embeddings_complete((written = 0, pending = 0))   # all chunks already embedded
        @test !_embeddings_complete((written = 2, pending = 1))
        # Empty input never probes the backend or Qdrant, even when asked to skip embeddings.
        @test _embed_upsert!("empty.jl", "test", Tuple{Dict,String}[];
                embedding_model = "qwen3-embedding:0.6b", project_path = pwd(),
                embedder_up = false) == (written = 0, pending = 0)
    end
end
