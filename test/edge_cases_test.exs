defmodule ExGIP.EdgeCasesTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  alias ExGIP.{Client, Example, MCP, Wire}
  alias ExGIP.HTTP, as: Listener
  alias ExGIP.HTTP.{OpenAPI, Response}
  alias ExGIP.MCP.{Capability, Tool}
  alias ExGIP.Transport.{HTTP, Local, WebSocket}

  @alpha "https://alpha.example"
  @beta "https://beta.example"
  @gamma "https://gamma.example"
  @edge "alpha-beta"
  @init %{
    "protocolVersion" => "2025-11-25",
    "capabilities" => %{},
    "clientInfo" => %{"name" => "test", "version" => "1"}
  }
  @mcp_args %{"request_id" => "op-42", "input" => %{"pool_ref" => "public"}}

  defmodule ResponseSocket do
    @moduledoc false
    @behaviour WebSock

    @impl true
    def init(response), do: {:ok, response}

    @impl true
    def handle_in({_packet, _options}, :wait), do: {:ok, :wait}
    def handle_in({_packet, _options}, response), do: {:push, response, response}

    @impl true
    def handle_info(_, state), do: {:ok, state}
  end

  defmodule BrokenBodyPlug do
    @moduledoc false
    @behaviour Plug.Conn.Adapter

    @impl true
    def read_req_body(_payload, _options), do: {:error, :timeout}

    @impl true
    defdelegate send_resp(payload, status, headers, body), to: Plug.Adapters.Test.Conn

    @impl true
    defdelegate send_file(payload, status, headers, path, offset, length),
      to: Plug.Adapters.Test.Conn

    @impl true
    defdelegate send_chunked(payload, status, headers), to: Plug.Adapters.Test.Conn

    @impl true
    defdelegate chunk(payload, body), to: Plug.Adapters.Test.Conn

    @impl true
    defdelegate inform(payload, status, headers), to: Plug.Adapters.Test.Conn

    @impl true
    defdelegate upgrade(payload, protocol, options), to: Plug.Adapters.Test.Conn

    @impl true
    defdelegate push(payload, path, headers), to: Plug.Adapters.Test.Conn

    @impl true
    defdelegate get_peer_data(payload), to: Plug.Adapters.Test.Conn

    @impl true
    defdelegate get_http_protocol(payload), to: Plug.Adapters.Test.Conn

    @impl true
    defdelegate get_sock_data(payload), to: Plug.Adapters.Test.Conn
  end

  defmodule ReturningTransport do
    @moduledoc false
    @behaviour ExGIP.Transport

    @impl true
    def exchange(_packet, response), do: response
  end

  test "HTTP treats broken success and non-GIP server responses as carrier errors" do
    unrelated = http_server(fn conn -> Plug.Conn.send_resp(conn, 200, "not a GIP reply") end)
    unavailable = http_server(fn conn -> Plug.Conn.send_resp(conn, 500, "down") end)

    assert {:error, :invalid_response} = HTTP.exchange("{}", url: unrelated)
    assert {:error, {:http_status, 500}} = HTTP.exchange("{}", url: unavailable)
  end

  test "HTTP reports a real receive timeout" do
    server =
      http_server(fn conn ->
        Process.sleep(250)
        Plug.Conn.send_resp(conn, 202, ~s({"accepted":true}))
      end)

    assert {:error, :timeout} = HTTP.exchange("{}", url: server, timeout: 25)
  end

  test "HTTP rejects a truncated request body and validates listener limits" do
    initial = Plug.Test.conn("POST", "/gip", "{}")
    {_adapter, payload} = initial.adapter

    conn =
      %{initial | adapter: {BrokenBodyPlug, payload}}
      |> Plug.Conn.put_req_header("content-type", "application/json")

    assert %{status: 400, resp_body: ~s({"error":"invalid_packet"})} =
             Listener.call(conn, Listener.init(gateway: self()))

    assert_raise ArgumentError, "max_packet_bytes must be a positive integer", fn ->
      Listener.init(gateway: self(), max_packet_bytes: 0)
    end
  end

  test "WebSocket rejects inconsistent reply opcodes and times out on a silent peer" do
    binary = ws_server({:binary, ~s({"accepted":true})})
    silent = ws_server(:wait)

    assert {:error, :invalid_response} = WebSocket.exchange("{}", url: binary)
    assert {:error, :timeout} = WebSocket.exchange("{}", url: silent, timeout: 50)
  end

  test "open API discovery works on caller-only nodes and unknown transport errors stay generic" do
    assert %{"openapi" => "3.1.1", "x-gip-capabilities" => []} =
             OpenAPI.document()

    assert {422, ~s({"error":"rejected"})} = Response.error({:private, "detail"})
  end

  test "MCP invocation limit is renewed after the time window" do
    tool = tool(fn _arguments -> {:ok, %{"value" => "ready"}} end)
    state = ready(MCP.new(tools: [tool], max_calls: 1, window_ms: 2))
    {state, _reply} = call_tool(state)
    Process.sleep(6)
    assert {_, %{"result" => %{"structuredContent" => %{"value" => "ready"}}}} = call_tool(state)
  end

  test "MCP handles a tool crash without exposing the exception or arguments" do
    tool = tool(fn _arguments -> raise "private tool exception" end)
    state = ready(MCP.new(tools: [tool]))

    output =
      capture_io(:stderr, fn ->
        assert {_, %{"error" => %{"code" => -32_603, "message" => "Internal tool error."}}} =
                 call_tool(state)
      end)

    assert output =~ "edge.tool failed (error)"
    refute output =~ "private tool exception"
  end

  test "MCP rejects invalid tool registrations and unexpected callback results" do
    assert_raise ArgumentError, fn -> tool(fn -> {:error, "wrong arity"} end) end

    assert tool(fn _ -> :unexpected end) |> Tool.call(%{}) |> public_error() ==
             "The tool returned an invalid result."
  end

  test "MCP terminates a session cleanly when its input or output IO closes" do
    state = MCP.new(tools: [])
    {:ok, closed} = StringIO.open("")
    {:ok, _} = StringIO.close(closed)
    {:ok, readable} = StringIO.open(~s({"jsonrpc":"2.0","id":9,"method":"ping"}\n))

    assert {:error, _} = MCP.run_stdio(state, input: closed, output: self())
    assert {:error, _} = MCP.run_stdio(state, input: readable, output: closed)
    StringIO.close(readable)
  end

  describe "gateway and tool edges" do
    @describetag tmp_dir: System.pid()

    setup %{tmp_dir: directory} do
      keys = Example.keys()

      alpha =
        start_supervised!({ExGIP, Example.options(@alpha, keys, directory)}, id: @alpha)

      beta =
        start_supervised!({ExGIP, Example.options(@beta, keys, directory)}, id: @beta)

      %{
        alpha: alpha,
        beta: beta,
        keys: keys,
        client: Client.new(alpha, {Local, beta}),
        params: [
          name: "capacity.search",
          description: "Search the public pool.",
          input_schema: Example.doc(@edge, "search-input.schema"),
          scope_key: :crypto.hash(:sha256, "MCP edge scope"),
          request: [
            from: @alpha,
            to: @beta,
            capability: "capacity.search@1.0",
            relation: Example.doc(@edge, "relation") |> Map.take(["id", "generation"]),
            purpose: "capacity_planning",
            expires_at: ~U[2030-06-01 12:00:00Z]
          ]
        ]
      }
    end

    test "MCP fails with clear errors when transport delivery is ambiguous", context do
      false_ack = Client.new(context.alpha, {ReturningTransport, {:ok, "{}"}})
      [submit, status] = Capability.tools(false_ack, context.params)

      assert public_error(Tool.call(submit, @mcp_args)) =~ "Delivery was unconfirmed"

      assert Tool.call(status, %{"request_id" => "op-42"}) |> public_error() =~
               "Could not verify more observations"

      [_, checking] = Capability.tools(context.client, context.params)

      assert %{"structuredContent" => %{"status" => "pending_receipt"}} =
               Tool.call(checking, %{"request_id" => "op-42"})
    end

    test "MCP distinguishes an ID conflict from a locally denied send", context do
      [submit, _] = Capability.tools(context.client, context.params)
      result = Tool.call(submit, @mcp_args)
      assert result["structuredContent"]["status"] == "submitted"

      changed = Map.put(@mcp_args, "input", %{"pool_ref" => "restricted"})
      assert public_error(Tool.call(submit, changed)) =~ "already bound"

      request = Keyword.put(context.params[:request], :to, @gamma)

      [wrong_scope, _] =
        Capability.tools(context.client, Keyword.put(context.params, :request, request))

      assert public_error(Tool.call(wrong_scope, @mcp_args)) =~ "local gateway declined"
    end

    test "MCP capability scope and projection hooks are configuration-time errors", context do
      assert_raise ArgumentError,
                   "expected a scoped key, object schema and fixed request configuration",
                   fn ->
                     Capability.tools(
                       context.client,
                       Keyword.put(context.params, :scope_key, "too short")
                     )
                   end

      assert_raise ArgumentError, "expected authorization and output projection callbacks", fn ->
        Capability.tools(context.client, Keyword.put(context.params, :project_output, true))
      end
    end

    test "signed unknown document types cannot change inbox or journal state", context do
      raw = Example.doc(@edge, "request") |> Map.put("type", "relation") |> JSON.encode!()
      packet = Wire.sign(raw, elem(context.keys[@alpha], 1))

      assert {:error, :unknown_type} = ExGIP.dispatch(context.beta, Wire.pack(packet))
      assert {:error, :unknown_type} = ExGIP.ingest(context.beta, packet)
      assert {:error, :invalid_packet} = ExGIP.ingest(context.beta, %{})
      assert ExGIP.pending(context.beta) == []
    end

    test "unknown interactions and origin mismatches are rejected before disclosure", context do
      raw = Example.raw(@edge, "request")
      malformed = Wire.sign(raw, elem(context.keys[@alpha], 1)) |> Map.put(:signature, <<0>>)

      assert {:error, :unknown_request} = ExGIP.event_request(context.alpha, @beta, "unknown", 1)
      assert {:error, :unknown_request} = ExGIP.retry(context.alpha, @beta, "unknown")
      assert {:error, :unknown_request} = ExGIP.advance(context.beta, @alpha, "unknown")
      assert {:error, :invalid_peer} = ExGIP.send_request(context.beta, raw)
      assert {:error, :unauthenticated_or_misaddressed} = ExGIP.ingest(context.beta, malformed)
    end

    test "unknown capabilities are rejected on the sender and declined by the receiver",
         context do
      raw =
        Example.doc(@edge, "request")
        |> Map.put("capability", "unknown.request@1.0")
        |> JSON.encode!()

      assert {:error, :unknown_capability} = Client.submit(context.client, raw)
      packet = Wire.sign(raw, elem(context.keys[@alpha], 1))
      assert {:ok, :accepted} = ExGIP.dispatch(context.beta, Wire.pack(packet))

      assert {:ok, %{"status" => "declined", "reason" => "unknown_capability"}} =
               ExGIP.advance(context.beta, @alpha, JSON.decode!(raw)["id"])
    end

    test "waived approval cannot satisfy a capability that requires approval", context do
      gamma =
        start_supervised!(
          {ExGIP, Example.options(@gamma, context.keys, context.tmp_dir)},
          id: @gamma
        )

      :ok = ExGIP.put_relation(gamma, Example.doc("beta-gamma", "relation"))
      raw = Example.raw("beta-gamma", "request")
      facts = Example.facts("beta-gamma")
      receiver = Client.new(context.beta, {Local, gamma})
      :ok = ExGIP.put_review(gamma, raw, Map.put(facts, "approval", "waived"))
      {:ok, handle} = Client.submit(receiver, raw)

      assert {:ok, %{"status" => "awaiting_approval"}} =
               ExGIP.advance(gamma, @beta, handle.id)

      :ok = ExGIP.put_review(gamma, raw, facts)
      assert {:ok, %{"status" => "admitted"}} = ExGIP.advance(gamma, @beta, handle.id)
      assert {:ok, %{"status" => "completed"}} = ExGIP.advance(gamma, @beta, handle.id)
    end

    test "a valid proposal with no configured relationship fails closed", context do
      {:ok, handle} = Client.submit(context.client, Example.raw(@edge, "request"))

      assert {:ok, %{"status" => "declined", "reason" => "inactive_relation"}} =
               ExGIP.advance(context.beta, @alpha, handle.id)
    end

    test "request reviews validate bytes and type before persisting", context do
      assert {:error, :invalid_json} = ExGIP.put_review(context.beta, "[", %{})

      assert {:error, :invalid_review} =
               ExGIP.put_review(context.beta, Example.raw(@edge, "request"), "invalid")

      assert {:error, :invalid_contract} = ExGIP.put_relation(context.beta, %{})
    end

    test "public API bounds pending pages and synchronization batches", context do
      assert_raise ArgumentError, "pending limit must be in 1..1000", fn ->
        ExGIP.pending(context.beta, limit: 1001)
      end

      {:ok, handle} = Client.submit(context.client, Example.raw(@edge, "request"))

      assert_raise ArgumentError, "expected a positive observation limit", fn ->
        Client.sync(context.client, handle, limit: 0)
      end
    end
  end

  @tag capture_log: true
  test "worker keeps running while a registered gateway is unavailable" do
    worker =
      start_supervised!({ExGIP.Worker, gateway: :unavailable_edge_gateway, interval: 60_000})

    send(worker, :tick)
    assert %{cursor: nil} = :sys.get_state(worker)
    assert Process.alive?(worker)
  end

  defp ws_server(response) do
    url = http_server(&WebSockAdapter.upgrade(&1, ResponseSocket, response, []))
    String.replace_prefix(url, "http:", "ws:")
  end

  defp http_server(handler) do
    spec =
      Supervisor.child_spec(
        {Bandit,
         plug: fn conn, _opts -> handler.(conn) end,
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false},
        id: make_ref()
      )

    {:ok, {{127, 0, 0, 1}, port}} = spec |> start_supervised!() |> Listener.address()
    "http://127.0.0.1:#{port}/"
  end

  defp tool(handler) do
    Tool.new(
      name: "edge.tool",
      description: "Tests error handling.",
      input_schema: %{"type" => "object"},
      handler: handler
    )
  end

  defp public_error(%{"isError" => true, "content" => [%{"text" => message}]}), do: message

  defp ready(state) do
    {state, %{"result" => _}} = MCP.handle(state, notification("initialize", @init, 1))
    {state, nil} = MCP.handle(state, notification("notifications/initialized", %{}))
    state
  end

  defp call_tool(state),
    do: MCP.handle(state, notification("tools/call", %{"name" => "edge.tool"}, 2))

  defp notification(method, params, id \\ nil) do
    message = %{"jsonrpc" => "2.0", "method" => method, "params" => params}
    if id, do: Map.put(message, "id", id), else: message
  end
end
