# The Gate

The Gate is Kaimon's bridge between external Julia processes and the MCP server. It lets any Julia REPL -- your application, a data pipeline, a TUI -- expose itself as a live session that AI agents can interact with, complete with custom tools.

!!! note "Two ways to get the gate"
    The gate lives in its own lightweight package, **`KaimonGate`** (ZMQ + stdlib only — safe to add to any project, fast to install on remote/compute nodes):

    ```julia
    ]add KaimonGate
    using KaimonGate
    KaimonGate.serve()
    ```

    The full `Kaimon` CLI bundles `KaimonGate` and installs it automatically — use `KaimonGate.*` everywhere. (`Kaimon.Gate` is retained only as a **deprecated** alias so old `using Kaimon; Gate.serve()` code keeps working; new code should use `KaimonGate`.)

## Architecture

The Gate uses ZMQ (ZeroMQ) IPC sockets for communication:

```mermaid
flowchart TD
    agent["AI Agent<br/>Claude · Cursor · VS Code"]

    subgraph kaimon["Kaimon Server"]
        mcp["MCP Protocol<br/>HTTP / stdio"]
        gc["Gate Client<br/>ConnectionManager"]
        mcp --> gc
    end

    subgraph repl["Your Julia Process"]
        gate["KaimonGate.serve()"]
        tools["Custom GateTools"]
        code["Application Code"]
        gate --- tools
        gate --- code
    end

    agent <-->|"JSON-RPC"| mcp
    gc <-->|"ZMQ REP<br/>(eval · tools · ping)"| gate
    gate -.->|"ZMQ PUB<br/>(stdout · stderr)"| gc
    gc -.->|"auto-discover<br/>~/.cache/kaimon/sock/"| gate
```

- A **REP socket** handles request-reply messages: eval, tool calls, pings, restarts, option changes.
- A **PUB socket** streams stdout/stderr in real-time so the agent and TUI see output as it happens.
- **Session discovery** works via JSON metadata files written to `~/.cache/kaimon/sock/`. The Kaimon server watches this directory and automatically connects to new sessions.

## GateTool

`GateTool` is the struct that wraps a Julia function for exposure as an MCP tool. Kaimon reflects on the function's signature to auto-generate the MCP schema -- argument names, types, required/optional status, and docstrings are all extracted automatically.

```julia
GateTool(name, handler; timeout_ms = nothing, schema = nothing, description = "")
```

`name` becomes the MCP tool name (potentially prefixed by the session namespace). `handler` is any Julia function whose signature will be introspected. `timeout_ms` declares how long the tool may go silent before the client gives up on it.

### Declared schema

A handler that forwards its arguments elsewhere has no signature to reflect on. Give it a `schema` (a JSON schema for the tool's input) and a `description`, and it is called with the arguments as they come, as one `Dict{String,Any}`:

```julia
GateTool("lookup", args -> forward("lookup", args);
         description = "Look a name up.",
         schema = Dict("type" => "object",
                       "properties" => Dict("name" => Dict("type" => "string")),
                       "required" => ["name"]))
```

### Removing tools

`KaimonGate.remove_tools!(["lookup"])` withdraws tools from a running gate and returns how many it removed. Kaimon drops them from its tool list on its next ping.

### Internal (hidden) tools

A tool whose `name` starts with a double underscore (`__`) is treated as **internal**: it is registered and fully callable, but omitted from the agent-facing `tools/list` by default. This is for worker tools that an intermediary session relays to behind the scenes (for example, a notebook extension that exposes one clean `run`/`eval` tool to the agent and drives per-cell `__`-prefixed workers under the hood) — the plumbing stays out of the agent's tool list without losing any capability.

To reveal them, pass `include_hidden=true`:

- MCP `tools/list` request: `params.include_hidden = true`.
- From the REPL: `Kaimon.list_tools(include_hidden=true)`.

`tool_help` resolves against the full registry, so a hidden tool remains documentable by name whether or not it is listed.

## serve()

Start the gate from any Julia REPL:

```julia
using KaimonGate
KaimonGate.serve()
```

This is non-blocking. The gate runs in a background task and returns immediately. Kaimon's server discovers the session automatically. `KaimonGate.connect!()` is a convenience wrapper that loads Revise (if available) and then calls `serve()` in the background.

### Full signature

```julia
KaimonGate.serve(;
    session_id::Union{String,Nothing} = nothing,
    force::Bool = false,
    tools::Vector{GateTool} = GateTool[],
    namespace::String = "",
    allow_mirror::Bool = true,
    allow_restart::Bool = true,
)
```

| Parameter | Description |
|-----------|-------------|
| `session_id` | Reuse a session ID (e.g., after an exec restart). Auto-generated if `nothing`. |
| `force` | Skip the TTY check. Required for non-interactive processes that want a gate. |
| `tools` | Session-scoped tools to expose via MCP. |
| `namespace` | Stable prefix for tool names. Auto-derived from project basename if empty. |
| `allow_mirror` | Whether the agent can enable host REPL mirroring. Default `true`. |
| `allow_restart` | Whether the agent can trigger a remote restart via `manage_repl`. Default `true`. |

## Building Custom Tools

Define a plain Julia function with typed arguments, then wrap it in a `GateTool`:

```julia
using KaimonGate: GateTool, serve

function greet(name::String, excited::Bool=false)
    msg = "Hello, $name!"
    excited ? uppercase(msg) : msg
end

serve(tools=[GateTool("greet", greet)])
```

When the agent calls the `greet` tool, Kaimon will:

1. **Reflect** on `greet`'s method signature to discover that `name` is a required `String` and `excited` is an optional `Bool`.
2. **Generate an MCP schema** with the correct JSON types, required fields, and descriptions (pulled from the function's docstring if present).
3. **Coerce** the incoming JSON arguments to the correct Julia types before calling the function.

### Type introspection details

Kaimon's `_type_to_meta` handles the full type mapping:

| Julia Type | MCP Schema Kind |
|------------|----------------|
| `String` | `"string"` |
| `Bool` | `"boolean"` |
| `Integer` subtypes | `"integer"` |
| `AbstractFloat` subtypes | `"number"` |
| `Symbol` | `"string"` (coerced from string) |
| `@enum` types | `"enum"` with values |
| Structs | `"struct"` with recursive field schemas |
| `AbstractVector` | `"array"` with element type |
| `Union{T, Nothing}` | Schema for `T`, marked as optional |
| `Any` | `"any"` (pass-through) |

### Structs as parameters

Custom structs are automatically decomposed into nested object schemas:

```julia
@enum Priority low medium high critical

struct Tag
    name::String
    color::Symbol
end

struct Task
    title::String
    description::String
    priority::Priority
    tags::Vector{Tag}
end

function add_task(task::Task)
    # Kaimon will construct Task from the incoming JSON Dict,
    # including nested Tag structs and the Priority enum.
    push!(task_list, task)
    "Added: $(task.title)"
end

serve(tools=[GateTool("add_task", add_task)])
```

The agent sees an MCP tool with a nested object schema for `Task`, enum values for `Priority`, and a `Tag` array -- all generated from the Julia types.

### Keyword arguments

Keyword arguments are discovered via `Base.kwarg_decl` and exposed as optional parameters:

```julia
function search(query::String; limit::Int=10, case_sensitive::Bool=false)
    # ...
end

serve(tools=[GateTool("search", search)])
# Agent sees: query (required), limit (optional), case_sensitive (optional)
```

### Dict handler escape hatch

If your handler accepts `Dict{String,Any}`, Kaimon passes the raw arguments directly without reflection:

```julia
function raw_handler(args::Dict{String,Any})
    name = get(args, "name", "world")
    "Hello, $name!"
end
```

## Namespaces

When multiple Julia processes serve tools with the same name, namespaces prevent conflicts. The namespace is auto-derived from the project's directory name, or you can set it explicitly:

```julia
# Two instances of the same app, differentiated by namespace
serve(tools=my_tools, namespace="todo_dev")    # branch A
serve(tools=my_tools, namespace="todo_main")   # branch B
```

Tool names appear in MCP as `namespace_toolname` (e.g., `todo_dev_add_task`). The agent sees and calls them by their namespaced names.

## Mirror Mode

When mirroring is enabled, the agent's code and output are echoed in the host Julia REPL:

```
agent> x = rand(3)
3-element Vector{Float64}:
 0.123
 0.456
 0.789
```

This is controlled by two settings:

- **`allow_mirror`**: Set at `serve()` time. If `false`, the agent cannot enable mirroring. Default `true`.
- **Mirror toggle**: The agent can enable/disable mirroring at runtime via the `set_option` message (`mirror_repl = true/false`), but only if `allow_mirror` is `true`.

The initial mirror state is read from the user's Preferences configuration.

## allow_restart

By default, sessions can be restarted via the agent (`manage_repl(command="restart")`), directly from the REPL (`KaimonGate.restart()`), or from the TUI Sessions tab (`r` key). All three methods use `execvp` -- the process image is replaced with a fresh Julia, same PID, same terminal, fresh state. The session key is preserved so the TUI and agents reconnect seamlessly.

Set `allow_restart=false` to disable this:

```julia
serve(tools=my_tools, allow_restart=false)
```

Both agent-initiated and REPL-initiated restarts will be blocked. The agent will see a warning message and must restart the process manually (or rely on Revise for hot-reloading).

## Complete Example

A minimal application with custom tools:

```julia
# my_app.jl
module MyApp

using KaimonGate: GateTool, serve

# Domain types
@enum Status pending running done

struct Job
    id::Int
    name::String
    status::Status
end

# In-memory state
const JOBS = Job[]

# Tool handlers
"""Create a new job with the given name."""
function create_job(name::String)
    id = length(JOBS) + 1
    job = Job(id, name, pending)
    push!(JOBS, job)
    "Created job #$id: $name"
end

"""List all jobs, optionally filtered by status."""
function list_jobs(status::Union{Status, Nothing}=nothing)
    filtered = status === nothing ? JOBS : filter(j -> j.status == status, JOBS)
    join(["#$(j.id) $(j.name) [$(j.status)]" for j in filtered], "\n")
end

function run()
    serve(
        tools=[
            GateTool("create_job", create_job),
            GateTool("list_jobs", list_jobs),
        ],
        namespace="myapp",
        force=true,
    )
end

end # module

MyApp.run()
```

Run it with `julia --project my_app.jl`. The agent will see `myapp_create_job` and `myapp_list_jobs` as available tools, with schemas generated from the function signatures and docstrings.

## TCP Mode

By default, the Gate uses IPC (Unix domain sockets) for local communication. For remote sessions — servers, cloud instances, HPC nodes — use TCP mode:

```julia
KaimonGate.serve(mode=:tcp, port=10005, stream_port=10007, force=true)
```

!!! tip "Lightweight remote gates"
    `KaimonGate` is the ideal way to make a remote or compute-node session reachable: it pulls in only ZMQ + stdlib, so `]add KaimonGate` is fast even on a fresh Slurm/SSH node. Install it there, start a TCP gate, and set `KAIMON_GATE_TOKEN` for authentication (see [Authentication](#authentication) — the security-config token tier is only available under a full Kaimon install).

This binds the REP socket on `port` and the PUB socket on `stream_port`. Both ports are printed on startup:

```
⚡ Kaimon gate listening (myproject)
  TCP mode: tcp://127.0.0.1:10005 (PUB: tcp://127.0.0.1:10007)
  Auth: none (lax mode)
```

### SSH Tunneling

To connect to a remote gate through an SSH tunnel, use fixed ports (not ephemeral) and tunnel both:

```bash
ssh -L 10006:localhost:10005 -L 10008:localhost:10007 remote-host
```

Then configure in Kaimon's Config tab with host `127.0.0.1`, port `10006`, stream port `10008`.

A gate reached through a tunnel, a container's port-forward or any other loopback address that leads to another machine is still treated as remote: each gate reports a machine identity, and Kaimon checks a gate's process ID only when that identity is its own. Gates older than KaimonGate 1.7 report none, and are judged by their address.

### Windows Gates from WSL

Kaimon running in WSL also finds the TCP gates of Julia sessions on the Windows side, with no `tcp_gates.json` entry, when Linux and Windows share one loopback: WSL1, or WSL2 with mirrored networking. Kaimon reads the Windows sessions' files from `%LOCALAPPDATA%\Kaimon\sock`, and removes one only when `tasklist.exe` shows its gate's process has gone (a gate that crashed, or one lost when Windows restarted); set `KAIMON_WINDOWS_SOCK_DIR` to name another directory, or to `off` to stop looking. A gate that requires a token must be registered with it, as for any TCP gate.

Windows gates call back into Kaimon (`KaimonGate.call_tool`, `list_tools`) on `127.0.0.1:9877`, so Kaimon in WSL listens there too, beside its usual socket. Like a Kaimon running on Windows, that port asks for no token, so any local program can call Kaimon's tools through it. `KAIMON_SERVICE_TCP_PORT` moves it; set the same value for Kaimon and the gates. A call that finds no Kaimon there fails after 5 seconds (`KAIMON_SERVICE_CONNECT_TIMEOUT_S`).

**WSL2 with NAT networking** (the default). `127.0.0.1` in Linux is the WSL2 virtual machine's own, so Kaimon does not look for Windows gates and they must be registered by address:

1. Start the gate listening on an address the virtual machine can reach: `KAIMON_GATE_HOST=0.0.0.0`, or the IP of the `vEthernet (WSL)` adapter.
2. Give it a token (`KAIMON_GATE_TOKEN`), since it now accepts connections from beyond the machine's loopback.
3. Allow inbound connections to its ports from the WSL network in Windows Firewall.
4. Register it in Kaimon with the Windows host's IP as seen from Linux (the default gateway, `ip route show default`), its ports and the token.

Gates calling back into Kaimon are not reachable this way.

**VPNs.** A corporate VPN, or the security software that comes with one, can block loopback traffic between WSL2 and Windows even with mirrored networking. The session shows as stalled in Kaimon, while the gate's `KaimonGate.status()` reports `Messages: 0`. If disconnecting the VPN makes it work, keep Kaimon and Julia on the same side (both in WSL, or both on Windows), use WSL1, or ask for the VPN's policy to allow that traffic.

### Environment Variables

TCP mode can be configured via environment variables:

| Variable | Description | Default |
|---|---|---|
| `KAIMON_GATE_MODE` | `"ipc"` or `"tcp"` | `"ipc"` |
| `KAIMON_GATE_HOST` | Bind address | `"127.0.0.1"` |
| `KAIMON_GATE_PORT` | REP socket port | `0` (ephemeral) |
| `KAIMON_GATE_STREAM_PORT` | PUB socket port | `0` (ephemeral) |
| `KAIMON_GATE_TOKEN` | Auth token | (none) |

Setting `KAIMON_GATE_PORT` automatically implies TCP mode.

### kaimon.toml Configuration

Add a `[gate]` section to your project's `kaimon.toml` for automatic TCP gate startup:

```toml
[gate]
mode = "tcp"
port = 10005
stream_port = 10007
host = "0.0.0.0"
force = true
```

When `serve()` is called (e.g., from `startup.jl`), it reads this configuration automatically.

!!! warning "Auto-start is full-Kaimon only"
    Under the full `Kaimon` install, the gate **auto-starts** from `[gate]` / `KAIMON_GATE_*` when the package loads (no explicit `serve()` call needed). A standalone `using KaimonGate` session does **not** auto-start — call `KaimonGate.serve()` explicitly (it still reads `kaimon.toml`/env for its settings).

### Authentication

TCP mode supports token-based authentication.

- **Standalone `KaimonGate`:** the token comes from the `KAIMON_GATE_TOKEN` env var. If it's unset, the gate is **open** (no auth, same as lax mode) — set the env var before exposing a gate on a shared network.
- **Full `Kaimon`:** priority is `KAIMON_GATE_TOKEN` env var > a token derived from your security config's API keys (when the config mode isn't `:lax`) > none.

When a token is set, every request must include it. The token is displayed on startup and can be queried with `KaimonGate.status()`.

### CURVE Encryption

TCP gates can be **encrypted and mutually authenticated** with CURVE
(Curve25519). This is the recommended way to expose a gate beyond `localhost` —
it provides confidentiality, integrity, and authentication on the wire, so an SSH
tunnel is no longer needed *for security* (only for reachability). See
[Encrypted Transport (CURVE)](curve.md) for the trust model, key management, and
the SSH-bootstrap ("soy-free") flow that closes the trust-on-first-use gap.

```julia
KaimonGate.serve(mode=:tcp, port=10005, curve=true)                  # strict allow-list
KaimonGate.serve(mode=:tcp, port=10005, curve=true, allow_any=true)  # pin-only
```

The server's public key is printed on startup — share it (or fetch it over SSH —
see soy-free mode) so clients can pin it:

```
⚡ Kaimon gate listening (myproject)
  TCP mode: tcp://127.0.0.1:10005 (PUB: tcp://127.0.0.1:10007)
  Auth: none (lax mode)
  🔒 CURVE: on (allow-list)
  Server key: d{+51R#s}UQq*2#3(ZMVmy+YzSAg9It=?qVhByF*
```

CURVE is also resolvable from env vars / `kaimon.toml` `[gate]`:

| Env var | `kaimon.toml` `[gate]` | Description | Default |
|---|---|---|---|
| `KAIMON_GATE_CURVE` | `curve` | enable CURVE (`true`/`false`) | `false` |
| `KAIMON_GATE_CURVE_ALLOW_ANY` | `curve_allow_any` | accept any client holding the key (skip the allow-list) | `false` |
| `KAIMON_GATE_CURVE_SECRET` | — | explicit server secret key (otherwise the persisted host key) | (host key) |
| `KAIMON_GATE_CURVE_ALLOW` | — | comma-separated client public keys to enroll at startup | (none) |

Connecting clients resolve the server key to pin from
`KAIMON_GATE_CURVE_SERVERKEY`, the `server_key` argument to `connect_tcp`, or a
prior TOFU / soy-free pin in `known_servers`.

## Background Jobs

When an `ex()` evaluation exceeds 30 seconds, it's automatically promoted to a background job. The agent receives the job ID immediately and can continue working.

### Checking Status

```
check_eval(eval_id="abc123")
```

Returns status, elapsed time, and the full result if completed.

### Stashing Intermediate Values

Running code can report intermediate values using `KaimonGate.stash()`:

```julia
for epoch in 1:100
    loss = train_epoch!(model)
    KaimonGate.stash("epoch", epoch)
    KaimonGate.stash("loss", loss)
    KaimonGate.progress("Epoch $epoch: loss=$loss")
end
```

The agent sees stashed values when calling `check_eval`:

```
Stashed values:
  epoch = 42
  loss = 0.0231
```

### Cooperative Cancellation

The agent can cancel a background job:

```
cancel_eval(eval_id="abc123")
```

Running code must check `KaimonGate.is_cancelled()` cooperatively:

```julia
for epoch in 1:1000
    KaimonGate.is_cancelled() && break
    loss = train_epoch!(model)
    KaimonGate.stash("epoch", epoch)
end
```

`cancel_eval` records a request; it does not end the job. Until the code stops, `check_eval` reports the job as `running, …, cancel requested Ns ago`. When it stops, the job is recorded as `cancelled` together with its result. Code that never checks `is_cancelled()` runs to the end and is then recorded as `cancelled`. A shortened eval id works if it matches exactly one running job. Cancelling a job that has already finished leaves it unchanged and reports its status.

### Notices when a job finishes

A Claude Code session with Kaimon's job-notice bridge is told when a job it started finishes, so it does not have to poll `check_eval`. See [Job notices](@ref job-notices) for the setup.

A tool of your own that hands back a job id can send the same notice when the job ends. Capture the caller inside the handler, since spawned tasks don't inherit it:

```julia
GateTool("render", function (scene::String)
    caller = KaimonGate.current_caller()      # read here: spawned tasks don't inherit it
    told = KaimonGate.caller_gets_notices()
    Threads.@spawn begin
        result = render_scene(scene)
        KaimonGate.notify_caller(caller, "Render of $scene finished: $result";
                                 kind = "render", id = scene, status = "completed")
    end
    return "Rendering $scene." *
           (told ? " You'll get a notice when it finishes." : " Check render_status(scene).")
end)
```

`notify_caller` does nothing when the caller has no bridge, or when there is no caller, so it can be called unconditionally. `caller_gets_notices()` says whether the caller will receive the notice, so the tool can tell it whether to poll.

### Listing Jobs

```
list_jobs(stats=true)
```

Shows all background jobs with status, elapsed time, and aggregate statistics.

### Persistence

Background jobs are stored in SQLite and survive TUI restarts. On restart, Kaimon reconciles stale jobs by querying gate sessions for cached results.

## Streaming Progress

`KaimonGate.progress(message)` sends real-time SSE progress notifications from within a GateTool handler:

```julia
tool = GateTool("compile_kernel", function(name::String)
    progress("Parsing $name...")
    # ...
    progress("Optimizing $name...")
    # ...
    return "Compiled $name"
end)
```

Progress messages are visible in the Kaimon TUI Activity tab and delivered to the MCP client.
