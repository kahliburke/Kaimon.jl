# ─────────────────────────────────────────────────────────────────────────────
# Kaimon Qdrant indexer · index_file/reindex/directory/project · sync_index  (split from qdrant_indexer.jl)
# ─────────────────────────────────────────────────────────────────────────────

# Deterministic point IDs (uuid5, SHA1-based) so the lexical and embedding passes
# derive identical IDs for the same chunk independently — and so reindexing unchanged
# content overwrites the same point instead of churning a fresh random UUID. The name
# folds collection + file + span + the full chunk text, so any content change yields a
# new ID (old one cleared by the reindex delete-by-file).
const _KAIMON_PID_NAMESPACE = UUID("d7a3e0b2-1c4f-5a86-9b3d-2e7f6c1a8b40")
function _chunk_point_id(collection::AbstractString, chunk::Dict)
    key = string(collection, '|', chunk["file"], '|', chunk["start_line"], '|', chunk["end_line"], '|', chunk["text"])
    # SHA1→hex first: Julia's uuid5 runs unescape_string on its name, which throws on
    # backslash sequences like `\d`/`\w` that are normal in regex-heavy code. Hashing to
    # a plain hex string makes the name escape-safe while staying deterministic.
    return string(uuid5(_KAIMON_PID_NAMESPACE, bytes2hex(sha1(key))))
end

"""Read a file's indexable text (PDF or plain), or `nothing` to skip. File-log only."""
function _read_indexable_content(file_path::String)
    isfile(file_path) || (with_index_logger(() -> @warn "File not found" file = file_path); return nothing)
    content = if endswith(lowercase(file_path), ".pdf")
        text = applicable(_extract_pdf_text, file_path) ? _extract_pdf_text(file_path) : nothing
        text === nothing && (with_index_logger(() -> @info "Skipping PDF (PDFIO not loaded)" file = basename(file_path)); return nothing)
        text
    else
        try
            read(file_path, String)
        catch e
            with_index_logger(() -> @warn "Failed to read file" file = basename(file_path) exception = e)
            return nothing
        end
    end
    isempty(strip(content)) && return nothing
    return content
end

"""
    _prepare_file_chunks(file_path, collection, max_length) -> Vector{Tuple{Dict,String}}

Read + chunk + size-split a file and attach a deterministic point ID to each piece.
Pure aside from reading the file (no Ollama/Qdrant), so the lexical and embedding passes
can each call it and get an identical `(chunk, point_id)` set. `[]` on skip/empty.
"""
function _prepare_file_chunks(file_path::String, collection::String, max_length::Int)
    content = _read_indexable_content(file_path)
    content === nothing && return Tuple{Dict,String}[]
    # A parse failure here usually means the file is being actively edited (transiently
    # invalid syntax) — skip quietly and let the next save reindex it, rather than
    # surfacing a loud "Error indexing" with a useless backtrace.
    chunks = try
        chunk_code(content, file_path)
    catch e
        with_index_logger(() -> @debug "Could not parse file for chunking (may be mid-edit); skipping" file = basename(file_path) reason = sprint(showerror, e))
        return Tuple{Dict,String}[]
    end
    isempty(chunks) && return Tuple{Dict,String}[]
    prepared = Tuple{Dict,String}[]
    seen = Set{String}()
    for chunk in chunks
        isempty(strip(chunk["text"])) && continue
        for sub in split_to_fit(chunk, max_length)
            # Overlapping windows can split into the same piece; keep one.
            pid = _chunk_point_id(collection, sub)
            pid in seen || (push!(seen, pid); push!(prepared, (sub, pid)))
        end
    end
    return prepared
end

"""Write the lexical (FTS5) rows for a file's prepared chunks. No Ollama. Idempotent
(delete-then-insert). Non-fatal on error. Returns the row count."""
function _write_fts!(file_path::String, collection::String, prepared::Vector{Tuple{Dict,String}})
    fts_rows = Dict[]
    for (chunk, point_id) in prepared
        push!(fts_rows, Dict(
            "point_id" => point_id,
            "collection" => collection,
            "file" => chunk["file"],
            "name" => chunk["name"],
            "type" => chunk["type"],
            "start_line" => chunk["start_line"],
            "end_line" => chunk["end_line"],
            "text" => chunk["text"],  # full text (not the 2000-char vector-payload truncation)
        ))
    end
    try
        FtsIndex.delete_file!(collection, file_path)
        FtsIndex.add_chunks!(fts_rows)
    catch e
        with_index_logger(() -> @warn "Lexical (FTS) index write failed (non-fatal)" file = basename(file_path) exception = e)
    end
    return length(fts_rows)
end

"""
The prepared chunks that need a vector: those whose point is missing, or was embedded by another
model. `have` maps the point IDs already stored to the model each was embedded with. A point's ID
covers its collection, file, span and text, so a stored point with this model is the same vector.
"""
_needs_embedding(prepared::Vector{Tuple{Dict,String}}, have::AbstractDict, model::AbstractString) =
    Tuple{Dict,String}[(c, pid) for (c, pid) in prepared if get(have, pid, nothing) != model]

"Characters of a chunk's text kept in its point payload."
const _PAYLOAD_TEXT_CHARS = 2000

"Hash of the exact text a vector was computed from."
_text_hash(text::AbstractString) = bytes2hex(sha1(text))

"""
The hash of the text a stored point's vector was computed from, or `nothing` when it can't be
known. Points written before `text_hash` was recorded only carry the first
`_PAYLOAD_TEXT_CHARS` characters of their text, which is the whole text only when shorter.
"""
function _stored_text_hash(payload::AbstractDict)
    h = get(payload, "text_hash", nothing)
    h isa AbstractString && return String(h)
    t = get(payload, "text", nothing)
    return t isa AbstractString && length(t) < _PAYLOAD_TEXT_CHARS ? _text_hash(t) : nothing
end

"The Qdrant payload stored with a chunk's vector."
function _chunk_payload(chunk::AbstractDict; collection::AbstractString,
                        project_path::AbstractString, embedding_model::AbstractString)
    payload = Dict{String,Any}(
        "file" => chunk["file"],
        "start_line" => chunk["start_line"],
        "end_line" => chunk["end_line"],
        "type" => chunk["type"],
        "name" => chunk["name"],
        "text" => first(chunk["text"], _PAYLOAD_TEXT_CHARS),  # Unicode-safe truncation
        "text_hash" => _text_hash(chunk["text"]),
        "project_path" => project_path,
        "collection" => collection,
        "indexed_at" => round(Int, time()),
        "embedding_model" => embedding_model,
        "kaimon_schema" => 1,  # schema version for future migrations
    )
    for key in ("signature", "parameters", "type_params", "parent_type", "is_mutable", "is_exported")
        if haskey(chunk, key) && !isempty(chunk[key])
            payload[key] = chunk[key]
        end
    end
    return payload
end

"""
    _carry_over_plan(old, prepared, embedding_model) -> (carried, stale)

Which vectors of a changed file can be kept. `old` are the file's stored points (with payload and
vector); `prepared` its new `(chunk, point_id)` pairs. A point ID covers the chunk's line span, so
an edit that shifts lines gives unchanged chunks new IDs. `carried` pairs each such chunk with a
stored vector computed by `embedding_model` from the same text, as `(chunk, point_id, vector)`.
`stale` are the stored IDs that no prepared chunk has.
"""
function _carry_over_plan(old::AbstractVector, prepared::Vector{Tuple{Dict,String}},
                          embedding_model::AbstractString)
    vectors = Dict{String,Any}()
    existing = Set{String}()
    for p in old
        push!(existing, string(p["id"]))
        pl = get(p, "payload", nothing)
        pl isa AbstractDict || continue
        get(pl, "embedding_model", nothing) == embedding_model || continue
        v = get(p, "vector", nothing)
        h = _stored_text_hash(pl)
        (v === nothing || h === nothing) || (vectors[h] = v)
    end
    carried = Tuple{Dict,String,Any}[]
    for (chunk, pid) in prepared
        pid in existing && continue
        v = get(vectors, _text_hash(chunk["text"]), nothing)
        v === nothing || push!(carried, (chunk, pid, v))
    end
    keep = Set(pid for (_, pid) in prepared)
    stale = [p["id"] for p in old if !(string(p["id"]) in keep)]
    return (carried = carried, stale = stale)
end

"""
    _replace_file_points!(collection, file_path, prepared; embedding_model, project_path) -> Int

Bring a changed file's stored points in line with its new chunks, without embedding: vectors of
unchanged text move to the chunks' new IDs (see [`_carry_over_plan`](@ref)), then every point no
chunk has is deleted. Only the chunks still without a point need embedding afterwards. Returns
the number of vectors carried over. If the file's points can't be read, they are all deleted, so
no stale vector outlives the change.
"""
function _replace_file_points!(collection::String, file_path::String,
                               prepared::Vector{Tuple{Dict,String}};
                               embedding_model::String, project_path::String)
    old = QdrantClient.points_by_file(collection, file_path; with_vector = true)
    if old === nothing
        QdrantClient.delete_by_file(collection, file_path)
        return 0
    end
    plan = _carry_over_plan(old, prepared, embedding_model)
    for batch in Iterators.partition(plan.carried, 64)
        QdrantClient.upsert_points(collection, Dict[
            Dict("id" => pid, "vector" => v,
                 "payload" => _chunk_payload(chunk; collection, project_path, embedding_model))
            for (chunk, pid, v) in batch])
    end
    QdrantClient.delete_points(collection, plan.stale)
    return length(plan.carried)
end

"""Embed a file's prepared chunks and upsert them to Qdrant under their shared deterministic IDs,
skipping the ones already stored with this model, so an interrupted index resumes where it stopped.
Returns `(written, pending)`: the vectors written and the chunks still lacking one. `pending > 0`
means the file must be retried on the next sync, so callers must not mark it indexed.

A pre-flight health check is not a substitute for `pending`: Pass 1 deletes the old points
before this runs, and the backend can die mid-sync (or one chunk can fail) after that
deletion. `pending == 0` also covers the resume case where every chunk was already embedded,
which a simple `written > 0` check would keep retrying forever."""
function _embed_upsert!(
    file_path::String,
    collection::String,
    prepared::Vector{Tuple{Dict,String}};
    embedding_model::String,
    project_path::String,
    embedder_up::Bool = ping_embedder(),
)
    isempty(prepared) && return (written = 0, pending = 0)
    if !embedder_up
        # One check per file, not six doomed POSTs per chunk. Conservatively leave every
        # chunk pending: some may already be embedded, but a recheck is cheap and safe.
        with_index_logger(() -> @warn "Skipping embeddings; embedding backend unavailable" backend = embedding_backend())
        return (written = 0, pending = length(prepared))
    end
    max_length = get_embedding_config(embedding_model).context_chars
    have = QdrantClient.point_payload_field(collection, [pid for (_, pid) in prepared], "embedding_model")
    points = Dict[]
    n = 0
    pending = 0
    for (chunk, point_id) in _needs_embedding(prepared, have, embedding_model)
        wait_while_paused()
        text = chunk["text"]

        # Chunks are already size-fit by split_to_fit; embed directly. A rare embed
        # failure retries on the truncated text under the SAME id (keeps FTS↔Qdrant 1:1);
        # if that also fails the chunk stays lexical-only.
        embedding = get_embedding(text; model=embedding_model)
        if isempty(embedding)
            embedding = get_embedding(first(text, max_length); model=embedding_model)
            if isempty(embedding)
                with_index_logger(() -> @warn "Failed to embed chunk; lexical-only" file = basename(file_path) start_line = chunk["start_line"])
                pending += 1
                continue
            end
        end

        payload = _chunk_payload(chunk; collection, project_path, embedding_model)
        push!(points, Dict("id" => point_id, "vector" => embedding, "payload" => payload))
        n += 1

        if length(points) >= 10
            QdrantClient.upsert_points(collection, points)
            points = Dict[]
        end
    end
    if !isempty(points)
        QdrantClient.upsert_points(collection, points)
    end
    return (written = n, pending = pending)
end

"A file is fully indexed only when no chunk is still waiting for a vector."
_embeddings_complete(result) = result.pending == 0

"""
    _index_files_two_pass(files, collection; project_path, embedding_model, reindex=false, verbose=true, silent=false) -> Int

Index a list of files **FTS-first**: Pass 1 writes the lexical (FTS5) rows for every
file (Ollama-free — keyword/identifier search lights up immediately), Pass 2 embeds +
upserts the vectors (the slow part). Deterministic IDs make re-preparing in Pass 2 line
up with Pass 1. With `reindex=true`, each file's stale Qdrant points are deleted in
Pass 1 first (changed content yields new IDs, orphaning the old chunks). Returns total
chunks. Shared by `index_directory` (fresh index) and `sync_index` (incremental).
"""
function _index_files_two_pass(
    files::Vector{String},
    collection::String;
    project_path::String,
    embedding_model::String,
    reindex::Bool=false,
    verbose::Bool=true,
    silent::Bool=false,
    progress_cb::Union{Nothing,Function}=nothing,
)
    isempty(files) && return 0
    max_length = get_embedding_config(embedding_model).context_chars
    n = length(files)
    # Report per-file progress to a watcher (e.g. a background job). `phase` is 1 (lexical)
    # or 2 (embeddings); called once per file even when it yields no chunks so the count
    # advances monotonically. Best-effort — a throwing callback must never abort indexing.
    report(phase, i, chunks) = progress_cb === nothing ? nothing :
        (try; progress_cb(phase, i, n, chunks); catch; end)
    index_progress!("lexical pass"; done = 0, total = n)

    # Pass 1 — lexical (Ollama-free): keyword/identifier search lights up here.
    !silent && verbose && println("Pass 1/2 (lexical): $n files…")
    for (i, f) in enumerate(files)
        # Pass 1 clears a changed file's vectors, so a pause stops it here rather than
        # leaving files without vectors until the resume.
        wait_while_paused()
        try
            prepared = _prepare_file_chunks(f, collection, max_length)
            if reindex
                # Keep the vectors of unchanged text under the chunks' new IDs and drop the
                # rest, so Pass 2 embeds only what changed and no stale vector lingers.
                try
                    _replace_file_points!(collection, f, prepared; embedding_model, project_path)
                catch e
                    with_index_logger(() -> @warn "Replacing a file's vectors failed; clearing them" file = basename(f) reason = sprint(showerror, e))
                    try; QdrantClient.delete_by_file(collection, f); catch; end
                end
            end
            isempty(prepared) || _write_fts!(f, collection, prepared)
        catch e
            with_index_logger(() -> @warn "Lexical pass failed for file" file = basename(f) reason = sprint(showerror, e))
        end
        report(1, i, 0)
        index_progress!("lexical pass"; done = i, total = n)
    end

    # Pass 2 — semantic (embeddings + vector upsert).
    !silent && verbose && println("Pass 2/2 (embeddings): $n files…")
    total = 0
    index_progress!("embedding"; done = 0, total = n)
    for (i, f) in enumerate(files)
        try
            prepared = _prepare_file_chunks(f, collection, max_length)
            if !isempty(prepared)
                !silent && verbose && println("  📄 $(basename(f)): $(length(prepared)) chunks")
                res = _embed_upsert!(f, collection, prepared; embedding_model=embedding_model, project_path=project_path)
                if _embeddings_complete(res)
                    record_indexed_file(project_path, f, mtime(f), length(prepared))
                    delete!(INDEX_FAILED_FILES[], f)
                else
                    # Lexical rows exist, but some vectors don't. Leave the file stale so
                    # a later sync retries it once the embedder is back.
                    INDEX_FAILED_FILES[][f] = get(INDEX_FAILED_FILES[], f, 0) + 1
                end
                total += length(prepared)
            end
        catch e
            e isa IndexCancelled && rethrow()
            INDEX_FAILED_FILES[][f] = get(INDEX_FAILED_FILES[], f, 0) + 1
            !silent && verbose && println("  ❌ Error indexing $(basename(f)): $e")
            with_index_logger(() -> @error "Error indexing file" file = f reason = sprint(showerror, e))
        end
        report(2, i, total)
        index_progress!("embedding"; done = i, total = n)
    end
    return total
end

"""
    index_file(file_path::String, collection::String; project_path::String=pwd(), verbose::Bool=true, silent::Bool=false) -> Int

Index a single file: write its lexical rows, then embed + upsert its vectors (the
single-file path, e.g. reindex-on-save — both halves in one go). Returns chunk count.
Set silent=true to suppress all output (logs to file only).
"""
function index_file(
    file_path::String,
    collection::String;
    project_path::String=pwd(),
    verbose::Bool=true,
    silent::Bool=false,
    embedding_model::String=resolve_search_model(collection),
)
    try
        max_length = get_embedding_config(embedding_model).context_chars
        prepared = _prepare_file_chunks(file_path, collection, max_length)
        isempty(prepared) && return 0

        !silent && verbose && println("  📄 $(basename(file_path)): $(length(prepared)) chunks")

        _write_fts!(file_path, collection, prepared)
        res = _embed_upsert!(file_path, collection, prepared; embedding_model=embedding_model, project_path=project_path)

        if _embeddings_complete(res)
            record_indexed_file(project_path, file_path, mtime(file_path), length(prepared))
            delete!(INDEX_FAILED_FILES[], file_path)
            with_index_logger(() -> @info "Successfully indexed file" file = basename(file_path) chunks = length(prepared))
        else
            INDEX_FAILED_FILES[][file_path] = get(INDEX_FAILED_FILES[], file_path, 0) + 1
        end
        return length(prepared)
    catch e
        e isa IndexCancelled && rethrow()
        INDEX_FAILED_FILES[][file_path] = get(INDEX_FAILED_FILES[], file_path, 0) + 1
        fail_count = INDEX_FAILED_FILES[][file_path]
        msg = "Error indexing $(basename(file_path))"
        !silent && verbose && println("  ❌ $msg: $e")
        with_index_logger(() -> @error msg file = file_path fail_count = fail_count reason = sprint(showerror, e))
        return 0
    end
end

"""
    reindex_file(file_path::String, collection::String; project_path::String=pwd(), verbose::Bool=true, silent::Bool=false) -> Int

Re-index a single file: replace its stored points with its current chunks, keeping the vectors
of unchanged text, then embed the rest. Returns number of chunks indexed.
Set silent=true to suppress all output (logs to file only).
"""
function reindex_file(
    file_path::String,
    collection::String;
    project_path::String=pwd(),
    verbose::Bool=true,
    silent::Bool=false,
    embedding_model::String=resolve_search_model(collection),
)
    collection = normalize_collection_name(collection)
    !silent && verbose && println("  Re-indexing: $(basename(file_path))")
    with_index_logger(() -> @info "Re-indexing file" file = basename(file_path))

    try
        max_length = get_embedding_config(embedding_model).context_chars
        prepared = _prepare_file_chunks(file_path, collection, max_length)
        _replace_file_points!(collection, file_path, prepared; embedding_model, project_path)
    catch e
        with_index_logger(() -> @warn "Replacing a file's vectors failed; clearing them" file = basename(file_path) reason = sprint(showerror, e))
        QdrantClient.delete_by_file(collection, file_path)
    end

    return index_file(file_path, collection; project_path=project_path, verbose=verbose, silent=silent, embedding_model=embedding_model)
end

"""
    _qdrant_distinct_files(collection; batch=256) -> Set{String}

Scroll a Qdrant collection and collect the distinct `file` payload values. Heavier
than the FTS list (a full scroll), so only used for `deep` reconciliation — to catch
points whose FTS co-write failed (FTS writes are best-effort) and were then deleted.
"""
function _qdrant_distinct_files(collection::String; batch::Int=256)
    files = Set{String}()
    QdrantClient.collection_exists(collection) || return files
    offset = nothing
    while true
        res = QdrantClient.scroll_points(collection; limit=batch, offset=offset, with_vector=false)
        haskey(res, "error") && break
        pts = get(res, "points", [])
        isempty(pts) && break
        for pt in pts
            f = get(get(pt, "payload", Dict()), "file", "")
            (f === nothing || isempty(f)) && continue
            push!(files, String(f))
        end
        offset = get(res, "next_page_offset", nothing)
        offset === nothing && break
    end
    return files
end

"""
    _orphan_files(collection; deep=false) -> Vector{String}

The indexed files for `collection` that no longer exist on disk. Candidate set is
the FTS `distinct_files` list (cheap, and a faithful proxy since `index_file`
dual-writes Qdrant + FTS); with `deep=true` it is unioned with the Qdrant scroll.
Pure (no side effects) so the detection logic is unit-testable without Qdrant.
"""
function _orphan_files(collection::String; deep::Bool=false)
    collection = normalize_collection_name(collection)
    candidates = Set{String}()
    try
        union!(candidates, FtsIndex.distinct_files(collection))
    catch e
        with_index_logger(() -> @warn "FTS distinct_files failed during orphan scan" collection = collection exception = e)
    end
    if deep
        try
            union!(candidates, _qdrant_distinct_files(collection))
        catch e
            with_index_logger(() -> @warn "Qdrant distinct-file scan failed during orphan scan" collection = collection exception = e)
        end
    end
    # A point with no file (ingested through qdrant_upsert_points, e.g. package docstrings) is not
    # backed by anything on disk, so it can never be an orphan.
    return String[f for f in candidates if !isempty(f) && !isfile(f)]
end

"""
    prune_orphans!(collection; project_path=nothing, deep=false, verbose=true, silent=false) -> NamedTuple

Remove index entries for files that no longer exist on disk, from BOTH the vector
(Qdrant — project + global collections) and lexical (FTS) indexes. When `project_path`
is given, also drops the file from the index-state cache. Returns
`(pruned=N, live=M, files=[...])` where `live` is the count of still-existing indexed
files (used by the sweep to detect wholesale-missing collections).

Each delete is guarded independently: an FTS failure must not abort the Qdrant cleanup
and vice versa.
"""
function prune_orphans!(
    collection::String;
    project_path::Union{String,Nothing}=nothing,
    deep::Bool=false,
    verbose::Bool=true,
    silent::Bool=false,
)
    col = normalize_collection_name(collection)
    orphans = _orphan_files(col; deep=deep)

    # Count of still-live indexed files (for wholesale-missing detection).
    live = 0
    try
        live = count(isfile, FtsIndex.distinct_files(col))
    catch
    end

    isempty(orphans) && return (pruned=0, live=live, files=String[])

    for file_path in orphans
        !silent && verbose && println("  Removing orphan: $(basename(file_path))")
        with_index_logger(() -> @info "Removing orphaned index entry" collection = col file = basename(file_path))
        try; QdrantClient.delete_by_file(col, file_path); catch; end
        try; FtsIndex.delete_file!(col, file_path); catch; end
        project_path !== nothing && try; remove_indexed_file(project_path, file_path); catch; end
    end
    return (pruned=length(orphans), live=live, files=orphans)
end

"""
    gc_index_orphans!(; deep=false, drop_empty=false, verbose=true, silent=false) -> NamedTuple

Cross-collection sweep: prune orphaned index entries from every project collection
(both Qdrant and FTS). Reaches collections that per-project [`sync_index`](@ref) can
never touch — e.g. a project whose source tree was deleted wholesale. With
`drop_empty=true`, a collection left with zero on-disk files is dropped entirely
(Qdrant collection + FTS rows); otherwise it is left intact with a logged notice
(at startup an empty collection is indistinguishable from a temporarily-unavailable
mount/worktree). Returns `(pruned=N, dropped=[...], collections=K)`.
"""
function gc_index_orphans!(; deep::Bool=false, drop_empty::Bool=false, verbose::Bool=true, silent::Bool=false)
    gc = global_collection_name()
    cols = Set{String}()
    try; union!(cols, QdrantClient.list_collections()); catch; end
    try; union!(cols, (c.collection for c in FtsIndex.coverage().collections)); catch; end
    delete!(cols, gc)

    total_pruned = 0
    dropped = String[]
    for col in cols
        res = try
            prune_orphans!(col; deep=deep, verbose=verbose, silent=silent)
        catch e
            with_index_logger(() -> @warn "Orphan prune failed" collection = col exception = e)
            continue
        end
        total_pruned += res.pruned
        if res.live == 0 && (res.pruned > 0 || drop_empty)
            if drop_empty
                !silent && verbose && println("  Dropping empty collection: $col")
                with_index_logger(() -> @info "Dropping empty collection (no files on disk)" collection = col)
                try; QdrantClient.delete_collection(col); catch; end
                try; FtsIndex.clear_collection!(col); catch; end
                push!(dropped, col)
            else
                with_index_logger(() -> @warn "Collection has no files on disk — possible deleted project or unavailable mount; run gc_index_orphans!(drop_empty=true) to drop" collection = col)
            end
        end
    end
    return (pruned=total_pruned, dropped=dropped, collections=length(cols))
end

"""
    index_directory(dir_path::String, collection::String; project_path::String=pwd(), extensions::Vector{String}=DEFAULT_INDEX_EXTENSIONS, verbose::Bool=true, silent::Bool=false) -> Int

Index all matching files in a directory. Returns total chunks indexed.
File selection goes through `collect_index_files`, so `.gitignore`, build/vendor
directories, and generated artifacts are excluded here exactly as they are for a
whole-project index. Set silent=true to suppress all output (logs to file only).
"""
function index_directory(
    dir_path::String,
    collection::String;
    project_path::String=pwd(),
    extensions::Vector{String}=DEFAULT_INDEX_EXTENSIONS,
    exclude_dirs::Vector{String}=String[],
    verbose::Bool=true,
    silent::Bool=false,
    embedding_model::String=resolve_search_model(collection),
    progress_cb::Union{Nothing,Function}=nothing,
)
    total_chunks = 0
    isdir(dir_path) || return total_chunks

    files = collect_index_files(project_path; dirs=[dir_path],
                                extensions=extensions, exclude_dirs=exclude_dirs)

    !silent && verbose && println("Found $(length(files)) files to index")
    with_index_logger(() -> @info "Indexing directory" dir = dir_path file_count = length(files))

    total_chunks = _index_files_two_pass(
        files, collection;
        project_path=project_path, embedding_model=embedding_model,
        reindex=false, verbose=verbose, silent=silent, progress_cb=progress_cb,
    )

    with_index_logger(() -> @info "Directory indexing complete" total_chunks = total_chunks)
    return total_chunks
end

"""
    index_project(project_path::String=pwd(); collection::Union{String,Nothing}=nothing, recreate::Bool=false, silent::Bool=false, extra_dirs::Vector{String}=String[], extensions::Vector{String}=DEFAULT_INDEX_EXTENSIONS) -> Int

Index a Julia project into Qdrant. Uses project directory name as collection if not specified.

# Arguments
- `project_path`: Path to project root (default: current directory)
- `collection`: Collection name (default: project directory name)
- `recreate`: Delete and recreate collection (default: false)
- `silent`: Suppress all output (default: false)
- `extra_dirs`: Additional directories to index beyond configured defaults (e.g., ["frontend/src", "dashboard-ui/src"])
- `extensions`: File extensions to index (default: the project's configured list, else
  git-aware auto-detection, else `DEFAULT_INDEX_EXTENSIONS`)

# Returns
Total number of chunks indexed across all directories.

# Configuration
Directories and extensions are resolved by `resolve_index_config`: the search config
(`~/.config/kaimon/search.json`) first, then the index-state cache, then git-aware
auto-detection. Use the Search Config panel in the TUI to pin them explicitly.

The file set itself comes from `collect_index_files`, which the stale-file counter also
uses — so what the Collection Manager reports as stale is what a sync actually visits.
"""
function index_project(
    project_path::String=pwd();
    collection::Union{String,Nothing}=nothing,
    recreate::Bool=false,
    silent::Bool=false,
    extra_dirs::Vector{String}=String[],
    extensions::Union{Vector{String},Nothing}=nothing,
    source::String="manual",
    embedding_model::String=_load_embedding_model(),
    progress_cb::Union{Nothing,Function}=nothing,
)
    # Use project name as collection if not specified; always normalize
    col_name = collection === nothing ? get_project_collection_name(project_path) : normalize_collection_name(collection)

    # Config resolution and file enumeration are shared with sync_index and the
    # Collection Manager's stale count, so all three see the same file set (#80).
    cfg = resolve_index_config(project_path; extensions=extensions, extra_dirs=extra_dirs)
    dirs_to_index = cfg.dirs
    actual_extensions = cfg.extensions
    config_exclude_dirs = cfg.exclude_dirs

    if !isempty(cfg.missing_dirs)
        !silent && @warn "Configured index directory not found, skipping" dirs = cfg.missing_dirs
        with_index_logger(() -> @warn "Configured index directory not found" project = project_path dirs = cfg.missing_dirs)
    end

    files_to_index = collect_index_files(project_path; dirs=dirs_to_index,
        extensions=actual_extensions, exclude_dirs=config_exclude_dirs)

    # Registration and collection setup still run on an empty result, so a `recreate`
    # of an emptied project still purges and the project stays configurable.
    if isempty(files_to_index)
        !silent && @warn "No indexable files found" project = project_path dirs = dirs_to_index extensions = actual_extensions
        with_index_logger(() -> @warn "No indexable files found" project = project_path dirs = dirs_to_index extensions = actual_extensions origin = cfg.origin)
    end

    # Resolve the effective model. A recreate (or a brand-new collection) uses the
    # requested model; indexing INTO an existing collection keeps the model it was
    # built with (recorded, else DEFAULT for legacy) so we never mix vector spaces.
    existing_collections = QdrantClient.list_collections()
    col_exists = col_name in existing_collections
    if !recreate && col_exists
        eff_model = resolve_search_model(col_name)
        if eff_model != embedding_model
            !silent && @warn "Indexing into an existing collection with its own model (vectors from different models don't mix)" collection = col_name effective = eff_model requested = embedding_model
        end
        embedding_model = eff_model
    end

    # Get vector size for the embedding model
    embedding_config = get_embedding_config(embedding_model)
    vector_size = embedding_config.dims

    if recreate
        !silent && println("Recreating collection '$col_name' (model: $embedding_model, dims: $vector_size)...")
        with_index_logger(() -> @info "Recreating collection" collection = col_name model = embedding_model vector_size = vector_size)
        QdrantClient.delete_collection(col_name)
        QdrantClient.create_collection(col_name; vector_size=vector_size)
        # Purge the lexical index for this collection in lockstep.
        try; FtsIndex.clear_collection!(col_name); catch; end
    elseif !col_exists
        !silent && println("Creating collection '$col_name' (model: $embedding_model, dims: $vector_size)...")
        with_index_logger(() -> @info "Creating collection" collection = col_name model = embedding_model vector_size = vector_size)
        QdrantClient.create_collection(col_name; vector_size=vector_size)
    end

    # Stamp the model so searches query with the right one and future incremental
    # indexing stays consistent.
    set_collection_model!(col_name, embedding_model)

    !silent && println("Indexing $(length(files_to_index)) file$(length(files_to_index) == 1 ? "" : "s") from $(length(dirs_to_index)) director$(length(dirs_to_index) == 1 ? "y" : "ies") into collection '$col_name'...")
    with_index_logger(() -> @info "Indexing project" collection = col_name dirs = dirs_to_index extensions = actual_extensions files = length(files_to_index) origin = cfg.origin)

    # Register project before indexing so that record_indexed_file can persist
    # per-file state to the registry during the loop (external projects store
    # index_state inside the registry entry; if the entry doesn't exist yet,
    # save_index_state silently drops every file's mtime record).
    register_project!(
        project_path;
        collection = col_name,
        dirs = dirs_to_index,
        extensions = actual_extensions,
        exclude_dirs = config_exclude_dirs,
        source = source,
    )

    # One pass over the whole enumerated set, so progress `(phase, done, total, chunks)`
    # counts against the project's real file total instead of restarting per directory.
    total_chunks = _index_files_two_pass(
        files_to_index, col_name;
        project_path=project_path, embedding_model=embedding_model,
        reindex=false, verbose=!silent, silent=silent, progress_cb=progress_cb,
    )

    # Save completion timestamp to index cache
    state = load_index_state(project_path)
    state["last_indexed"] = round(Int, time())
    save_index_state(project_path, state)

    return total_chunks
end

"""
    sync_index(project_path::String=pwd(); collection::Union{String,Nothing}=nothing, verbose::Bool=true, silent::Bool=false) -> NamedTuple

Sync the Qdrant index with the current state of files on disk.
- Re-indexes files that have been modified since last index
- Removes index entries for deleted files
- Skips unchanged files

Uses the directory and extension configuration from the initial index_project call.

Returns (reindexed=N, deleted=M, chunks=K)
Set silent=true to suppress all output (logs to file only).
"""
# ── Sync coalescing guard ─────────────────────────────────────────────────────
# Many independent triggers call sync_index for the same project (Revise callback +
# event watcher, TUI + headless periodic sync, the MCP tool, the manage panel). On a
# large backlog a sync runs longer than the trigger interval, so without a guard the
# runs overlap — reprocessing the same files and racing on the index-state JSON, so the
# backlog never converges. _run_coalesced serializes per project and collapses rapid
# triggers into a single pending re-run.
const _SYNC_GUARD_LOCK = ReentrantLock()
const _SYNC_RUNNING = Set{String}()   # project keys with a sync in flight
const _SYNC_PENDING = Set{String}()   # keys with one coalesced re-run queued

"""
    _run_coalesced(key, f) -> result | nothing

Run `f()` for `key`, serialized per key. If a run is already in flight, mark a single
pending re-run and return `nothing` (the trigger is coalesced). When a run finishes, if
a re-run was requested it loops once more (to pick up changes that arrived mid-run). The
key is always cleared, even on error.
"""
function _run_coalesced(key::String, f)
    proceed = lock(_SYNC_GUARD_LOCK) do
        if key in _SYNC_RUNNING
            push!(_SYNC_PENDING, key)
            return false
        end
        push!(_SYNC_RUNNING, key)
        return true
    end
    proceed || return nothing

    try
        local result = nothing
        while true
            result = f()
            rerun = lock(_SYNC_GUARD_LOCK) do
                if key in _SYNC_PENDING
                    delete!(_SYNC_PENDING, key)
                    return true
                end
                delete!(_SYNC_RUNNING, key)
                return false
            end
            rerun || break
        end
        return result
    catch e
        lock(_SYNC_GUARD_LOCK) do
            delete!(_SYNC_RUNNING, key)
            delete!(_SYNC_PENDING, key)
        end
        rethrow(e)
    end
end

"""
    sync_pending(project_path; collection=nothing) -> Bool

Whether [`sync_index`](@ref) would change anything: a file is new or modified since it was
indexed, or an indexed file is gone from disk. Reads the file list, file times, the index
state and the lexical index's file list, and never calls the embedding model, so it can
decide whether a sync is worth queueing.
"""
function sync_pending(project_path::String; collection::Union{String,Nothing}=nothing)
    col_name = collection === nothing ? get_project_collection_name(project_path) : normalize_collection_name(collection)
    cfg = resolve_index_config(project_path)
    isempty(cfg.dirs) && return false
    files = collect_index_files(project_path; dirs=cfg.dirs,
        extensions=cfg.extensions, exclude_dirs=cfg.exclude_dirs)
    isempty(_filter_stale(project_path, files)) || return true
    isempty(get_deleted_files(project_path)) || return true
    return !isempty(_orphan_files(col_name))
end

function sync_index(
    project_path::String=pwd();
    collection::Union{String,Nothing}=nothing,
    verbose::Bool=true,
    silent::Bool=false,
)
    # Coalesce overlapping syncs of the same project (see _run_coalesced). A coalesced
    # trigger returns a zero-result of the usual shape so callers reading
    # .reindexed/.deleted/.chunks keep working. (Pass the thunk explicitly — a `do`
    # block would bind it as the FIRST arg, ahead of the key.)
    result = _run_coalesced(
        abspath(project_path),
        () -> _sync_index_impl(project_path; collection=collection, verbose=verbose, silent=silent),
    )
    if result === nothing
        with_index_logger(() -> @debug "sync_index already running for project; coalesced" project = abspath(project_path))
        return (reindexed=0, deleted=0, chunks=0)
    end
    return result
end

function _sync_index_impl(
    project_path::String=pwd();
    collection::Union{String,Nothing}=nothing,
    verbose::Bool=true,
    silent::Bool=false,
)
    col_name = collection === nothing ? get_project_collection_name(project_path) : normalize_collection_name(collection)

    # Same resolver the indexer and the Collection Manager use, so a sync visits exactly
    # the files the TUI reported as stale (#80).
    cfg = resolve_index_config(project_path)
    dirs_to_sync = cfg.dirs
    if isempty(dirs_to_sync)
        !silent && verbose && println("⚠️  No indexable directories found for '$col_name'")
        with_index_logger(() -> @warn "No indexable directories found" collection = col_name project = project_path)
        return (reindexed=0, deleted=0, chunks=0)
    end

    !silent && verbose && println("🔄 Syncing index for collection '$col_name' ($(length(dirs_to_sync)) director$(length(dirs_to_sync) == 1 ? "y" : "ies"))...")
    with_index_logger(() -> @info "Starting index sync" collection = col_name dirs = dirs_to_sync extensions = cfg.extensions origin = cfg.origin)

    index_progress!("scanning files")
    all_files = collect_index_files(project_path; dirs=dirs_to_sync,
        extensions=cfg.extensions, exclude_dirs=cfg.exclude_dirs)
    stale_files = _filter_stale(project_path, all_files)

    # Deleted files: the union of cache-tracked-but-missing (fast path) and any
    # orphans the cache no longer knows about (cache reset, narrowed dirs, indexed
    # elsewhere) — found by reconciling the FTS file list against disk. This prunes
    # BOTH the vector and lexical indexes; the cache-only path used to miss the FTS
    # side entirely, leaving stale lexical hits.
    deleted_files = unique(vcat(get_deleted_files(project_path), _orphan_files(col_name)))

    reindexed = 0
    deleted = 0
    total_chunks = 0

    # Handle deleted files (remove from the project collection + FTS)
    isempty(deleted_files) || index_progress!("removing deleted files"; total = length(deleted_files))
    for file_path in deleted_files
        !silent && verbose && println("  Removing deleted: $(basename(file_path))")
        with_index_logger(() -> @info "Removing deleted file" file = basename(file_path))
        try; QdrantClient.delete_by_file(col_name, file_path); catch; end
        try; FtsIndex.delete_file!(col_name, file_path); catch; end
        remove_indexed_file(project_path, file_path)
        deleted += 1
    end

    # Re-index stale files FTS-first: Pass 1 refreshes the lexical index for the whole
    # stale set (keyword search updates immediately, even on a huge backlog), Pass 2
    # backfills embeddings. reindex=true clears each file's old vectors first.
    total_chunks += _index_files_two_pass(
        stale_files, col_name;
        project_path=project_path, embedding_model=resolve_search_model(col_name),
        reindex=true, verbose=verbose, silent=silent,
    )
    reindexed = length(stale_files)

    if !silent && verbose
        if reindexed == 0 && deleted == 0
            println("✓ Index is up to date")
        else
            println(
                "✓ Sync complete: $reindexed files re-indexed ($total_chunks chunks), $deleted files removed",
            )
        end
    end

    if reindexed > 0 || deleted > 0
        state = load_index_state(project_path)
        state["last_indexed"] = round(Int, time())
        save_index_state(project_path, state)
    end
    with_index_logger(() -> @info "Index sync complete" reindexed = reindexed deleted = deleted chunks = total_chunks)
    return (reindexed=reindexed, deleted=deleted, chunks=total_chunks)
end

"""
    backfill_fts!(collection; batch=256) -> Int

Build the lexical (FTS5) index for an already-vector-indexed collection by
scrolling its Qdrant payloads — **no re-embedding**. Each payload already carries
`text` + metadata, so this is cheap and is how existing indexes light up hybrid
search without a re-index. Clears the collection's FTS rows first (idempotent).
Returns the number of chunks written. Skips the global cross-project collection
(lexical search spans per-project collections directly).
"""
function backfill_fts!(collection::String; batch::Int=256)
    collection = normalize_collection_name(collection)
    collection == global_collection_name() && return 0
    QdrantClient.collection_exists(collection) || return 0

    FtsIndex.clear_collection!(collection)
    total = 0
    offset = nothing
    while true
        res = QdrantClient.scroll_points(collection; limit=batch, offset=offset, with_vector=false)
        haskey(res, "error") && break
        pts = get(res, "points", [])
        isempty(pts) && break

        rows = Dict[]
        for pt in pts
            payload = get(pt, "payload", Dict())
            txt = get(payload, "text", "")
            (txt === nothing || isempty(txt)) && continue
            push!(rows, Dict(
                "point_id" => get(pt, "id", nothing),
                "collection" => collection,
                "file" => get(payload, "file", ""),
                "name" => get(payload, "name", ""),
                "type" => get(payload, "type", ""),
                "start_line" => get(payload, "start_line", 0),
                "end_line" => get(payload, "end_line", 0),
                "text" => txt,
                # Mirror opt-in metadata (e.g. {"module":"X"}) from the Qdrant payload so
                # the lexical side's metadata filters work, not just the direct-ingest path.
                "metadata" => get(payload, "metadata", nothing),
            ))
        end
        total += FtsIndex.add_chunks!(rows)

        offset = get(res, "next_page_offset", nothing)
        offset === nothing && break
    end
    with_index_logger(() -> @info "FTS backfill complete" collection = collection chunks = total)
    return total
end

"""
    ensure_fts_coverage(collection::String) -> Int

Ensure one collection's payloads are mirrored into the lexical (FTS5) index so
[`fts_search`](@ref) / hybrid search can find them, and return the chunk count.

Thin, idempotent public wrapper over [`backfill_fts!`](@ref): scrolls the
collection's Qdrant payloads (each carrying a `text` field) — **no re-embedding** —
and clears+rebuilds its FTS rows. Call this AFTER writing points with a `text`
payload via the plain upsert path (`QdrantClient.upsert_points` /
`qdrant_upsert_points`), which does NOT touch the FTS index — only Kaimon's own
`index_file` pipeline co-writes FTS. Safe to call repeatedly: once FTS is at parity
it just re-scrolls and rewrites the same rows.
"""
ensure_fts_coverage(collection::String) = backfill_fts!(collection)

"""Backfill the lexical index for every vector-indexed project collection."""
function backfill_fts_all!()
    gc = global_collection_name()
    counts = Pair{String,Int}[]
    for col in QdrantClient.list_collections()
        col == gc && continue
        n = try; backfill_fts!(col); catch; 0; end
        push!(counts, col => n)
    end
    return counts
end

"""
    ensure_fts_coverage!() -> Vector{Pair{String,Int}}

Bring the lexical (FTS5) index up to parity with the vector index, then return the
collections it (re)built. For each vector collection, if its lexical coverage is
materially below its Qdrant point count — e.g. a collection indexed before the 2.0
hybrid-search upgrade, when no FTS index existed — backfill it from Qdrant payloads
(no re-embedding). Idempotent: once the counts match this is a cheap no-op (one
info call per collection), so it's safe to run on every startup; if the FTS DB is
ever lost it self-heals on the next boot. Runs in the background at startup.
"""
function ensure_fts_coverage!()
    QdrantClient.ping() || return Pair{String,Int}[]
    drop_legacy_global_collection!()
    gc = global_collection_name()
    cov = try; FtsIndex.coverage(); catch; (collections = NamedTuple[], total = 0); end
    fts_counts = Dict(c.collection => c.n for c in cov.collections)

    built = Pair{String,Int}[]
    pruned = 0
    for col in QdrantClient.list_collections()
        col == gc && continue
        # Self-healing GC: drop index entries for files removed since last index,
        # from both Qdrant and FTS (cheap — an FTS DISTINCT scan + isfile). Individual
        # orphans only; a wholesale-missing collection is left intact (at boot that's
        # indistinguishable from an unavailable mount/worktree) — use
        # gc_index_orphans!(drop_empty=true) to drop those.
        pruned += try
            prune_orphans!(col; verbose = false, silent = true).pruned
        catch e
            with_index_logger(() -> @warn "Startup orphan prune failed" collection = col exception = e)
            0
        end
        qn = try
            round(Int, get(QdrantClient.get_collection_info(col), "points_count", 0))
        catch; 0; end
        qn == 0 && continue
        # The mapping is 1:1 — every non-empty chunk is exactly one Qdrant point
        # and one FTS row — so a correct index has fcount == qcount. Any shortfall
        # means FTS genuinely fell behind (never built, or a co-write that threw),
        # so rebuild it; once parity is reached this is a no-op (no churn). A
        # concurrent reindex_file deletes by (collection, file), so any transient
        # duplicate self-heals on that file's next reindex.
        if get(fts_counts, col, 0) < qn
            n = try
                backfill_fts!(col)
            catch e
                with_index_logger(() -> @warn "FTS coverage backfill failed" collection = col exception = e)
                continue
            end
            n > 0 && push!(built, col => n)
        end
    end
    (isempty(built) && pruned == 0) || with_index_logger(() -> @info "FTS coverage sync complete" built = built orphans_pruned = pruned)
    return built
end

"""
    _spawn_fts_coverage_sync!(; delay=8) -> Task

Run [`ensure_fts_coverage!`](@ref) once in the background, after a short delay so
startup auto-indexing settles first. Called from BOTH startup paths — the TUI
(`Tachikoma.setup!`) and headless (`_start_gate_services!`) — since they don't
share a single init. Errors are non-fatal and logged.
"""
function _spawn_fts_coverage_sync!(; delay::Real = 8)
    code_indexing() || return nothing
    return Threads.@spawn begin
        try
            sleep(delay)
            ensure_fts_coverage!()
        catch e
            with_index_logger(() -> @warn "FTS coverage sync failed" exception = e)
        end
    end
end

