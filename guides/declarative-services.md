# Declarative services and named routes

The service module describes public contracts. Deployment configuration supplies keys, peers, routes, storage and supervision. Runtime policy supplies review decisions, evidence and bilateral relations.

To develop against a sibling ExGIP checkout, add `{:ex_gip, path: "../ex_gip"}`
to your Mix dependencies and run `mix deps.get` from your application.

## Use the local handler and policy

Declare the capability, schemas, governance and handler in a module with
`use ExGIP.Service`. The [service DSL guide](service-dsl.md) includes the
complete block syntax and generated file layout.

The service can implement `disclose?/2` and the optional `review/2` itself.
Set `adapter: MyPolicy` to delegate governance to a separate module. That
module can dispatch an admitted effect through the service's generated
`execute/3`. Install the local bilateral relation before advancing a
request. Provide reviewed facts through `review/2` or `ExGIP.put_review/3`.
Set `worker: true` to advance the inbox automatically after your policy is
configured.

## Generate and import JSON

Run these commands from the application that compiles the service module.

```sh
mix gip.export Beta.Service --output priv/gip/beta
mix gip.check Beta.Service --output priv/gip/beta
```

The bundle contains a manifest and versioned input and output schemas. The default HTTP-compatible binding also includes an OpenAPI 3.1 document. The check compares the generated documents with files on disk and fails on drift. Put the check in CI when publishing a bundle. Review the bundle as public data before deployment. Signing keys, handlers, individual relationships and reviews belong to runtime configuration or local storage.

A caller can import a trusted local service module with `imports: [Beta.Service]`. To load an exported contract instead, use `imports: [{:directory, path}]`. Install the bundle from a source you trust and pin its contents in your deployment. Schema resolution uses local artifacts. Importing supplies payload contracts and advertised semantics. Configure the peer's public key and carrier endpoint independently.

## Start a node

`ExGIP.Node` is an OTP supervisor for one service. Its gateway is the process
that handles requests, checks policy and owns the journal. Configure a
listener to accept incoming network packets and a worker to process accepted
requests. These run as separate children of the node alongside the gateway.

`Beta.Service` is the [receiver module defined in the README](../README.md#define-the-receiving-service).
Put its private signing seed, trusted public keys, listener and worker
settings under `config :ex_gip, Beta.Service, ...` in `config/runtime.exs`.
Then add the node to your application's supervisor.

```elixir
{ExGIP.Node, Beta.Service}
```

To initialize directly from a script or test, call `ExGIP.Node.start_link/1`
with the service and its options. For example, generate temporary keys and
start Beta's gateway and a listener on an available port.

```elixir
{alpha_public_key, alpha_signing_seed} = :crypto.generate_key(:eddsa, :ed25519)
{beta_public_key, beta_signing_seed} = :crypto.generate_key(:eddsa, :ed25519)

{:ok, beta_node} =
  ExGIP.Node.start_link(
    {Beta.Service,
     secret: beta_signing_seed,
     peers: %{"https://alpha.example" => alpha_public_key},
     listener: [port: 0],
     worker: true}
  )
```

`beta_node` is the supervisor PID. The gateway is registered under
`Beta.Service` by default, so use `Beta.Service` with gateway functions such
as `ExGIP.put_relation/2`. Set `:name` to use a different gateway name. Use
`alpha_signing_seed` and `beta_public_key` when starting Alpha. The
[runnable example](../examples/declarative.exs) shows how to read the port
assigned to the listener and use it in the caller's route.

Install the bilateral relationship in Beta's local gateway after startup
and before Alpha submits a request. Its kind matches the capability's
`relation :resource_partner` declaration. Its ID and generation match the
caller's route.

```elixir
:ok =
  ExGIP.put_relation(Beta.Service, %{
    "id" => "capacity-partners",
    "generation" => 1,
    "kind" => "resource_partner",
    "state" => "active",
    "parties" => ["https://alpha.example", "https://beta.example"]
  })
```

For an embedded domain or test launched by an existing supervisor, use
`{ExGIP.Node, {Beta.Service, options}}` to pass these options through the
child specification.

- `listener: [port: 4000]` starts the Bandit convenience listener with HTTP and WebSocket.
- `listener: [port: 4000, carriers: [:websocket]]` enables discovery and WebSocket.
- Omit `:listener` when mounting `ExGIP.Plug` under your existing server.
- `listener: {MyApp.Server, options}` accepts any OTP child implementation. The node passes its configured gateway under `:gateway`.
- `store: :ets`, `store: {:mnesia, storage: :disc_copies}` or `store: {MyApp.Store, options}` independently selects the journal.

See [transports](transports.md) for the Plug adapter and [storage](storage.md) for persistent setup and behaviour callbacks.

## Node configuration reference

Set defaults under `config :ex_gip, MyService, ...` in `config/runtime.exs`.
An override supplied with the child specification replaces the corresponding
top-level setting for that instance.

| Option | Value |
| --- | --- |
| `:secret` | Required 32-byte Ed25519 signing seed provided by your deployment. |
| `:peers` | Map of canonical remote domain IDs to 32-byte Ed25519 public keys. Defaults to an empty map. |
| `:name` | OTP name for the gateway. Defaults to the service module. |
| `:imports` | Service modules or `{:directory, path}` bundles compiled into the gateway's local contract catalog. Defaults to an empty list. |
| `:routes` | Named outbound routes for `ExGIP.submit/4`. Defaults to an empty list. |
| `:adapter`, `:context` | Local `ExGIP.Governance` implementation and the term passed to its callbacks. The service module is the default adapter. |
| `:listener` | Built-in listener options or `{module, keyword_options}` for a custom OTP child. Omit it for an independently mounted listener or a caller. |
| `:worker` | Set to `true` for the inbox worker or pass its options. Defaults are a 1,000 ms interval and a 32-entry page. |
| `:store`, `:database` | Journal selection. See [storage configuration](storage.md) for defaults, overrides and durable backends. |
| `:journal`, `:retention` | Journal limits and cleanup scheduling. See [retention and quotas](storage.md#retention-and-quotas). |
| `:clock` | Zero-arity function returning the local `DateTime`. Defaults to `DateTime.utc_now/0`. A fixed clock is useful in tests. |

When integration calls for a manually assembled gateway instead of a service
node, `ExGIP.start_link/1` accepts the owner, pinned manifest and payload
schema lists, keys, policy and storage options directly. See the [federation
example](../examples/federation.exs) for that entry point.

## Configure a caller once

`Alpha.Service` defines the caller's identity and permits sending proposals
and observation requests to Beta. The caller has no local capabilities in
this example.

```elixir
defmodule Alpha.Service do
  use ExGIP.Service
  @behaviour ExGIP.Governance

  identity "https://alpha.example"

  @impl true
  def disclose?(doc, _context) do
    doc["to"] == "https://beta.example" and doc["type"] in ["request", "event_request"]
  end
end
```

With `Beta.Service` available to the caller application, import its
contracts directly and configure the `:search` route in `config/runtime.exs`.
The example assumes Beta listens on the same host on port 4000. Supply the
caller's seed and Beta's public key as Base64 strings for their 32-byte values.

```elixir
import Config

config :ex_gip, Alpha.Service,
  secret: Base.decode64!(System.fetch_env!("ALPHA_SIGNING_SEED")),
  peers: %{"https://beta.example" => Base.decode64!(System.fetch_env!("BETA_PUBLIC_KEY"))},
  imports: [Beta.Service],
  routes: [
    search: [
      peer: Beta.Service,
      capability: "capacity.search@1.0",
      relation: {"capacity-partners", 1},
      transport: {:http, url: "http://127.0.0.1:4000/gip"}
    ]
  ]
```

Add `{ExGIP.Node, Alpha.Service}` to the caller's supervisor. The `:search`
route names the destination, capability and relationship. On Beta,
`handler :search` selects the local `search/3` function. Use
`imports: [{:directory, path}]` and `peer: "https://beta.example"` when Alpha
loads a published bundle in place of Beta's Elixir module.

Use `purpose:` when the capability advertises several purposes. A single
advertised purpose is resolved when the gateway starts. Provide an exact
version when several versions share the same capability ID. The route
deadline defaults to 300 seconds and can be set with `ttl:`. A module
implementing `ExGIP.Transport` can be selected as `{MyCarrier, options}`.

```elixir
{:ok, handle} = ExGIP.submit(Alpha.Service, :search, %{"pool_ref" => "public"}, id: "work-41")
{:ok, observation} = ExGIP.sync(Alpha.Service, handle)
```

Input uses JSON maps with string keys, lists and scalar values. Submission may also supply `:evidence_refs` and `:expires_at`. An accepted submission confirms delivery. Verified state is available through sync and the local journal.

Save the handle before continuing application work. For a known application ID, recover it with `ExGIP.resume(Alpha.Service, :search, "work-41")`. When transport delivery is ambiguous, `{:error, {:delivery_failed, handle, reason}}` contains the reference for `ExGIP.retry/2`. A timeout while journaling returns `{:error, {:submission_unconfirmed, id}}`. Use that ID and the same route and input when recovering.

Submitting the same proposal with the same ID under a stable peer reuses the saved deadline and signed body. Changed input, evidence, an explicitly changed deadline or a different binding under the same peer yields a conflict. The ID is scoped to the sender and recipient. Resume or retry a saved handle after a configuration change. It checks the original peer, capability, purpose and relationship generation before using the current carrier. Keep those settings stable while work is pending and preserve the referenced contract version in the imported bundle.

For custom packet transports and request construction, use the lower-level `ExGIP.Client`, `ExGIP.Request` and `ExGIP.dispatch/2` APIs. The declarative API runs on the same authentication and journal path.
