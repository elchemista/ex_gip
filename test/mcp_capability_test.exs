defmodule ExGIP.MCPCapabilityTest do
  use ExUnit.Case, async: true

  alias ExGIP.{Client, Example, Request}
  alias ExGIP.HTTP, as: Listener
  alias ExGIP.MCP.{Capability, Tool}
  alias ExGIP.Transport.{HTTP, Local, WebSocket}

  @alpha "https://alpha.example"
  @beta "https://beta.example"
  @edge "alpha-beta"
  @secret :crypto.hash(:sha256, "MCP test scope")
  @arguments %{"request_id" => "op-42", "input" => %{"pool_ref" => "public"}}
  @status_args Map.take(@arguments, ["request_id"])
  @moduletag tmp_dir: System.pid()

  setup %{tmp_dir: dir} do
    keys = Example.keys()

    caller = gateway(@alpha, keys, dir)
    receiver = gateway(@beta, keys, dir)
    relation = Example.doc(@edge, "relation")
    :ok = ExGIP.put_relation(receiver, relation)

    params = [
      name: "capacity.search",
      description: "Search the public pool.",
      input_schema: Example.doc(@edge, "search-input.schema"),
      scope_key: @secret,
      request: [
        from: @alpha,
        to: @beta,
        capability: "capacity.search@1.0",
        relation: Map.take(relation, ["id", "generation"]),
        purpose: "capacity_planning",
        expires_at: ~U[2030-06-01 12:00:00Z]
      ]
    ]

    %{caller: caller, receiver: receiver, params: params}
  end

  test "bind the tool to local scope and honor receiver policy", context do
    %{caller: caller, receiver: receiver, params: params} = context
    client = Client.new(caller, {Local, receiver})
    [submit, status] = Capability.tools(client, params)
    [_, other_status] = Capability.tools(client, Keyword.put(params, :scope_key, <<0::256>>))

    assert Tool.call(submit, Map.put(@arguments, "from", @beta))["isError"]
    assert Tool.call(submit, Map.put(@arguments, "input", %{"permit" => true}))["isError"]
    assert ExGIP.pending(receiver) == []

    assert Tool.call(submit, @arguments)["structuredContent"]["status"] == "submitted"
    assert Tool.call(status, @status_args)["structuredContent"]["status"] == "received"
    assert Tool.call(other_status, @status_args)["isError"]

    [handle] = ExGIP.pending(receiver)
    # This receiver has no local permit. MCP cannot promote its receipt.
    assert {:ok, %{"status" => "declined"}} = ExGIP.advance(receiver, @alpha, handle.id)
    projection = Tool.call(status, @status_args)["structuredContent"]
    assert projection == %{"request_id" => "op-42", "sequence" => 2, "status" => "declined"}

    [denied_submit, denied_status] =
      Capability.tools(client, Keyword.put(params, :authorize, fn _, _ -> false end))

    for {tool, args} <- [{denied_submit, @arguments}, {denied_status, @status_args}] do
      assert %{"isError" => true, "content" => [%{"text" => "Tool access denied."}]} =
               Tool.call(tool, args)
    end
  end

  test "submit over HTTP and verify status over WebSocket under the same tool scope", context do
    %{caller: caller, receiver: receiver, params: params} = context

    listener = start_supervised!({Listener, gateway: receiver})
    {:ok, {{127, 0, 0, 1}, port}} = Listener.address(listener)
    http = Client.new(caller, {HTTP, url: "http://127.0.0.1:#{port}/gip"})
    ws = Client.new(caller, {WebSocket, url: "ws://127.0.0.1:#{port}/gip/ws"})

    [submit, _] = Capability.tools(http, params)
    [_, status] = Capability.tools(ws, params)

    [_, projected_status] =
      Capability.tools(ws, Keyword.put(params, :project_output, &Map.take(&1, ["unit_refs"])))

    assert Tool.call(submit, @arguments)["structuredContent"]["status"] == "submitted"
    assert Tool.call(status, @status_args)["structuredContent"]["status"] == "received"

    [handle] = ExGIP.pending(receiver)
    body = params[:request] |> Keyword.merge(id: handle.id, input: @arguments["input"])
    raw = body |> Request.new() |> Request.encode()
    :ok = ExGIP.put_review(receiver, raw, %{"permit" => true})
    assert {:ok, %{"status" => "admitted"}} = ExGIP.advance(receiver, @alpha, handle.id)
    assert Tool.call(status, @status_args)["structuredContent"]["status"] == "admitted"

    assert {:ok, %{"status" => "completed"}} = ExGIP.advance(receiver, @alpha, handle.id)
    hidden = Tool.call(status, @status_args)["structuredContent"]

    assert hidden == %{
             "request_id" => "op-42",
             "sequence" => 3,
             "status" => "completed"
           }

    shown = Tool.call(projected_status, @status_args)["structuredContent"]
    assert shown == Map.put(hidden, "output", %{"unit_refs" => []})
  end

  defp gateway(domain, keys, directory) do
    options = Example.options(domain, keys, directory)
    start_supervised!(Supervisor.child_spec({ExGIP, options}, id: domain))
  end
end
