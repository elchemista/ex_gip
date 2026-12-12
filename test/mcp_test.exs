defmodule ExGIP.MCPTest do
  use ExUnit.Case, async: true

  alias ExGIP.MCP
  alias ExGIP.MCP.Tool

  @object %{"type" => "object", "additionalProperties" => false}

  test "stdio advertises the installed ExGIP release by default" do
    assert ExGIP.version() == to_string(Application.spec(:ex_gip, :vsn))
    assert MCP.new(tools: []).server_info["version"] == ExGIP.version()
  end

  test "advertise tools only after negotiation and preserve Unicode" do
    echo =
      Tool.new(
        name: "echo",
        description: "Écho d’un message",
        input_schema: %{
          "type" => "object",
          "properties" => %{"text" => %{"type" => "string"}},
          "required" => ["text"],
          "additionalProperties" => false
        },
        handler: &{:ok, &1}
      )

    state = MCP.new(tools: [echo], name: "example", version: "2.0")

    assert {^state, %{"id" => "first", "error" => %{"code" => -32_002}}} =
             MCP.handle(state, request("first", "tools/list"))

    assert {^state, %{"result" => %{}}} = MCP.handle(state, request("ping", "ping"))

    {state, response} = MCP.handle(state, initialize("2000-01-01"))

    assert response == %{
             "jsonrpc" => "2.0",
             "id" => 1,
             "result" => %{
               "capabilities" => %{"tools" => %{}},
               "protocolVersion" => "2025-11-25",
               "serverInfo" => %{"name" => "example", "version" => "2.0"}
             }
           }

    assert {^state, %{"error" => %{"code" => -32_002}}} =
             MCP.handle(state, request(2, "tools/list"))

    {state, nil} = MCP.handle(state, notice("notifications/initialized"))

    assert {^state, %{"result" => %{"tools" => [description]}}} =
             MCP.handle(state, request(3, "tools/list"))

    assert description["description"] == "Écho d’un message"

    input = %{"text" => "ciao λ 🌱"}
    {_state, %{"result" => result}} = MCP.handle(state, call(4, "echo", input))
    assert result["structuredContent"] == input
    assert [%{"type" => "text", "text" => text}] = result["content"]
    assert JSON.decode!(text) == input
  end

  test "syntax, duplicated JSON keys, invalid IDs and bad params return protocol errors" do
    session = MCP.new(tools: [])

    for {line, code} <- [
          {"{oops", -32_700},
          {"null", -32_600},
          {"[]", -32_600},
          {~s({"jsonrpc":"1.0","id":1,"method":"ping"}), -32_600},
          {~s({"jsonrpc":"2.0","id":null,"method":"ping"}), -32_600},
          {~s({"jsonrpc":"2.0","id":false,"method":"ping"}), -32_600},
          {~s({"jsonrpc":"2.0","id":1.5,"method":"ping"}), -32_600},
          {~s({"jsonrpc":"2.0","id":9,"method":"ping","params":{"x":1,"x":2}}), -32_600},
          {String.duplicate("x", 1_048_577), -32_600}
        ] do
      assert {^session, %{"id" => nil, "error" => %{"code" => ^code}}} =
               MCP.handle_line(session, line)
    end

    assert {^session, %{"id" => 1, "error" => %{"code" => -32_602}}} =
             MCP.handle(session, request(1, "initialize"))
  end

  test "separate method errors, unknown tools and failed validation from tool execution" do
    saved = self()

    tool =
      Tool.new(
        name: "restricted",
        description: "Accept empty arguments",
        input_schema: @object,
        handler: fn _ ->
          send(saved, :called)
          {:error, "Temporarily unavailable."}
        end
      )

    state = ready(MCP.new(tools: [tool]))
    assert {^state, nil} = MCP.handle(state, notice("tools/call"))

    for {message, code} <- [
          {initialize("2025-11-25"), -32_600},
          {request(2, "unknown"), -32_601},
          {request(3, "tools/list", %{"cursor" => "invalid"}), -32_602},
          {request(4, "tools/call", []), -32_602},
          {request(5, "tools/call", %{}), -32_602},
          {call(6, "unknown", %{}), -32_602},
          {call(7, "restricted", []), -32_602}
        ] do
      assert {^state, %{"error" => %{"code" => ^code}}} = MCP.handle(state, message)
      refute_received :called
    end

    {state, %{"result" => %{"isError" => true}}} =
      MCP.handle(state, call(8, "restricted", %{"forbidden" => "field"}))

    refute_received :called

    {_state, %{"result" => %{"isError" => true, "content" => [%{"text" => message}]}}} =
      MCP.handle(state, call(9, "restricted", %{}))

    assert message == "Temporarily unavailable."
    assert_received :called
  end

  test "apply an invocation budget per session and reject duplicate registrations" do
    tool =
      Tool.new(
        name: "budget",
        description: "A replay-safe call",
        input_schema: @object,
        handler: fn _ -> {:ok, %{"accepted" => true}} end
      )

    assert_raise ArgumentError, fn -> MCP.new(tools: [tool, tool]) end
    assert_raise ArgumentError, fn -> MCP.new(tools: [tool], max_calls: 0) end

    state = ready(MCP.new(tools: [tool], max_calls: 1))

    {state, %{"result" => %{"structuredContent" => %{"accepted" => true}}}} =
      MCP.handle(state, call(3, "budget", %{}))

    assert {^state, %{"result" => %{"isError" => true}}} =
             MCP.handle(state, call(4, "budget", %{}))
  end

  test "publishes a result schema and validates the JSON object a caller will receive" do
    output_schema = %{
      "type" => "object",
      "properties" => %{"accepted" => %{"type" => "boolean"}},
      "required" => ["accepted"]
    }

    options = [name: "result", description: "Check the result", input_schema: @object]

    tool =
      Tool.new(
        options ++ [output_schema: output_schema, handler: fn _ -> {:ok, %{accepted: true}} end]
      )

    assert Tool.describe(tool)["outputSchema"] == output_schema

    assert %{"structuredContent" => %{"accepted" => true}} = Tool.call(tool, %{})

    duplicate =
      Tool.new(options ++ [handler: fn _ -> {:ok, %{"accepted" => true, accepted: false}} end])

    assert %{"isError" => true} = result = Tool.call(duplicate, %{})
    refute Map.has_key?(result, "structuredContent")

    assert_raise ArgumentError, ~r/object schema for MCP tool output/, fn ->
      Tool.new(options ++ [output_schema: %{"type" => "array"}, handler: &{:ok, &1}])
    end
  end

  test "stdio device loop emits one JSON line per request and handles CRLF" do
    lines = [
      initialize("2025-11-25"),
      notice("notifications/initialized"),
      request(2, "tools/list")
    ]

    {:ok, input} = StringIO.open(Enum.map_join(lines, &"#{JSON.encode!(&1)}\r\n"))
    {:ok, output} = StringIO.open("")
    assert :ok = MCP.run_stdio(MCP.new(tools: []), input: input, output: output)
    {"", body} = StringIO.contents(output)
    assert [%{"id" => 1}, %{"id" => 2, "result" => %{"tools" => []}}] = decode_lines(body)
  end

  @tag tmp_dir: System.pid()
  test "real subprocess runs initialize through verified GIP completion over stdio", %{
    tmp_dir: dir
  } do
    lines = [
      initialize("2025-11-25"),
      notice("notifications/initialized"),
      request(2, "tools/list"),
      call(3, "capacity.search.status", %{"request_id" => "roundtrip"}),
      call(4, "capacity.search.submit", arguments("public")),
      call(5, "capacity.search.status", %{"request_id" => "roundtrip"}),
      call(6, "capacity.search.submit", arguments("public")),
      call(7, "capacity.search.submit", arguments("other")),
      call(8, "capacity.search.status", %{"request_id" => "roundtrip"})
    ]

    input = Path.join(dir, "client.ndjson")
    File.write!(input, Enum.map_join(lines, &"#{JSON.encode!(&1)}\n"))
    mix = System.find_executable("mix")
    script = Path.expand("../examples/mcp.exs", __DIR__)

    {stdout, 0} =
      System.cmd(
        "sh",
        ["-c", ~s(exec "$1" run --no-compile "$2" < "$3"), "mcp", mix, script, input],
        cd: Path.expand("..", __DIR__),
        env: [{"MIX_ENV", "test"}, {"ERL_FLAGS", "+S 2:2 +SDcpu 1 +SDio 1"}]
      )

    replies = decode_lines(stdout)
    assert Enum.map(replies, & &1["id"]) == Enum.to_list(1..8)
    [_, list, absent, sent, done, duplicate, conflict, recovered] = replies

    assert Enum.map(list["result"]["tools"], & &1["name"]) ==
             ["capacity.search.status", "capacity.search.submit"]

    assert absent["result"]["isError"]
    assert sent["result"]["structuredContent"]["status"] == "submitted"
    assert duplicate["result"] == sent["result"]
    assert conflict["result"]["isError"] == true

    assert done["result"]["structuredContent"] == %{
             "request_id" => "roundtrip",
             "sequence" => 3,
             "status" => "completed",
             "output" => %{"unit_refs" => []}
           }

    assert done["result"] == recovered["result"]
  end

  defp decode_lines(body),
    do: body |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)

  defp arguments(pool), do: %{"request_id" => "roundtrip", "input" => %{"pool_ref" => pool}}

  defp ready(state) do
    {state, _} = MCP.handle(state, initialize("2025-11-25"))
    {state, nil} = MCP.handle(state, notice("notifications/initialized"))
    state
  end

  defp initialize(version) do
    request(1, "initialize", %{
      "protocolVersion" => version,
      "clientInfo" => %{"name" => "test", "version" => "1.0"},
      "capabilities" => %{}
    })
  end

  defp notice(method), do: %{"jsonrpc" => "2.0", "method" => method}

  defp request(id, method, params \\ %{}),
    do: notice(method) |> Map.put("id", id) |> Map.put("params", params)

  defp call(id, tool, arguments),
    do: request(id, "tools/call", %{"name" => tool, "arguments" => arguments})
end
