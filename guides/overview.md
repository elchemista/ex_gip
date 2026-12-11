# ExGIP documentation

Each domain publishes capabilities and runs its own gateway. The caller
decides what to disclose. The recipient checks its local policy before
staging an effect. Both sides journal the interaction and its observations.

## Find a guide

| Task | Guide |
| --- | --- |
| Run your first request | [Quick start](../README.md) |
| Declare a service and export its manifest and schemas | [Service DSL](service-dsl.md) |
| Start a node, import contracts and configure named routes | [Declarative services](declarative-services.md) |
| Publish definitions, contracts and interface changes at runtime | [Runtime services guide](servizi-dinamici.md) |
| Submit, inspect, recover or retry an interaction | [Interaction lifecycle](interaction-lifecycle.md) |
| Mount the gateway in Bandit, Cowboy or an existing Plug router | [HTTP, OpenAPI and WebSocket](transports.md) |
| Implement delivery over another protocol | [Custom transport behaviour](custom-transports.md) |
| Choose storage, quotas and retention | [Configure storage](storage.md) |
| Implement a database adapter | [Store behaviour](store-adapters.md) |
| Provide a local authorization policy and effect handler | [Governance behaviour](governance-adapters.md) |
| Write reusable input and output schemas | [Schema provider behaviour](schema-providers.md) |
| Read or reproduce the storage measurements | [Storage performance](storage-performance.md) |
| Expose governed capabilities as agent tools | [MCP tools](mcp.md) · [Spectre example](integrations.md#spectre) |
| Run a custom unary RPC carrier | [gRPC example](integrations.md#grpc) |

## Where each part runs

```mermaid
flowchart LR
    A["Caller application"] --> G["Caller gateway"]
    G --> C["Transport adapter"]
    C --> L["Receiver listener"]
    L --> D["Receiver gateway"]
    D --> P["Local governance and handler"]
    G --> S["Caller store"]
    D --> R["Receiver store"]
    P --> D
    D --> L
    L --> C
    C --> G
```

| Part | Responsibility |
| --- | --- |
| Service declaration | Publishes identity, versioned capabilities, JSON Schemas and advertised governance requirements. `ExGIP.Service` generates `identity/0`, `manifest/0` and `schemas/0`. |
| Deployment configuration | Supplies signing keys, trusted peer keys, local imports, carrier endpoints, supervision and storage. |
| Gateway | Signs authorized outbound packets, authenticates incoming packets and keeps its local sequence of observations. |
| Transport | Moves packed bytes and reports ingress acceptance, a signed event or an error. |
| Listener | Handles network framing and invokes `ExGIP.dispatch/2`. An application listener can run as a standard OTP child. |
| Governance | Uses local facts and application rules to decide what may be disclosed and what may execute. |
| Store | Journals original request bytes, events, relations and reviews. A staged local resource update and its terminal event commit in one transaction. |
| Worker | Optionally advances open inbound interactions. It uses the same local gates as an explicit `ExGIP.advance/3` call. |

A peer can use another language as long as it implements the same signed
packet binding and capability contracts. The protocol repository defines the
wire schemas and the reference conformance corpus. [GIP protocol](https://github.com/elchemista/gip)

## Build and verify the docs

```sh
mix deps.get
mix format --check-formatted
mix compile --warnings-as-errors
mix credo --strict
mix dialyzer
mix test --warnings-as-errors --cover
mix docs --warnings-as-errors
```

ExDoc renders the guides and API reference under `doc/`. The standalone gRPC
and Spectre projects have their own dependencies and tests. The main test
suite includes the HTTP and WebSocket integration tests.

With GIP and ExGIP checked out as siblings, run `make reference` from the
GIP checkout to compare the bundled artifacts byte for byte and run the
reference suite and demonstration. The protocol repository also describes
the formal model and proof assumptions. [GIP formal model](https://github.com/elchemista/gip/tree/main/lean)
