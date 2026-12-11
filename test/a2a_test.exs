defmodule ExGIP.A2ATest do
  use ExUnit.Case, async: true

  alias ExGIP.{A2A, Client, Example, Transport, Wire}

  @alpha "https://alpha.example"
  @beta "https://beta.example"
  @edge "alpha-beta"
  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    keys = Example.keys()
    alpha = start_supervised!({ExGIP, Example.options(@alpha, keys, dir)}, id: :alpha)
    beta = start_supervised!({ExGIP, Example.options(@beta, keys, dir)}, id: :beta)
    request = Example.raw(@edge, "request")

    :ok = ExGIP.put_relation(beta, Example.doc(@edge, "relation"))
    :ok = ExGIP.put_review(beta, request, Example.facts(@edge))

    authenticate = fn
      :verified_host_credential -> {:ok, @alpha}
      _ -> {:error, :invalid_credentials}
    end

    %{alpha: alpha, beta: beta, request: request, authenticate: authenticate}
  end

  test "a signed proposal and its observations round trip through A2A SendMessage", ctx do
    send_rpc = fn outgoing ->
      incoming = outgoing |> JSON.encode!() |> JSON.decode!()
      assert incoming["method"] == "SendMessage"
      assert incoming["params"]["tenant"] == "beta-service"

      response =
        A2A.dispatch(ctx.beta, incoming, :verified_host_credential,
          authenticate: ctx.authenticate
        )

      assert response["id"] == incoming["id"]
      {:ok, response |> JSON.encode!() |> JSON.decode!()}
    end

    adapter = {Transport.A2A, send: send_rpc, tenant: "beta-service"}
    caller = Client.new(ctx.alpha, adapter)

    assert {:ok, handle} = Client.submit(caller, ctx.request)
    assert {:ok, nil} = Client.status(caller, handle)
    assert {:ok, %{"status" => "received"}} = Client.sync(caller, handle)
    assert {:ok, %{"status" => "admitted"}} = ExGIP.advance(ctx.beta, @alpha, handle.id)
    assert {:ok, %{"status" => "completed"}} = ExGIP.advance(ctx.beta, @alpha, handle.id)

    digest = Wire.digest(ctx.request)

    assert {:ok, %{"status" => "completed", "request_digest" => ^digest}} =
             Client.sync(caller, handle)
  end

  test "correlates A2A receipts to the GIP interaction", ctx do
    assert {:ok, signed} = ExGIP.send_request(ctx.alpha, ctx.request)
    packet = Wire.pack(signed)
    assert {:ok, expected_context} = A2A.context_id(packet)

    request_id = JSON.decode!(ctx.request)["id"]
    assert {:ok, observation} = ExGIP.event_request(ctx.alpha, @beta, request_id, 1)
    assert {:ok, ^expected_context} = observation |> Wire.pack() |> A2A.context_id()

    wrong_context = "gip-" <> String.duplicate("0", 64)

    send_rpc = fn outgoing ->
      reply =
        A2A.dispatch(ctx.beta, outgoing, :verified_host_credential,
          authenticate: ctx.authenticate
        )

      assert reply["result"]["message"]["contextId"] == expected_context
      {:ok, put_in(reply["result"]["message"]["contextId"], wrong_context)}
    end

    assert {:error, :invalid_response} = Transport.A2A.exchange(packet, send: send_rpc)
    assert {:error, :invalid_packet} = Transport.A2A.exchange("bad-packet", send: send_rpc)
  end

  test "preserves the packed bytes and requires transport identity and packet verification",
       ctx do
    assert {:ok, packet} = ExGIP.send_request(ctx.alpha, ctx.request)
    raw = "\n" <> Wire.pack(packet) <> "\n"
    id = "rpc-1"
    request = A2A.request(raw, id)
    part = get_in(request, ["params", "message", "parts"]) |> hd()
    assert Base.decode64!(part["data"]["packet"]) == raw
    assert request["params"]["message"]["extensions"] == [A2A.extension()]

    assert {:error, :unauthenticated_or_misaddressed} =
             ctx.beta
             |> A2A.dispatch(request, :unknown_credential, authenticate: ctx.authenticate)
             |> A2A.decode_response(id)

    assert {:error, :unauthenticated_or_misaddressed} =
             ctx.beta
             |> A2A.dispatch(request, :verified, authenticate: fn _ -> {:ok, @beta} end)
             |> A2A.decode_response(id)

    forged = Wire.pack(%{packet | signature: :crypto.strong_rand_bytes(64)})

    assert {:error, :unauthenticated_or_misaddressed} =
             ctx.beta
             |> A2A.dispatch(A2A.request(forged, id), :verified_host_credential,
               authenticate: ctx.authenticate
             )
             |> A2A.decode_response(id)

    assert {:error, :packet_too_large} =
             ctx.beta
             |> A2A.dispatch(request, :verified_host_credential,
               authenticate: ctx.authenticate,
               max_packet_bytes: 10
             )
             |> A2A.decode_response(id)

    request_id = JSON.decode!(ctx.request)["id"]
    assert {:error, :unknown_request} = ExGIP.status(ctx.beta, :inbound, @alpha, request_id)

    result =
      A2A.dispatch(ctx.beta, request, :verified_host_credential, authenticate: ctx.authenticate)

    assert {:ok, :accepted} = A2A.decode_response(result, id)
    assert {:error, :invalid_response} = A2A.decode_response(result, "other")
    assert result["result"]["message"]["role"] == "ROLE_AGENT"
    context_id = result["result"]["message"]["contextId"]
    assert String.starts_with?(context_id, "gip-")

    for {field, value} <- [{"contextId", "unrelated"}, {"taskId", "host-task"}] do
      unrelated = put_in(request["params"]["message"][field], value)

      reply =
        A2A.dispatch(ctx.beta, unrelated, :verified_host_credential,
          authenticate: ctx.authenticate
        )

      assert {:error, {:a2a_error, -32_602}} = A2A.decode_response(reply, id)
    end

    correlated = put_in(request["params"]["message"]["contextId"], context_id)

    reply =
      A2A.dispatch(ctx.beta, correlated, :verified_host_credential,
        authenticate: ctx.authenticate
      )

    assert {:ok, :accepted} = A2A.decode_response(reply, id)
  end

  test "malformed A2A messages do not reach the gateway", ctx do
    assert {:ok, packet} = ExGIP.send_request(ctx.alpha, ctx.request)
    rpc = A2A.request(Wire.pack(packet), "rpc")
    bad_extension = put_in(rpc["params"]["message"]["extensions"], [])

    assert {:error, {:a2a_error, -32_602}} =
             ctx.beta
             |> A2A.dispatch(bad_extension, :verified_host_credential,
               authenticate: ctx.authenticate
             )
             |> A2A.decode_response("rpc")

    for malformed <- [
          Map.delete(rpc, "params"),
          put_in(rpc["params"]["message"]["role"], "ROLE_AGENT"),
          put_in(rpc["params"]["message"]["parts"], [])
        ] do
      reply =
        A2A.dispatch(ctx.beta, malformed, :verified_host_credential,
          authenticate: ctx.authenticate
        )

      assert {:error, {:a2a_error, -32_602}} = A2A.decode_response(reply, "rpc")
    end

    for data <- [%{}, %{"packet" => "%broken%"}] do
      invalid_packet =
        update_in(rpc["params"]["message"]["parts"], fn [part] ->
          [%{part | "data" => data}]
        end)

      reply =
        A2A.dispatch(ctx.beta, invalid_packet, :verified_host_credential,
          authenticate: ctx.authenticate
        )

      assert {:error, :invalid_packet} = A2A.decode_response(reply, "rpc")
    end

    unknown_method = %{rpc | "method" => "GetTask"}
    assert %{"error" => %{"code" => -32_601}} = A2A.dispatch(ctx.beta, unknown_method, nil, [])
    assert %{"id" => nil, "error" => %{"code" => -32_600}} = A2A.dispatch(ctx.beta, [], nil, [])

    reply = A2A.dispatch(ctx.beta, rpc, :verified_host_credential, authenticate: ctx.authenticate)

    no_context = update_in(reply["result"]["message"], &Map.delete(&1, "contextId"))
    assert {:error, :invalid_response} = A2A.decode_response(no_context, "rpc")

    task_bound = put_in(reply["result"]["message"]["taskId"], "host-task")
    assert {:error, :invalid_response} = A2A.decode_response(task_bound, "rpc")

    no_observation =
      update_in(reply["result"]["message"]["parts"], fn [part] ->
        [%{part | "data" => %{"packet" => Base.encode64("malformed")}}]
      end)

    assert {:error, :invalid_packet} = A2A.decode_response(no_observation, "rpc")

    wrong_role = put_in(reply["result"]["message"]["role"], "ROLE_USER")
    assert {:error, :invalid_response} = A2A.decode_response(wrong_role, "rpc")

    invalid_error = %{"jsonrpc" => "2.0", "id" => "rpc", "error" => "wrong shape"}
    assert {:error, :invalid_response} = A2A.decode_response(invalid_error, "rpc")
  end
end
