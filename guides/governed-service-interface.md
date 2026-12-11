# Governed Service Interface

An `ExGIP.Service` can publish a Service Card and mount several interfaces for
the same versioned capabilities. The gateway applies the same input and output
contracts, governance review, journal and local handler across those interfaces.

Run `mix run examples/governed_service.exs` to try the Animalia walkthrough
over real loopback HTTP and WebSocket connections. The script checks discovery,
submission, approval, status and retries as it goes.
[Step-by-step walkthrough in Italian](guida-pratica.md)

```elixir
defmodule Animalia.Service do
  use ExGIP.Service

  identity "https://animalia.example", name: "Animalia"
  description "Animal welfare and community services"
  domains [:animals, :adoption]
  endpoint "https://animalia.example/services/gip"

  expose :gip
  expose :websocket
  expose :openapi
  expose :mcp, mode: :standard
  expose :mcp, mode: :kinetic, adapter: ExGIP.Kinetic

  capability "animals.report" do
    description "Report an animal in need"
    input %{
      type: "object",
      properties: %{description: %{type: "string"}, location: %{type: "string"}},
      required: ["description", "location"],
      additionalProperties: false
    }
    output %{type: "object"}

    language do
      canonical "REPORT ANIMAL"
      aliases ["REPORT STRAY"]
      example ~s(REPORT ANIMAL WITH: DESCRIPTION="Injured dog" LOCATION="Como")
    end

    governance do
      purpose :animal_welfare
      relation :community_member
      approval :required
      effect :report_created
    end

    handler :report_animal
  end

  defp report_animal(request, resources, _context) do
    reference = request["id"]
    {:ok, %{"report_id" => reference}, Map.put(resources, reference, request["input"])}
  end
end
```

`expose :openapi` and `expose :rest` both select the capability REST API.
`expose :mcp, mode: :kinetic` requires the separate `ex_gip_kinetic` library.
For a capability that requires authenticated discovery, declare `visibility :private`.
The public Service Card, manifest, payload schema routes and bundle export use
public capabilities. The gateway retains the full contract and local authorization
controls which capabilities appear in the authenticated REST and MCP views.
A public payload schema must resolve using the public schema catalog. Put shared
definitions in a public schema or inside the public document's `$defs`.
A card that advertises zero capabilities needs an explicit `:manifest` URL for
the deployment's access-controlled manifest.
When moving a previously public capability to private, export the public bundle
to a fresh directory before deploying it as static files. An existing export
can retain schema files from the previous publication.

## Mount in Phoenix

Start `{ExGIP.Node, Animalia.Service}` with a configured
`ExGIP.Governance` adapter, local signing seed and peer keys. The adapter can
delegate `execute/3` to `Animalia.Service`. Configure an inbox worker to
advance native requests and pick up locally recorded approvals.

Mount the Service Card and public payload schemas at the Endpoint before
the router.

```elixir
plug ExGIP.Service.CardPlug, service: Animalia.Service, mount: "/services"
```

In the router, forward the service prefix to `ServicePlug` before a router
pipeline consumes signed packet bodies. An application can also place both
Plugs before `Plug.Parsers` at the Endpoint using `Plug.Router` for forwarding.

```elixir
forward "/services", ExGIP.ServicePlug,
  service: Animalia.Service,
  authorization: Animalia.Authorization
```

Use `interfaces: [...]` to override the DSL selection for a mount. Pass
`interfaces: ExGIP.ServicePlug.interfaces(opts, "/services")` to the Card
Plug for the same selection, or supply descriptors for separately deployed
interfaces such as an agent's A2A binding. Set a different manifest path with
`manifest: "/path/to/manifest"` when the deployment serves it elsewhere.

| Route | Purpose |
| --- | --- |
| `GET /.well-known/gip-service.json` | Public Service Card |
| `GET /services/.well-known/gip-manifest` | Public GIP manifest |
| `POST /services/gip` | Signed GIP HTTP exchange |
| `GET /services/gip/ws` | Signed GIP WebSocket exchange |
| `GET /services/openapi.json` | OpenAPI for the native carriers |
| `GET /services/api/openapi.json` | Capability OpenAPI scoped to the current subject |
| `GET /services/api/capabilities` | Authenticated capability discovery |
| `POST /services/api/capabilities/animals.report/1.0` | Submit a capability request |
| `GET /services/api/requests/report-42` | Read the current outcome |
| `POST /services/mcp` | Standard MCP Streamable HTTP |
| `POST /services/mcp/kinetic` | Kinetic MCP when both profiles are mounted |

With a single MCP profile, its default path is `/mcp` under the service mount.
Standard MCP lists one tool per authorized capability version and `gip.request.status`.
Kinetic MCP exposes `action.language`, `action.dictionary`, `action.discover`
and `action.command`. Both use a caller-chosen request ID for recovery.

## Bind local authority

Implement `ExGIP.Service.Authorization` in the host application.
`authenticate/2` verifies credentials or receives a verified subject from
an upstream authentication Plug. `principal/2` returns a stable key that
includes the relevant realm or tenant. `authorize/4` covers `:discover`,
`:submit` and `:status` independently. `proposal/3` resolves the subject to a
GIP domain, a purpose allowed by the contract and a locally installed relation.
It can also supply verified evidence references.

A REST submission carries the request ID and capability input.

```json
{"request_id":"report-42","input":{"description":"Injured dog","location":"Como"}}
```

The gateway keeps locally mediated requests in the authenticated principal's
journal scope. The native signature path checks the signed sender and the
pinned peer key. The local authorization boundary provides the subject and
the proposal binding for REST and MCP. Every advance applies the ordinary
governance review. Outcome disclosure also uses the gateway's `disclose?/2`.

A pending submission returns its `request_id`, `status` and `sequence`.
Callers authorized only to submit receive the original `received` receipt.
An operator that approves this request can record a decision with
`ExGIP.Service.Runtime.put_review(opts, subject, "report-42", facts)`.
The worker can advance it from there. After a timeout, look up the same ID
or submit the original input and pinned version with that ID. A changed
proposal with the same ID conflicts. The journal's persistence and retention
settings apply to local requests. Set `request_ttl` on `ServicePlug` to allow
more time for evidence or approval. The default is 300 seconds.
[Storage guide](storage.md)

## Import a remote service

Fetch a card from an HTTPS origin provisioned by your application. Contract
imports pin the capabilities and schemas from the returned manifest. Configure
the recipient's GIP public key, transport and authorized local relation
separately before starting the caller gateway.

```elixir
{:ok, bundle} =
  ExGIP.Service.Discovery.fetch("https://animalia.example",
    expected_identity: "https://animalia.example"
  )

# Use imports: [bundle] in the caller's ExGIP.Node configuration.
# bundle.interfaces contains the published absolute interface URLs.
```

The importer fetches contracts on the trusted HTTPS origin and disables redirects.
It validates announced identities, capability versions and schema IDs offline.
An interface advertised on another origin requires explicit local trust before use.
