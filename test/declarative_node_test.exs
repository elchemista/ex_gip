defmodule ExGIP.DeclarativeNodeTest do
  use ExUnit.Case, async: false

  alias ExGIP.{Example, Handle, HTTP, Node, Transport, Wire}

  @alpha "https://alpha.example"
  @beta "https://beta.example"
  @now ~U[2029-01-01 00:00:00Z]
  @moduletag tmp_dir: System.pid()

  defmodule SearchInput do
    @behaviour ExGIP.Schema

    @impl true
    def json_schema do
      %{
        "type" => "object",
        "required" => ["pool_ref"],
        "properties" => %{
          "pool_ref" => %{"type" => "string"}
        },
        "additionalProperties" => false
      }
    end
  end

  defmodule Alpha do
    use ExGIP.Service
    identity("https://alpha.example")

    def disclose?(_doc, _context), do: true
  end

  defmodule Beta do
    use ExGIP.Service
    identity("https://beta.example", name: "Beta")

    governance do
      purpose(:capacity_planning)
      relation(:resource_partner)
    end

    capability "capacity.search" do
      interaction(:query)
      input(SearchInput)

      output(%{
        "type" => "object",
        "required" => ["matching"],
        "properties" => %{"matching" => %{"type" => "string"}}
      })

      handler(:search)
    end

    capability "capacity.snapshot" do
      interaction(:query)
      input(SearchInput)
      handler(:search)
    end

    def disclose?(_doc, _context), do: true

    def review(%{"from" => "https://alpha.example"}, %{allowed: allowed}),
      do: %{"permit" => allowed}

    defp search(%{"input" => %{"pool_ref" => "invalid-handler-result"}}, _resources, _context),
      do: {:ok, %{}}

    defp search(%{"input" => %{"pool_ref" => pool}}, resources, _context),
      do: {:ok, %{"matching" => pool}, resources}
  end

  defmodule UncertainCarrier do
    @behaviour Transport

    @impl true
    def exchange(packet, {gateway, observer, toggle}) do
      result = Transport.Local.exchange(packet, gateway)
      send(observer, {:carrier, packet})

      if Agent.get_and_update(toggle, &{&1, false}), do: {:error, :lost_ack}, else: result
    end
  end

  setup do
    clock = start_supervised!({Agent, fn -> @now end}, id: :clock)
    %{keys: Example.keys(), clock: clock}
  end

  defp options(ctx, owner, peer) do
    {_, secret} = ctx.keys[owner]
    {public, _} = ctx.keys[peer]
    [secret: secret, peers: %{peer => public}, clock: fn -> Agent.get(ctx.clock, & &1) end]
  end

  defp start_beta(ctx, extra \\ []) do
    opts = Keyword.merge(options(ctx, @beta, @alpha), [context: %{allowed: true}] ++ extra)
    sup = start_supervised!({Node, {Beta, opts}})

    :ok =
      ExGIP.put_relation(Beta, %{
        "id" => "alpha-beta-partners",
        "kind" => "resource_partner",
        "state" => "active",
        "generation" => 3,
        "parties" => [@alpha, @beta]
      })

    sup
  end

  defp alpha_options(ctx, transport, extra \\ []) do
    opts =
      options(ctx, @alpha, @beta) ++
        [
          imports: [Beta],
          routes: [search: route(transport)]
        ]

    Keyword.merge(opts, extra)
  end

  defp route(transport, attrs \\ []) do
    Keyword.merge(
      [
        peer: Beta,
        capability: "capacity.search",
        relation: {"alpha-beta-partners", 3},
        transport: transport
      ],
      attrs
    )
  end

  test "service configuration starts a WebSocket-only node and invokes its private handler",
       ctx do
    beta = start_beta(ctx, listener: [port: 0, carriers: [:websocket]])

    {HTTP, listener, :supervisor, [HTTP]} =
      Supervisor.which_children(beta) |> List.keyfind!(HTTP, 0)

    {:ok, {_, port}} = HTTP.address(listener)
    opts = alpha_options(ctx, {:websocket, url: "ws://127.0.0.1:#{port}/gip/ws"})

    old = Application.fetch_env(:ex_gip, Alpha)

    on_exit(fn ->
      case old do
        {:ok, original} -> Application.put_env(:ex_gip, Alpha, original)
        :error -> Application.delete_env(:ex_gip, Alpha)
      end
    end)

    Application.put_env(:ex_gip, Alpha, opts)
    start_supervised!({Node, Alpha})

    assert {:ok, manifest} = ExGIP.manifest(Beta)
    assert manifest == Beta.manifest()
    assert {:error, :unknown_manifest} = ExGIP.manifest(Alpha)

    assert {:ok, %Handle{route: :search, id: "job"} = handle} =
             ExGIP.submit(Alpha, :search, %{"pool_ref" => "north"}, id: "job")

    assert {:ok, ^handle} = ExGIP.resume(Alpha, :search, "job")
    assert {:ok, %{"status" => "received"}} = ExGIP.sync(Alpha, handle)
    assert {:ok, %{"status" => "admitted"}} = ExGIP.advance(Beta, @alpha, handle.id)
    assert {:ok, %{"status" => "completed"}} = ExGIP.advance(Beta, @alpha, handle.id)

    assert {:ok, %{"status" => "completed", "output" => %{"matching" => "north"}}} =
             ExGIP.sync(Alpha, handle)
  end

  test "same ID retries exact bytes despite changed clock and a lost acknowledgement", ctx do
    start_beta(ctx)
    drop = start_supervised!({Agent, fn -> true end}, id: :drop)
    opts = alpha_options(ctx, {UncertainCarrier, {Beta, self(), drop}})
    start_supervised!({Node, {Alpha, opts}})

    input = %{"pool_ref" => "north"}

    assert {:error, {:delivery_failed, %Handle{} = handle, :lost_ack}} =
             ExGIP.submit(Alpha, :search, input, id: "lost")

    assert_receive {:carrier, original}
    assert {:ok, packet} = Wire.unpack(original)
    assert JSON.decode!(packet.body)["expires_at"] == "2029-01-01T00:05:00Z"

    Agent.update(ctx.clock, fn _ -> DateTime.add(@now, 60) end)

    assert {:ok, ^handle} = ExGIP.submit(Alpha, :search, input, id: "lost")
    assert_receive {:carrier, ^original}
    assert {:ok, ^handle} = ExGIP.retry(Alpha, handle)
    assert_receive {:carrier, ^original}

    assert {:error, :id_conflict} =
             ExGIP.submit(Alpha, :search, %{"pool_ref" => "south"}, id: "lost")

    assert {:error, :id_conflict} =
             ExGIP.submit(Alpha, :search, input, id: "lost", evidence_refs: ["other"])

    assert {:error, :id_conflict} =
             ExGIP.submit(Alpha, :search, input, id: "lost", expires_at: DateTime.add(@now, 301))

    assert {:ok, ^handle} =
             ExGIP.submit(Alpha, :search, input, id: "lost", expires_at: DateTime.add(@now, 300))

    assert_receive {:carrier, ^original}
    assert [%Handle{id: "lost"}] = ExGIP.pending(Beta)
  end

  test "persisted handles reject changed semantic routes after restart", %{tmp_dir: dir} = ctx do
    beta = start_beta(ctx, listener: [port: 0])

    {HTTP, listener, :supervisor, [HTTP]} =
      Supervisor.which_children(beta) |> List.keyfind!(HTTP, 0)

    {:ok, {_, port}} = HTTP.address(listener)
    transport = {:local, Beta}
    store = {:sqlite, database: Path.join(dir, "caller.db")}
    opts = alpha_options(ctx, transport, store: store)
    start_supervised!({Node, {Alpha, opts}})
    {:ok, handle} = ExGIP.submit(Alpha, :search, %{"pool_ref" => "north"}, id: "saved")

    assert {:error, :route_peer_mismatch} = ExGIP.retry(Alpha, %{handle | peer: @alpha})
    assert {:error, :unknown_route} = ExGIP.sync(Alpha, %{handle | route: :renamed})
    legacy = handle |> Map.delete(:route) |> :erlang.term_to_binary() |> :erlang.binary_to_term()
    assert {:error, :unknown_route} = ExGIP.sync(Alpha, legacy)
    assert {:error, :invalid_handle} = ExGIP.resume(Alpha, :search, self())
    assert {:error, :unknown_request} = ExGIP.resume(Alpha, :search, "absent")

    :ok = stop_supervised({Node, Alpha})

    changed =
      Keyword.put(opts, :routes, search: route(transport, capability: "capacity.snapshot"))

    start_supervised!({Node, {Alpha, changed}})

    assert {:error, :route_binding_changed} = ExGIP.retry(Alpha, handle)
    assert {:error, :route_binding_changed} = ExGIP.sync(Alpha, handle)
    assert {:error, :route_binding_changed} = ExGIP.resume(Alpha, :search, "saved")

    assert {:error, :id_conflict} =
             ExGIP.submit(Alpha, :search, %{"pool_ref" => "north"}, id: "saved")

    :ok = stop_supervised({Node, Alpha})
    web_socket = {:websocket, url: "ws://127.0.0.1:#{port}/gip/ws"}
    restored = Keyword.put(opts, :routes, search: route(web_socket))
    start_supervised!({Node, {Alpha, restored}})
    assert {:ok, ^handle} = ExGIP.resume(Alpha, :search, "saved")
    assert {:ok, %{"status" => "received"}} = ExGIP.sync(Alpha, handle)
  end

  test "invalid submissions preserve gateway availability and do not reach receiver", ctx do
    start_beta(ctx)
    start_supervised!({Node, {Alpha, alpha_options(ctx, {:local, Beta})}})
    input = %{"pool_ref" => "north"}

    assert {:error, :unknown_route} = ExGIP.submit(Alpha, :other, input)
    assert {:error, :invalid_submission} = ExGIP.submit(Alpha, :search, input, peer: @beta)
    assert {:error, :invalid_submission} = ExGIP.submit(Alpha, :search, input, %{id: "bad"})
    assert {:error, :invalid_submission} = ExGIP.submit(Alpha, :search, input, id: self())

    assert {:error, :invalid_submission} =
             ExGIP.submit(Alpha, :search, input, expires_at: "later")

    assert {:error, :invalid_submission} =
             ExGIP.submit(Alpha, :search, input, evidence_refs: :invalid)

    assert {:error, :invalid_submission} = ExGIP.submit(Alpha, :search, %{"pool_ref" => @now})
    assert {:error, :invalid_submission} = ExGIP.submit(Alpha, :search, %{pool_ref: "north"})
    assert {:error, :invalid_submission} = ExGIP.submit(Alpha, :search, [])
    assert {:error, :invalid_contract} = ExGIP.submit(Alpha, :search, %{"unexpected" => 123})
    assert ExGIP.pending(Beta) == []
    assert {:ok, %Handle{id: id}} = ExGIP.submit(Alpha, :search, input)
    assert String.starts_with?(id, "req-")
  end

  test "a malformed DSL handler result becomes a terminal failure", ctx do
    start_beta(ctx)
    start_supervised!({Node, {Alpha, alpha_options(ctx, {:local, Beta})}})
    {:ok, handle} = ExGIP.submit(Alpha, :search, %{"pool_ref" => "invalid-handler-result"})
    assert {:ok, %{"status" => "admitted"}} = ExGIP.advance(Beta, @alpha, handle.id)

    assert {:ok, %{"status" => "failed", "reason" => "invalid_handler_result"}} =
             ExGIP.advance(Beta, @alpha, handle.id)

    assert {:ok, %{"status" => "failed"}} = ExGIP.sync(Alpha, handle)
    assert {:ok, %{"status" => "failed"}} = ExGIP.status(Alpha, handle)
  end

  test "custom listener child receives the name of the gateway", ctx do
    subscriber = self()

    opts =
      options(ctx, @beta, @alpha) ++
        [
          name: :alternate_gateway,
          listener: {__MODULE__.TestListener, observer: subscriber}
        ]

    assert inspect(Node.child_spec({Beta, opts})) =~ "#Function"
    start_supervised!({Node, {Beta, opts}})
    assert_receive {:listener_gateway, :alternate_gateway}
  end

  test "a generated bundle can configure a caller without the provider module",
       %{tmp_dir: dir} = ctx do
    start_beta(ctx)
    assert {:ok, _files} = ExGIP.Bundle.export(Beta, dir)
    transport = {:local, Beta}

    opts =
      alpha_options(ctx, transport,
        imports: [{:directory, dir}],
        routes: [search: route(transport, peer: @beta, purpose: :capacity_planning)]
      )

    start_supervised!({Node, {Alpha, opts}})
    {:ok, handle} = ExGIP.submit(Alpha, :search, %{"pool_ref" => "north"})
    assert {:ok, %{"status" => "received"}} = ExGIP.sync(Alpha, handle)
  end

  test "route compilation rejects unpinned and ambiguous configuration", ctx do
    manifest = Beta.manifest()
    one = hd(manifest["capabilities"])
    two = Map.put(one, "version", "2.0")
    two = put_in(two, ["governance", "purposes"], ["capacity_planning", "research"])

    catalog = %{@beta => %{"capacity.search@1.0" => one, "capacity.search@2.0" => two}}
    peers = %{@beta => elem(ctx.keys[@beta], 0)}
    transport = {:local, Beta}

    build = fn attrs, trusted ->
      ExGIP.Route.build!([search: route(transport, attrs)], catalog, trusted, @alpha)
    end

    for {attributes, message} <- [
          {[peer: :not_a_service], ~r/ExGIP.Service module/},
          {[peer: 123], ~r/ExGIP.Service module/},
          {[capability: "missing@1.0"], ~r/unpinned capability/},
          {[], ~r/select one capability version/},
          {[capability: "capacity.search@2.0"], ~r/select one capability purpose/},
          {[capability: "capacity.search@1.0", purpose: :research], ~r/purpose is unadvertised/},
          {[capability: "capacity.search@1.0", ttl: 0], ~r/TTL must be positive/},
          {[capability: "capacity.search@1.0", relation: {"x", 0}], ~r/positive generation/},
          {[capability: "capacity.search@1.0", transport: {String, []}],
           ~r/implement ExGIP.Transport/},
          {[capability: "capacity.search@1.0", transport: :http], ~r/carrier, options/}
        ] do
      assert_raise ArgumentError, message, fn -> build.(attributes, peers) end
    end

    assert_raise ArgumentError, ~r/trusted remote peer/, fn -> build.([], %{}) end

    assert %{search: %ExGIP.Route{capability: "capacity.search@2.0", purpose: "research"}} =
             build.([capability: "capacity.search@2.0", purpose: "research"], peers)
  end

  test "Node validates imports, policies and credentials before opening a listener",
       %{tmp_dir: dir} = ctx do
    opts = options(ctx, @beta, @alpha)

    assert_raise ArgumentError, ~r/expected an ExGIP.Service module/, fn ->
      Node.init({String, opts})
    end

    assert_raise ArgumentError, ~r/cannot import GIP bundle/, fn ->
      Node.init({Beta, Keyword.put(opts, :imports, [{:directory, dir}])})
    end

    assert_raise ArgumentError, ~r/Governance adapter/, fn ->
      Node.init({Beta, Keyword.put(opts, :adapter, String)})
    end

    assert_raise ArgumentError, ~r/32-byte Ed25519 signing seed/, fn ->
      Node.init({Beta, Keyword.put(opts, :secret, "short")})
    end

    assert_raise ArgumentError, ~r/32-byte Ed25519 public keys/, fn ->
      Node.init({Beta, Keyword.put(opts, :peers, %{@alpha => "short"})})
    end
  end

  test "the caller retains its ID when preparation has an unconfirmed outcome" do
    gateway =
      spawn(fn ->
        receive do
          {:"$gen_call", _from, {:submit, :search, _input, _opts}} -> exit(:timeout)
        end
      end)

    assert {:error, {:submission_unconfirmed, id}} =
             ExGIP.submit(gateway, :search, %{"pool_ref" => "north"})

    assert String.starts_with?(id, "req-")
  end

  defmodule TestListener do
    use Agent

    def start_link(opts) do
      Agent.start_link(fn ->
        send(opts[:observer], {:listener_gateway, opts[:gateway]})
      end)
    end
  end
end
