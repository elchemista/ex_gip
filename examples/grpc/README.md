# A custom ExGIP transport over gRPC

This example exchanges signed ExGIP packets through a unary gRPC service on loopback. It uses its own Mix project and dependency lock. [gRPC Elixir client](https://hexdocs.pm/grpc/readme.html) · [gRPC Elixir server](https://hexdocs.pm/grpc_server/readme.html)

```sh
cd examples/grpc
mix deps.get
mix test
mix run demo.exs
```

The demo submits a capacity reservation, reads its receipt, advances it through the receiver's local policy and retries the original submission. It then verifies and prints the signed completion.

## Connect a route

The caller creates a reusable channel and assigns the custom transport to its route.

```elixir
{:ok, channel} = GRPC.Stub.connect("127.0.0.1:50051", adapter: GRPC.Client.Adapters.Mint)
transport = {ExGIP.GRPCExample.Transport, channel: channel}
```

The receiver supervises a gRPC listener by setting `listener: {ExGIP.GRPCExample.Listener, port: 50051}`. The example uses an ephemeral port in its smoke test. For a deployed listener, use authenticated TLS credentials and a trusted client connection. Signing protects and authenticates the ExGIP packet at the gateway boundary. TLS protects the connection and the confidentiality of packet contents.

- The client adapter implements `ExGIP.Transport.exchange/2` and places the packed binary in a Protobuf bytes field. [Client adapter](lib/transport.ex)
- The unary server forwards the bytes to `ExGIP.dispatch/2`. It returns an acceptance, a packed signed event or a protocol rejection. The injected gateway remains responsible for authorization and disclosure. [Server and listener](lib/listener.ex)
- The protobuf definition gives another implementation the same binary request and response shape. `lib/rpc.ex` contains the Elixir declarations for this schema. [Protobuf definition](priv/proto/gip_transport.proto)

The sample service advertises `gip.grpc.v1` as its binding and declares a public `grpcs://` endpoint. The actual channel address is deployment configuration. [Example declarations](lib/services.ex)
