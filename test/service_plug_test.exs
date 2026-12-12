defmodule ExGIP.ServicePlugTest do
  use ExUnit.Case, async: true

  import Plug.Conn
  import Plug.Test

  alias ExGIP.MCP.Standard
  alias ExGIP.{Node, ServicePlug}
  alias ExGIP.Service.OpenAPI

  @client "https://transport-caller.example"
  @owner "https://transport-service.example"
  @mount ["services"]

  defmodule Adapter do
    @behaviour ExGIP.MCP.Adapter

    @impl true
    def tools(%{adapter_options: [tool: name]}) do
      [
        %{
          "name" => name,
          "description" => "Uses the same proposal runtime as REST.",
          "inputSchema" => %{
            "type" => "object",
            "properties" => %{
              "description" => %{"type" => "string"},
              "request_id" => %{"type" => "string"}
            },
            "required" => ["description", "request_id"]
          },
          "outputSchema" => OpenAPI.outcome_schema()
        }
      ]
    end

    @impl true
    def call(_name, %{"description" => "diagnostic"}, _context),
      do: {:error, "A public tool diagnostic."}

    def call(_name, %{"description" => "invalid-output"}, _context),
      do: {:ok, %{"private_result" => "unexpected data"}}

    def call(_name, %{"request_id" => request_id, "description" => description}, context) do
      context.submit.("animals.report", "1.0", %{"description" => description}, request_id)
    end
  end

  defmodule CallerOnly do
    use ExGIP.Service
    identity("https://transport-caller.example")
  end

  defmodule ClosedBody do
    def read_req_body(_payload, _opts), do: {:error, :closed}
    defdelegate send_resp(payload, status, headers, body), to: Plug.Adapters.Test.Conn
  end

  defmodule Animals do
    use ExGIP.Service

    identity("https://transport-service.example", name: "Transport Animalia")
    expose(:gip)
    expose(:websocket)
    expose(:openapi)
    expose(:mcp)

    expose(:mcp,
      mode: :kinetic,
      adapter: ExGIP.ServicePlugTest.Adapter,
      adapter_options: [tool: "action.command"]
    )

    governance do
      purpose(:animal_welfare)
      relation(:community_member)
    end

    @report_input %{
      "type" => "object",
      "properties" => %{"description" => %{"$ref" => "#/$defs/Description"}},
      "required" => ["description"],
      "additionalProperties" => false,
      "$defs" => %{"Description" => %{"type" => "string", "minLength" => 1}}
    }

    @report_output %{
      "type" => "object",
      "properties" => %{"accepted" => %{"type" => "boolean"}},
      "required" => ["accepted"],
      "additionalProperties" => false
    }

    capability "animals.report" do
      description("Report an animal in need")
      input(@report_input)
      output(@report_output)
      handler(:report)
    end

    capability "animals:review" do
      visibility(:private)
      input(@report_input)
      output(@report_output)

      governance do
        approval(:required)
      end

      handler(:report)
    end

    def disclose?(_document, _context), do: true
    def review(_proposal, _context), do: %{"permit" => true}

    defp report(request, resources, receiver) do
      send(receiver, {:executed, request["input"]})
      {:ok, %{"accepted" => true}, resources}
    end
  end

  defmodule Authorization do
    @behaviour ExGIP.Service.Authorization

    @impl true
    def authenticate(conn, _context) do
      case Plug.Conn.get_req_header(conn, "authorization") do
        [token] when token in ["alice", "bob", "admin"] -> {:ok, token}
        _ -> {:error, :unknown_token}
      end
    end

    @impl true
    def principal(subject, _context), do: {:ok, subject}

    @impl true
    def authorize("admin", _operation, _capability, _context), do: :ok
    def authorize(_subject, _operation, %{visibility: :public}, _context), do: :ok
    def authorize(_subject, _operation, _capability, _context), do: {:error, :forbidden}

    @impl true
    def proposal(_subject, _capability, caller) do
      {:ok,
       %{
         from: caller,
         purpose: "animal_welfare",
         relation: %{"id" => "community", "generation" => 1}
       }}
    end
  end

  setup do
    {_public, secret} = :crypto.generate_key(:eddsa, :ed25519)
    start_supervised!({Node, {Animals, [secret: secret, context: self()]}})

    :ok =
      ExGIP.put_relation(Animals, %{
        "id" => "community",
        "kind" => "community_member",
        "state" => "active",
        "generation" => 1,
        "parties" => [@client, @owner]
      })

    config = ServicePlug.init(service: Animals, authorization: Authorization, context: @client)
    %{config: config}
  end

  test "publishes the enabled transports, and filters dormant capability contracts", %{
    config: config
  } do
    assert ServicePlug.interfaces(config, "/services") ==
             ServicePlug.interfaces([service: Animals], "/services")

    assert Enum.map(ServicePlug.interfaces(config, "/services"), & &1["url"]) ==
             ~w(/services/gip /services/gip/ws /services/api /services/mcp /services/mcp/kinetic)

    manifest = request(config, :get, "/.well-known/gip-manifest") |> body(200)
    assert Enum.map(manifest["capabilities"], & &1["id"]) == ["animals.report"]

    native = request(config, :get, "/openapi.json") |> body(200)
    assert native["servers"] == [%{"url" => "/services"}]
    assert native["x-gip-websocket"]["path"] == "/gip/ws"
    assert [%{"id" => "animals.report@1.0"}] = native["x-gip-capabilities"]

    alice = request(config, :get, "/api/openapi.json", nil, "alice") |> body(200)
    admin = request(config, :get, "/api/openapi.json", nil, "admin") |> body(200)
    assert alice["servers"] == [%{"url" => "/services/api"}]
    assert Map.has_key?(alice["paths"], "/capabilities/animals.report/1.0")
    refute Map.has_key?(alice["paths"], "/capabilities/animals%3Areview/1.0")
    assert Map.has_key?(admin["paths"], "/capabilities/animals%3Areview/1.0")

    visible = request(config, :get, "/api/capabilities", nil, "alice") |> body(200)
    assert [%{"id" => "animals.report"}] = visible["capabilities"]

    assert %{"error" => "unsupported_media_type"} =
             request(config, :post, "/gip", "{}") |> body(415)

    assert %{"error" => "invalid_packet"} =
             request(config, :post, "/gip", "{}", nil, json_headers()) |> body(400)
  end

  test "REST and both MCP profiles share request ownership, validation and lifecycle", %{
    config: config
  } do
    input = %{"description" => "Injured dog"}
    envelope = %{"request_id" => "shared:1", "input" => input}
    route = "/api/capabilities/animals.report/1.0"
    standard = Standard.tool_name("animals.report", "1.0")

    assert %{"status" => "completed", "output" => %{"accepted" => true}} =
             outcome =
             request(config, :post, route, envelope, "alice") |> body(200)

    assert_receive {:executed, ^input}
    assert mcp_result(config, "/mcp", standard, envelope) == outcome

    assert mcp_result(config, "/mcp/kinetic", "action.command", %{
             "request_id" => "shared:1",
             "description" => "Injured dog"
           }) == outcome

    assert mcp_result(config, "/mcp", "gip.request.status", %{"request_id" => "shared:1"}) ==
             outcome

    refute_receive {:executed, _}
    assert request(config, :get, "/api/requests/shared%3A1", nil, "alice") |> body(200) == outcome

    assert %{"error" => "unknown_request"} =
             request(config, :get, "/api/requests/shared%3A1", nil, "bob") |> body(404)

    changed = put_in(envelope["input"]["description"], "Different input")

    assert %{"error" => "id_conflict"} =
             request(config, :post, route, changed, "alice") |> body(409)

    malformed = Map.put(envelope, "subject", "admin")

    assert %{"error" => "invalid_request"} =
             request(config, :post, route, malformed, "alice") |> body(400)

    invalid_input = %{"request_id" => "fresh-invalid", "input" => %{}}

    assert %{"error" => "invalid_contract"} =
             request(config, :post, route, invalid_input, "alice") |> body(422)

    private = "/api/capabilities/animals%3Areview/1.0"

    assert %{"error" => "forbidden"} =
             request(config, :post, private, envelope, "alice") |> body(403)

    pending = request(config, :post, private, envelope, "admin")
    assert get_resp_header(pending, "location") == ["/services/api/requests/shared%3A1"]
    assert %{"status" => "awaiting_approval"} = body(pending, 202)
    refute_receive {:executed, _}
  end

  test "MCP authenticates every exchange and enforces the stateless transport", %{config: config} do
    version = "2025-11-25"

    params = %{
      "protocolVersion" => version,
      "clientInfo" => %{"name" => "tester", "version" => "0.1.0"},
      "capabilities" => %{}
    }

    release = ExGIP.version()

    assert %{
             "result" => %{
               "protocolVersion" => ^version,
               "capabilities" => %{"tools" => %{}},
               "serverInfo" => %{"version" => ^release}
             }
           } =
             rpc(config, "/mcp", "initialize", params, "alice")

    initialized = %{"jsonrpc" => "2.0", "method" => "notifications/initialized"}
    assert %{status: 202, resp_body: ""} = request(config, :post, "/mcp", initialized, "alice")
    assert %{status: 405} = request(config, :get, "/mcp", nil, "alice")
    assert %{status: 401} = request(config, :post, "/mcp", initialized)

    assert %{"error" => "invalid_origin"} =
             request(config, :post, "/mcp", initialized, "alice", [
               {"origin", "https://untrusted.example"}
             ])
             |> body(403)

    assert %{"error" => "unsupported_version"} =
             request(config, :post, "/mcp", initialized, "alice", [
               {"mcp-protocol-version", "bogus"}
             ])
             |> body(400)

    assert %{"error" => %{"code" => -32_700}} =
             request(config, :post, "/mcp", "{", "alice", json_headers()) |> body(400)

    assert %{"error" => %{"code" => -32_600}} =
             request(config, :post, "/mcp", "[]", "alice", json_headers()) |> body(400)

    assert %{"result" => %{"tools" => tools}} = rpc(config, "/mcp", "tools/list", %{}, "alice")
    assert Enum.map(tools, & &1["name"]) == ["animals.report.v1.0", "gip.request.status"]

    assert hd(tools)["outputSchema"]["properties"]["output"]["properties"]["accepted"]["type"] ==
             "boolean"

    assert %{"result" => %{"tools" => [private | _]}} =
             rpc(config, "/mcp", "tools/list", %{}, "admin")

    assert Enum.any?(
             rpc(config, "/mcp", "tools/list", %{}, "admin")["result"]["tools"],
             &(&1["name"] == Standard.tool_name("animals:review", "1.0"))
           )

    assert private["name"] == "animals.report.v1.0"

    assert %{"result" => %{"tools" => [%{"name" => "action.command"}]}} =
             rpc(config, "/mcp/kinetic", "tools/list", %{}, "alice")

    assert %{"result" => %{"isError" => true}} =
             rpc(config, "/mcp", "tools/call", %{"name" => "animals.report.v1.0"}, "alice")
  end

  test "MCP declines structured results outside the advertised contract", %{config: config} do
    assert %{
             "result" =>
               %{
                 "isError" => true,
                 "content" => [%{"text" => "The tool result did not match its output schema."}]
               } = result
           } =
             rpc(
               config,
               "/mcp/kinetic",
               "tools/call",
               %{
                 "name" => "action.command",
                 "arguments" => %{"request_id" => "invalid", "description" => "invalid-output"}
               },
               "alice"
             )

    refute Map.has_key?(result, "structuredContent")

    validator = JSV.build!(OpenAPI.outcome_schema())
    completed = %{"status" => "completed", "request_id" => "report-42", "sequence" => 3}
    assert {:error, _} = JSV.validate(completed, validator)
    assert {:ok, _} = JSV.validate(Map.put(completed, "output", %{}), validator)
    pending = %{completed | "status" => "admitted"}
    assert {:ok, _} = JSV.validate(pending, validator)
    assert {:error, _} = JSV.validate(Map.put(pending, "output", %{}), validator)
  end

  test "known REST routes advertise the allowed method", %{config: config} do
    for {path, allowed} <- [
          {"/api/openapi.json", "GET"},
          {"/api/capabilities", "GET"},
          {"/api/requests/report-42", "GET"},
          {"/api/capabilities/animals.report/1.0", "POST"}
        ] do
      response = request(config, :delete, path, nil, "alice")
      assert response.status == 405
      assert get_resp_header(response, "allow") == [allowed]
    end
  end

  test "interface selection and HTTP limits apply without modifying the native gateway", %{
    config: config
  } do
    assert_raise ArgumentError, ~r/Authorization/, fn ->
      ServicePlug.init(service: Animals)
    end

    assert_raise ArgumentError, ~r/distinct routes/, fn ->
      ServicePlug.init(service: Animals, interfaces: [:gip, :gip])
    end

    only_native = ServicePlug.init(service: Animals, interfaces: [:gip])
    assert %{status: 404} = request(only_native, :get, "/api/capabilities", nil, "alice")
    assert %{status: 404} = request(only_native, :get, "/gip/ws")

    config = %{config | max_request_bytes: 20}

    assert %{status: 413} =
             request(
               config,
               :post,
               "/api/capabilities/animals.report/1.0",
               %{
                 "request_id" => "oversize",
                 "input" => %{"description" => "over HTTP limit"}
               },
               "alice"
             )
  end

  test "rejects malformed, unauthorized and unsupported MCP calls", %{config: config} do
    for {method, params, code} <- [
          {"initialize", %{}, -32_602},
          {"ping", "not-a-map", -32_602},
          {"tools/list", %{"cursor" => "unknown"}, -32_602},
          {"tools/call", %{"name" => "unknown"}, -32_602},
          {"tools/call", %{"name" => "gip.request.status", "arguments" => false}, -32_602},
          {"tools/call", %{}, -32_602},
          {"resources/list", %{}, -32_601}
        ] do
      assert %{"error" => %{"code" => ^code}} = rpc(config, "/mcp", method, params, "alice")
    end

    assert %{"result" => %{}} = rpc(config, "/mcp", "ping", %{}, "alice")

    for payload <- [
          %{"jsonrpc" => "2.0", "id" => nil, "method" => "ping"},
          %{"jsonrpc" => "2.0", "method" => "ping", "params" => true},
          %{"jsonrpc" => "invalid", "id" => 1, "method" => "ping"}
        ] do
      assert %{"error" => %{"code" => -32_600}} =
               request(config, :post, "/mcp", payload, "alice") |> body(400)
    end

    assert %{"result" => %{"isError" => true, "content" => [%{"text" => "Request unavailable."}]}} =
             rpc(
               config,
               "/mcp",
               "tools/call",
               %{
                 "name" => "gip.request.status",
                 "arguments" => %{"request_id" => "unknown"}
               },
               "alice"
             )

    assert %{
             "result" => %{
               "isError" => true,
               "content" => [%{"text" => "A public tool diagnostic."}]
             }
           } =
             rpc(
               config,
               "/mcp/kinetic",
               "tools/call",
               %{
                 "name" => "action.command",
                 "arguments" => %{"request_id" => "diagnostics", "description" => "diagnostic"}
               },
               "alice"
             )

    misconfigured = put_in(config.mcp[["mcp", "kinetic"]][:adapter_options], [])

    assert %{"error" => %{"code" => -32_603}} =
             rpc(misconfigured, "/mcp/kinetic", "tools/list", %{}, "alice")

    assert {:error, :unknown_capability} =
             Standard.call("wrong", %{"request_id" => "request", "input" => %{}}, %{
               capabilities: []
             })

    assert {:error, :invalid_request} = Standard.call("wrong", %{}, %{})
  end

  test "handles gateway-only mounting, overridden interfaces and invalid configuration", %{
    config: config
  } do
    assert [] == ServicePlug.interfaces(service: CallerOnly)
    caller = ServicePlug.init(service: CallerOnly)
    assert %{status: 404} = request(caller, :get, "/.well-known/gip-manifest")
    assert %{status: 405} = request(config, :post, "/.well-known/gip-manifest")
    assert %{status: 405} = request(config, :post, "/openapi.json")
    assert %{status: 404} = request(config, :get, "/api/missing", nil, "alice")

    selections = [
      {:mcp, Adapter},
      {:openapi, []}
    ]

    assert [%{"url" => "/mcp"}, %{"url" => "/api"}] =
             ServicePlug.interfaces(service: Animals, interfaces: selections)

    assert [%{"url" => "/mcp", "profile" => "standard"}] =
             ServicePlug.interfaces(service: CallerOnly, interfaces: [:mcp])

    assert [%{"url" => "/api"}] =
             ServicePlug.interfaces(service: Animals, interfaces: [:openapi])

    for {options, message} <- [
          {[interfaces: [:unsupported]], ~r/invalid ServicePlug interface/},
          {[interfaces: [mcp: [mode: :unsupported]]], ~r/MCP mode/},
          {[interfaces: [mcp: [mode: :standard, adapter: CallerOnly]]], ~r/MCP adapter/},
          {[interfaces: [mcp: [path: "/api"]]], ~r/MCP :path/},
          {[max_request_bytes: 0], ~r/max_request_bytes/},
          {[allowed_origins: nil], ~r/allowed_origins/},
          {[allowed_origins: [:invalid]], ~r/allowed_origins/}
        ] do
      assert_raise ArgumentError, message, fn ->
        ServicePlug.init([service: Animals, authorization: Authorization] ++ options)
      end
    end
  end

  test "uses the host body parser when installed and checks authentication headers", %{
    config: config
  } do
    body = %{"request_id" => "parsed-request", "input" => %{"description" => "parsed"}}
    route = "/api/capabilities/animals.report/1.0"

    parsed =
      conn(:post, route)
      |> put_req_header("authorization", "alice")
      |> put_req_header("content-type", "application/json")
      |> Map.put(:body_params, body)

    assert %{status: 200} = ServicePlug.call(parsed, config)
    assert %{status: 413} = ServicePlug.call(parsed, %{config | max_request_bytes: 10})

    assert %{status: 415} = request(config, :post, "/mcp", "{}", "alice")

    assert %{status: 415} =
             request(config, :post, "/mcp", "{}", "alice", [{"content-type", "text/plain"}])

    assert %{"error" => "invalid_request"} =
             request(
               config,
               :post,
               route,
               ~s({"request_id":"a","request_id":"b","input":{}}),
               "alice",
               json_headers()
             )
             |> body(400)

    {_, payload} = parsed.adapter

    closed = %{
      parsed
      | body_params: %Plug.Conn.Unfetched{aspect: :body_params},
        adapter: {ClosedBody, payload}
    }

    assert %{status: 400} = ServicePlug.call(closed, config)

    response = request(%{config | authentication_challenge: "Bearer"}, :get, "/api/capabilities")
    assert response.status == 401
    assert get_resp_header(response, "www-authenticate") == ["Bearer"]

    read_request = conn(:get, "/api/capabilities") |> put_req_header("authorization", "alice")
    origins = [{"origin", "https://first.example"}, {"origin", "https://second.example"}]

    assert %{status: 403} =
             ServicePlug.call(
               %{read_request | req_headers: origins ++ read_request.req_headers},
               config
             )

    initialized = %{"jsonrpc" => "2.0", "method" => "notifications/initialized"}
    rpc_conn = conn(:post, "/mcp", JSON.encode!(initialized))

    duplicated_version = [
      {"authorization", "alice"},
      {"content-type", "application/json"},
      {"mcp-protocol-version", "2025-11-25"},
      {"mcp-protocol-version", "2025-11-25"}
    ]

    assert %{status: 400} =
             ServicePlug.call(%{rpc_conn | req_headers: duplicated_version}, config)
  end

  defp mcp_result(config, path, tool, args) do
    rpc(config, path, "tools/call", %{"name" => tool, "arguments" => args}, "alice")
    |> get_in(["result", "structuredContent"])
  end

  defp rpc(config, path, method, params, subject) do
    request(
      config,
      :post,
      path,
      %{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params},
      subject
    )
    |> body(200)
  end

  defp request(config, method, path, data \\ nil, subject \\ nil, headers \\ []) do
    {data, headers} =
      if is_map(data), do: {JSON.encode!(data), headers ++ json_headers()}, else: {data, headers}

    headers = if subject, do: [{"authorization", subject} | headers], else: headers

    conn = conn(method, path, data)

    conn =
      Enum.reduce(headers, conn, fn {name, value}, req -> put_req_header(req, name, value) end)

    ServicePlug.call(%{conn | script_name: @mount}, config)
  end

  defp json_headers, do: [{"content-type", "application/json"}]

  defp body(conn, status) do
    assert conn.status == status
    JSON.decode!(conn.resp_body)
  end
end
