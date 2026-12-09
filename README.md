# ExGIP

ExGIP lets one Elixir service ask another to perform a capability and follow the result. A caller authorizes what it sends, a recipient authorizes what it executes, and both keep their own durable record. A request can travel over HTTP and its signed outcome can come back over WebSocket with the same interaction ID.

## Run the examples

Use Elixir 1.18 or later and OTP with Ed25519 support. SQLite uses a native library. A system without a matching prebuilt library needs a C toolchain.

```sh
mix deps.get
mix run examples/federation.exs
mix run examples/http_websocket.exs
mix test
```

| Example | What it exercises |
| --- | --- |
| [Federation](examples/federation.exs) | Three independent SQLite gateways, a downstream reservation and a retry |
| [HTTP and WebSocket](examples/http_websocket.exs) | A live loopback listener, OpenAPI and manifest discovery, submission and observation on different carriers |
| [Transport guide](guides/transports.md) | Mounting, HTTP client options, TLS and WebSocket frames |
| [MCP guide](guides/mcp.md) | Stdio tool discovery and calls, scoped submission and status, and a client using the official Python SDK |
| [Spectre](examples/spectre/README.md) | An independently runnable project using a real managed agent, GAM approval and GIP observation |

## Three pieces to integrate

1. **Configure a gateway.** Give it the local identity, a private signing seed, trusted public keys, manifests, payload schemas and a journal backend. Each independent domain owns its journal. The default is ETS. For a durable deployment use Mnesia disk copies or SQLite.
2. **Implement local policy.** Supply an `ExGIP.Governance` adapter for outbound disclosure and local execution. Install verified bilateral relations. A local reviewer can automate the decision in `review/2` or record a decision with `put_review/3`.
3. **Choose a carrier.** Create an `ExGIP.Client` against the caller gateway and pick Local, HTTP, WebSocket or your own `ExGIP.Transport` implementation. Use the same handle to query progress through any route to that peer.

### Set up a gateway

For example, Beta's supervisor can own the gateway and listener. The manifest and the JSON Schemas come from the deployment's trusted configuration. The public discovery endpoint lets others learn what Beta offers.

```elixir
children = [
  {ExGIP,
   name: :beta_gateway,
   owner: "https://beta.example",
   store: :ets,
   secret: beta_signing_seed,
   peers: %{"https://alpha.example" => alpha_public_key},
   manifests: [beta_manifest],
   payload_schemas: [allocation_input_schema, allocation_output_schema],
   adapter: Beta.Policy,
   context: %{trusted_peer: "https://alpha.example"}},
  {ExGIP.HTTP, gateway: :beta_gateway, port: 4000}
]

Supervisor.start_link(children, strategy: :one_for_one)
:ok = ExGIP.put_relation(:beta_gateway, verified_bilateral_relation)
```

The example uses a volatile ETS journal and a loopback listener. Configure a durable backend if the request keys and resources must survive a restart. See the [storage guide](guides/storage.md) for configuration, retention and custom adapters. Configure Bandit TLS or an authenticated TLS terminator for confidential HTTP and WebSocket deployments. Pin the peer keys and the immutable capability schemas when creating your gateway. Keep the referenced versions available while requests are outstanding. A caller-only gateway needs manifests for its destinations and may omit its own manifest.

### Submit and recover

Assume Alpha has a gateway configured with Beta's public key and manifest. Beta publishes `allocation.request@1.0`. The ID below comes from Alpha's durable application work. The constructor can also generate a random ID.

```elixir
alias ExGIP.{Client, Request, Transport}

client = Client.new(:alpha_gateway, {Transport.HTTP, url: "http://127.0.0.1:4000/gip"})

request =
  Request.new(
    id: "work-0041",
    from: "https://alpha.example",
    to: "https://beta.example",
    capability: "allocation.request@1.0",
    relation: %{"id" => "alpha-beta-partners", "generation" => 3},
    purpose: "capacity_planning",
    input: %{"unit_ref" => "unit-42"},
    evidence_refs: ["evidence-42"],
    expires_at: DateTime.add(DateTime.utc_now(), 300)
  )

case Client.submit(client, request) do
  {:ok, handle} -> save_interaction(handle)
  {:error, {:delivery_failed, handle, reason}} -> schedule_retry(handle, reason)
  {:error, reason} -> reject_local_proposal(reason)
end
```

The outbound journal survives ambiguous delivery. `Client.retry(client, handle)` reloads the same bytes and checks disclosure again. For a terminal result, retain the handle to read the verified projection later.

```elixir
# The same caller journal can switch carriers.
socket = Client.new(:alpha_gateway, {Transport.WebSocket, url: "ws://127.0.0.1:4000/gip/ws"})

case Client.sync(socket, handle) do
  {:ok, %{"status" => "completed", "output" => output}} -> reconcile(output)
  {:ok, observation} -> schedule_follow_up(handle, observation)
  {:error, reason} -> retry_observation_later(handle, reason)
end
```

Use `Client.status/2` for a local read. `Client.observations/2` streams newly reachable events lazily. It stops at a missing event or a terminal state. `Client.sync/3` bounds one pull by `:limit` and returns the last verified observation available. Each outcome is checked against the exact saved request and contiguous journal.

### Write a local policy

This small policy handles an allocation declared by the deployment. The receiver's application has already verified the evidence and installed scoped review facts. The handler stages a result and resources, which ExGIP commits together.

```elixir
defmodule Beta.Policy do
  @behaviour ExGIP.Governance

  @impl true
  @spec disclose?(ExGIP.document(), map()) :: boolean()
  def disclose?(doc, %{trusted_peer: peer}) do
    doc["to"] == peer and doc["type"] == "outcome"
  end

  @impl true
  @spec execute(ExGIP.document(), map(), term()) ::
          {:ok, ExGIP.document(), map()} | {:error, atom()}
  def execute(
        %{"capability" => "allocation.request@1.0", "input" => %{"unit_ref" => unit}},
        resources,
        _context
      ) do
    if Map.has_key?(resources, unit) do
      {:error, :already_allocated}
    else
      output = %{"allocation_ref" => "ref-" <> unit}
      {:ok, output, Map.put(resources, unit, output)}
    end
  end
end
```

Review the proposal under local rules and attach verified evidence to its exact signed body. Configure application approval separately from permission.

```elixir
:ok = ExGIP.put_review(:beta_gateway, original_request_bytes, %{
  "permit" => true,
  "evidence" => verified_records,
  "approval" => "approved"
})
```

For automated admission, define the optional `review(request, context)` callback. The callback supplies current local facts for the already-verified request. An explicit stored review takes precedence. Carefully scope positive decisions to the correct peer, contract and application input. The gateway applies capability, purpose, relationship, freshness, evidence kind and approval constraints at both admission and execution.

Add `{ExGIP.Worker, gateway: :beta_gateway, interval: 250}` to your supervision tree to advance pending work in bounded pages. An application can instead call `ExGIP.pending/2` and `ExGIP.advance/3` on its own schedule. Start the worker when the receiver's review policy can independently decide a newly arrived request. A gateway without positive review declines when advanced. See [the executable federation example](examples/federation.exs) for an explicit review schedule.

### Add a carrier

Your adapter only exchanges packed binaries and returns `{:ok, :accepted}`, `{:ok, signed_outcome_bytes}` or `{:error, reason}`. The [in-VM transport](lib/ex_gip/transport/local.ex) implements the entire behavior in a few lines. A network adapter uses `ExGIP.dispatch/2` at the receiver boundary. Use `ExGIP.ingest/2` in trusted local code. Its return value can contain data that requires a separate disclosure decision.

The local effect handler must remain pure. Network calls and external effects require a recoverable intent log, downstream idempotency and reconciliation at the application boundary. The caller understands an `uncertain` event and can later verify the terminal observation.

## Verify the library

```sh
mix format --check-formatted
mix compile --warnings-as-errors
mix credo --strict
mix dialyzer
mix test --warnings-as-errors --cover
mix docs
```

With the sibling protocol checkout, `make reference` in GIP compares the bundled artifacts byte for byte and runs the tests and demonstration. The sibling GIP checkout records the wire semantics in `SPECIFICATION.md` and the proof assumptions in `lean/README.md`.
