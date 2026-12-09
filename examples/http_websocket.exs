Code.require_file("domains.exs", __DIR__)

defmodule ExGIP.CarrierExample do
  @moduledoc "Runs the same governed request across HTTP and WebSocket on loopback."

  alias ExGIP.{Client, Example, HTTP, Request}
  alias ExGIP.Transport.HTTP, as: HTTPTransport
  alias ExGIP.Transport.WebSocket, as: WebSocketTransport

  @alpha "https://alpha.example"
  @beta "https://beta.example"
  @edge "alpha-beta"

  @doc "Start two gateways and one network listener, exchange a request, and close them."
  @spec run() :: :ok
  def run do
    keys = Example.keys()

    children = [
      Supervisor.child_spec({ExGIP, options(@alpha, keys)}, id: :alpha),
      Supervisor.child_spec({ExGIP, options(@beta, keys)}, id: :beta),
      {HTTP, gateway: :beta_gateway, port: 0}
    ]

    {:ok, supervisor} = Supervisor.start_link(children, strategy: :one_for_one)

    try do
      {HTTP, listener, _type, _modules} =
        List.keyfind(Supervisor.which_children(supervisor), HTTP, 0)

      {:ok, {{127, 0, 0, 1}, port}} = HTTP.address(listener)
      run_exchange(port)
    after
      Supervisor.stop(supervisor)
    end
  end

  defp run_exchange(port) do
    http_base = "http://127.0.0.1:#{port}"
    ws_base = "ws://127.0.0.1:#{port}"
    http = Client.new(:alpha_gateway, {HTTPTransport, [url: http_base <> "/gip"]})
    ws = Client.new(:alpha_gateway, {WebSocketTransport, [url: ws_base <> "/gip/ws"]})

    stored = Example.doc(@edge, "request")

    proposal =
      Request.new(
        from: @alpha,
        to: @beta,
        capability: stored["capability"],
        relation: stored["relation"],
        purpose: stored["purpose"],
        input: stored["input"],
        evidence_refs: stored["evidence_refs"],
        expires_at: ~U[2030-06-01 12:00:00Z]
      )

    raw = Request.encode(proposal)
    :ok = ExGIP.put_relation(:beta_gateway, Example.doc(@edge, "relation"))
    :ok = ExGIP.put_review(:beta_gateway, raw, Example.facts(@edge))

    {:ok, %{body: %{"openapi" => version}}} = Req.get(http_base <> "/openapi.json")
    IO.puts("Discovered OpenAPI #{version} at #{http_base}/openapi.json")

    {:ok, handle} = Client.submit(http, raw)
    {:ok, %{"status" => "received"}} = Client.sync(ws, handle)
    {:ok, %{"status" => "admitted"}} = ExGIP.advance(:beta_gateway, @alpha, handle.id)
    {:ok, %{"status" => "completed"}} = ExGIP.advance(:beta_gateway, @alpha, handle.id)

    ws
    |> Client.observations(handle)
    |> Stream.map(fn {:ok, %{"sequence" => seq, "status" => status}} -> "#{seq} #{status}" end)
    |> Enum.each(&IO.puts/1)

    {:ok, ^handle} = Client.retry(http, handle)
    {:ok, %{"status" => "completed", "sequence" => 3}} = Client.status(ws, handle)
    IO.puts("The same handle can be retried over HTTP and resumed over WebSocket.")
  end

  defp options(domain, keys) do
    name = if domain == @alpha, do: :alpha_gateway, else: :beta_gateway
    Example.options(domain, keys, ".", database: ":memory:", name: name)
  end
end

ExGIP.CarrierExample.run()
