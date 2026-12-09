defmodule ExGIP.GRPCExample.Beta do
  @moduledoc false
  use ExGIP.Service,
    binding: "gip.grpc.v1",
    endpoint: "grpcs://beta.example:50051"

  @behaviour ExGIP.Governance

  identity("https://beta.example", name: "Beta")

  capability "capacity.reserve" do
    input(%{
      type: "object",
      required: ["pool_ref"],
      properties: %{pool_ref: %{type: "string"}},
      additionalProperties: false
    })

    output(%{
      type: "object",
      required: ["reservation_count"],
      properties: %{reservation_count: %{type: "integer"}},
      additionalProperties: false
    })

    governance do
      purpose(:capacity_planning)
      relation(:resource_partner)
      effect(:reserve_capacity)
    end

    handler(:reserve)
  end

  @impl true
  def disclose?(_doc, %{reveal_outcomes: false}), do: false

  def disclose?(doc, _context) do
    doc["to"] == "https://alpha.example" and doc["type"] == "outcome"
  end

  @impl true
  def review(proposal, _context) do
    %{"permit" => proposal["from"] == "https://alpha.example"}
  end

  defp reserve(%{"input" => %{"pool_ref" => pool}}, resources, _context) do
    updated = Map.update(resources, pool, 1, &(&1 + 1))
    {:ok, %{"reservation_count" => updated[pool]}, updated}
  end
end

defmodule ExGIP.GRPCExample.Alpha do
  @moduledoc false
  use ExGIP.Service
  @behaviour ExGIP.Governance

  identity("https://alpha.example", name: "Alpha")

  @impl true
  def disclose?(doc, _context) do
    doc["to"] == "https://beta.example" and doc["type"] in ["request", "event_request"]
  end
end
