# ExGIP

[![CI](https://github.com/elchemista/ex_gip/actions/workflows/ci.yml/badge.svg?branch=main&event=push)](https://github.com/elchemista/ex_gip/actions/workflows/ci.yml)

ExGIP is an Elixir implementation of the Governed Interoperability Protocol.
One service can request a capability from another. Each service controls its
own data, approvals and local effects.

## Try it

Run from the checkout with Elixir 1.18 or later.

```sh
mix deps.get
mix run examples/declarative.exs
```

The example starts two gateways, configures a trusted relationship and runs a
read-only capacity query. Look for `"status": "completed"` and
`"output": {"matching": "public"}` in the verified outcome. Add `--websocket` to
run the same interaction over WebSocket. [Service setup](guides/declarative-services.md)

## Use it in your application

Declare each capability inside a module that uses `ExGIP.Service`. This query
uses a schema provider for its input and calls the local `search/3` handler.

```elixir
capability "capacity.search" do
  version "1.0"
  interaction :query
  input Beta.Schemas.Search
  output %{type: :object, properties: %{units: %{type: :array}}}
  handler :search
end
```

The [complete service declaration](guides/service-dsl.md) includes the identity,
schemas, purpose and relation requirements. Configure keys, the listener and
named routes in your deployment, then add a node to your supervisor.
[Runtime configuration](guides/declarative-services.md)

```elixir
children = [{ExGIP.Node, Beta.Service}]
```

On a caller with a configured `:search` route, application code submits input
and reads observations.

```elixir
{:ok, handle} = ExGIP.submit(Alpha.Service, :search, %{"pool_ref" => "public"}, id: "job-41")
{:ok, observation} = ExGIP.sync(Alpha.Service, handle)
```

The handle identifies the saved proposal. `sync` verifies available signed
observations. Use the same handle to retry an ambiguous delivery. Check the
observation's status before using the result. [Submission, status and recovery](guides/interaction-lifecycle.md)

Generate public contracts from the service declaration and check them in CI.

```sh
mix gip.export Beta.Service --output priv/gip/beta
mix gip.check Beta.Service --output priv/gip/beta
```

## Implement a behaviour

| What you want to supply | Contract | Guide |
| --- | --- | --- |
| A carrier such as gRPC or queue request/reply | `ExGIP.Transport` | [Custom transports](guides/custom-transports.md) |
| The database that stores requests and outcomes | `ExGIP.Store` | [Implement a store](guides/store-adapters.md) |
| Local authorization, evidence review and effects | `ExGIP.Governance` | [Implement a policy adapter](guides/governance-adapters.md) |
| Reusable input and output contracts | `ExGIP.Schema` | [Implement a schema provider](guides/schema-providers.md) |

Use the [documentation index](guides/overview.md) for all guides, built-in
options and runnable integrations with [gRPC](guides/integrations.md#grpc),
[MCP](guides/mcp.md) and [Spectre](guides/integrations.md#spectre).
