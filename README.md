# ExGIP

[![CI](https://github.com/elchemista/ex_gip/actions/workflows/ci.yml/badge.svg?branch=main&event=push)](https://github.com/elchemista/ex_gip/actions/workflows/ci.yml)

ExGIP is an Elixir implementation of the Governed Interoperability Protocol.
One service can request a capability from another. Each service controls its
own data, approvals and local effects.

The Governed Service Interface profile adds a Service Card and lets an
`ExGIP.Service` declare REST, OpenAPI, MCP and native GIP interfaces from
the same capability catalog. [Governed Service Interface guide](guides/governed-service-interface.md)

Run the Animalia demo with `mix run examples/governed_service.exs`.
[Guida pratica in italiano con esempi da lanciare](guides/guida-pratica.md)

## Run the two-node example

From the checkout, run this with Elixir 1.18 or later.

```sh
mix deps.get
mix run examples/declarative.exs
```

The script starts `Alpha.Service` as the caller and `Beta.Service` as the
receiver. It generates demo keys, installs an active relationship, and sends a
read-only query. The verified outcome contains `"status": "completed"` and
`"output": {"matching": "public"}`. Add `--websocket` to run it over WebSocket.
[Runnable example](https://github.com/elchemista/ex_gip/blob/main/examples/declarative.exs)

## Define the receiving service

Add ExGIP to your Mix dependencies, then save this module as
`lib/beta/service.ex`. `Beta.Service` declares what the receiver offers,
how it handles the query and which caller it permits. [Mix dependency setup](guides/declarative-services.md)

```elixir
defmodule Beta.Service do
  use ExGIP.Service
  @behaviour ExGIP.Governance

  identity "https://beta.example", name: "Beta"

  capability "capacity.search" do
    version "1.0"
    interaction :query

    input %{
      type: :object,
      required: ["pool_ref"],
      properties: %{pool_ref: %{type: :string}},
      additionalProperties: false
    }

    output %{
      type: :object,
      required: ["matching"],
      properties: %{matching: %{type: :string}},
      additionalProperties: false
    }

    governance do
      purpose :capacity_planning
      relation :resource_partner
    end

    handler :search
  end

  @impl true
  def disclose?(doc, _context),
    do: doc["to"] == "https://alpha.example" and doc["type"] == "outcome"

  @impl true
  def review(proposal, _context),
    do: %{"permit" => proposal["from"] == "https://alpha.example"}

  defp search(%{"input" => %{"pool_ref" => pool}}, resources, _context) do
    {:ok, %{"matching" => pool}, resources}
  end
end
```

Once Beta admits a request for `capacity.search@1.0`, `handler :search` tells
ExGIP to call `Beta.Service`'s `search/3` function. This demo handler echoes the
pool reference and carries the current resources forward. [Service DSL](guides/service-dsl.md)

## Initialize Beta

`ExGIP.Node` is an OTP supervisor for one ExGIP service. It starts the
gateway process, which validates requests and stores their progress. It also
starts the listener and inbox worker when configured. The gateway is
registered as `Beta.Service` by default, so that name identifies it in
calls such as `ExGIP.put_relation(Beta.Service, relation)`.

Put Beta's configuration in `config/runtime.exs` in the receiver application.
Supply the two environment variables as Base64 strings for a 32-byte Ed25519
signing seed and the caller's 32-byte public key, respectively.

```elixir
import Config

config :ex_gip, Beta.Service,
  secret: Base.decode64!(System.fetch_env!("BETA_SIGNING_SEED")),
  peers: %{"https://alpha.example" => Base.decode64!(System.fetch_env!("ALPHA_PUBLIC_KEY"))},
  listener: [port: 4000],
  worker: true
```

In your application's `start/2` callback, add this child to the supervisor.
The argument `Beta.Service` tells `ExGIP.Node` which declaration and runtime
configuration to load.

```elixir
children = [{ExGIP.Node, Beta.Service}]
Supervisor.start_link(children, strategy: :one_for_one)
```

The listener serves HTTP at `/gip` and WebSocket at `/gip/ws`. Install the
active relationship between Alpha and Beta before sending a request. The
inbox worker then advances accepted requests under Beta's policy.
[Receiver initialization and relationship setup](guides/declarative-services.md#start-a-node)

## Call Beta from Alpha

`Alpha.Service` is the caller module defined in the runnable example. Start
it on the caller side with `{ExGIP.Node, Alpha.Service}` after configuring its
own signing seed, Beta's public key and input/output contracts. Configure an
outbound route named `:search` that points to Beta's `capacity.search@1.0`.
[Alpha.Service declaration and route configuration](guides/declarative-services.md#configure-a-caller-once)

```elixir
{:ok, handle} = ExGIP.submit(Alpha.Service, :search, %{"pool_ref" => "public"}, id: "job-41")
{:ok, observation} = ExGIP.sync(Alpha.Service, handle)
```

The handle identifies the saved request. `sync` verifies signed observations
that are available when it runs. The first call may return a receipt. Read
`"output"` when the status is `"completed"`. [Submission, status and recovery](guides/interaction-lifecycle.md)

## Export the manifest and schemas

Run these commands from the Mix application that defines `Beta.Service`.

```sh
mix gip.export Beta.Service --output priv/gip/beta
mix gip.check Beta.Service --output priv/gip/beta
```

## Publish a service revision at runtime

Start a registry with your node to publish capabilities and interfaces from
versioned definitions. The DSL can supply the initial definition, and the
registry accepts authorized changes while the gateway runs.

```sh
mix run examples/runtime_service.exs
```

The demo publishes a new Animalia contract and completes a waiting request
with its original version. [Guida ai servizi dinamici](guides/servizi-dinamici.md)

## Implement a behaviour

| What you want to supply | Contract | Guide |
| --- | --- | --- |
| A carrier such as gRPC or queue request/reply | `ExGIP.Transport` | [Custom transports](guides/custom-transports.md) |
| The database that stores requests and outcomes | `ExGIP.Store` | [Implement a store](guides/store-adapters.md) |
| Local authorization, evidence review and effects | `ExGIP.Governance` | [Implement a policy adapter](guides/governance-adapters.md) |
| Reusable input and output contracts | `ExGIP.Schema` | [Implement a schema provider](guides/schema-providers.md) |

For deployment options and runnable gRPC, MCP and Spectre examples, see the
[documentation index](guides/overview.md).
