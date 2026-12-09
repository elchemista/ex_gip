# Examples and integrations

Run the HTTP, WebSocket, federation and MCP examples from the ExGIP root.
Each starts local gateways. gRPC and Spectre run as independent Mix
projects with their own dependencies and tests.

## HTTP and WebSocket

```sh
mix run examples/http_websocket.exs
```

The example discovers OpenAPI, submits over HTTP and retrieves verified
observations over WebSocket. Both carriers use the same request handle.
The demo retries the submission and reports the existing result.
[Transport configuration](transports.md) · [Example source](../examples/http_websocket.exs)

## Downstream interaction

```sh
mix run examples/federation.exs
```

Three independent SQLite gateways exchange signed proposals. A recipient
requires evidence from a downstream interaction before proceeding. The
example exercises receipt, waiting, admission, completion and replay.
[Example source](../examples/federation.exs) · [Lifecycle](interaction-lifecycle.md)

## gRPC

```sh
cd examples/grpc
mix deps.get
mix test
mix run demo.exs
```

The caller wraps the packed GIP document in a protobuf `bytes` field. A
unary RPC forwards it to the receiving gateway and returns intake
acceptance, a signed observation or an error. The demo prints a verified
completed reservation. Its loopback tests exercise signature validation,
replay, disclosure denial and a message size limit.
Use the custom transport guide to adapt the client and listener to a
deployment. [Transport behaviour](custom-transports.md) · [Client](../examples/grpc/lib/transport.ex) · [Server](../examples/grpc/lib/listener.ex) · [Protobuf definition](../examples/grpc/priv/proto/gip_transport.proto)

## MCP

```sh
mix compile
uv run examples/mcp_client.py
```

The Python SDK starts the Elixir stdio server, initializes an MCP session
and submits a read-only query via the registered tools. It retrieves the
verified completion through a separate status tool.
[Register a governed MCP tool](mcp.md) · [Elixir example](../examples/mcp.exs)

## Spectre

```sh
cd examples/spectre
mix deps.get
mix test
mix run demo.exs
```

A managed Spectre agent prepares a scoped proposal. A local GAM approval
allows it to submit through the gateway. A separate supervised activity
uses the handle to retrieve verified observations. The recipient checks
its own policy before acting.
[Tool implementation](../examples/spectre/lib/tool.ex) · [Observation activity](../examples/spectre/lib/observer.ex)
