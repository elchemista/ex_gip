# Expose a governed capability as an MCP tool

The server runs one MCP 2025-11-25 stdio session per process. An initialized
client can discover tools with `tools/list` and invoke them with `tools/call`.
A paired submit and status interface lets an operation wait for local review
or finish on a different connection. [MCP tools and lifecycle](https://modelcontextprotocol.io/specification/2025-11-25/server/tools)

## Try a round trip

From the ExGIP checkout, compile the application, then run the official Python
MCP SDK example. The example launches the Elixir process, negotiates the
session, discovers the tools, submits a read-only query and verifies the
reported output.

```sh
mix deps.get
mix compile
uv run examples/mcp_client.py
```

A local MCP host can also launch the same command directly. Set its process
working directory to the ExGIP checkout and put `mix` on its path.

```text
mix run --no-compile examples/mcp.exs
```

The example keeps separate Alpha and Beta journals, uses temporary identities,
and attaches a synthetic receiver policy that admits only queries for the
public pool. Keeping that receiver advance synchronous makes the walkthrough
deterministic. Use a supervised inbox worker for real asynchronous processing.

## Register a tool for your application

Provision a caller gateway, a confidential carrier to the destination and a
locally pinned manifest and input schema. Pass the configured client and the
tool's fixed request context to the bridge. The input schema used by MCP must
describe an object. If its local references depend on a schema resource root,
give the nested resource an absolute `$id`.

```elixir
alias ExGIP.MCP
alias ExGIP.MCP.Capability

tools =
  Capability.tools(client,
    name: "capacity.search",
    description: "Submit a read-only capacity query.",
    input_schema: capacity_schema,
    scope_key: scope_key,
    request: [
      from: "https://alpha.example",
      to: "https://beta.example",
      capability: "capacity.search@1.0",
      relation: %{"id" => "capacity-partners", "generation" => 3},
      purpose: "capacity_planning",
      expires_at: session_deadline
    ],
    authorize: fn action, arguments ->
      LocalPolicy.allows?(configured_principal, action, arguments)
    end,
    project_output: &Map.take(&1, ["unit_refs"])
  )

MCP.new(tools: tools, max_calls: 20, window_ms: 60_000)
|> MCP.run_stdio()
```

Bind the process to a trusted caller context when it starts. Only registered
tools are visible. The optional `authorize` callback runs before each submit
or status operation. An application can recheck user-specific access there.
Use a random, persisted scope key per caller context. Keep it private.
The scope key and fixed target bind operation IDs to their request namespace.
The GIP caller still validates its own disclosure policy. The GIP recipient
still checks the relationship, capability, purpose, evidence and approvals.

The client supplies `request_id` and `input` to `capacity.search.submit`.
Reuse the same ID and input after an ambiguous acknowledgement. For changed
input or a changed deadline, use a fresh operation ID. The gateway journals the
original bytes and rejects a conflicting body. A submit result of `submitted`
reports transport intake. Call `capacity.search.status` with that operation ID
to synchronize the observation chain. Status can report `pending_receipt` or
any verified GIP status. Completed application fields require an explicit
output projection. Remote reason text and raw signed packets stay in the
gateway context.

## Use the session independently

`ExGIP.MCP.Tool.new/1` creates an individual schema-validated tool with a
trusted callback. Return `{:ok, %{"key" => value}}` for structured output or
`{:error, public_message}` for a tool error. `ExGIP.MCP.handle/2` processes
decoded JSON-RPC messages for embedders. `run_stdio/2` applies newline framing
and writes JSON-RPC on standard output. Configure application logging to
standard error in any process used by a stdio host. The server processes tool
calls sequentially and applies its invocation budget per session. It supports
stdio tools, including ping and session initialization. HTTP session
management, client-side sampling and MCP tasks are outside this adapter.
[MCP stdio transport](https://modelcontextprotocol.io/specification/2025-11-25/basic/transports)
