# Code Search

Kaimon gives you **two complementary tools** for finding code, both repo-scoped,
`.gitignore`-aware, and richer than shell `grep`/`find` (every hit carries its
enclosing function or struct):

- **`search_code`** — find code by **meaning**. Describe a concept or behaviour
  ("function that handles HTTP routing") and a hybrid semantic + lexical engine
  returns one ranked list. Reach for it when exploring or when you can't name
  what you're looking for — it's the default for learning a codebase.
- **`grep_code`** — find an **exact pattern**. Give it a literal string or regex
  (a symbol, a call site, a `TODO`) and it runs a real regex over the live working
  tree, returning every match with its enclosing symbol.

Rule of thumb: **describe it → `search_code`; already hold the exact token →
`grep_code`.** Default to `search_code` when exploring — `grep_code` only finds the
text you type, so it can't see synonyms, indirection, or code you didn't know to
name; guessing a symbol and grepping it is the classic miss. Reach for `grep_code`
the moment you have a real identifier or string in hand. Most of this page covers
`search_code` (the semantic engine); `grep_code` is summarized in its own section at
the end.

![Kaimon search tab](./assets/kaimon_search.gif)

## How It Works

1. Source files are split into **chunks** (function definitions, struct definitions, and sliding text windows).
2. Each chunk is converted into a vector embedding using a local Ollama model **and** mirrored into a local SQLite/FTS5 full-text index.
3. Embeddings are stored in a Qdrant vector database; the chunk text + metadata are stored in the lexical index.
4. When you search, the query is embedded and compared against stored vectors (semantic), and matched against the full-text index (lexical). The two ranked lists are fused with [Reciprocal Rank Fusion](https://en.wikipedia.org/wiki/Learning_to_rank) so a chunk found by both rises to the top.

All processing happens locally — no code leaves your machine.

## Hybrid Search (Semantic + Lexical)

The lexical half is a local SQLite/FTS5 index with two tokenizers — word-level
(`get_ollama_embedding` → `get`/`ollama`/`embedding`) and trigram (substring, so
`eval_with` finds `_eval_with_capture`). It catches exactly what embeddings miss:
exact identifiers, error strings, config keys, and rare tokens. The keyword half
also supports FTS query syntax — phrases (`"exact phrase"`), boolean
(`memory AND leak`), and prefix (`mem*`) — through the same query box.

### Modes

`search_code` takes an optional `mode`:

| Mode | Behavior |
|---|---|
| `hybrid` (default) | Semantic + lexical, fused. Best results; no need to think about it. |
| `semantic` | Vector search only. |
| `lexical` | Exact keyword/identifier only. **Works even when Ollama/Qdrant are down** (the index is local SQLite). |

Each result is tagged with its origin: `⚯` found by both, `≈` semantic, `⚡` exact
keyword, `⊂` substring — and lexical hits show the matched snippet.

In `hybrid` mode the engine **weights the lexical arm by the shape of your query**,
so you don't have to tune anything: a natural-language sentence leans almost fully
semantic (keyword coincidences can't crowd out the conceptual answer), while a
quoted `"exact phrase"`, a boolean (`AND`/`OR`/`NOT`), or a bare code-shaped symbol
leans lexical. Overlapping hits (a sliding window that contains a definition, or the
same span found by several methods) are **collapsed before the top-N cut**, so you
get distinct results rather than repeats of one span — but pure exact-symbol hunts
still belong in `grep_code`.

### Structured Output and Filters

`search_code` takes two more options for programmatic and scoped use:

- `format="structured"` returns a JSON array of hits —
  `{point_id, name, file, type, start_line, end_line, text, snippet, sources, score}` —
  instead of the ranked text.
- `filters={field: [allowed values]}` restricts results to indexed chunks whose
  `metadata` matches (AND across fields, any-of within a field), applied in-query on
  both the vector and lexical engines so `limit` is honoured after filtering.

### Resilience

Hybrid mode degrades gracefully: if embeddings are unavailable (Ollama down or a
missing model) or Qdrant is unreachable, search automatically falls back to
lexical-only results with a note, instead of failing. The lexical index is local,
so basic search keeps working through service outages.

## Requirements

Semantic search requires two external services running locally:

- **Qdrant** — a vector database that stores and searches embeddings.
- **Ollama** — a local model runner that generates embeddings from text.

### Setting Up Qdrant

**Managed Qdrant (no Docker required).** Kaimon can run Qdrant for you. On the
Search tab, when Qdrant isn't reachable the status row shows:

    ○ Qdrant  [l] enable managed Qdrant

Press `l` and Kaimon downloads the Qdrant binary (via `Qdrant_jll`) into a private
service environment, launches it on the default port (`6333`), and stores its data
under `~/.cache/kaimon/qdrant/`. This is opt-in — nothing is downloaded until you
ask, so Docker users pay nothing. While a managed instance is running the row
becomes:

    ◆ Qdrant managed by Kaimon  [l] stop  [x] remove

`l` stops it, `x` removes the install (the on-disk index is kept). Ownership is
tracked in a PID file, so Kaimon still recognizes and controls its managed Qdrant
across restarts. Set the policy with `KAIMON_QDRANT_MANAGED` (`auto` / `always` /
`off`) or the `qdrant_managed` preference.

**Run it yourself instead.** Any Qdrant answering on `6333` works — Kaimon uses
whatever is already there and leaves the managed launcher out of the way. For
example, with Docker:

```bash
docker run -d --name qdrant -p 6333:6333 \
  -v qdrant_storage:/qdrant/storage \
  qdrant/qdrant
```

The `-v qdrant_storage:/qdrant/storage` volume persists your index across
container restarts and reboots.

### Setting Up Ollama

Install Ollama from [ollama.com](https://ollama.com), then pull the default embedding model:

```bash
ollama pull qwen3-embedding:0.6b
```

The Search tab will show a health indicator for both services. If either is not running, the indicator turns red with an error message.

## Indexing a Project

Before you can search, index the project. From the Search tab press `i`, or use the MCP tool directly:

```
qdrant_index_project()
qdrant_index_project(project_path="/path/to/project")
qdrant_index_project(recreate=true)   # rebuild from scratch
```

Indexing splits the project's source files into chunks, computes embeddings, and stores everything in a Qdrant collection named after the project.

### What gets indexed

Kaimon resolves the file set in one place, so the stale-file count shown in the Collection Manager is exactly the set a sync will visit.

- **Directories** come from the project's configuration (Search Config panel → `~/.config/kaimon/search.json`) when set. Otherwise Kaimon auto-detects them from the repository.
- A directory entry ending in `/*` is scanned **non-recursively** — the files directly inside it, not its subtree. Auto-detection uses this for the project root, so root-level files (`README.md`, `Project.toml`, top-level scripts) are indexed while the real source directories stay listed in their own right. That keeps the scope explicit: a new top-level directory isn't silently swallowed, and the directory list alone tells you exactly what gets scanned.
- **Extensions** likewise come from configuration when set, otherwise from the languages actually present in the repo — so a Python, Rust, or Go project is indexed as readily as a Julia one.
- **Exclusions** are applied in layers: `.gitignore` (in a git repository the candidate list comes from git, so the index sees the same files as `grep_code`), then well-known build and vendor directories (`node_modules/`, `dist/`, `.next/`, `target/`, …), then generated artifacts by name (`*.min.js`, `*.d.ts`, source maps) and by shape — oversized files and single-line bundles are skipped.

Committed build output is the case these layers exist for: without them a checked-in JS bundle directory can easily outweigh a project's real sources.

### Auto-Indexing

When a Julia REPL gate connects to Kaimon, the server automatically indexes its project in the background:

- If no collection exists yet, Kaimon runs a full index.
- If a collection already exists, Kaimon runs an incremental sync to pick up any changed files.

File-change notifications from the gate trigger incremental re-indexing automatically once edits settle; see [Reindexing after edits](@ref reindex-timing).

### Backfilling the Lexical Index

The lexical index is populated automatically as files are indexed or re-indexed.
For collections that were indexed before hybrid search existed, you can build the
lexical index from the existing Qdrant payloads — **without re-embedding** — by
running once from the REPL:

```julia
Kaimon.backfill_fts!("MyProject")   # one collection
Kaimon.backfill_fts_all!()          # every indexed collection
```

A normal `qdrant_sync_index` or reindex also fills it in.

## The Search Tab

Press `4` in the TUI to open the Search tab. It has three panes:

**Status pane** (top) — shows Qdrant and Ollama health, the active collection, and the current embedding model.

**Query pane** (middle) — type your search query here.

**Results pane** (bottom) — scrollable list of matching code chunks with relevance scores.

### Running a Search

1. Press `/` to focus the query input.
2. Type your query in plain language.
3. Press `Enter` to run the search.
4. Use `Tab` to move focus to the results pane, then `↑`/`↓` to scroll.

### Switching Collections

If you have multiple projects indexed, use `↑`/`↓` in the status pane to cycle through available collections. The active collection is highlighted.

### Filtering by Chunk Type

Press `d` to cycle through chunk type filters:

| Filter | What it returns |
|---|---|
| `all` (default) | Both definition chunks and window chunks |
| `definitions` | Only functions, structs, macros, and constants |
| `windows` | Only sliding-window context chunks |

Use `definitions` when looking for a specific function or type. Use `windows` when you need broader context that spans multiple definitions.

### Key Reference

| Key | Action |
|---|---|
| `/` | Focus query input |
| `Enter` | Submit query (when input focused) |
| `Tab` | Cycle pane focus |
| `d` | Cycle chunk type filter |
| `o` | Open embedding model configuration |
| `m` | Open collection manager |
| `r` | Force-refresh service health |

## Embedding Model Configuration

Press `o` to open the model configuration overlay. This shows all supported embedding models with their vector dimensions, context window size, and whether they are installed in Ollama.

| Model | Dimensions | Context | Notes |
|---|---|---|---|
| `qwen3-embedding:0.6b` | 1024 | 8192 tokens | **Default** — best balance of quality, speed, and size |
| `qwen3-embedding:4b` | 2560 | 8192 tokens | Highest quality, 4x larger |
| `qwen3-embedding:8b` | 4096 | 8192 tokens | Largest model |
| `embeddinggemma:latest` | 768 | 2048 tokens | Most consistent on Julia code |
| `nomic-embed-text:latest` | 768 | 512 tokens | Lightweight alternative |
| `snowflake-arctic-embed:latest` | 1024 | 512 tokens | Not recommended |

### Switching Models

Press `o` from the Search tab to open the model configuration overlay. Navigate with `↑`/`↓` and press `Enter` to select a model. Select "Custom..." at the bottom to enter any Ollama model name manually.

If the new model has a different vector dimension than the current collection, Kaimon will warn you and prompt you to reindex (`y`/`n`). Press `y` to reindex all connected project collections with the new model.

Your model choice is saved to `~/.config/kaimon/search.json` and persists across restarts.

Changing the embedding model requires reindexing — vectors from different models are not compatible. If you search and see a "dimension mismatch" error, press `o`, confirm the correct model is selected, and reindex.

## Collection Manager

Press `m` to open the Collection Manager overlay. This shows all indexed projects with their status: vector count, stale file count (files changed since last index), and any active operations.

From the Collection Manager you can:

- **Reindex** a collection — re-index all stale files in the background.
- **Delete** a collection: remove its vectors, its lexical index and its index records. The project is then left out of automatic indexing (at startup, when a session connects, and after edits), which `search.json` records as `"auto_index": false` in the project's entry. Indexing the project again from the Collection Manager or with `qdrant_index_project` turns automatic indexing back on.
- **Add an external project** — index a project that is not currently connected as a gate session. Enter the project path, optionally adjust the source directories and file extensions, then confirm.

### Stale Files

The stale count shows how many files have been modified since the last indexing run. A stale collection will return outdated results for changed code. Use reindex (from the Collection Manager or `qdrant_sync_index`) to bring it up to date.

## [Reindexing after edits](@id reindex-timing)

A session tells Kaimon when its files change, and Kaimon reindexes that project once the files
have been quiet for 30 seconds, so a burst of edits costs one sync instead of one per save. While
edits continue without a pause, a change waits at most 5 minutes before it is indexed.

Set both in the Search Config panel (`o` on the Search tab): `d`/`D` lengthens or shortens the
quiet period, `w`/`W` the maximum wait. They are saved in `~/.config/kaimon/search.json`:

```json
"auto_reindex": { "quiet_seconds": 30, "max_wait_seconds": 300 }
```

`max_wait_seconds = 0` waits for a quiet period however long the edits run. The environment
variables `KAIMON_REINDEX_QUIET` and `KAIMON_REINDEX_MAX_WAIT` override the file. A change made to
the file by hand applies after Kaimon restarts.

## [Pausing indexing](@id index-pause)

At startup Kaimon syncs the index of every enabled project in the allowed list, and it syncs a
project again when a session connects or its files change. Before queueing a project it checks
the project's file list and modification times against its index, without calling the embedding
model, and skips a project with nothing new, changed or deleted. At most
`KAIMON_INDEX_CONCURRENCY` projects (default 2) index at once; the rest queue. An embedding server handles requests one at a
time, so more parallel syncs don't finish sooner, and a search's query embedding would wait behind
them.

Press `P` on the Search tab, or call `qdrant_indexing(action="pause")`, to pause indexing. Syncs
that haven't started wait, and running ones stop before their next chunk; `P` again, or
`action="resume"`, continues them where they stopped. While paused, `qdrant_index_project`,
`qdrant_sync_index`, `qdrant_reindex_file` and the Collection Manager's actions are refused. Search
works throughout. The Search tab shows how many syncs are running and waiting, with a line for
each running sync: its project, what it is doing (scanning files, the lexical pass, or embedding,
with files done of the total) and how long it has been running. `qdrant_indexing` reports the
same lines.

A pause lasts until it is resumed or Kaimon restarts. Set `KAIMON_INDEX_PAUSED=1` to start paused.

## Collection Management Tools

| Tool | Description |
|---|---|
| `qdrant_index_project` | Index or re-index a project. Use `recreate=true` to rebuild from scratch. |
| `qdrant_sync_index` | Sync the index: re-index changed files, remove deleted ones. |
| `qdrant_reindex_file` | Re-index a single file. |
| `qdrant_indexing` | Show, pause or resume indexing (`action` = `status`, `pause`, `resume`). |
| `qdrant_browse_collection` | Browse indexed points with pagination. |
| `qdrant_collection_info` | Get vector count, size, and configuration for a collection. |
| `qdrant_list_collections` | List all available collections. |

```
qdrant_sync_index()
qdrant_sync_index(collection="MyProject")
```

## Exact-Pattern Search (grep_code)

`grep_code` is the exact-pattern counterpart to `search_code`. It runs a real regex
over the **live working tree** (no index, so it always reflects the current files),
scoped to the bound project by default, and returns every match `file:line` **with
its enclosing function or struct** — so it locates code, not just lines.

```
grep_code(pattern="_eval_with_capture")          # every occurrence + enclosing symbol
grep_code(pattern="function\\s+set_\\w+")         # regex
grep_code(pattern="TODO|FIXME", glob=["src/**/*.jl"])
```

Reach for it whenever you know the literal text or a regex — a symbol name, a call
site, an error string, a `TODO`. It beats shell `grep`/`rg`/`find`, which aren't
repo-scoped and don't report the enclosing symbol.

Key options:

| Option | Effect |
|---|---|
| `path` / `file` / `glob` | Narrow the scope to a subtree, one file, or ripgrep-style globs. |
| `query` | An optional natural-language intent. Ranks the matching files by semantic relevance and expands context around the relevant hits. |
| `ignore_case`, `word`, `fixed` | Case-insensitive, whole-word, or literal (non-regex) matching. |
| `no_ignore` | Also search `.gitignored`/hidden/generated files — so you can grep **logs and build output** without leaving the Kaimon tools. |
| `context` | Lines of surrounding context per hit. |

Like `search_code`'s lexical arm, `grep_code` needs **no external services** — it
works with Qdrant and Ollama down.
