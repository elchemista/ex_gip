defmodule Beta.Service do
  use ExGIP.Service
  @behaviour ExGIP.Governance

  identity("https://beta.example", name: "Beta")

  capability "capacity.search" do
    version("1.0")
    interaction(:query)

    input(%{
      type: "object",
      required: ["pool_ref"],
      properties: %{pool_ref: %{type: "string"}},
      additionalProperties: false
    })

    output(%{
      type: "object",
      required: ["matching"],
      properties: %{matching: %{type: "string"}},
      additionalProperties: false
    })

    governance do
      purpose(:capacity_planning)
      relation(:resource_partner)
    end

    handler(:search)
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

defmodule Alpha.Service do
  use ExGIP.Service
  @behaviour ExGIP.Governance

  identity("https://alpha.example")

  @impl true
  def disclose?(doc, _context) do
    doc["to"] == "https://beta.example" and doc["type"] in ["request", "event_request"]
  end
end

alias Alpha.Service, as: Alpha
alias Beta.Service, as: Beta
alias ExGIP.{HTTP, Node}

{alpha_key, alpha_seed} = :crypto.generate_key(:eddsa, :ed25519)
{beta_key, beta_seed} = :crypto.generate_key(:eddsa, :ed25519)
websocket? = "--websocket" in System.argv()

{:ok, beta} =
  Node.start_link(
    {Beta, secret: beta_seed, peers: %{Alpha.identity() => alpha_key}, listener: [port: 0]}
  )

{HTTP, listener, :supervisor, _} = beta |> Supervisor.which_children() |> List.keyfind!(HTTP, 0)
{:ok, {_ip, port}} = HTTP.address(listener)

transport =
  if websocket?,
    do: {:websocket, url: "ws://127.0.0.1:#{port}/gip/ws"},
    else: {:http, url: "http://127.0.0.1:#{port}/gip"}

:ok =
  ExGIP.put_relation(Beta, %{
    "id" => "capacity-partners",
    "generation" => 1,
    "kind" => "resource_partner",
    "state" => "active",
    "parties" => [Alpha.identity(), Beta.identity()]
  })

{:ok, _alpha} =
  Node.start_link(
    {Alpha,
     secret: alpha_seed,
     peers: %{Beta.identity() => beta_key},
     imports: [Beta],
     routes: [
       search: [
         peer: Beta,
         capability: "capacity.search",
         relation: {"capacity-partners", 1},
         transport: transport
       ]
     ]}
  )

{:ok, reference} = ExGIP.submit(Alpha, :search, %{"pool_ref" => "public"}, id: "demo-1")
{:ok, _admission} = ExGIP.advance(Beta, Alpha.identity(), reference.id)
{:ok, _completion} = ExGIP.advance(Beta, Alpha.identity(), reference.id)
{:ok, %{"status" => "completed"} = outcome} = ExGIP.sync(Alpha, reference)

IO.puts(JSON.encode!(outcome))
