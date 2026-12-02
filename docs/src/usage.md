# Usage

Kaimon's terminal UI has ten tabs, each accessible by pressing its number key. This page walks through each tab.

![Kaimon dashboard](./assets/kaimon_overview.gif)

| Key | Tab | Purpose |
|---|---|---|
| `1` | Server | Live server logs and status |
| `2` | Sessions | Connected Julia REPLs |
| `3` | Activity | Tool call history and results |
| `4` | Search | Semantic code search |
| `5` | Tests | Run and browse test results |
| `6` | Config | MCP client setup and onboarding |
| `7` | Debug | Interactive breakpoint debugging (Infiltrator) |
| `8` | Extensions | Extension management |
| `9` | Agents | Kaimon-owned AI agent monitor |
| `0` | Advanced | Stress testing and diagnostics |

Press `q` to quit, `?` to show a key reference overlay.

---

## 1 — Server

The Server tab shows live output from the Kaimon MCP server: incoming requests, authentication events, errors, and internal diagnostics. Use it to confirm that clients are connecting and requests are being routed correctly.

The status bar at the top shows the server address and port.

---

## 2 — Sessions

The Sessions tab lists all Julia REPLs currently connected through the Gate.

![Sessions tab](./assets/kaimon_sessions.gif)

Each entry shows:
- The 8-character **session key** (used to target tools at a specific REPL)
- Connection status and heartbeat health
- Julia version and active project

When multiple sessions are connected, tools that execute code require a `ses` or `session` parameter to specify the target. See [Sessions](sessions.md) for routing details.

The tab also shows a **Clients** pane (and the bottom bar's `clients` count): the MCP clients connected to Kaimon's server — your editor or CLI (Claude Code, Cursor, Gemini CLI, …) that *consumes* Kaimon's tools. These are distinct from the **Agents** tab (tab 9), which monitors **Kaimon-owned** AI agents that Kaimon *spawns and drives*. In short: a **client** connects *in* to use Kaimon; an **agent** is launched *by* Kaimon.

For agent-spawned sessions (started via the `start_session` tool), select the session and press `Enter` to open an embedded terminal with direct REPL access.

### Key Reference

| Key | Action |
|-----|--------|
| `↑` / `↓` | Navigate session list |
| `Enter` | Open terminal for agent-spawned session |
| `f` | Filter sessions |
| `Esc` | Close terminal or filter |

---

## 3 — Activity

The Activity tab is a real-time feed of every tool call the MCP server has handled.

![Activity tab](./assets/kaimon_activity.gif)

The left pane shows a scrollable list of tool call records. Each entry shows the tool name, session target, timestamp, and result status:

| Marker | Meaning |
|---|---|
| ✓ | completed |
| ✗ | failed |
| ⊘ | cancelled |
| ⏳ | a background job that is still running |

A call that is still executing shows a spinner. An `ex` promoted to a background job shows the job's status, not the status of the call that promoted it.

Select a record with `↑`/`↓` and press `Enter` to open the detail pane on the right, which shows the full input arguments, the return value, and any error message.

### Key Reference

| Key | Action |
|---|---|
| `↑` / `↓` | Navigate entries |
| `Enter` | Open detail pane |
| `Esc` | Close detail pane |
| `Tab` | Cycle pane focus |

---

## 4 — Search

The Search tab manages semantic vector indexes over your codebase and runs natural language queries against them.

![Search tab](./assets/kaimon_search.gif)

The tab has three panes:

- **Status** (top) — Qdrant and Ollama health, active collection, embedding model
- **Query** (middle) — type your search query here
- **Results** (bottom) — ranked code chunks with relevance scores

Press `/` to focus the query input, type a natural language description, and press `Enter`. Use `Tab` to move to results and `↑`/`↓` to scroll.

Press `i` to index the current project, `m` to open the Collection Manager, and `o` to configure the embedding model.

![Search model configuration](./assets/kaimon_search_config.gif)

![Collection manager](./assets/kaimon_collection_manager.gif)

For full details — key reference, model options, collection management — see [Semantic Search](search.md).

---

## 5 — Tests

The Tests tab is primarily a display surface for test runs triggered by the AI agent via the `run_tests` tool. When the agent runs your tests, results stream in here in real time — you can watch progress, see which testsets pass or fail, and read failure details without leaving the TUI.

You can also trigger a run manually with `r`. If more than one gate session with a `test/runtests.jl` is connected, or the project defines [test profiles](@ref test-profiles), a picker lists each session's default run and each of its profiles. `R` runs the selected run again with the same pattern, profile and coverage. A run under a profile shows the profile's name after the project.

![Tests tab](./assets/kaimon_tests.gif)

Results stream in as they complete. When all tests finish, the pane shows a pass/fail summary tree.

Select a failed test with `↑`/`↓` and press `Space` to expand it. The right pane shows the failure message and backtrace. Toggle between the structured tree view and raw output with `o`.

### Key Reference

| Key | Action |
|---|---|
| `r` | Run tests (opens the session and profile picker if needed) |
| `R` | Run the selected run again |
| `o` | Toggle tree / raw output view |
| `F` | Toggle follow mode (auto-select newest run) |
| `x` | Cancel a running test |
| `↑` / `↓` | Navigate runs or tree nodes |
| `Space` | Expand / collapse tree node |
| `Esc` | Cancel running test |
| `Tab` | Cycle pane focus |

---

## 6 — Config

The Config tab handles all MCP client setup. It generates and writes configuration files for supported editors and CLI tools.

![Config tab](./assets/kaimon_config.gif)

Supported clients: **Claude Code**, **VS Code** (Copilot / Continue), **Cursor**, **Gemini CLI**, **KiloCode**.

Press `i` to open the client list and select a target. Press `Enter` to write the config. Kaimon writes the correct format for each client including your API key if running in authenticated mode.

The global gate option (`g`) appends the gate snippet to `~/.julia/config/startup.jl` so every Julia session connects automatically. For per-project auto-connect instead, see "Connect External REPLs" in [Getting Started](getting-started.md).

![Global gate](./assets/kaimon_startup_global.gif)

Press `o` to cycle how much agent print output is removed from evals (`off`, `moderate`, `high`); see [Print Stripping](@ref print-strip). Press `a` to choose whether agents share one session per project or get their own; see [Private sessions](sessions.md#Private-sessions).

The Config tab also manages the **allowed projects list** for managed sessions. Add projects here to enable AI agents to spawn sessions via the `start_session` tool. See [Projects Configuration](configuration.md#projects-configuration) for the file format.

See [Getting Started](getting-started.md) for the full onboarding walkthrough.

---

## 7 — Debug

The Debug tab is for interactive breakpoint debugging with Infiltrator.jl. When a session hits `@infiltrate` (or you inject one with `debug_exfiltrate`), execution pauses and you can inspect locals and evaluate expressions in the breakpoint scope — alongside the agent driving it via `debug_ctrl`/`debug_eval`. See [Debugging](debugging.md).

---

## 8 — Extensions

The Extensions tab manages Kaimon extensions — Julia packages that add domain-specific MCP tools. The tab has a two-pane layout showing all registered extensions with their status, and a detail view with tool documentation and error logs. Control lifecycle here (start/stop/restart, enable, auto-start) or via the `manage_extension` MCP tool.

See [Extensions](extensions.md) for full documentation on the extension system, including how to write and register extensions.

---

## 9 — Agents

The Agents tab monitors Kaimon-owned AI agent sessions — headless `claude` processes spawned with `agent_open`. It shows each agent's live status (a colored, breathing status dot), token usage, and a scrollable event feed; press Enter on an event for its full text, or on an agent for the full transcript. See [AI Agent Sessions](agents.md).

---

## 0 — Advanced

The Advanced tab provides stress testing and load diagnostics. It lets you fire configurable bursts of concurrent tool calls against the running server to measure throughput and latency under load.

Use this tab to verify that the server handles parallel requests correctly when multiple agents or sessions are active simultaneously.
