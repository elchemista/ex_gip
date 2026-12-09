# Implement a schema provider

Use `ExGIP.Schema` when a capability's payload contract deserves its own module
or will be reused. Implement `c:ExGIP.Schema.json_schema/0` and return a JSON
Schema object as an Elixir map. The service reads the schema when it compiles.
A map can also be supplied inline in the capability. [Service DSL](service-dsl.md)

## Define and use a provider

This example adds a nonempty string constraint to the search input and
publishes it as `capacity.search@1.1`. A local reference lets the schema reuse
a definition within the same file.

```elixir
defmodule Beta.Schemas.Search do
  @behaviour ExGIP.Schema

  @impl true
  def json_schema do
    %{
      "$defs" => %{"pool_ref" => %{"type" => "string", "minLength" => 1}},
      "type" => "object",
      "properties" => %{"pool_ref" => %{"$ref" => "#/$defs/pool_ref"}},
      "required" => ["pool_ref"],
      "additionalProperties" => false
    }
  end
end

defmodule Beta.Service do
  use ExGIP.Service
  identity "https://beta.example", name: "Beta"

  capability "capacity.search" do
    version "1.1"
    interaction :query
    input Beta.Schemas.Search

    output %{
      type: "object",
      properties: %{matching: %{type: "string"}},
      required: ["matching"],
      additionalProperties: false
    }

    governance do
      purpose :capacity_planning
      relation :resource_partner
    end
  end
end
```

The example declares a contract. Supply a handler or a governance adapter
when running its receiver. You can use providers for both input and output.
An omitted output uses an object schema. The caller validates its input and a
received completion against the pinned contracts. The receiver validates input
before admission and output before it commits the result.
[Runnable service with a handler](../examples/declarative.exs) · [Handlers and policy](governance-adapters.md)

## Publish versioned schemas

The service assigns JSON Schema Draft 2020-12 and an absolute schema ID based on
the service identity, capability version and direction. In the example the
input ID is `https://beta.example/schemas/capacity.search/1.1/input.schema.json`.
Leave `$schema` and `$id` out of a reusable provider so the service can
supply them. A provider that includes them must use the exact expected values.

Use local fragments such as `#/$defs/pool_ref` for shared constraints inside
one document. References to other bundled schemas resolve against their
known IDs in the local catalog. Validation enables format assertions. Choose
JSON values with unique object keys so the schema can round-trip through the
public artifact format. Export and imports use the data returned by the
provider. The resulting schemas stay independent of the provider module.

```sh
mix gip.export Beta.Service --output priv/gip/beta
mix gip.check Beta.Service --output priv/gip/beta
```

Commit the generated artifacts with the declarations if you distribute them
from the repository. CI can run `mix gip.check` to detect missing or edited
files. For a changed published contract, declare a new capability version
and keep the old one pinned while its requests can still be resumed. ExGIP
supports declaring multiple versions under the same capability ID.
[Bundle layout and import](service-dsl.md) · [Caller configuration](declarative-services.md)
