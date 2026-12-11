defmodule ExGIP.RuntimeServiceProjectionTest do
  use ExUnit.Case, async: true

  import Plug.Conn
  import Plug.Test

  alias ExGIP.{HTTP, Node, ServicePlug}
  alias ExGIP.Service.{Capability, Card, CardPlug, Definition, Registry}

  @service "https://runtime-projections.example"
  @registry __MODULE__.Registry
  @gateway __MODULE__.Gateway
  @mount ["services"]
  @revision_header "x-gip-service-revision"

  defmodule Policy do
    @behaviour ExGIP.Governance

    @impl true
    def review(_proposal, _context), do: %{"permit" => true}

    @impl true
    def disclose?(_document, _context), do: true

    @impl true
    def execute(_request, _resources, _context), do: {:error, :unknown_binding}
  end

  defmodule Authorization do
    @behaviour ExGIP.Service.Authorization

    @impl true
    def authenticate(conn, {:pause, parent, reference}) do
      send(parent, {:authenticating, self(), reference})

      receive do
        ^reference -> authenticate(conn, nil)
      end
    end

    def authenticate(conn, _context) do
      case get_req_header(conn, "authorization") do
        [token] when token in ["member", "admin"] -> {:ok, token}
        _ -> {:error, :unknown_subject}
      end
    end

    @impl true
    def principal(subject, _context), do: {:ok, subject}

    @impl true
    def authorize("admin", _operation, _capability, _context), do: :ok
    def authorize(_subject, _operation, %{visibility: :public}, _context), do: :ok
    def authorize(_subject, _operation, _capability, _context), do: {:error, :forbidden}

    @impl true
    def proposal(_subject, _capability, _context), do: {:error, :forbidden}
  end

  defmodule SemanticAdapter do
    @behaviour ExGIP.MCP.Adapter

    @impl true
    def tools(%{adapter_options: [tool: name]}) do
      [
        %{
          "name" => name,
          "description" => "Lists the commands available in this service revision.",
          "inputSchema" => %{"type" => "object"}
        }
      ]
    end

    @impl true
    def call("action.dictionary", %{}, context) do
      {:ok,
       %{
         "revision" => context.revision,
         "service" => context.service_identity,
         "commands" => Enum.map(context.capabilities, & &1.language.canonical)
       }}
    end
  end

  defmodule DSLAdapterConfiguration do
    use ExGIP.Service

    identity("https://runtime-projections.example")

    expose(:mcp,
      mode: :kinetic,
      adapter: ExGIP.RuntimeServiceProjectionTest.SemanticAdapter,
      adapter_options: [tool: "action.dictionary"]
    )
  end

  defmodule SocketProbe do
    use WebSockex

    @impl true
    def handle_frame({:text, body}, parent) do
      send(parent, {:websocket_response, JSON.decode!(body)})
      {:ok, parent}
    end
  end

  setup do
    public = capability("animals.search", "1.0", "SEARCH ANIMALS")
    private = capability("animals.review", "1.0", "REVIEW ANIMALS", :private)

    definition =
      Definition.new(identity: @service, name: "Original service")
      |> Definition.include([public, private])
      |> Definition.expose(:gip)
      |> Definition.expose(:websocket)
      |> Definition.expose(:rest)
      |> Definition.expose(:mcp)

    {_key, seed} = :crypto.generate_key(:eddsa, :ed25519)

    start_supervised!(
      {Node,
       {definition,
        [
          name: @gateway,
          secret: seed,
          adapter: Policy,
          handlers: %{"search" => fn _input, resources, _ -> {:ok, %{}, resources} end},
          registry: [name: @registry, authorization: &authorize_admin/3]
        ]}}
    )

    mount = [
      registry: @registry,
      authorization: Authorization,
      mcp_adapters: [kinetic: {SemanticAdapter, [tool: "action.dictionary"]}]
    ]

    %{
      definition: definition,
      mount: mount,
      card: CardPlug.init(registry: @registry, mount: "/services", service_options: mount),
      plug: ServicePlug.init(mount)
    }
  end

  test "publications update one mounted Card, schemas, both OpenAPIs and both MCP profiles", %{
    definition: definition,
    card: card,
    mount: mount,
    plug: plug
  } do
    before = CardPlug.call(conn(:get, Card.path()), card) |> body(200, 1)
    assert before["manifest"] == "/services/.well-known/gip-manifest"
    assert before["name"] == "Original service"
    assert [%{"id" => "animals.search", "version" => "1.0"}] = before["capabilities"]

    old_schema_path =
      plug
      |> request(:get, "/.well-known/gip-manifest")
      |> body(200, 1)
      |> schema_path()

    assert CardPlug.call(conn(:get, old_schema_path), card).status == 200
    assert %{status: 404} = rpc(plug, "/mcp/kinetic", "tools/list", %{})

    {:ok, draft, 1} = Registry.open_draft(@registry, :admin)

    {:ok, revised} =
      Definition.update_capability(definition, "animals.search@1.0", status: :retired)

    revised =
      %{
        revised
        | name: "Published service",
          interfaces: Enum.reject(revised.interfaces, &(&1["protocol"] == "websocket"))
      }
      |> Definition.add_capability(capability("animals.search", "2.0", "FIND ANIMALS"))
      |> Definition.expose(:mcp, mode: :kinetic)

    :ok = Registry.replace_definition(@registry, draft, revised, :admin)
    assert CardPlug.call(conn(:get, Card.path()), card) |> body(200, 1) == before
    assert {:ok, %{number: 2}} = Registry.publish(@registry, draft, :admin, expected_revision: 1)

    current = CardPlug.call(conn(:get, Card.path()), card) |> body(200, 2)
    assert current["name"] == "Published service"
    assert [%{"id" => "animals.search", "version" => "2.0"}] = current["capabilities"]

    urls = ~w(/services/gip /services/api /services/mcp /services/mcp/kinetic)
    assert Enum.map(current["interfaces"], & &1["url"]) == urls
    assert ServicePlug.interfaces(plug, "/services") == current["interfaces"]
    assert ServicePlug.interfaces(mount, "/services") == current["interfaces"]

    assert Card.build(Registry.snapshot(@registry), mount: "/services", service_options: mount) ==
             current

    manifest = request(plug, :get, "/.well-known/gip-manifest") |> body(200, 2)
    assert [%{"id" => "animals.search", "version" => "2.0"}] = manifest["capabilities"]
    assert CardPlug.call(conn(:get, old_schema_path), card).status == nil

    assert CardPlug.call(conn(:get, schema_path(manifest)), card)
           |> body(200, 2)
           |> Map.has_key?("$id")

    native = request(plug, :get, "/openapi.json") |> body(200, 2)
    refute Map.has_key?(native, "x-gip-websocket")
    assert [%{"id" => "animals.search@2.0"}] = native["x-gip-capabilities"]
    assert request(plug, :post, "/gip", %{}) |> body(400, 2) == %{"error" => "invalid_packet"}
    assert request(plug, :get, "/gip/ws") |> body(404, 2) == %{"error" => "not_found"}

    rest = request(plug, :get, "/api/openapi.json") |> body(200, 2)
    assert rest["info"]["title"] == "Published service capabilities"
    assert rest["paths"]["/capabilities/animals.search/2.0"]
    refute rest["paths"]["/capabilities/animals.search/1.0"]
    refute rest["paths"]["/capabilities/animals.review/1.0"]

    standard = rpc(plug, "/mcp", "tools/list", %{}) |> body(200, 2)

    assert Enum.map(standard["result"]["tools"], & &1["name"]) ==
             ["animals.search.v2.0", "gip.request.status"]

    semantic =
      rpc(plug, "/mcp/kinetic", "tools/call", %{"name" => "action.dictionary", "arguments" => %{}})
      |> body(200, 2)

    assert semantic["result"]["structuredContent"] == %{
             "service" => @service,
             "revision" => 2,
             "commands" => ["FIND ANIMALS"]
           }
  end

  test "a native listener and already open WebSocket use the active carrier configuration", %{
    definition: definition
  } do
    listener = start_supervised!({HTTP, gateway: @gateway})
    assert {:ok, {{127, 0, 0, 1}, port}} = HTTP.address(listener)
    base = "http://127.0.0.1:#{port}"
    url = "ws://127.0.0.1:#{port}/gip/ws"
    assert {:ok, socket} = WebSockex.start(url, SocketProbe, self())
    on_exit(fn -> Process.exit(socket, :kill) end)

    assert :ok = WebSockex.send_frame(socket, {:text, "{}"})
    assert_receive {:websocket_response, %{"error" => "invalid_packet"}}, 1_000
    initial = Req.get!(base <> "/openapi.json", retry: false)
    assert Req.Response.get_header(initial, @revision_header) == ["1"]
    assert initial.body["x-gip-websocket"]["path"] == "/gip/ws"

    {:ok, draft, 1} = Registry.open_draft(@registry, :admin)
    revised = %{definition | interfaces: [%{"protocol" => "rest"}]}
    :ok = Registry.replace_definition(@registry, draft, revised, :admin)
    assert {:ok, %{number: 2}} = Registry.publish(@registry, draft, :admin, expected_revision: 1)

    assert :ok = WebSockex.send_frame(socket, {:text, "{}"})
    assert_receive {:websocket_response, %{"error" => "carrier_disabled"}}, 1_000

    current = Req.get!(base <> "/openapi.json", retry: false)
    assert Req.Response.get_header(current, @revision_header) == ["2"]
    refute Map.has_key?(current.body, "x-gip-websocket")
    refute Map.has_key?(current.body["paths"], "/gip")

    manifest = Req.get!(base <> "/.well-known/gip-manifest", retry: false)
    assert Req.Response.get_header(manifest, @revision_header) == ["2"]
    assert manifest.body["identity"]["id"] == @service

    assert %{status: 404, body: %{"error" => "carrier_disabled"}} =
             Req.post!(base <> "/gip", json: %{}, retry: false)

    assert %{status: 404, body: %{"error" => "carrier_disabled"}} =
             Req.get!(base <> "/gip/ws", retry: false)
  end

  test "a discovery response stays on its initial revision during a concurrent publish" do
    reference = make_ref()

    plug =
      ServicePlug.init(
        registry: @registry,
        gateway: @gateway,
        authorization: Authorization,
        context: {:pause, self(), reference}
      )

    task = Task.async(fn -> request(plug, :get, "/api/openapi.json") end)
    assert_receive {:authenticating, worker, ^reference}, 1_000

    {:ok, draft, 1} = Registry.open_draft(@registry, :admin)
    :ok = Registry.disable_capability(@registry, draft, "animals.search@1.0", :admin)
    assert {:ok, %{number: 2}} = Registry.publish(@registry, draft, :admin, expected_revision: 1)

    send(worker, reference)
    initial = task |> Task.await() |> body(200, 1)
    assert initial["paths"]["/capabilities/animals.search/1.0"]

    current =
      ServicePlug.init(registry: @registry, authorization: Authorization)
      |> request(:get, "/api/openapi.json")
      |> body(200, 2)

    refute current["paths"]["/capabilities/animals.search/1.0"]
  end

  test "a deployment can limit mounted protocols and defer schema publication", %{
    card: card,
    definition: definition
  } do
    options = [registry: @registry, interfaces: [:gip]]
    plug = ServicePlug.init(options)

    assert [%{"protocol" => "rest"}] =
             ServicePlug.interfaces(registry: @registry, interfaces: [:openapi])

    limited =
      CardPlug.init(
        registry: @registry,
        publish_schemas: false,
        service_options: options
      )

    assert [%{"url" => "/gip"}] =
             CardPlug.call(conn(:get, Card.path()), limited)
             |> body(200, 1)
             |> Map.fetch!("interfaces")

    schema =
      plug |> request(:get, "/.well-known/gip-manifest") |> body(200, 1) |> schema_path()

    assert CardPlug.call(conn(:get, schema), limited).status == nil
    assert request(plug, :get, "/api/capabilities").status == 404
    assert request(plug, :get, "/gip/ws").status == 404

    {:ok, draft, 1} = Registry.open_draft(@registry, :admin)
    :ok = Registry.replace_definition(@registry, draft, %{definition | interfaces: []}, :admin)
    assert {:ok, %{number: 2}} = Registry.publish(@registry, draft, :admin, expected_revision: 1)

    assert CardPlug.call(conn(:get, Card.path()), card).status == nil
    assert request(plug, :get, "/openapi.json").status == 404
  end

  test "missing host configuration fails closed for dynamic endpoints" do
    missing = __MODULE__.Unregistered
    card = CardPlug.init(registry: missing)
    assert CardPlug.call(conn(:get, Card.path()), card).status == 503
    assert CardPlug.call(conn(:get, "/other"), card).status == nil
    assert CardPlug.call(conn(:post, Card.path()), card).status == nil

    assert ServicePlug.init(registry: missing)
           |> request(:get, "/api/capabilities")
           |> Map.fetch!(:status) == 503

    assert ServicePlug.init(registry: @registry, gateway: missing)
           |> request(:get, "/.well-known/gip-manifest")
           |> Map.fetch!(:status) == 503

    assert_raise ArgumentError, fn -> ServicePlug.init(registry: @registry, interfaces: :gip) end

    assert_raise ArgumentError, fn ->
      ServicePlug.init(registry: @registry, interfaces: [:unknown])
    end

    assert_raise ArgumentError, fn ->
      ServicePlug.init(registry: @registry, mcp_adapters: [kinetic: {SemanticAdapter, %{}}])
    end

    {:ok, draft, 1} = Registry.open_draft(@registry, :admin)
    definition = Registry.get(@registry) |> Definition.expose(:mcp, mode: :kinetic)
    :ok = Registry.replace_definition(@registry, draft, definition, :admin)
    assert {:ok, %{number: 2}} = Registry.publish(@registry, draft, :admin, expected_revision: 1)

    without_policy = ServicePlug.init(registry: @registry)
    without_kinetic = ServicePlug.init(registry: @registry, authorization: Authorization)
    assert request(without_policy, :get, "/api/capabilities").status == 503
    assert rpc(without_kinetic, "/mcp/kinetic", "tools/list", %{}).status == 404
    assert rpc(without_kinetic, "/mcp", "tools/list", %{}).status == 200

    no_kinetic = CardPlug.init(registry: @registry)
    declared = CardPlug.call(conn(:get, Card.path()), no_kinetic) |> body(200, 2)
    refute Enum.any?(declared["interfaces"], &(&1["profile"] == "kinetic"))

    service_options = [
      registry: @registry,
      service: DSLAdapterConfiguration,
      authorization: Authorization
    ]

    with_dsl = ServicePlug.init(service_options)
    semantic = rpc(with_dsl, "/mcp/kinetic", "tools/list", %{}) |> body(200, 2)
    assert [%{"name" => "action.dictionary"}] = semantic["result"]["tools"]

    assert Card.build(Registry.snapshot(@registry), service_options: service_options)[
             "interfaces"
           ] ==
             ServicePlug.interfaces(with_dsl)
  end

  defp authorize_admin(:admin, _action, _definition), do: {:ok, "test administrator"}

  defp capability(id, version, command, visibility \\ :public) do
    Capability.new(
      id: id,
      version: version,
      input_schema: %{"type" => "object"},
      output_schema: %{"type" => "object"},
      governance: %{"purposes" => ["animal_welfare"], "relation" => "member"},
      language: %{"canonical" => command},
      binding: %{"type" => "local", "handler" => "search"},
      visibility: visibility,
      status: :active
    )
  end

  defp request(config, method, path, input \\ nil) do
    conn =
      conn(method, path, input && JSON.encode!(input))
      |> put_req_header("authorization", "member")
      |> put_req_header("content-type", "application/json")

    ServicePlug.call(%{conn | script_name: @mount}, config)
  end

  defp rpc(config, path, method, params),
    do:
      request(config, :post, path, %{
        "id" => 1,
        "jsonrpc" => "2.0",
        "method" => method,
        "params" => params
      })

  defp body(conn, status, revision) do
    assert conn.status == status
    assert get_resp_header(conn, @revision_header) == [Integer.to_string(revision)]
    JSON.decode!(conn.resp_body)
  end

  defp schema_path(manifest) do
    [capability] = manifest["capabilities"]
    URI.parse(capability["input"]).path
  end
end
