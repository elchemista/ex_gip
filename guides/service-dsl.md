# Declare a service and export its contracts

A service module defines a domain identity and its public capabilities. This
is the receiver from the [README](../README.md#define-the-receiving-service),
with its input schema moved to a reusable provider.

```elixir
defmodule Beta.Schemas.Search do
  @behaviour ExGIP.Schema

  @impl true
  def json_schema do
    %{
      type: :object,
      properties: %{pool_ref: %{type: :string}},
      required: ["pool_ref"],
      additionalProperties: false
    }
  end
end

defmodule Beta.Service do
  use ExGIP.Service
  @behaviour ExGIP.Governance

  identity "https://beta.example", name: "Beta"

  capability "capacity.search" do
    version "1.0"
    interaction :query
    input Beta.Schemas.Search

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

The capability compiles its payload schemas at versioned URLs and checks its
manifest against the GIP contracts. Use a schema map, a module attribute or an
`ExGIP.Schema` provider. Add a service-level `governance` block when several
capabilities share a purpose or relation kind. Individual capabilities can
override these fields and specify effects, evidence kinds and approval. The
declaration advertises these requirements. The receiver still verifies the
actual relationship, evidence, approval and permission when processing work.

A handler receives the verified request document, the gateway's current
resource map and its local context. ExGIP dispatches the admitted capability
to that handler by ID and version. Return `{:ok, output, new_resources}` to
stage a result or `{:error, reason}` to report failure. The [storage
guide](storage.md) explains how the gateway records both the outcome and the
resource change inside its journal transaction.

## Generate and verify JSON

```bash
mix gip.export Beta.Service --output priv/gip
mix gip.check Beta.Service --output priv/gip
```

The command compiles the service and writes these files.

```text
priv/gip/
├── manifest.json
├── openapi.json
└── schemas/
    └── capacity.search/
        └── 1.0/
            ├── input.schema.json
            └── output.schema.json
```

Supply the public endpoint with `endpoint` if it differs from
`https://beta.example/gip`. The default binding uses HTTPS. A custom binding
can declare an absolute URI for its carrier. The built-in carrier uses `<prefix>/gip` for
HTTP and `<prefix>/gip/ws` for WebSocket. For the default `gip.detached.v1` binding, static OpenAPI describes the exact HTTP endpoint and live OpenAPI reflects the enabled routes. A service declaring a different binding exports the manifest and schemas. Supply the descriptor for that carrier separately. See the [transport guide](transports.md)
for mounting and carrier choices.

Run the check in CI to catch missing or edited output for the current
declaration. When you change a published contract, declare a new capability
version and retain any old versions your callers still use. Export keeps
earlier schema files in the output directory so you can publish both
versions. Load a partner's pinned manifest and its referenced schemas from
a trusted directory with `ExGIP.Bundle.load/1`. Bundle imports resolve
schemas locally.
See [schema providers](schema-providers.md) for reusable payload contracts
and [governance adapters](governance-adapters.md) for local review and
handler execution. Export, import and check reject symlink entries under the
selected directory.
