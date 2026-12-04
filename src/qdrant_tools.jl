"""
MCP Tools for Qdrant Vector Database

Tools for semantic code search using Qdrant.
"""

using Logging
import ..QdrantClient

# Default embedding model (used by both qdrant_tools and qdrant_indexer)
const DEFAULT_EMBEDDING_MODEL = "qwen3-embedding:0.6b"

# Note: Embeddings are maintained by external process
# The search tool below requires embeddings to be generated externally or via Ollama
# The browse/list tools work without needing embeddings

# ============================================================================
# Optional: Ollama Embeddings Helper (if needed for search)
# ============================================================================

"""
    get_ollama_embedding(text::String; model::String=DEFAULT_EMBEDDING_MODEL) -> Vector{Float64}

Get embedding for text using Ollama's `/api/embed` endpoint at `ollama_url()`.
"""
function get_ollama_embedding(
    text::String;
    model::String = DEFAULT_EMBEDDING_MODEL,
    retries::Int = 2,
)
    body = JSON.json(Dict("model" => model, "input" => text))
    last_note = ""
    # The embedding runner can transiently drop the connection ("… : EOF") or
    # otherwise fail under load — especially larger models. These are recoverable,
    # so retry a couple of times with a short backoff before giving up (which
    # leaves the chunk lexical-only). A truly bad input fails all attempts.
    for attempt in 0:retries
        try
            response = HTTP.post(
                "$(ollama_url())/api/embed",
                ["Content-Type" => "application/json"],
                body;
                status_exception = false,
            )
            body_text = String(response.body)

            if response.status == 200
                data = JSON.parse(body_text)
                embeddings = get(data, "embeddings", [])
                if !isempty(embeddings) && !isempty(first(embeddings))
                    return Float64.(first(embeddings))
                end
                last_note = "empty embeddings"
            else
                last_note = "status $(response.status): $(first(body_text, 200))"
            end
        catch e
            last_note = sprint(showerror, e)
        end
        # Backoff before the next attempt; give the runner a moment to recover.
        attempt < retries && sleep(0.25 * (attempt + 1))
    end
    @warn "Ollama embedding failed after retries" model = model attempts = (retries + 1) note =
        last_note
    return Float64[]
end

"""
    get_embedding(text::String; model::String=DEFAULT_EMBEDDING_MODEL) -> Vector{Float64}

Embed `text` with the configured backend (`embedding_backend()`): Ollama, or Kaimon's managed
llama.cpp server running the same model file. Empty on failure.
"""
get_embedding(text::String; model::String = DEFAULT_EMBEDDING_MODEL, retries::Int = 2) =
    embedding_backend() === :llamacpp ? llamacpp_embedding(text, model) :
                                        get_ollama_embedding(text; model, retries)

# ============================================================================
# Health Checks & Service Guards
# ============================================================================

"Ollama's installed models (`GET /api/tags`), or `nothing` when it can't be reached."
function _ollama_tags()
    try
        response = HTTP.get(
            "$(ollama_url())/api/tags";
            connect_timeout = 2,
            request_timeout = 3,
        )
        response.status == 200 || return nothing
        return String[get(m, "name", "") for m in get(JSON.parse(String(response.body)), "models", [])]
    catch
        return nothing
    end
end

"""
    ping_ollama() -> Bool

Check if Ollama is reachable via GET /api/tags with a 2-second timeout.
"""
ping_ollama() = _ollama_tags() !== nothing

"""
    ping_embedder() -> Bool

Whether the configured embedding backend can serve: Ollama answering, or the llama.cpp backend
installed (its server starts on first use).
"""
ping_embedder() = embedding_backend() === :llamacpp ? llamacpp_installed() : ping_ollama()

# Ollama names a model without a tag `name:latest`; otherwise the tag must match, since
# `name:0.6b` and `name:8b` are different models.
_with_tag(m::AbstractString) = occursin(':', m) ? String(m) : String(m) * ":latest"
_model_matches(installed::AbstractString, model::AbstractString) = _with_tag(installed) == _with_tag(model)

"""
    check_ollama_model(model::String) -> Bool

Check if a specific model is available in Ollama.
"""
function check_ollama_model(model::String)
    tags = _ollama_tags()
    return tags !== nothing && any(t -> _model_matches(t, model), tags)
end

"""
    embedding_model_available(model) -> Bool

Whether the configured backend has `model`: installed in Ollama, or a model file the llama.cpp
backend can run (in an Ollama store or downloaded).
"""
embedding_model_available(model::String) =
    embedding_backend() === :llamacpp ? embedding_model_file(model) !== nothing : check_ollama_model(model)

"""
    list_ollama_models() -> Vector{String}

Return names of all models installed in Ollama.
Calls `GET /api/tags` and extracts the `name` field from each entry.
Returns an empty vector on error or if Ollama is unreachable.
"""
list_ollama_models() = something(_ollama_tags(), String[])

"Ask Ollama to delete `model`. True when it did."
function remove_ollama_model(model::AbstractString)::Bool
    try
        r = HTTP.request("DELETE", "$(ollama_url())/api/delete", ["Content-Type" => "application/json"],
                         JSON.json(Dict("model" => model, "name" => model));
                         status_exception = false, retry = false, connect_timeout = 2, request_timeout = 30)
        return r.status == 200
    catch
        return false
    end
end

"Models the configured embedding backend has locally."
list_embedding_models() = embedding_backend() === :llamacpp ? llamacpp_local_models() : list_ollama_models()

"The embedding backend's name, for messages."
embedder_name() = embedding_backend() === :llamacpp ? "llama.cpp" : "Ollama"

"""
    check_search_health(; model=DEFAULT_EMBEDDING_MODEL)

Returns a NamedTuple: whether Qdrant and the embedding backend are up, whether `model` is
available, the collection count, and the managed-Qdrant state. Cheap enough to poll.
"""
function check_search_health(; model::String = DEFAULT_EMBEDDING_MODEL)
    qdrant_up = QdrantClient.ping()
    embedder_up = ping_embedder()
    model_available = embedder_up ? embedding_model_available(model) : false
    collection_count = qdrant_up ? length(QdrantClient.list_collections()) : 0
    K = parentmodule(@__MODULE__)
    return (
        qdrant_up = qdrant_up,
        embedder_up = embedder_up,
        embedding_backend = embedding_backend(),
        embedding_where = embedding_backend() === :llamacpp ? embedding_model_dir() : ollama_url(),
        model_available = model_available,
        collection_count = collection_count,
        managed_qdrant_enabled = K.qdrant_managed_mode() !== :off,
        managed_qdrant_installed = K.managed_qdrant_installed(),
        managed_qdrant_running = K.managed_qdrant_running(),
        managed_qdrant_starting = K.managed_qdrant_starting(),
    )
end

"Whether indexing can run now: Qdrant reachable, embedder up, and its model available."
_indexing_services_ready(health) = health.qdrant_up && health.embedder_up && health.model_available

"""
    _require_services(; need_qdrant=true, need_embedder=false, model=DEFAULT_EMBEDDING_MODEL) -> Union{String,Nothing}

Pre-flight check before tool execution. Returns a friendly error string if
any required service is unavailable, or `nothing` if all checks pass.
"""
function _require_services(;
    need_qdrant::Bool = true,
    need_embedder::Bool = false,
    model::String = DEFAULT_EMBEDDING_MODEL,
)
    if need_qdrant && !QdrantClient.ping()
        # Try to bring up a Kaimon-managed Qdrant child (opt-in via Qdrant_jll);
        # a no-op that returns false when managed mode is off or the launcher
        # isn't installed, in which case we fall through to the guidance below.
        if !parentmodule(@__MODULE__).ensure_qdrant!()
            return "Qdrant is not reachable at $(QdrantClient.QDRANT_URL[]). Is it running? \
                    (e.g., `docker run -p 6333:6333 qdrant/qdrant`, or add `Qdrant_jll` to let \
                    Kaimon run it for you)"
        end
    end
    if need_embedder
        if embedding_backend() === :llamacpp
            llamacpp_installed() ||
                return "The llama.cpp embedding backend is not installed. Install it from the Search tab's config ([o], then [b])."
            embedding_model_file(model) === nothing &&
                return "No model file for '$model'. Pull it from the Search tab ([p]) or place it in $(embedding_model_dir())."
        else
            ping_ollama() ||
                return "Ollama is not reachable at $(ollama_url()). Is it running? (e.g., `ollama serve`)"
            check_ollama_model(model) ||
                return "Ollama model '$model' is not available. Pull it with: `ollama pull $model`"
        end
    end
    return nothing
end

# ============================================================================
# MCP Tool Definitions
# ============================================================================

mutable struct QdrantIndexLogger <: AbstractLogger
    records::Vector{NamedTuple}
    min_level::LogLevel
end

QdrantIndexLogger(; min_level::LogLevel = Logging.Warn) =
    QdrantIndexLogger(NamedTuple[], min_level)

Logging.min_enabled_level(logger::QdrantIndexLogger) = logger.min_level
Logging.shouldlog(logger::QdrantIndexLogger, level, _module, group, id) =
    level >= logger.min_level

function Logging.handle_message(
    logger::QdrantIndexLogger,
    level,
    message,
    _module,
    group,
    id,
    file,
    line;
    kwargs...,
)
    push!(
        logger.records,
        (
            level = level,
            message = message,
            mod = _module,
            file = file,
            line = line,
            kwargs = kwargs,
        ),
    )
end

function format_indexing_report(message::String, records::Vector{NamedTuple})
    error_count = count(r -> r.level >= Logging.Error, records)
    warn_count = count(r -> r.level == Logging.Warn, records)

    output = message
    if error_count > 0 || warn_count > 0
        output *= "\n\n⚠️  Indexing reported $warn_count warnings and $error_count errors."
        max_records = 20
        for (i, record) in enumerate(records)
            if i > max_records
                output *= "\n... (truncated; total $(length(records)) records)"
                break
            end
            level = record.level
            msg = record.message
            output *= "\n- [$level] $msg"
            if !isempty(record.kwargs)
                details = join([string(k, "=", v) for (k, v) in pairs(record.kwargs)], ", ")
                output *= " (" * details * ")"
            end
        end
    end

    return output
end

qdrant_list_collections_tool = @mcp_tool(
    :qdrant_list_collections,
    "List all available Qdrant vector collections. Shows which code collections are available for semantic search.",
    Dict("type" => "object", "properties" => Dict(), "required" => []),
    function (args)
        err = _require_services()
        err !== nothing && return err

        collections = QdrantClient.list_collections()

        if isempty(collections)
            return "No collections found in Qdrant."
        end

        # Associate each collection with a live REPL session (if any) so an agent
        # can see which `ses=`/project a collection belongs to, and which is likely
        # its own. (Hints only — full list always shown.)
        K = parentmodule(@__MODULE__)
        mgr = try; K.GATE_CONN_MGR[]; catch; nothing; end
        sessions = mgr === nothing ? () : K.connected_sessions(mgr)
        by_col = Dict{String,Any}()
        for c in sessions
            rn, _ = _resolve_collection(get_project_collection_name(c.project_path), collections)
            rn in collections && (by_col[rn] = c)
        end
        caller_proj = try; K._last_session_project_path(); catch; ""; end
        caller_col = if isempty(caller_proj)
            ""
        else
            rn, _ = _resolve_collection(get_project_collection_name(caller_proj), collections)
            rn
        end

        result = "📚 Available Collections:\n\n"
        for (i, name) in enumerate(collections)
            info = QdrantClient.get_collection_info(name)
            vector_count = get(get(info, "vectors_count", Dict()), "count", "unknown")
            result *= "$i. $name (vectors: $vector_count)"
            if haskey(by_col, name)
                c = by_col[name]
                result *= "  ↔ ses=$(K.short_key(c)) ($(c.project_path))"
            end
            name == caller_col && !isempty(caller_col) &&
                (result *= "  ← likely this agent's project")
            result *= "\n"
        end
        if !isempty(sessions)
            result *= "\nTip: search_code defaults to your bound session's collection; pass collection= to override.\n"
        end

        return result
    end
)

qdrant_collection_info_tool = @mcp_tool(
    :qdrant_collection_info,
    "Get detailed information about a Qdrant collection including vector count, size, and configuration.",
    Dict(
        "type" => "object",
        "properties" => Dict(
            "collection" =>
                Dict("type" => "string", "description" => "Name of the collection"),
        ),
        "required" => ["collection"],
    ),
    function (args)
        err = _require_services()
        err !== nothing && return err

        raw_collection = get(args, "collection", "")
        if isempty(raw_collection)
            return "Error: collection name is required"
        end

        collections = QdrantClient.list_collections()
        collection, col_err = _resolve_collection(raw_collection, collections)
        if col_err !== nothing
            return "Error: $col_err"
        end

        info = QdrantClient.get_collection_info(collection)

        if haskey(info, "error")
            return "Error: $(info["error"])"
        end

        # Format the info nicely
        result = "📊 Collection: $collection\n\n"

        if haskey(info, "vectors_count")
            result *= "Vectors: $(info["vectors_count"])\n"
        end

        if haskey(info, "points_count")
            result *= "Points: $(info["points_count"])\n"
        end

        if haskey(info, "config")
            config = info["config"]
            if haskey(config, "params") && haskey(config["params"], "vectors")
                vectors_config = config["params"]["vectors"]
                if haskey(vectors_config, "size")
                    result *= "Vector dimension: $(vectors_config["size"])\n"
                end
                if haskey(vectors_config, "distance")
                    result *= "Distance metric: $(vectors_config["distance"])\n"
                end
            end
        end

        return result
    end
)

# Shared JSON schema for the code-search tool (used by the `search_code` primary
# and the deprecated `qdrant_search_code` alias).
const _SEARCH_CODE_PARAMS = Dict(
    "type" => "object",
    "properties" => Dict(
        "query" => Dict(
            "type" => "string",
            "description" => "What you're looking for, by meaning — ideally a short natural-language phrase describing the concept or behaviour (e.g. 'function that handles HTTP routing', 'apply a browser value change to a cell'). Semantic-first, so a sentence is good, not bad. For an exact symbol or pattern, use grep_code instead. Advanced (lexical half): Julia punctuation is matched literally (push!, @view, Base.foo); \"exact phrase\", full-word AND/OR/NOT, and prefix* give finer control.",
        ),
        "collection" => Dict(
            "type" => "string",
            "description" => "Collection name to search (optional, defaults to last-used session's project)",
        ),
        "cross_project" => Dict(
            "type" => "boolean",
            "description" => "Search across ALL indexed projects at once (default: false). Ignores 'collection' when true.",
        ),
        "limit" => Dict(
            "type" => "integer",
            "description" => "Maximum number of results (default: 5)",
        ),
        "chunk_type" => Dict(
            "type" => "string",
            "description" => "Filter by chunk type: 'definitions' (functions/structs only), 'windows' (sliding window chunks only), or 'all' (default: all)",
            "enum" => ["all", "definitions", "windows"],
        ),
        "embedding_model" => Dict(
            "type" => "string",
            "description" => "Ollama model for embeddings (default: $DEFAULT_EMBEDDING_MODEL)",
        ),
        "mode" => Dict(
            "type" => "string",
            "description" => "Search mode: 'hybrid' (default — semantic + keyword), 'semantic' (vector only; concept queries), or 'lexical' (exact keyword/identifier only — best for symbol hunts, and works even when embeddings are unavailable).",
            "enum" => ["hybrid", "semantic", "lexical"],
        ),
        "format" => Dict(
            "type" => "string",
            "description" => "Output format: 'text' (default — ranked, human-readable) or 'structured' (a JSON array of hits {point_id, name, file, type, start_line, end_line, text, snippet, sources, score} for programmatic use).",
            "enum" => ["text", "structured"],
        ),
        "filters" => Dict(
            "type" => "object",
            "description" => "Optional metadata filter applied to indexed chunks that carry a `metadata` payload. An object of field → allowed-values: a result must match, for EVERY field, at least one of its values (AND across fields, any-of within). Applied in-query on both engines, so the limit is honored after filtering. Example: {\"module\": [\"DataFrames\", \"Plots\"]}. No effect on chunks without that metadata field.",
            "additionalProperties" => Dict("type" => "array", "items" => Dict("type" => "string")),
        ),
    ),
    "required" => ["query"],
)

# Primary, backend-agnostic name. Implementation lives in qdrant_hybrid.jl
# (`_qdrant_search_code`) so the semantic + lexical fusion stays readable/testable.
search_code_tool = @mcp_tool(
    :search_code,
    "Search indexed code by MEANING — find code from a concept or behaviour you can describe, even when you don't know the exact name. Semantic (vector) search is the primary signal, lightly boosted by exact keyword matches, so natural-language phrases work well (e.g. 'function that handles HTTP routing', 'apply a browser value change to a cell') — a full sentence is fine, you don't need to reduce it to keywords. For an EXACT pattern or a symbol you can already name (e.g. every call site of `_eval_with_capture`, or a regex), use grep_code instead — it's exact, repo-scoped, and returns each hit's enclosing function. Scoped to one collection (defaults to your bound session's project); cross_project=true fans out over all projects (slower — only when you don't know which one). modes: 'hybrid' (default — semantic + a light lexical boost), 'semantic' (pure meaning), 'lexical' (exact keyword only; also works when embeddings/Ollama are down). format='structured' returns hits as a JSON array. Call tool_help(:search_code, extended=true) for the full reference.",
    _SEARCH_CODE_PARAMS,
    args -> _qdrant_search_code(args),
)

# grep_code — exact-pattern counterpart to search_code (implementation in grep_code.jl).
const _GREP_CODE_PARAMS = Dict(
    "type" => "object",
    "properties" => Dict(
        "pattern" => Dict(
            "type" => "string",
            "description" => "A ripgrep regex, or literal text with fixed=true. E.g. `_eval_with_capture\\b`, `function\\s+set_\\w+`, `TODO|FIXME`, `foo\\(` (an escaped paren). Escape ( ) [ ] . * + ? | to match them literally.",
        ),
        "multiline" => Dict(
            "type" => "boolean",
            "description" => "Let the pattern match across lines, writing a line break as `\\n` (default: false, one line at a time).",
        ),
        "path" => Dict(
            "type" => "string",
            "description" => "Directory or file to search, relative to the bound project or absolute (default: the bound project root). Use this to scope to a subtree, e.g. 'src/server'.",
        ),
        "file" => Dict(
            "type" => "string",
            "description" => "Search a single file (relative to the bound project or absolute) — the common 'grep one file to locate a function' case. For a set of files use glob=.",
        ),
        "glob" => Dict(
            "type" => "array",
            "items" => Dict("type" => "string"),
            "description" => "Include-only globs in ripgrep syntax, e.g. ['src/**/*.jl', '!**/test/**']. Repeatable; narrows which files are scanned within the scope. Slash-containing globs are anchored to the PROJECT ROOT — written exactly like `path=`/`file=`, i.e. relative to the repo, NOT to `path=`. So don't repeat a `path=` prefix inside the glob: `path='src'` + glob=['src/**/*.jl'] is fine (both project-relative, no double-anchor), and glob=['src/**/*.jl'] alone works too. A glob with no `/` (e.g. 'worker.jl', '*.jl') matches that basename at ANY depth.",
        ),
        "query" => Dict(
            "type" => "string",
            "description" => "Optional natural-language intent. When given, the files that matched are RANKED by semantic relevance to this query (most relevant first), and hits inside a semantically-relevant region get a few lines of surrounding context. Use it to say what you're actually after, e.g. pattern='set_bind' + query='applying a browser value change to a cell'.",
        ),
        "collection" => Dict(
            "type" => "string",
            "description" => "Collection to use for semantic ranking when `query` is set (default: the scope project's collection). Ignored without a `query`.",
        ),
        "context" => Dict(
            "type" => "integer",
            "description" => "Lines of surrounding context to show on every hit (default: 0 — one tight line per hit; semantically-relevant hits already auto-expand when `query` is set).",
        ),
        "ignore_case" => Dict("type" => "boolean", "description" => "Case-insensitive match (default: false)."),
        "word" => Dict("type" => "boolean", "description" => "Match whole words only (default: false)."),
        "fixed" => Dict("type" => "boolean", "description" => "Treat the pattern as a literal string, not a regex (default: false)."),
        "no_ignore" => Dict("type" => "boolean", "description" => "Also search .gitignored and hidden files — logs, build/generated output, dotfiles (default: false, which keeps code search free of build noise). Use this to grep logs or generated text without falling back to shell grep."),
        "limit" => Dict("type" => "integer", "description" => "Budget of match lines to show (default: 20). Split FAIRLY across matching files (max-min water-fill), not depth-first, so every matching file stays visible — a clipped file is headed `(showing X of N)` and the global header reads `T matches in F files, showing S`. Files past a display cap collapse into a `…and K more files` stub. Raise it for more depth/breadth; a broad search is also hard-capped at ~8 KB of output."),
    ),
    "required" => ["pattern"],
)

grep_code_tool = @mcp_tool(
    :grep_code,
    "Search files for an exact pattern and get file:line hits, each with the function or struct it is in. Use it instead of shell grep/rg when you know the text: a symbol, a call site, a string, a TODO. Searches the bound project, or your workspace root when no project is bound, skipping .gitignored files; narrow with path=, file= or glob=, all relative to the project root. Examples: grep_code(pattern=\"_eval_with_capture\"); grep_code(pattern=\"foo(\", fixed=true) for literal text; grep_code(pattern=\"TODO|FIXME\", glob=[\"src/**/*.jl\"]). The pattern is a ripgrep regex: escape ( [ . * + ? | to match them literally, or pass fixed=true; there is no look-around or backreference. It matches one line at a time unless multiline=true. no_ignore=true also searches logs and gitignored files. query=\"…\" ranks the matching files by relevance. To find code you can only describe, use search_code. A path outside the project and your workspace needs the user's approval.",
    _GREP_CODE_PARAMS,
    args -> _grep_code(args),
)

qdrant_browse_collection_tool = @mcp_tool(
    :qdrant_browse_collection,
    "Browse points in a collection with pagination. Useful for exploring what's indexed.",
    Dict(
        "type" => "object",
        "properties" => Dict(
            "collection" =>
                Dict("type" => "string", "description" => "Name of the collection"),
            "limit" => Dict(
                "type" => "integer",
                "description" => "Number of points to retrieve (default: 10)",
            ),
        ),
        "required" => ["collection"],
    ),
    function (args)
        err = _require_services()
        err !== nothing && return err

        raw_collection = get(args, "collection", "")
        limit = get(args, "limit", 10)

        if isempty(raw_collection)
            return "Error: collection name is required"
        end

        collections = QdrantClient.list_collections()
        collection, col_err = _resolve_collection(raw_collection, collections)
        if col_err !== nothing
            return "Error: $col_err"
        end

        result = QdrantClient.scroll_points(collection; limit = limit)

        if haskey(result, "error")
            return "Error: $(result["error"])"
        end

        points = get(result, "points", [])

        if isempty(points)
            return "No points found in collection: $collection"
        end

        output = "📄 Points in $collection (showing $(length(points))):\n\n"

        for (i, point) in enumerate(points)
            point_id = get(point, "id", "unknown")
            payload = get(point, "payload", Dict())

            output *= "$i. ID: $point_id\n"

            for (key, value) in payload
                value_str = string(value)
                if length(value_str) > 100
                    value_str = first(value_str, 100) * "..."
                end
                output *= "   $key: $value_str\n"
            end
            output *= "\n"
        end

        next_offset = get(result, "next_page_offset", nothing)
        if next_offset !== nothing
            output *= "More results available (next offset: $next_offset)\n"
        end

        return output
    end
)

# Run an indexing operation as a tracked background job: register it in the
# background_jobs table, spawn the work, and return the job id immediately so the
# MCP call never blocks (full-project indexing can take minutes and would
# otherwise time out the request). Poll via list_jobs / check_eval — mirrors how
# slow evals are promoted to background jobs.
function _run_index_as_job(description::AbstractString, work::Function)
    job_id = bytes2hex(rand(UInt8, 4))   # 8 hex chars, eval_id-style
    now = time()
    Database.persist_job!(job_id, "indexer", String(description), now, now)
    Threads.@spawn begin
        try
            # Live progress into result_preview (throttled to ~2 Hz, but always on a
            # pass's final file) so check_eval / list_jobs report "Pass P/2 · done/total
            # files · N chunks" instead of only elapsed time. work() receives this cb and
            # threads it down through index_project.
            last = Ref(0.0)
            progress = function (phase, done, total, chunks)
                t = time()
                (done == total || t - last[] >= 0.5) || return
                last[] = t
                pct = total > 0 ? round(Int, 100 * done / total) : 0
                msg = "Pass $phase/2 · $done/$total files ($pct%)" *
                      (chunks > 0 ? " · $chunks chunks" : "")
                Database.update_job!(job_id; result_preview = msg)
            end
            summary = work(progress)
            Database.update_job!(job_id; status = "completed", result = summary,
                result_preview = summary, finished_at = time())
        catch e
            msg = "Indexing failed: " * sprint(showerror, e)
            Database.update_job!(job_id; status = "failed", result = msg,
                result_preview = msg, finished_at = time())
            @debug "Background index job failed" job_id exception = (e, catch_backtrace())
        end
    end
    return job_id
end

qdrant_index_project_tool = @mcp_tool(
    :qdrant_index_project,
    "Index a Julia project into Qdrant. Runs in the BACKGROUND and returns a job id immediately (full-project indexing can take minutes) — poll with list_jobs() or check_eval(eval_id). Pass wait=true to block and return the chunk count inline (small projects). Creates or recreates the collection and indexes project source files.",
    Dict(
        "type" => "object",
        "properties" => Dict(
            "project_path" => Dict(
                "type" => "string",
                "description" => "Project path to index (default: current working directory)",
            ),
            "collection" => Dict(
                "type" => "string",
                "description" => "Collection name to use (optional, defaults to project name)",
            ),
            "recreate" => Dict(
                "type" => "boolean",
                "description" => "Recreate the collection before indexing (default: false)",
            ),
            "extra_dirs" => Dict(
                "type" => "array",
                "items" => Dict("type" => "string"),
                "description" => "Additional directories to index beyond the resolved set (e.g., [\"frontend/src\", \"dashboard-ui/src\"])",
            ),
            "extensions" => Dict(
                "type" => "array",
                "items" => Dict("type" => "string"),
                "description" => "File extensions to index. Defaults to the project's configured list, else git-aware auto-detection of the languages actually present.",
            ),
            "wait" => Dict(
                "type" => "boolean",
                "description" => "Block until indexing finishes and return the chunk count (default: false — runs in the background and returns a job id).",
            ),
        ),
        "required" => [],
    ),
    function (args)
        # Indexing embeds with the configured model, so that is the one that must be available.
        err = something(_paused_refusal(),
                        _require_services(need_embedder = true, model = configured_embedding_model()),
                        Some(nothing))
        err !== nothing && return err

        project_path = get(args, "project_path", pwd())
        collection = get(args, "collection", nothing)
        recreate = let v = get(args, "recreate", false); v isa Bool ? v : v == "true"; end
        wait_flag = let v = get(args, "wait", false); v isa Bool ? v : v == "true"; end

        # Convert to Vector{String} (args from JSON may be Vector{Any})
        extra_dirs = Vector{String}(get(args, "extra_dirs", String[]))
        extensions = Vector{String}(get(args, "extensions", DEFAULT_INDEX_EXTENSIONS))

        if collection isa String && isempty(collection)
            collection = nothing
        end

        # Normalize for display (index_project also normalizes internally)
        col_name =
            collection === nothing ? get_project_collection_name(project_path) :
            normalize_collection_name(collection)

        work = function (progress_cb)
            chunks = index_project(
                project_path;
                collection = collection,
                recreate = recreate,
                silent = true,
                extra_dirs = extra_dirs,
                extensions = extensions,
                progress_cb = progress_cb,
            )
            "✓ Indexed $chunks chunks into '$col_name' from $(1 + length(extra_dirs)) director$(length(extra_dirs) == 0 ? "y" : "ies")."
        end

        wait_flag && return work(nothing)

        job_id = _run_index_as_job("index_project $col_name (recreate=$recreate)", work)
        return "🔄 Indexing '$col_name' started in the background (job `$job_id`) — returns immediately so the request won't time out.\n" *
               "Poll: list_jobs() or check_eval(eval_id=\"$job_id\"). Watch growth: qdrant_collection_info(collection=\"$col_name\")."
    end
)

qdrant_sync_index_tool = @mcp_tool(
    :qdrant_sync_index,
    "Sync Qdrant index with current files. Reindexes changed files and removes deleted ones. Uses the directory and extension configuration from the initial index_project call.",
    Dict(
        "type" => "object",
        "properties" => Dict(
            "project_path" => Dict(
                "type" => "string",
                "description" => "Project path to sync (default: current working directory)",
            ),
            "collection" => Dict(
                "type" => "string",
                "description" => "Collection name to sync (optional, defaults to project name)",
            ),
            "verbose" => Dict(
                "type" => "boolean",
                "description" => "Print progress to stdout (default: true)",
            ),
        ),
        "required" => [],
    ),
    function (args)
        # Indexing embeds with the configured model, so that is the one that must be available.
        err = something(_paused_refusal(),
                        _require_services(need_embedder = true, model = configured_embedding_model()),
                        Some(nothing))
        err !== nothing && return err

        project_path = get(args, "project_path", pwd())
        collection = get(args, "collection", nothing)
        verbose = get(args, "verbose", true)

        if collection isa String && isempty(collection)
            collection = nothing
        end

        # Normalize for display (sync_index also normalizes internally)
        col_name =
            collection === nothing ? get_project_collection_name(project_path) :
            normalize_collection_name(collection)

        result = sync_index(
            project_path;
            collection = collection,
            silent = true,
            verbose = verbose,
        )

        return "✓ Sync complete for '$col_name': $(result.reindexed) files reindexed, $(result.deleted) files removed, $(result.chunks) chunks indexed."
    end
)

qdrant_reindex_file_tool = @mcp_tool(
    :qdrant_reindex_file,
    "Re-index a single file: delete old chunks then index fresh.",
    Dict(
        "type" => "object",
        "properties" => Dict(
            "file_path" =>
                Dict("type" => "string", "description" => "File path to re-index"),
            "collection" =>
                Dict("type" => "string", "description" => "Collection name"),
            "project_path" => Dict(
                "type" => "string",
                "description" => "Project path for index tracking (default: current working directory)",
            ),
            "verbose" => Dict(
                "type" => "boolean",
                "description" => "Print progress to stdout (default: true)",
            ),
        ),
        "required" => ["file_path", "collection"],
    ),
    function (args)
        # Indexing embeds with the configured model, so that is the one that must be available.
        err = something(_paused_refusal(),
                        _require_services(need_embedder = true, model = configured_embedding_model()),
                        Some(nothing))
        err !== nothing && return err

        file_path = get(args, "file_path", "")
        raw_collection = get(args, "collection", "")
        project_path = get(args, "project_path", pwd())
        verbose = get(args, "verbose", true)

        if isempty(file_path)
            return "Error: file_path is required"
        end
        if isempty(raw_collection)
            return "Error: collection is required"
        end

        # Resolve collection name (reindex_file also normalizes internally)
        collections = QdrantClient.list_collections()
        collection, col_err = _resolve_collection(raw_collection, collections)
        if col_err !== nothing
            return "Error: $col_err"
        end

        chunks = reindex_file(
            file_path,
            collection;
            project_path = project_path,
            silent = true,
            verbose = false,
        )
        return "✓ Re-indexed $chunks chunks for $(basename(file_path)) in '$collection'."
    end
)

qdrant_indexing_tool = @mcp_tool(
    :qdrant_indexing,
    """Show, pause or resume Kaimon's code indexing.

Pausing holds every index and sync: queued ones wait, running ones stop before their next chunk, and
the index tools refuse until it is resumed. Resuming continues them where they stopped. Search keeps
working throughout. A pause lasts until it is resumed or Kaimon restarts.""",
    Dict(
        "type" => "object",
        "properties" => Dict(
            "action" => Dict(
                "type" => "string",
                "enum" => ["status", "pause", "resume"],
                "description" => "status (default), pause or resume",
            ),
        ),
        "required" => [],
    ),
    function (args)
        action = string(get(args, "action", "status"))
        if action == "pause"
            pause_indexing!()
        elseif action == "resume"
            resume_indexing!()
        elseif action != "status"
            return "Error: action must be status, pause or resume"
        end
        return indexing_status_text()
    end
)

# ============================================================================
# Low-Level Tools (for extensions calling via KaimonGate.call_tool)
# ============================================================================

qdrant_collection_exists_tool = @mcp_tool(
    :qdrant_collection_exists,
    "Check whether a Qdrant collection exists. Returns true/false.",
    Dict(
        "type" => "object",
        "properties" => Dict(
            "collection" =>
                Dict("type" => "string", "description" => "Name of the collection to check"),
        ),
        "required" => ["collection"],
    ),
    function (args)
        err = _require_services()
        err !== nothing && return err

        collection = get(args, "collection", "")
        isempty(collection) && return "Error: collection name is required"

        return QdrantClient.collection_exists(collection)
    end
)

qdrant_create_collection_tool = @mcp_tool(
    :qdrant_create_collection,
    "Create a new Qdrant collection with specified vector configuration.",
    Dict(
        "type" => "object",
        "properties" => Dict(
            "collection" =>
                Dict("type" => "string", "description" => "Name of the collection to create"),
            "vector_size" => Dict(
                "type" => "integer",
                "description" => "Dimension of vectors (default: 768)",
            ),
            "distance" => Dict(
                "type" => "string",
                "description" => "Distance metric: Cosine, Euclid, or Dot (default: Cosine)",
            ),
        ),
        "required" => ["collection"],
    ),
    function (args)
        err = _require_services()
        err !== nothing && return err

        collection = get(args, "collection", "")
        isempty(collection) && return "Error: collection name is required"
        vector_size = Int(get(args, "vector_size", 768))
        distance = get(args, "distance", "Cosine")

        ok = QdrantClient.create_collection(collection; vector_size = vector_size, distance = distance)
        return ok ? "Created collection '$collection' (dim=$vector_size, distance=$distance)" :
               "Error: failed to create collection '$collection'"
    end
)

qdrant_delete_collection_tool = @mcp_tool(
    :qdrant_delete_collection,
    "Delete a Qdrant collection.",
    Dict(
        "type" => "object",
        "properties" => Dict(
            "collection" =>
                Dict("type" => "string", "description" => "Name of the collection to delete"),
        ),
        "required" => ["collection"],
    ),
    function (args)
        err = _require_services()
        err !== nothing && return err

        collection = get(args, "collection", "")
        isempty(collection) && return "Error: collection name is required"

        ok = QdrantClient.delete_collection(collection)
        return ok ? "Deleted collection '$collection'" : "Collection '$collection' not found or already deleted"
    end
)

qdrant_upsert_points_tool = @mcp_tool(
    :qdrant_upsert_points,
    "Upsert points (vectors with payloads) into a Qdrant collection.",
    Dict(
        "type" => "object",
        "properties" => Dict(
            "collection" =>
                Dict("type" => "string", "description" => "Name of the collection"),
            "points" => Dict(
                "type" => "array",
                "description" => "Array of point dicts with 'id', 'vector', and 'payload' keys",
                "items" => Dict("type" => "object"),
            ),
        ),
        "required" => ["collection", "points"],
    ),
    function (args)
        err = _require_services()
        err !== nothing && return err

        collection = get(args, "collection", "")
        isempty(collection) && return "Error: collection name is required"
        points = get(args, "points", Dict[])
        isempty(points) && return "Error: points array is empty"

        points_vec, skipped = _points_with_vectors(points)
        note = isempty(skipped) ? "" :
            "; skipped $(length(skipped)) without a vector (ids: $(join(first(skipped, 10), ", "))" *
            (length(skipped) > 10 ? ", …" : "") * ")"
        isempty(points_vec) && return "Error: no point has a vector$note"
        ok = QdrantClient.upsert_points(collection, points_vec)
        return ok ? "Upserted $(length(points_vec)) points into '$collection'$note" :
               "Error: upsert failed for '$collection'$note"
    end
)

qdrant_delete_points_tool = @mcp_tool(
    :qdrant_delete_points,
    "Delete specific points by ID from a Qdrant collection.",
    Dict(
        "type" => "object",
        "properties" => Dict(
            "collection" =>
                Dict("type" => "string", "description" => "Name of the collection"),
            "point_ids" => Dict(
                "type" => "array",
                "description" => "Array of point IDs to delete (numeric or UUID; numeric strings like \"1\" delete integer-id points)",
                "items" => Dict("type" => "string"),
            ),
        ),
        "required" => ["collection", "point_ids"],
    ),
    function (args)
        err = _require_services()
        err !== nothing && return err

        collection = get(args, "collection", "")
        isempty(collection) && return "Error: collection name is required"
        # Don't force IDs to String — Qdrant IDs are integers or UUID strings,
        # and the client normalizes each one (a numeric "1" must delete the
        # point stored with integer id 1, not a string "1").
        point_ids = collect(get(args, "point_ids", []))
        isempty(point_ids) && return "No point IDs to delete"

        ok = QdrantClient.delete_points(collection, point_ids)
        return ok ? "Deleted $(length(point_ids)) points from '$collection'" :
               "Error: delete failed for '$collection'"
    end
)


# Idempotent single-collection FTS coverage: mirror a collection's `text` payloads
# into the local lexical index so qdrant_fts_search / search_code can find them.
# Wraps `ensure_fts_coverage` (qdrant_indexer_index.jl). Needs Qdrant (it scrolls
# payloads), so it keeps the service guard.
qdrant_ensure_fts_coverage_tool = @mcp_tool(
    :qdrant_ensure_fts_coverage,
    "Ensure a Qdrant collection's `text` payloads are mirrored into the local lexical (FTS5) index so qdrant_fts_search / search_code can find them. Idempotent: scrolls the collection's payloads (NO re-embedding) and clears+rebuilds its FTS rows. Call this after upserting points that carry a `text` payload via qdrant_upsert_points — the plain upsert path does NOT touch the FTS index (only the built-in code indexer co-writes it). Returns a JSON object {collection, chunks} with the number of chunks indexed.",
    Dict(
        "type" => "object",
        "properties" => Dict(
            "collection" =>
                Dict("type" => "string", "description" => "Name of the collection to FTS-cover"),
        ),
        "required" => ["collection"],
    ),
    function (args)
        err = _require_services()
        err !== nothing && return err

        collection = get(args, "collection", "")
        isempty(collection) && return "Error: collection is required"

        n = ensure_fts_coverage(String(collection))
        # Structured JSON (parses cleanly for _kt); `collection` is normalized to the
        # name the chunks are stored under (matches qdrant_fts_search's scoping).
        return JSON.json((collection = normalize_collection_name(String(collection)), chunks = n))
    end
)


# Low-level building blocks for extensions (e.g. KaimonSlate's doc pipeline):
# precomputed-vector search + Ollama embedding. Off the default agent surface
# (DEFAULT_OFF_TOOLS) but callable by trusted extensions via the service endpoint.
qdrant_search_tool = @mcp_tool(
    :qdrant_search,
    "Search a Qdrant collection with a pre-computed vector. Returns raw results with scores and payloads. Optional filter narrows results by payload fields (Qdrant filter syntax).",
    Dict(
        "type" => "object",
        "properties" => Dict(
            "collection" =>
                Dict("type" => "string", "description" => "Name of the collection"),
            "vector" => Dict(
                "type" => "array",
                "description" => "Query vector (Float64 array)",
                "items" => Dict("type" => "number"),
            ),
            "limit" => Dict(
                "type" => "integer",
                "description" => "Maximum number of results (default: 10)",
            ),
            "filter" => Dict(
                "type" => "object",
                "description" => "Qdrant payload filter (e.g., {\"must\": [{\"key\": \"tier\", \"match\": {\"value\": \"derived\"}}]})",
            ),
        ),
        "required" => ["collection", "vector"],
    ),
    function (args)
        err = _require_services()
        err !== nothing && return err

        collection = get(args, "collection", "")
        isempty(collection) && return "Error: collection name is required"
        raw_vector = get(args, "vector", Float64[])
        isempty(raw_vector) && return "Error: vector is required"
        vector = Vector{Float64}(raw_vector)
        limit = Int(get(args, "limit", 10))
        filter = get(args, "filter", nothing)

        # Serialize to a JSON string so the MCP layer wraps it as text content.
        return JSON.json(
            QdrantClient.search(collection, vector; limit = limit, filter = filter),
        )
    end
)

ollama_embed_tool = @mcp_tool(
    :ollama_embed,
    "Get an embedding vector for text using Ollama. Returns Vector{Float64}.",
    Dict(
        "type" => "object",
        "properties" => Dict(
            "text" =>
                Dict("type" => "string", "description" => "Text to embed"),
            "model" => Dict(
                "type" => "string",
                "description" => "Ollama embedding model (default: the model configured in search.json, else $DEFAULT_EMBEDDING_MODEL)",
            ),
        ),
        "required" => ["text"],
    ),
    function (args)
        # Follow the configured model, not the compiled-in default: an extension
        # embedding through this tool has to land in the same vector space as the
        # collections the indexer builds, or its vectors are silently unusable.
        model = get(args, "model", configured_embedding_model())
        err = _require_services(need_embedder = true, model = model)
        err !== nothing && return err

        text = get(args, "text", "")
        isempty(text) && return "Error: text is required"

        return _embedding_or_throw(get_embedding(text; model = model), model)
    end
)

"""
An embedding as the embed tool returns it. `get_embedding` returns an empty vector when the
backend fails; a caller that stored it would write a point Qdrant rejects, so this throws, which
reaches an extension as an error from `KaimonGate.call_tool`.
"""
function _embedding_or_throw(v::AbstractVector, model::AbstractString)
    isempty(v) && error("The embedding backend ($(embedding_backend())) returned no vector for model " *
                        "'$model'; see Kaimon's server log for why.")
    return v
end

"""
Split upsert points into those with a vector and the ids of those without one, which Qdrant
would reject (and log) one by one.
"""
function _points_with_vectors(points)
    ok, skipped = Dict[], Any[]
    for p in points
        v = p isa AbstractDict ? get(p, "vector", nothing) : nothing
        if v isa AbstractVector && !isempty(v)
            push!(ok, p)
        else
            push!(skipped, p isa AbstractDict ? get(p, "id", nothing) : nothing)
        end
    end
    return ok, skipped
end


# ============================================================================
# Tool Registration
# ============================================================================

function create_qdrant_tools()
    return [
        # Everyday surface
        qdrant_list_collections_tool,
        search_code_tool,                # hybrid; format="structured" replaces qdrant_fts_search
        grep_code_tool,                  # exact-pattern (ripgrep) counterpart to search_code
        qdrant_index_project_tool,
        qdrant_sync_index_tool,
        qdrant_reindex_file_tool,
        qdrant_indexing_tool,
        # Vector-DB admin — gated off by default via DEFAULT_OFF_TOOLS (kaimon_tools.jl)
        qdrant_collection_info_tool,
        qdrant_collection_exists_tool,
        qdrant_browse_collection_tool,
        qdrant_create_collection_tool,
        qdrant_delete_collection_tool,
        qdrant_upsert_points_tool,
        qdrant_delete_points_tool,
        qdrant_ensure_fts_coverage_tool,
        # Extension building blocks (off the agent surface, callable via the service
        # endpoint) — KaimonSlate's doc pipeline embeds + upserts + searches through these.
        qdrant_search_tool,
        ollama_embed_tool,
        # Removed from the surface: qdrant_search_code (deprecated alias of search_code),
        # qdrant_fts_search (folded into search_code format="structured").
    ]
end
