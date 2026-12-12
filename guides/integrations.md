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

```sh
uv run examples/governed_service_client.py
```

The SDK can also start the Animalia demo and use MCP Streamable HTTP to
list its tools, submit a report and poll the same request ID. The demo
supplies the operator approval through the server's local terminal input.
[Python HTTP example](../examples/governed_service_client.py)

## A2A

```sh
mix run examples/a2a.exs
```

The demo runs a loopback HTTP endpoint with the GIP extension. It verifies
that the host rejects an unknown credential, sends a signed proposal through
`SendMessage`, reads the signed receipt and completion, and retries the same
request. [Runnable example](../examples/a2a.exs)

An A2A 1.0 host can advertise `ExGIP.A2A.extension/0` in its Agent Card and
delegate the negotiated JSON-RPC `SendMessage` request after authenticating the
connection. Pass a callback that resolves the host's verified request context
to a configured GIP peer identity. The receiver checks the identity against
the packet sender and verifies the native GIP signature and destination.
[A2A 1.0.1 JSON-RPC binding](https://a2a-protocol.org/v1.0.1/specification/#9-json-rpc-protocol-binding)

```elixir
ExGIP.A2A.dispatch(Animalia.Service, rpc_request, host_context,
  authenticate: &Animalia.A2A.verified_peer/1
)
```

In the calling gateway's route, configure
`transport: {ExGIP.Transport.A2A, send: &Animalia.A2A.send_rpc/1}`.
The application's `send_rpc/1` sends the JSON-RPC request with the negotiated
`A2A-Version`, `A2A-Extensions` and credentials, and returns
`{:ok, response_map}` or `{:error, reason}`. Set `:tenant` in the transport
options when the Agent Interface declares one.

Each GIP exchange returns an A2A Message with an intake acknowledgement or
an exact signed observation. Existing caller handles verify and retrieve
outcomes through the same carrier. A2A task orchestration belongs to the host.
[GIP A2A profile](https://github.com/elchemista/gip/tree/main/profiles/a2a)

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
[Tool implementation](https://github.com/elchemista/spectre_gip/blob/db4f5aa69191efddae6e296779fa85307052c248/lib/spectre_gip/tool.ex) · [Observation activity](https://github.com/elchemista/spectre_gip/blob/db4f5aa69191efddae6e296779fa85307052c248/lib/spectre_gip/observer.ex)
