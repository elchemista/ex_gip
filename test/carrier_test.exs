defmodule ExGIP.CarrierTest do
  use ExUnit.Case, async: true

  alias ExGIP.{Client, Example, Wire}
  alias ExGIP.HTTP, as: Listener
  alias ExGIP.Transport.{HTTP, WebSocket}

  @alpha "https://alpha.example"
  @beta "https://beta.example"
  @gamma "https://gamma.example"
  @edge "alpha-beta"
  @moduletag tmp_dir: System.pid()

  defmodule Probe do
    use WebSockex

    @impl true
    def handle_frame(frame, parent) do
      send(parent, {:frame, frame})
      {:ok, parent}
    end

    @impl true
    def handle_disconnect(%{reason: reason}, parent) do
      send(parent, {:disconnected, reason})
      {:ok, parent}
    end
  end

  setup %{tmp_dir: dir} do
    keys = Example.keys()

    alpha = gateway(@alpha, keys, dir)
    beta = gateway(@beta, keys, dir)
    raw = Example.raw(@edge, "request")
    :ok = ExGIP.put_relation(beta, Example.doc(@edge, "relation"))
    :ok = ExGIP.put_review(beta, raw, Example.facts(@edge))

    base = listen(beta)

    %{
      alpha: alpha,
      beta: beta,
      raw: raw,
      keys: keys,
      base: base,
      transports: %{
        HTTP => [url: base <> "/gip"],
        WebSocket => [url: String.replace_prefix(base, "http", "ws") <> "/gip/ws"]
      }
    }
  end

  for carrier <- [HTTP, WebSocket] do
    test "#{inspect(carrier)} acknowledges delivery and retrieves verified results", context do
      carrier = unquote(carrier)
      opts = context.transports[carrier]
      client = Client.new(context.alpha, {carrier, opts})

      assert {:ok, handle} = Client.submit(client, context.raw)
      assert {:ok, nil} = Client.status(client, handle)
      assert {:ok, %{"status" => "received"}} = Client.sync(client, handle)

      assert {:ok, %{"status" => "admitted"}} = ExGIP.advance(context.beta, @alpha, handle.id)
      assert {:ok, %{"status" => "completed"}} = ExGIP.advance(context.beta, @alpha, handle.id)
      assert {:ok, ^handle} = Client.retry(client, handle)

      assert [
               ok: %{"status" => "admitted", "sequence" => 2},
               ok: %{"status" => "completed", "sequence" => 3}
             ] = client |> Client.observations(handle) |> Enum.to_list()

      assert {:ok, %{"status" => "completed", "sequence" => 3}} = Client.status(client, handle)
      assert [] = client |> Client.observations(handle) |> Enum.to_list()
    end

    test "#{inspect(carrier)} checks signer, destination and digest for every fetch", context do
      carrier = unquote(carrier)
      opts = context.transports[carrier]
      client = Client.new(context.alpha, {carrier, opts})
      assert {:ok, handle} = Client.submit(client, context.raw)

      assert {:ok, signed} = ExGIP.event_request(context.alpha, @beta, handle.id, 1)
      assert {:ok, body} = Wire.decode(signed.body)
      assert {:ok, packed} = carrier.exchange(Wire.pack(signed), opts)
      assert {:ok, %{body: event}} = Wire.unpack(packed)
      assert {:ok, %{"status" => "received"}} = Wire.decode(event)

      cases = [
        {Map.put(body, "to", @gamma), @alpha, :unauthenticated_or_misaddressed},
        {body, @gamma, :unauthenticated_or_misaddressed},
        {Map.put(body, "from", @gamma), @gamma, :unknown_event},
        {Map.put(body, "request_digest", String.duplicate("0", 64)), @alpha, :unknown_event},
        {Map.put(body, "expires_at", "2020-01-01T00:00:00Z"), @alpha, :unknown_event}
      ]

      for {request, signer, reason} <- cases do
        assert {:error, ^reason} = carrier.exchange(sign(request, signer, context.keys), opts)
      end

      assert {:error, :invalid_packet} = carrier.exchange(~s({"bad":"packet"}), opts)
    end

    test "#{inspect(carrier)} bounds reply bytes", context do
      carrier = unquote(carrier)
      opts = Keyword.put(context.transports[carrier], :max_response_bytes, 8)
      assert {:ok, signed} = ExGIP.send_request(context.alpha, context.raw)
      assert {:error, :response_too_large} = carrier.exchange(Wire.pack(signed), opts)
    end
  end

  test "submit over HTTP and sync over WebSocket with the same handle", c do
    http = Client.new(c.alpha, {HTTP, c.transports[HTTP]})
    ws = Client.new(c.alpha, {WebSocket, c.transports[WebSocket]})

    assert {:ok, handle} = Client.submit(http, c.raw)
    assert {:ok, %{"status" => "received"}} = Client.sync(ws, handle)
    assert {:ok, %{"status" => "admitted"}} = ExGIP.advance(c.beta, @alpha, handle.id)
    assert {:ok, %{"status" => "completed"}} = ExGIP.advance(c.beta, @alpha, handle.id)
    assert {:ok, %{"status" => "completed"}} = Client.sync(http, handle)
  end

  test "one WebSocket session can submit and fetch, and closes on unsupported frames", c do
    {:ok, socket} = WebSockex.start(c.transports[WebSocket][:url], Probe, self())
    monitor = Process.monitor(socket)
    {:ok, request} = ExGIP.send_request(c.alpha, c.raw)
    assert :ok = WebSockex.send_frame(socket, {:text, Wire.pack(request)})
    assert_receive {:frame, {:text, ~s({"accepted":true})}}, 2000

    id = JSON.decode!(c.raw)["id"]
    {:ok, fetch} = ExGIP.event_request(c.alpha, @beta, id, 1)
    assert :ok = WebSockex.send_frame(socket, {:text, Wire.pack(fetch)})
    assert_receive {:frame, {:text, packed}}, 2000
    assert {:ok, %{"status" => "received"}} = ExGIP.ingest(c.alpha, packed)

    assert :ok = WebSockex.send_frame(socket, {:binary, Wire.pack(request)})
    assert_receive {:disconnected, {:remote, 1003, _reason}}, 2000
    assert_receive {:DOWN, ^monitor, :process, ^socket, _reason}, 2000
  end

  test "WebSocket rejects a frame over the configured application limit", c do
    base = listen(c.beta, max_packet_bytes: 32)
    url = String.replace_prefix(base, "http:", "ws:") <> "/gip/ws"
    {:ok, socket} = WebSockex.start(url, Probe, self())
    monitor = Process.monitor(socket)
    assert :ok = WebSockex.send_frame(socket, {:text, String.duplicate("x", 33)})
    assert_receive {:disconnected, {:remote, 1009, _reason}}, 2000
    assert_receive {:DOWN, ^monitor, :process, ^socket, _reason}, 2000
    assert ExGIP.pending(c.beta) == []
  end

  test "OpenAPI advertises the live routes and capability versions", c do
    assert {:ok, %{status: 200, body: doc}} = Req.get(c.base <> "/openapi.json")
    assert doc["openapi"] == "3.1.1"
    assert get_in(doc, ["paths", "/gip", "post", "responses", "202", "description"])
    assert get_in(doc, ["paths", "/.well-known/gip-manifest", "get"])
    assert Enum.any?(doc["x-gip-capabilities"], &(&1["id"] == "allocation.request@1.0"))
    assert doc["x-gip-websocket"]["path"] == "/gip/ws"

    manifest = Example.doc(@edge, "manifest")
    assert {:ok, %{status: 200, body: ^manifest}} = Req.get(c.base <> "/.well-known/gip-manifest")
    assert {:ok, %{status: 404}} = Req.get(c.base <> "/missing")
    assert {:ok, %{status: 400}} = Req.get(c.base <> "/gip/ws")
  end

  test "a mounted carrier advertises its mount and a caller-only gateway has no public manifest",
       c do
    config = Listener.init(gateway: c.alpha)
    conn = %{Plug.Test.conn("GET", "/openapi.json") | script_name: ["federation"]}
    conn = Listener.call(conn, config)
    assert %{"servers" => [%{"url" => "/federation"}]} = JSON.decode!(conn.resp_body)

    conn = Plug.Test.conn("GET", "/.well-known/gip-manifest")
    assert %{status: 404} = Listener.call(conn, config)
  end

  test "current recipient disclosure policy applies to both network carriers", c do
    client = Client.new(c.alpha, {HTTP, c.transports[HTTP]})
    assert {:ok, handle} = Client.submit(client, c.raw)
    assert {:ok, signed} = ExGIP.event_request(c.alpha, @beta, handle.id, 1)

    :ok = stop_supervised(@beta)
    opts = Example.options(@beta, c.keys, c.tmp_dir, context: %{peers: []})
    beta = start_supervised!(Supervisor.child_spec({ExGIP, opts}, id: @beta))
    base = listen(beta)
    packet = Wire.pack(signed)

    assert {:error, :disclosure_denied} = HTTP.exchange(packet, url: base <> "/gip")
    ws_url = String.replace_prefix(base, "http:", "ws:") <> "/gip/ws"
    assert {:error, :disclosure_denied} = WebSocket.exchange(packet, url: ws_url)
  end

  test "the HTTP listener rejects oversized input and the wrong content type", c do
    small = listen(c.beta, max_packet_bytes: 32)

    assert {:ok, %{status: 415, body: %{"error" => "unsupported_media_type"}}} =
             Req.post(small <> "/gip", body: String.duplicate("x", 64))

    assert {:ok, %{status: 413, body: %{"error" => "packet_too_large"}}} =
             Req.post(small <> "/gip",
               headers: [{"content-type", "application/json"}],
               body: String.duplicate("x", 64)
             )
  end

  test "the HTTP transport never forwards signed bytes to a redirect target", c do
    {:ok, server} =
      start_supervised(
        {Bandit,
         plug: fn conn, _opts ->
           conn
           |> Plug.Conn.put_resp_header("location", c.base <> "/gip")
           |> Plug.Conn.send_resp(307, "")
         end,
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false}
      )

    {:ok, {{127, 0, 0, 1}, port}} = Listener.address(server)
    assert {:ok, signed} = ExGIP.send_request(c.alpha, c.raw)
    packet = Wire.pack(signed)

    assert {:error, {:http_status, 307}} =
             HTTP.exchange(packet, url: "http://127.0.0.1:#{port}/redirect")

    assert {:error, :unknown_request} =
             ExGIP.status(c.beta, :inbound, @alpha, JSON.decode!(c.raw)["id"])
  end

  @tag capture_log: true
  test "HTTPS and WSS verify locally issued certificates", c do
    cert_opts = [digest: :sha256, key: {:rsa, 2048, 65_537}]
    root = :public_key.pkix_test_root_cert(~c"GIP test CA", cert_opts)
    san = {:Extension, {2, 5, 29, 17}, false, [{:iPAddress, <<127, 0, 0, 1>>}]}
    cert = :public_key.pkix_test_data(%{root: root, peer: [extensions: [san]] ++ cert_opts})
    tls = [cert: cert[:cert], key: cert[:key]]

    base = listen(c.beta, scheme: :https, thousand_island_options: [transport_options: tls])
    secure_base = String.replace_prefix(base, "http:", "https:")
    wss_base = String.replace_prefix(base, "http:", "wss:")

    {:ok, signed} = ExGIP.send_request(c.alpha, c.raw)
    packet = Wire.pack(signed)

    assert {:error, {:connection, _}} = HTTP.exchange(packet, url: secure_base <> "/gip")
    assert {:error, {:connection, _}} = WebSocket.exchange(packet, url: wss_base <> "/gip/ws")

    assert {:error, :unknown_request} =
             ExGIP.status(c.beta, :inbound, @alpha, JSON.decode!(c.raw)["id"])

    assert {:ok, :accepted} =
             HTTP.exchange(packet,
               url: secure_base <> "/gip",
               transport_opts: [cacerts: [root.cert]]
             )

    assert {:ok, :accepted} =
             WebSocket.exchange(packet, url: wss_base <> "/gip/ws", cacerts: [root.cert])
  end

  test "carrier endpoint schemes and credential-bearing URLs are rejected" do
    assert {:error, :invalid_endpoint} = HTTP.exchange("{}", url: "file:///tmp/gip")
    assert {:error, :invalid_endpoint} = HTTP.exchange("{}", url: "https://u:p@beta.example/gip")
    assert {:error, :invalid_endpoint} = WebSocket.exchange("{}", url: "https://beta.example/gip")
    assert {:error, :invalid_endpoint} = WebSocket.exchange("{}", url: "ws:///gip")
  end

  defp gateway(domain, keys, dir) do
    opts = Example.options(domain, keys, dir)
    start_supervised!(Supervisor.child_spec({ExGIP, opts}, id: domain))
  end

  defp listen(gateway, opts \\ []) do
    spec = Supervisor.child_spec({Listener, [gateway: gateway] ++ opts}, id: make_ref())
    listener = start_supervised!(spec)
    {:ok, {{127, 0, 0, 1}, port}} = Listener.address(listener)
    "http://127.0.0.1:#{port}"
  end

  defp sign(body, signer, keys) do
    body
    |> JSON.encode!()
    |> Wire.sign(elem(keys[signer], 1))
    |> Wire.pack()
  end
end
