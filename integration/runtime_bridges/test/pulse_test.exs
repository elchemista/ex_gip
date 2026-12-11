defmodule RuntimeBridges.PulseTest do
  use ExUnit.Case, async: true

  alias ExGIP.{Client, Request, Wire}
  alias ExGIP.Service.Registry
  alias RuntimeBridges.Fixture
  alias Spectre.Pulse.{Envelope, GIP}

  @behaviour ExGIP.Governance

  @report "animals.report@1.0"
  @next_report "animals.report@2.0"
  @alice_address "spectre://alice/gateway"
  @animalia_address "spectre://animalia/gateway"

  @doc false
  @impl ExGIP.Governance
  @spec disclose?(ExGIP.document(), term()) :: boolean()
  def disclose?(%{"type" => type}, _context), do: type in ["request", "event_request"]

  test "a new capability needs a refreshed caller import and a current receiver classifier",
       context do
    env = Fixture.start!(context)
    first = publish_capability!(env, Fixture.capability())
    old_gateway = start_caller!(env, first.bundle)
    request = request(@next_report, "pulse-refresh")

    query =
      Fixture.capability(
        version: "2.0",
        interaction: :query,
        binding: %{"type" => "local", "handler" => "read_report_count"},
        governance: %{
          "purposes" => ["animal_welfare"],
          "relation" => "member",
          "approval" => "required",
          "effects" => []
        }
      )

    latest = publish_capability!(env, query)

    assert ExGIP.interaction_kind(old_gateway, Fixture.service_identity(), @next_report) == nil
    assert {:error, :unknown_capability} = Client.submit(client(env, old_gateway), request)

    fresh_gateway = start_caller!(env, latest.bundle)

    stale_client =
      client(env, fresh_gateway, receiver_interaction: classify(first.bundle.manifest))

    assert {:error, {:delivery_failed, handle, {:pulse_round_trip, :unknown_gip_interaction}}} =
             Client.submit(stale_client, request)

    assert_received {:pulse_envelope, :query, "gip.request"}

    assert {:error, :unknown_request} =
             ExGIP.status(env.gateway, :inbound, Fixture.peer_identity(), request.id)

    refreshed_client = client(env, fresh_gateway)
    assert {:ok, ^handle} = Client.retry(refreshed_client, handle)
    assert {:ok, %{"status" => "received"}} = Client.sync(refreshed_client, handle)

    complete!(env, request)
    digest = request |> Request.encode() |> Wire.digest()

    assert {:ok,
            %{
              "status" => "completed",
              "request_digest" => ^digest,
              "output" => %{"reference" => @next_report, "report_count" => 0}
            }} = Client.sync(refreshed_client, handle)
  end

  test "Pulse retries and signed outcomes keep using the contract of a retired request",
       context do
    env = Fixture.start!(context)
    first = publish_capability!(env, Fixture.capability())
    gateway = start_caller!(env, first.bundle)
    pulse = client(env, gateway)
    request = request(@report, "pulse-retired")

    assert {:ok, handle} = Client.submit(pulse, request)

    assert {:ok, %{"status" => "awaiting_approval"}} =
             ExGIP.advance(env.gateway, Fixture.peer_identity(), request.id)

    assert {:ok, %{"status" => "awaiting_approval", "sequence" => 2}} = Client.sync(pulse, handle)

    latest =
      Fixture.publish!(env, fn registry, draft, admin ->
        :ok = Registry.retire_capability(registry, draft, @report, admin)
        Registry.add_capability(registry, draft, Fixture.capability(version: "2.0"), admin)
      end)

    assert classify(latest.bundle.manifest).(@report) == nil
    assert ExGIP.interaction_kind(env.gateway, Fixture.service_identity(), @report) == :request

    active_only = client(env, gateway, receiver_interaction: classify(latest.bundle.manifest))

    assert {:error, {:delivery_failed, ^handle, {:pulse_round_trip, :unknown_gip_interaction}}} =
             Client.retry(active_only, handle)

    assert {:ok, ^handle} = Client.retry(pulse, handle)
    complete!(env, request)
    digest = request |> Request.encode() |> Wire.digest()

    assert {:ok,
            %{
              "status" => "completed",
              "sequence" => 4,
              "request_digest" => ^digest,
              "output" => %{"reference" => @report, "report_count" => 1}
            } = outcome} = Client.sync(active_only, handle)

    assert {:ok, ^handle} = Client.retry(pulse, handle)
    assert {:ok, ^outcome} = ExGIP.advance(env.gateway, Fixture.peer_identity(), request.id)

    refreshed_gateway = start_caller!(env, with_retained_contract(latest.bundle, first.bundle))
    refreshed = client(env, refreshed_gateway)

    assert ExGIP.interaction_kind(refreshed_gateway, Fixture.service_identity(), @next_report) ==
             :request

    assert {:ok, refreshed_handle} = Client.submit(refreshed, request)
    assert {:ok, ^outcome} = Client.sync(refreshed, refreshed_handle)

    assert {:ok, rejected} = Client.submit(pulse, request(@report, "pulse-retired-new"))

    assert {:ok, %{"status" => "declined", "reason" => "capability_retired"}} =
             Client.sync(pulse, rejected)
  end

  test "Pulse returns a signed revocation after admission and never applies the revoked effect",
       context do
    env = Fixture.start!(context)
    first = publish_capability!(env, Fixture.capability())
    pulse = client(env, start_caller!(env, first.bundle))
    request = request(@report, "pulse-revoked")

    assert {:ok, handle} = Client.submit(pulse, request)
    assert :ok = ExGIP.put_review(env.gateway, Request.encode(request), Fixture.facts())

    assert {:ok, %{"status" => "admitted"}} =
             ExGIP.advance(env.gateway, Fixture.peer_identity(), request.id)

    assert {:ok, %{"status" => "admitted"}} = Client.sync(pulse, handle)

    Fixture.publish!(env, fn registry, draft, admin ->
      Registry.disable_capability(registry, draft, @report, admin)
    end)

    assert ExGIP.interaction_kind(env.gateway, Fixture.service_identity(), @report) == :request

    assert {:ok, %{"status" => "declined", "reason" => "capability_revoked"}} =
             ExGIP.advance(env.gateway, Fixture.peer_identity(), request.id)

    assert {:ok, %{"status" => "declined", "reason" => "capability_revoked"} = declined} =
             Client.sync(pulse, handle)

    assert {:ok, ^handle} = Client.retry(pulse, handle)
    assert {:ok, ^declined} = ExGIP.advance(env.gateway, Fixture.peer_identity(), request.id)

    assert {:ok, rejected} = Client.submit(pulse, request(@report, "pulse-revoked-new"))

    assert {:ok, %{"status" => "declined", "reason" => "capability_revoked"}} =
             Client.sync(pulse, rejected)

    Fixture.publish!(env, fn registry, draft, admin ->
      Registry.enable_capability(registry, draft, @report, admin)
    end)

    confirmation = request(@report, "pulse-enabled")
    assert {:ok, enabled} = Client.submit(pulse, confirmation)
    complete!(env, confirmation)

    assert {:ok, %{"status" => "completed", "output" => %{"report_count" => 1}}} =
             Client.sync(pulse, enabled)
  end

  test "Pulse transport context and the GIP signature must agree before the request is stored",
       context do
    env = Fixture.start!(context)
    first = publish_capability!(env, Fixture.capability())
    gateway = start_caller!(env, first.bundle)
    request = request(@report, "pulse-authentication")

    bad_context = [request_sender: "spectre://intruder/gateway"]
    wrong_pulse_peer = client(env, gateway, bad_context)

    assert {:error,
            {:delivery_failed, handle, {:pulse_round_trip, :pulse_authentication_mismatch}}} =
             Client.submit(wrong_pulse_peer, request)

    assert {:error, :unknown_request} =
             ExGIP.status(env.gateway, :inbound, Fixture.peer_identity(), request.id)

    {_key, wrong_seed} = :crypto.generate_key(:eddsa, :ed25519)
    forged = request |> Request.encode() |> Wire.sign(wrong_seed) |> Wire.pack()

    assert {:error, {:pulse_round_trip, :unauthenticated_or_misaddressed}} =
             GIP.exchange(forged, pulse_opts(env, gateway, []))

    assert {:error, :unknown_request} =
             ExGIP.status(env.gateway, :inbound, Fixture.peer_identity(), request.id)

    assert {:ok, ^handle} = Client.retry(client(env, gateway), handle)
  end

  defp publish_capability!(env, cap) do
    Fixture.publish!(env, fn registry, draft, admin ->
      Registry.add_capability(registry, draft, cap, admin)
    end)
  end

  defp start_caller!(env, bundle) do
    opts = [
      owner: Fixture.peer_identity(),
      secret: env.peer_seed,
      peers: %{Fixture.service_identity() => env.service_key},
      manifests: [bundle.manifest],
      payload_schemas: bundle.schemas,
      adapter: __MODULE__,
      clock: &Fixture.now/0
    ]

    start_supervised!(Supervisor.child_spec({ExGIP, opts}, id: make_ref()))
  end

  defp with_retained_contract(current, prior) do
    manifest =
      Map.update!(current.manifest, "capabilities", &(prior.manifest["capabilities"] ++ &1))

    %{manifest: manifest, schemas: Enum.uniq(prior.schemas ++ current.schemas)}
  end

  defp request(capability, id) do
    Request.new(
      id: id,
      from: Fixture.peer_identity(),
      to: Fixture.service_identity(),
      capability: capability,
      relation: Fixture.relation(),
      purpose: "animal_welfare",
      input: %{"location" => "Como"},
      expires_at: DateTime.add(Fixture.now(), 300)
    )
  end

  defp complete!(env, request) do
    peer = Fixture.peer_identity()
    assert :ok = ExGIP.put_review(env.gateway, Request.encode(request), Fixture.facts())
    assert {:ok, %{"status" => "admitted"}} = ExGIP.advance(env.gateway, peer, request.id)
    assert {:ok, %{"status" => "completed"}} = ExGIP.advance(env.gateway, peer, request.id)
  end

  defp client(env, gateway, options \\ []),
    do: Client.new(gateway, {GIP, pulse_opts(env, gateway, options)})

  defp pulse_opts(env, gateway, options) do
    local = %{address: @alice_address, domain: Fixture.peer_identity()}
    peer = %{address: @animalia_address, domain: Fixture.service_identity()}

    receiver = [
      local: peer,
      peer: local,
      inspect_packet: &inspect_packet/1,
      interaction: Keyword.get(options, :receiver_interaction, interact(env.gateway)),
      dispatch: &ExGIP.dispatch(env.gateway, &1)
    ]

    sender = Keyword.get(options, :request_sender, local.address)

    [
      local: local,
      peer: peer,
      inspect_packet: &inspect_packet/1,
      interaction: interact(gateway),
      round_trip: fn envelope ->
        send(self(), {:pulse_envelope, envelope.act, envelope.payload.type})

        with {:ok, reply} <-
               GIP.dispatch(
                 Envelope.to_wire(envelope),
                 pulse_context(sender, peer.address),
                 receiver
               ) do
          {:ok, Envelope.to_wire(reply), pulse_context(peer.address, local.address)}
        end
      end
    ]
  end

  defp inspect_packet(bytes) do
    with {:ok, %{body: body}} <- Wire.unpack(bytes), do: Wire.decode(body)
  end

  defp interact(gateway),
    do: &ExGIP.interaction_kind(gateway, Fixture.service_identity(), &1)

  defp classify(manifest) do
    interactions =
      Map.new(manifest["capabilities"], fn %{
                                             "id" => id,
                                             "version" => version,
                                             "interaction" => kind
                                           } ->
        {"#{id}@#{version}", if(kind == "query", do: :query, else: :request)}
      end)

    &Map.get(interactions, &1)
  end

  defp pulse_context(sender, target),
    do: %{authenticated_identity: sender, target_identity: target, binding: :test}
end
