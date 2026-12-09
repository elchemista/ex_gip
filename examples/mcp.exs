Code.require_file("domains.exs", __DIR__)

defmodule ExGIP.Example.MCPReceiver do
  @moduledoc "Runs the synthetic receiver policy after accepted intake in the stdio example."

  @behaviour ExGIP.Transport
  alias ExGIP.{Transport.Local, Wire}

  @doc "Transfer one packet and advance any newly received query under the example policy."
  @impl ExGIP.Transport
  @spec exchange(binary(), GenServer.server()) :: ExGIP.Transport.response()
  def exchange(bytes, gateway) do
    result = Local.exchange(bytes, gateway)

    with {:ok, :accepted} <- result,
         {:ok, packet} <- Wire.unpack(bytes),
         {:ok, %{"type" => "request"} = request} <- Wire.decode(packet.body) do
      # Intake already authenticated this proposal. The receiver's own policy
      # grants a review only for the public capacity query.
      review = %{
        "permit" =>
          request["capability"] == "capacity.search@1.0" and
            request["input"] == %{"pool_ref" => "public"}
      }

      :ok = ExGIP.put_review(gateway, packet.body, review)
      {:ok, _} = ExGIP.advance(gateway, request["from"], request["id"])
      {:ok, _} = ExGIP.advance(gateway, request["from"], request["id"])
    end

    result
  end
end

alias ExGIP.{Client, Example, MCP}
alias ExGIP.Example.MCPReceiver
alias ExGIP.MCP.Capability

alpha = "https://alpha.example"
beta = "https://beta.example"

directory =
  Path.join(
    System.tmp_dir!(),
    "ex-gip-mcp-" <> Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
  )

File.mkdir!(directory)

try do
  keys = Example.keys()
  {:ok, caller} = ExGIP.start_link(Example.options(alpha, keys, directory))
  {:ok, receiver} = ExGIP.start_link(Example.options(beta, keys, directory))
  relation = Example.doc("alpha-beta", "relation")
  :ok = ExGIP.put_relation(receiver, relation)
  client = Client.new(caller, {MCPReceiver, receiver})

  tools =
    Capability.tools(client,
      name: "capacity.search",
      description: "Submit a read-only query for available units in the public pool.",
      input_schema: Example.doc("alpha-beta", "search-input.schema"),
      scope_key: :crypto.strong_rand_bytes(32),
      request: [
        from: alpha,
        to: beta,
        capability: "capacity.search@1.0",
        relation: Map.take(relation, ["id", "generation"]),
        purpose: "capacity_planning",
        expires_at: ~U[2030-06-01 12:00:00Z]
      ],
      project_output: &Map.take(&1, ["unit_refs"])
    )

  try do
    :ok = [tools: tools, name: "ex_gip_capacity"] |> MCP.new() |> MCP.run_stdio()
  after
    GenServer.stop(receiver)
    GenServer.stop(caller)
  end
after
  File.rm_rf!(directory)
end
