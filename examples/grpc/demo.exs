alias ExGIP.GRPCExample.{Alpha, Beta, Listener, Transport}

{alpha_key, alpha_seed} = :crypto.generate_key(:eddsa, :ed25519)
{beta_key, beta_seed} = :crypto.generate_key(:eddsa, :ed25519)

{:ok, beta} =
  ExGIP.Node.start_link(
    {Beta,
     secret: beta_seed, peers: %{Alpha.identity() => alpha_key}, listener: {Listener, port: 0}}
  )

{:ok, channel} =
  GRPC.Stub.connect("127.0.0.1:#{Listener.port()}", adapter: GRPC.Client.Adapters.Mint)

try do
  :ok =
    ExGIP.put_relation(Beta, %{
      "id" => "capacity-partners",
      "generation" => 1,
      "kind" => "resource_partner",
      "state" => "active",
      "parties" => [Alpha.identity(), Beta.identity()]
    })

  {:ok, alpha} =
    ExGIP.Node.start_link(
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
       ]}
    )

  try do
    {:ok, handle} = ExGIP.submit(Alpha, :reserve, %{"pool_ref" => "public"}, id: "demo-1")
    {:ok, %{"status" => "received"}} = ExGIP.sync(Alpha, handle)
    {:ok, _admission} = ExGIP.advance(Beta, Alpha.identity(), handle.id)
    {:ok, _completion} = ExGIP.advance(Beta, Alpha.identity(), handle.id)
    {:ok, ^handle} = ExGIP.retry(Alpha, handle)
    {:ok, %{"status" => "completed"} = outcome} = ExGIP.sync(Alpha, handle)

    IO.puts(JSON.encode!(outcome))
  after
    Supervisor.stop(alpha)
  end
after
  GRPC.Stub.disconnect(channel)
  Supervisor.stop(beta)
end
