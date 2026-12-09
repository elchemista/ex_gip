# HTTP, OpenAPI and WebSocket

ExGIP can submit a request over HTTP and verify its observations over
WebSocket using the same handle. Run the loopback example from the
repository root. [HTTP and WebSocket demo](../examples/http_websocket.exs)

```sh
mix run examples/http_websocket.exs
```

The demo reads the listener's OpenAPI description, submits a signed request,
retrieves its observations and retries the original bytes. For gRPC or
another request/reply protocol, use the [custom transport guide](custom-transports.md).

## Choose the receiving server

Supervise a declared service with `{ExGIP.Node, Beta.Service}`. Set
`:listener` on its gateway configuration to start the built-in Bandit
listener. It binds to loopback by default and hosts HTTP and WebSocket on
the same socket.

```elixir
config :ex_gip, Beta.Service,
  listener: [port: 4000]
```

Set `carriers: [:websocket]` for WebSocket exchange only or
`carriers: [:http]` for HTTP exchange only. Live OpenAPI advertises the
enabled routes. Both discovery documents remain available. An application
that starts its gateway directly can supervise
`{ExGIP.HTTP, gateway: gateway, port: 4000}` as a separate child.

| Route | Use |
| --- | --- |
| `GET /openapi.json` | Read the generated OpenAPI 3.1 description. |
| `GET /.well-known/gip-manifest` | Read the gateway's local capability manifest. |
| `POST /gip` | Send a packed signed request or event request with `Content-Type: application/json`. |
| `GET /gip/ws` | Upgrade a WebSocket and exchange one packed JSON packet per text frame. |

HTTP returns 202 for a submission acknowledgement and 200 with a packed
signed observation for a successful fetch. A WebSocket reply carries
`{"accepted":true}`, a packed signed observation or an error object.
Call `ExGIP.sync/2` to verify the receipt and later observations.

### Mount in an existing server

Leave `:listener` unset and mount `ExGIP.Plug` in your existing router.
HTTP works over a Plug server. For WebSocket, use a server supported by
WebSockAdapter, such as Bandit or Cowboy. Route ExGIP requests to the
Plug before any middleware consumes the body. Signature verification
uses the original bytes. [Supported WebSock transports](https://hexdocs.pm/websock_adapter/WebSockAdapter.html)

```elixir
forward "/federation", to: ExGIP.Plug, init_opts: [gateway: Beta.Service]
```

This mount exchanges HTTP packets at `/federation/gip` and WebSocket
frames at `/federation/gip/ws`. The OpenAPI server URL includes the
mount prefix. [Cowboy mount test](../test/server_test.exs)

### Start another server with the node

The listener can be any OTP child implementation. ExGIP supplies its `:gateway` reference to the child's options. This example starts a dedicated Cowboy listener. Add `:plug_cowboy` to your application's dependencies. The same Plug can also be hosted in an existing Cowboy router. [Plug.Cowboy options](https://hexdocs.pm/plug_cowboy/Plug.Cowboy.html)

```elixir
defmodule MyApp.GIPListener do
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    {gateway, cowboy_opts} = Keyword.pop!(opts, :gateway)

    Plug.Cowboy.child_spec(
      scheme: :http,
      plug: {ExGIP.Plug, gateway: gateway},
      options: cowboy_opts
    )
  end
end

config :ex_gip, Beta.Service,
  listener: {MyApp.GIPListener, ip: {127, 0, 0, 1}, port: 4000}
```

## Choose the caller's carrier

Configure the full exchange URL on each route. Pin the destination's
public contract and its Ed25519 public key. The URL directs the network
connection, and the trusted key authenticates the peer's signed packets.

```elixir
config :ex_gip, Alpha.Service,
  imports: [Beta.Service],
  peers: %{"https://beta.example" => beta_public_key},
  routes: [
    allocate: [
      peer: Beta.Service,
      capability: "allocation.request@1.0",
      relation: {"alpha-beta-partners", 3},
      transport: {:websocket, url: "ws://127.0.0.1:4000/gip/ws"}
    ]
  ]
```

```elixir
{:ok, handle} = ExGIP.submit(Alpha.Service, :allocate, %{"unit_ref" => "unit-42"})
{:ok, latest} = ExGIP.sync(Alpha.Service, handle)
```

Use `transport: {:http, url: "http://127.0.0.1:4000/gip"}` to submit or
fetch through HTTP. For dynamic carrier selection, pass a built-in or custom
transport tuple to `ExGIP.Client.new/2`. A caller can use the same journaled
handle across carriers. [Carrier switching demo](../examples/http_websocket.exs)

The HTTP client disables redirects and automatic retries. The WebSocket
adapter opens a connection for each exchange. A persistent client can
reuse a connection and process ordered exchanges one frame at a time.
When submission fails with `{:error, {:delivery_failed, handle, reason}}`,
use the saved handle with `ExGIP.retry/2` for recoverable delivery errors.

## Configure limits

| Option | Scope | Default |
| --- | --- | --- |
| `:max_packet_bytes` | Packed packet body limit on the listener | 1 MiB |
| `:read_timeout` | HTTP request body read timeout on the listener | 5,000 ms |
| `:websocket_idle_timeout` | WebSocket idle timeout on the listener | 60,000 ms |
| `:max_response_bytes` | Reply size limit on either client adapter | 1 MiB |
| `:timeout` | Timeout settings on either client adapter | 5,000 ms |

Set listener limits in the `ExGIP.Plug` options or the built-in
`:listener` configuration. Set client limits on the route's transport
tuple. For a mounted Plug, configure connection, frame and reassembled
message limits in the hosting server as well.

## TLS

Use `https` and `wss` for private exchanges over a network. TLS protects the
connection and verifies its server certificate. The detached signature
authenticates each packet's sender. Pass Bandit TLS options to the
supervised listener.

```elixir
{ExGIP.HTTP,
 gateway: MyApp.Gateway,
 scheme: :https,
 ip: {127, 0, 0, 1},
 port: 8_443,
 certfile: "/etc/gip/server.pem",
 keyfile: "/etc/gip/server-key.pem"}
```

For a private certificate authority, load its DER-encoded certificate and set
`transport_opts: [cacerts: [ca]]` for HTTP or `cacerts: [ca]` for WebSocket.
The loopback suite exercises both TLS carriers with a generated certificate
and checks that an untrusted CA is rejected. [Carrier tests](../test/carrier_test.exs)
