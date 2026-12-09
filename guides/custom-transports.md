# Implement a custom transport

A carrier exchanges one packed binary for one reply. Implement
`c:ExGIP.Transport.exchange/2` on the caller and pass each request to
`ExGIP.dispatch/2` on the receiver. The same contract works for in-process
delivery, a unary gRPC call or a queue with correlated replies.

## Implement the client callback

This complete adapter sends the packet directly to a receiving gateway in
the same BEAM. On a network carrier, replace the direct call with your
connection's request/reply operation. The configured options can be any
term, such as a gateway name, a connection or a pool configuration. [Built-in local adapter](../lib/ex_gip/transport/local.ex)

```elixir
defmodule MyApp.InProcessCarrier do
  @behaviour ExGIP.Transport

  @impl true
  @spec exchange(binary(), GenServer.server()) :: ExGIP.Transport.response()
  def exchange(packet, gateway) do
    ExGIP.dispatch(gateway, packet)
  catch
    :exit, _reason -> {:error, :gateway_unavailable}
  end
end
```

Set `transport: {MyApp.InProcessCarrier, Beta.Service}` on the caller's
named route or use the tuple with `ExGIP.Client.new/2`. The caller still pins
the remote capability contract and the peer's public key in deployment
configuration. [Named route configuration](declarative-services.md)

The callback receives a packed GIP envelope. Keep it opaque as it passes
through your framing. A protobuf `bytes` field or a binary message body can
carry the envelope directly. Use a bounded wait and route each reply to
the exchange that requested it.

| Callback result | What the caller does |
| --- | --- |
| `{:ok, :accepted}` | Returns the handle for the accepted submission. The application can fetch verified observations with `ExGIP.sync/2`. |
| `{:ok, packed_bytes}` | Verifies the returned observation against the original request and expected sequence before updating its projection. |
| `{:error, :unknown_event}` | Ends this sync pass at the first unavailable sequence and returns the last verified observation, which can be `nil`. |
| `{:error, reason}` | Reports the error. A submission error includes the saved handle as `{:error, {:delivery_failed, handle, reason}}`. |

Preserve `:unknown_event` for the receiver's explicit unavailable-event
reply. Give outages, timeouts, malformed replies and disclosure refusals
their own errors so the caller can distinguish them from a pending event.
Map remote error strings through a fixed vocabulary. When the adapter
callback exits, ExGIP reports `{:transport_exit, reason}`. A retry after
ambiguous delivery reuses the saved request and its exact signed body.
Fetch or retry through the same handle. [Client tests for lost acknowledgements and recovery](../test/client_test.exs)

## Host the receiving adapter

At the public boundary, call `ExGIP.dispatch(gateway, packet)` for a signed
proposal or event request. The gateway authenticates the packet, binds it
to the signed destination and checks disclosure before it returns an
observation. Serialize the returned acknowledgement, signed bytes or
protocol rejection in your carrier's framing. Reserve `ExGIP.ingest/2`
for local processing, where it can return a local observation.

Run the listener under your own supervision tree or supply
`listener: {MyApp.Listener, options}` on `ExGIP.Node`. The node passes
its configured gateway under `:gateway` to the listener's ordinary OTP
child specification. The listener manages its own connection security,
limits and timeouts. Use a confidential connection for private data and
bound message sizes in both directions. [Example receiver and OTP child](../examples/grpc/lib/listener.ex)

## Run a real gRPC exchange

From the ExGIP repository root, run the standalone example.

```sh
cd examples/grpc
mix deps.get
mix test --warnings-as-errors
mix run demo.exs
```

The demo starts the receiving node with
`listener: {ExGIP.GRPCExample.Listener, port: 0}`. Once that listener has
an assigned port, the caller creates a reusable channel and gives it to
the route's transport.

```elixir
alias ExGIP.GRPCExample.{Listener, Transport}

{:ok, channel} =
  GRPC.Stub.connect("127.0.0.1:#{Listener.port()}", adapter: GRPC.Client.Adapters.Mint)

transport = {Transport, channel: channel}
```

The unary `Exchange` RPC carries packed bytes in its `packet` field and
returns a Protobuf `oneof` for acceptance, signed bytes or a rejection.
The client decodes that result and the server obtains it from the
gateway. [Client adapter](../examples/grpc/lib/transport.ex) · [Server](../examples/grpc/lib/listener.ex) · [Protobuf definition](../examples/grpc/priv/proto/gip_transport.proto)

The demo reads a signed receipt, advances the proposal under local policy
and retries it. The verified completion still reports a reservation count
of one. The integration tests also cover an untrusted signature, a denied
observation and the receiver's message size limit. [Demo](../examples/grpc/demo.exs) · [gRPC tests](../examples/grpc/test/grpc_transport_test.exs)

## Publish a custom binding

A service can advertise `binding: "gip.grpc.v1"` and a native absolute
endpoint such as `grpcs://beta.example:50051`. The endpoint describes the
public binding. Set the actual channel address and trusted peer key in
deployment configuration. Run `mix gip.export` and `mix gip.check` for the
manifest and payload schemas, then publish the carrier descriptor alongside
them. [Service declaration](../examples/grpc/lib/services.ex) · [Export guide](service-dsl.md)
