defmodule ExGIP.Example do
  @moduledoc "Synthetic domains for the executable walkthrough and conformance suite."
  @behaviour ExGIP.Governance
  @data Path.join(__DIR__, "data")

  def raw(edge, name), do: File.read!(Path.join([@data, edge, name <> ".json"]))
  def doc(edge, name), do: raw(edge, name) |> JSON.decode!()

  def facts(edge),
    do: %{"permit" => true, "approval" => "approved", "evidence" => [doc(edge, "evidence")]}

  def keys do
    Map.new(~w(alpha beta gamma), fn label ->
      {"https://" <> label <> ".example", :crypto.generate_key(:eddsa, :ed25519)}
    end)
  end

  def options(domain, keys, dir, overrides \\ []) do
    peers = keys |> Map.delete(domain) |> Map.new(fn {id, {public, _}} -> {id, public} end)
    schemas = Path.wildcard(Path.join(@data, "*/*.schema.json"))

    [
      database: Path.join(dir, URI.parse(domain).host <> ".sqlite3"),
      owner: domain,
      secret: elem(keys[domain], 1),
      peers: peers,
      payload_schemas: Enum.map(schemas, &(File.read!(&1) |> JSON.decode!())),
      manifests: Enum.map(~w(alpha-beta beta-gamma), &doc(&1, "manifest")),
      adapter: __MODULE__,
      context: %{peers: Map.keys(peers)},
      clock: fn -> ~U[2029-01-01 00:00:00Z] end
    ]
    |> Keyword.merge(overrides)
  end

  @impl true
  def disclose?(doc, ctx) do
    doc["to"] in ctx.peers and
      (doc["type"] in ["outcome", "event_request"] or doc["purpose"] == "capacity_planning")
  end

  @impl true
  def execute(%{"capability" => "capacity.search@1.0"}, resources, _ctx) do
    {:ok, %{"unit_refs" => []}, resources}
  end

  def execute(r, resources, _ctx) do
    unit = r["input"]["unit_ref"]

    if Map.has_key?(resources, unit) do
      {:error, :already_allocated}
    else
      field =
        case r["capability"] do
          "allocation.request@1.0" -> "allocation_ref"
          "capacity.reserve@1.0" -> "reservation_ref"
        end

      result = %{field => "ref-" <> unit}
      {:ok, result, Map.put(resources, unit, result)}
    end
  end
end
