defmodule ExGIP.GRPCExample.TransportTest do
  use ExUnit.Case, async: false

  @moduletag capture_log: true

  alias ExGIP.{Request, Wire}
  alias ExGIP.GRPCExample.{Alpha, Beta, Listener, Transport}

  setup context do
    {alpha_key, alpha_seed} = :crypto.generate_key(:eddsa, :ed25519)
    {beta_key, beta_seed} = :crypto.generate_key(:eddsa, :ed25519)

    start_supervised!(
      {ExGIP.Node,
       {Beta,
        secret: beta_seed,
        peers: %{Alpha.identity() => alpha_key},
        listener:
          {Listener, port: 0, max_body_size: Map.get(context, :max_body_size, 2 * 1024 * 1024)},
        context: %{reveal_outcomes: Map.get(context, :reveal_outcomes, true)}}}
    )

    :ok =
      ExGIP.put_relation(Beta, %{
        "id" => "capacity-partners",
        "generation" => 1,
        "kind" => "resource_partner",
        "state" => "active",
        "parties" => [Alpha.identity(), Beta.identity()]
      })

    {:ok, channel} =
      GRPC.Stub.connect("127.0.0.1:#{Listener.port()}", adapter: GRPC.Client.Adapters.Mint)

    on_exit(fn -> GRPC.Stub.disconnect(channel) end)

    start_supervised!(
      {ExGIP.Node,
       {Alpha,
        secret: alpha_seed,
        peers: %{Beta.identity() => beta_key},
        imports: [Beta],
        routes: [
          reserve: [
            peer: Beta,
            capability: "capacity.reserve",
            relation: {"capacity-partners", 1},
            transport: {Transport, channel: channel}
          ]
        ]}}
    )

    %{channel: channel}
  end

  test "submits, retrieves a signed completion, and retries the same proposal over gRPC" do
    {:ok, first} = ExGIP.submit(Alpha, :reserve, %{"pool_ref" => "public"}, id: "request-1")
    assert {:ok, %{"status" => "received"}} = ExGIP.sync(Alpha, first)

    assert {:ok, %{"status" => "admitted"}} = ExGIP.advance(Beta, Alpha.identity(), first.id)
    assert {:ok, %{"status" => "completed"}} = ExGIP.advance(Beta, Alpha.identity(), first.id)
    assert {:ok, ^first} = ExGIP.retry(Alpha, first)

    assert {:ok, %{"status" => "completed", "output" => %{"reservation_count" => 1}}} =
             ExGIP.sync(Alpha, first)

    assert {:ok, %{"status" => "completed", "output" => %{"reservation_count" => 1}}} =
             ExGIP.advance(Beta, Alpha.identity(), first.id)

    {:ok, second} = ExGIP.submit(Alpha, :reserve, %{"pool_ref" => "public"}, id: "request-2")
    assert {:ok, %{"status" => "admitted"}} = ExGIP.advance(Beta, Alpha.identity(), second.id)
    assert {:ok, %{"status" => "completed"}} = ExGIP.advance(Beta, Alpha.identity(), second.id)

    assert {:ok, %{"status" => "completed", "output" => %{"reservation_count" => 2}}} =
             ExGIP.sync(Alpha, second)
  end

  test "rejects a packet signed with an untrusted key", %{channel: channel} do
    {_key, wrong_seed} = :crypto.generate_key(:eddsa, :ed25519)

    bytes =
      Request.new(
        id: "untrusted",
        from: Alpha.identity(),
        to: Beta.identity(),
        capability: "capacity.reserve@1.0",
        purpose: "capacity_planning",
        relation: %{"id" => "capacity-partners", "generation" => 1},
        input: %{"pool_ref" => "public"},
        expires_at: DateTime.add(DateTime.utc_now(), 60)
      )
      |> Request.encode()
      |> Wire.sign(wrong_seed)
      |> Wire.pack()

    assert {:error, :unauthenticated_or_misaddressed} =
             Transport.exchange(bytes, channel: channel)

    assert ExGIP.pending(Beta) == []
  end

  @tag max_body_size: 512
  test "enforces a gRPC message limit before forwarding to the gateway", %{channel: channel} do
    assert {:error, %GRPC.RPCError{status: 8}} =
             Transport.exchange(:binary.copy(<<0>>, 1024), channel: channel)

    assert ExGIP.pending(Beta) == []
  end

  @tag reveal_outcomes: false
  test "gRPC accepts the original submission and preserves denial of outcome disclosure" do
    assert {:ok, handle} =
             ExGIP.submit(Alpha, :reserve, %{"pool_ref" => "private"}, id: "private")

    assert {:error, :disclosure_denied} = ExGIP.sync(Alpha, handle)
    assert {:ok, nil} = ExGIP.status(Alpha, handle)
  end
end
