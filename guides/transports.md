# HTTP, OpenAPI and WebSocket

Run the loopback example from the ExGIP root.

```sh
mix run examples/http_websocket.exs
```

The example launches a caller, a receiver and an HTTP listener. It discovers the
OpenAPI description, submits a request over HTTP and collects observations over
WebSocket. A retransmission uses the same interaction ID and saved bytes.

## Attach a listener

Place the gateway and the HTTP listener in the same supervision tree. Configure
the gateway's local identity, trusted peer keys and capability contracts first.

```elixir
children = [
  {ExGIP, Keyword.put(domain_options, :name, MyApp.Gateway)},
  {ExGIP.HTTP, gateway: MyApp.Gateway, ip: {127, 0, 0, 1}, port: 8_080}
]

Supervisor.start_link(children, strategy: :one_for_one)
```

With a supported Plug server you can mount the carrier under an existing router.
The listener uses the prefix in its generated OpenAPI server URL.

```elixir
forward "/federation", to: ExGIP.HTTP, init_opts: [gateway: MyApp.Gateway]
```

| Route | Use |
| --- | --- |
| `GET /openapi.json` | Read the generated OpenAPI 3.1 description. |
| `GET /.well-known/gip-manifest` | Read the gateway's local capability manifest. |
| `POST /gip` | Send a signed request or fetch a specific observation with a signed event request. |
| `GET /gip/ws` | Upgrade to a WebSocket and exchange one packed JSON packet per text frame. |

Configure `max_packet_bytes`, `read_timeout` and `websocket_idle_timeout` on
the listener. When mounting served by another application, configure its maximum
WebSocket frame and reassembled message lengths as well.

## Set up either client

Give each transport the full URL. Set the scheme to match the server
configuration. Use `https` and `wss` when exchanging private data over a network.

```elixir
alias ExGIP.Client
alias ExGIP.Transport.{HTTP, WebSocket}

http = Client.new(MyApp.Gateway, {HTTP, url: "https://beta.example/federation/gip"})
ws = Client.new(MyApp.Gateway, {WebSocket, url: "wss://beta.example/federation/gip/ws"})

{:ok, handle} = Client.submit(http, request)
{:ok, latest} = Client.sync(ws, handle)
```

The handle refers to a journaled interaction and works with either transport.
An HTTP 202 response or a WebSocket frame containing `{"accepted":true}`
acknowledges intake. Fetch observations to learn about admission and execution.
`Client.sync/2` accepts contiguous observations once the caller verifies each
signature, digest and sequence.

Both transports support `timeout` in milliseconds and `max_response_bytes`.
The HTTP transport disables redirects and automatic retries. If delivery fails,
recover the saved handle from the error and use `Client.retry/2`. The built-in
WebSocket client opens a connection for each exchange. A persistent client can
reuse the server connection and process ordered exchanges one frame at a time.

## TLS

Pass Bandit TLS options to the supervised listener. The client adapters verify
the server certificate using their trust stores. Detached GIP signatures
separately authenticate the sender of each packet.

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
and checks that an untrusted CA is rejected.
