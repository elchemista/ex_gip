defmodule RuntimeBridges.CrossInterfaceTest do
  use ExUnit.Case, async: true

  alias ExGIP.{HTTP, Request, ServicePlug, Wire}
  alias ExGIP.Service.{CardPlug, Discovery, Registry}
  alias ExGIP.Transport.HTTP, as: HTTPTransport
  alias ExGIP.Transport.WebSocket, as: WebSocketTransport
  alias RuntimeBridges.Fixture

  @headers [{"authorization", "Bearer alice-test"}]
  @capability "animals.report"
  @reference "animals.report@1.0"

  defmodule Endpoint do
    @moduledoc false
    @behaviour Plug

    @impl true
    def init(options) do
      {CardPlug.init(registry: options[:registry], service_options: options),
       ServicePlug.init(options)}
    end

    @impl true
    def call(conn, {card, services}) do
      case CardPlug.call(conn, card) do
        %{halted: true} = served -> served
        conn -> ServicePlug.call(conn, services)
      end
    end
  end

  setup context do
    fixture = Fixture.start!(context)
    opts = Fixture.service_options(fixture)

    listener =
      start_supervised!(
        {Bandit, plug: {Endpoint, opts}, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
      )

    {:ok, {{127, 0, 0, 1}, port}} = HTTP.address(listener)

    assert %{number: 2} =
             Fixture.publish!(fixture, fn registry, draft, admin ->
               Registry.add_capability(registry, draft, Fixture.capability(), admin)
             end)

    %{fixture: fixture, base: "http://127.0.0.1:#{port}", socket: "ws://127.0.0.1:#{port}/gip/ws"}
  end

  test "HTTP discovery, REST and both MCP modes follow the same publication as signed ingress",
       ctx do
    assert_visible(ctx.base, "2", "1.0", "REPORT ANIMAL")

    assert {:ok, :accepted} =
             HTTPTransport.exchange(packet(ctx.fixture, "native-http"), url: ctx.base <> "/gip")

    assert {:ok, :accepted} =
             WebSocketTransport.exchange(packet(ctx.fixture, "native-ws"), url: ctx.socket)

    for id <- ["native-http", "native-ws"] do
      assert {:ok, %{"status" => "received"}} =
               ExGIP.status(ctx.fixture.gateway, :inbound, Fixture.peer_identity(), id)
    end

    assert %{number: 3} = publish_second(ctx.fixture)
    assert_visible(ctx.base, "3", "2.0", "REPORT STRAY ANIMAL")

    assert {:ok, :accepted} =
             HTTPTransport.exchange(packet(ctx.fixture, "retired"), url: ctx.base <> "/gip")

    assert {:ok, %{"status" => "declined", "reason" => "capability_retired"}} =
             ExGIP.status(ctx.fixture.gateway, :inbound, Fixture.peer_identity(), "retired")
  end

  test "an import begun before publication rejects a manifest from the next revision", ctx do
    get = fn url ->
      response = discovery_response(ctx.base, url)

      if URI.parse(url).path == "/.well-known/gip-service.json" do
        assert %{number: 3} = publish_second(ctx.fixture)
      end

      response
    end

    assert {:error, :service_revision_changed} =
             Discovery.fetch(Fixture.service_identity(), get: get)

    assert_visible(ctx.base, "3", "2.0", "REPORT STRAY ANIMAL")
  end

  test "an import identifies a schema withdrawn after the old manifest was read", ctx do
    get = fn url ->
      response = discovery_response(ctx.base, url)

      if URI.parse(url).path == "/.well-known/gip-manifest" do
        assert %{number: 3} = publish_second(ctx.fixture)
      end

      response
    end

    assert {:error, :service_revision_changed} =
             Discovery.fetch(Fixture.service_identity(), get: get)

    assert_visible(ctx.base, "3", "2.0", "REPORT STRAY ANIMAL")
  end

  test "a missing schema stays a 404 when the Card revision is still current", ctx do
    get = fn url ->
      if String.starts_with?(URI.parse(url).path, "/schemas/"),
        do: {:error, {:http_status, 404}},
        else: discovery_response(ctx.base, url)
    end

    assert {:error, {:http_status, 404}} = Discovery.fetch(Fixture.service_identity(), get: get)
  end

  defp publish_second(fixture) do
    next = Fixture.capability(version: "2.0", language: %{"canonical" => "REPORT STRAY ANIMAL"})

    Fixture.publish!(fixture, fn registry, draft, admin ->
      :ok = Registry.retire_capability(registry, draft, @reference, admin)
      Registry.add_capability(registry, draft, next, admin)
    end)
  end

  defp assert_visible(base, revision, version, canonical) do
    assert {:ok, bundle} =
             Discovery.fetch(Fixture.service_identity(), get: &discovery_response(base, &1))

    assert Integer.to_string(bundle.revision) == revision
    assert [%{"id" => @capability, "version" => ^version}] = bundle.card["capabilities"]
    assert [%{"id" => @capability, "version" => ^version}] = bundle.manifest["capabilities"]
    assert length(bundle.schemas) == 2

    assert %Req.Response{status: 401} = Req.get!(base <> "/api/capabilities")

    assert %Req.Response{
             status: 200,
             headers: %{"x-gip-service-revision" => [^revision]},
             body: %{"capabilities" => [%{"id" => @capability, "version" => ^version}]}
           } = Req.get!(base <> "/api/capabilities", headers: @headers)

    assert %Req.Response{
             status: 200,
             headers: %{"x-gip-service-revision" => [^revision]},
             body: %{"paths" => paths}
           } = Req.get!(base <> "/api/openapi.json", headers: @headers)

    assert Map.has_key?(paths, "/capabilities/#{@capability}/#{version}")

    assert %{"tools" => tools} = rpc(base <> "/mcp", revision, "tools/list", %{})
    assert Enum.map(tools, & &1["name"]) == ["#{@capability}.v#{version}", "gip.request.status"]

    assert %{"structuredContent" => %{"commands" => [^canonical]}} =
             rpc(base <> "/mcp/kinetic", revision, "tools/call", %{
               "name" => "action.dictionary",
               "arguments" => %{}
             })
  end

  defp rpc(url, revision, method, params) do
    assert %Req.Response{
             status: 200,
             headers: %{"x-gip-service-revision" => [^revision]},
             body: %{"result" => result}
           } =
             Req.post!(url,
               headers: @headers,
               json: %{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params}
             )

    result
  end

  defp discovery_response(base, url) do
    case Req.get!(base <> URI.parse(url).path, decode_body: false) do
      %Req.Response{status: 200, headers: %{"x-gip-service-revision" => [revision]}, body: body} ->
        {:ok, body, String.to_integer(revision)}

      %Req.Response{status: status} ->
        {:error, {:http_status, status}}
    end
  end

  defp packet(fixture, id) do
    Request.new(
      from: Fixture.peer_identity(),
      to: Fixture.service_identity(),
      id: id,
      capability: @reference,
      input: %{"location" => "Como"},
      purpose: "animal_welfare",
      relation: Fixture.relation(),
      expires_at: DateTime.add(Fixture.now(), 300)
    )
    |> Request.encode()
    |> Wire.sign(fixture.peer_seed)
    |> Wire.pack()
  end
end
