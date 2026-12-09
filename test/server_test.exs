defmodule ExGIP.ServerTest do
  use ExUnit.Case, async: true

  alias ExGIP.{Client, Example, Wire}
  alias ExGIP.Plug, as: GatewayPlug
  alias ExGIP.Transport.{HTTP, WebSocket}

  @alpha "https://alpha.example"
  @beta "https://beta.example"
  @edge "alpha-beta"
  @moduletag tmp_dir: System.pid()

  defmodule Router do
    use Plug.Router

    plug(:match)
    plug(:dispatch)

    forward("/federation", to: GatewayPlug, init_opts: [gateway: ExGIP.ServerTest.Receiver])

    get "/health" do
      Plug.Conn.send_resp(conn, 200, "ok")
    end
  end

  setup %{tmp_dir: dir} do
    keys = Example.keys()
    alpha = gateway(@alpha, keys, dir, [])
    beta = gateway(@beta, keys, dir, name: __MODULE__.Receiver)
    raw = Example.raw(@edge, "request")
    :ok = ExGIP.put_relation(beta, Example.doc(@edge, "relation"))
    :ok = ExGIP.put_review(beta, raw, Example.facts(@edge))

    %{alpha: alpha, beta: beta, raw: raw}
  end

  test "mounts in a Cowboy router and shares signed interactions across HTTP and WebSocket", c do
    ref = __MODULE__.Cowboy

    start_supervised!(
      {Plug.Cowboy, scheme: :http, plug: Router, options: [ip: {127, 0, 0, 1}, port: 0, ref: ref]}
    )

    host = "127.0.0.1:#{:ranch.get_port(ref)}"
    mount = "http://#{host}/federation"

    assert {:ok, %{status: 200, body: "ok"}} = Req.get("http://#{host}/health")
    assert {:ok, %{status: 200, body: spec}} = Req.get(mount <> "/openapi.json")
    assert spec["servers"] == [%{"url" => "/federation"}]

    assert {:ok, %{status: 200, body: manifest}} = Req.get(mount <> "/.well-known/gip-manifest")
    assert manifest["identity"]["id"] == @beta

    http = Client.new(c.alpha, {HTTP, url: mount <> "/gip"})
    socket = Client.new(c.alpha, {WebSocket, url: "ws://#{host}/federation/gip/ws"})

    assert {:ok, handle} = Client.submit(http, c.raw)
    assert {:ok, %{"status" => "received"}} = Client.sync(socket, handle)
    assert {:ok, %{"status" => "admitted"}} = ExGIP.advance(c.beta, @alpha, handle.id)
    assert {:ok, %{"status" => "completed"}} = ExGIP.advance(c.beta, @alpha, handle.id)
    assert {:ok, %{"status" => "completed", "sequence" => 3}} = Client.sync(socket, handle)
  end

  test "WebSocket-only Bandit listener advertises only the enabled exchange", c do
    listener = start_supervised!({ExGIP.HTTP, gateway: c.beta, carriers: [:websocket]})
    assert {:ok, {{127, 0, 0, 1}, port}} = ExGIP.HTTP.address(listener)
    host = "127.0.0.1:#{port}"

    assert {:ok, %{status: 200, body: spec}} = Req.get("http://#{host}/openapi.json")
    refute Map.has_key?(spec["paths"], "/gip")
    assert spec["x-gip-websocket"]["path"] == "/gip/ws"

    {:ok, packet} = ExGIP.send_request(c.alpha, c.raw)

    assert {:error, {:http_status, 404}} =
             HTTP.exchange(Wire.pack(packet), url: "http://#{host}/gip")

    socket = Client.new(c.alpha, {WebSocket, url: "ws://#{host}/gip/ws"})
    assert {:ok, handle} = Client.submit(socket, c.raw)
    assert {:ok, %{"status" => "received"}} = Client.sync(socket, handle)
  end

  test "an independently supervised server reports a gateway outage on each route", c do
    listener = start_supervised!({ExGIP.HTTP, gateway: __MODULE__.Receiver})
    assert {:ok, {{127, 0, 0, 1}, port}} = ExGIP.HTTP.address(listener)
    host = "127.0.0.1:#{port}"
    {:ok, packet} = ExGIP.send_request(c.alpha, c.raw)
    assert :ok = stop_supervised(@beta)

    for path <- ["/openapi.json", "/.well-known/gip-manifest"] do
      assert {:ok, %{status: 503, body: %{"error" => "gateway_unavailable"}}} =
               Req.get("http://#{host}" <> path, retry: false)
    end

    assert {:error, :gateway_unavailable} =
             HTTP.exchange(Wire.pack(packet), url: "http://#{host}/gip")

    assert {:error, :gateway_unavailable} =
             WebSocket.exchange(Wire.pack(packet), url: "ws://#{host}/gip/ws")
  end

  test "HTTP-only mount returns not found for WebSocket and omits the extension", c do
    config = GatewayPlug.init(gateway: c.beta, carriers: [:http])
    assert %{status: 404} = GatewayPlug.call(Plug.Test.conn("GET", "/gip/ws"), config)

    assert %{status: 200, resp_body: json} =
             GatewayPlug.call(Plug.Test.conn("GET", "/openapi.json"), config)

    spec = JSON.decode!(json)
    assert Map.has_key?(spec["paths"], "/gip")
    refute Map.has_key?(spec, "x-gip-websocket")
  end

  test "rejects an empty carrier list and unsupported carriers", c do
    assert_raise ArgumentError, ~r/non-empty list/, fn ->
      GatewayPlug.init(gateway: c.beta, carriers: [])
    end

    assert_raise ArgumentError, ~r/carriers must select/, fn ->
      GatewayPlug.init(gateway: c.beta, carriers: [:mcp])
    end
  end

  defp gateway(domain, keys, dir, opts) do
    opts = Example.options(domain, keys, dir, Keyword.put(opts, :store, :ets))
    start_supervised!(Supervisor.child_spec({ExGIP, opts}, id: domain))
  end
end
