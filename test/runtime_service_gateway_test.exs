defmodule ExGIP.RuntimeServiceGatewayTest do
  use ExUnit.Case, async: true

  alias ExGIP.{Node, Request, Service, Wire}
  alias ExGIP.Service.{Capability, Definition, Registry, Revision, Runtime}
  alias ExGIP.Service.Store.File, as: FileStore

  @owner "https://runtime-reports.example"
  @peer "https://runtime-sender.example"
  @relation %{"id" => "reporters", "generation" => 1}
  @approval %{"permit" => true, "approval" => "approved"}
  @reference "reports.file@1.0"
  @input %{"title" => "Bridge"}
  @now ~U[2031-02-01 10:00:00Z]

  defmodule Reports do
    use Service
    @behaviour ExGIP.Governance

    identity("https://runtime-reports.example")
    expose(:gip)
    expose(:rest)

    capability "reports.file" do
      input(%{type: "object", properties: %{title: %{type: "string"}}, required: ["title"]})

      governance do
        purpose(:file_report)
        relation(:reporter)
        approval(:required)
        effect(:report_filed)
      end

      handler(:file)
    end

    @impl true
    def disclose?(_document, _context), do: true
    @impl true
    def review(_proposal, _context), do: %{"permit" => true}

    defp file(_request, _resources, :external), do: :external

    defp file(request, resources, _context) do
      count = Map.get(resources, "count", 0) + 1
      {:ok, %{"reference" => request["capability"], "count" => count}, %{"count" => count}}
    end
  end

  defmodule Authorization do
    @behaviour Service.Authorization

    @impl true
    def authenticate(conn, _context), do: Map.fetch(conn.assigns, :subject)
    @impl true
    def principal(subject, _context), do: {:ok, subject}
    @impl true
    def authorize(_subject, _operation, _capability, _context), do: :ok

    @impl true
    def proposal(_subject, _capability, _context) do
      {:ok,
       %{
         from: "https://runtime-sender.example",
         purpose: "file_report",
         relation: %{"id" => "reporters", "generation" => 1}
       }}
    end
  end

  defmodule AssignedQueue do
    @behaviour ExGIP.Service.Binding

    @impl true
    def validate(%{"queue" => "reviewed-reports"}), do: :ok
    def validate(%{"queue" => "broken-validation"}), do: raise("invalid binding configuration")
    def validate(_), do: {:error, :unknown_queue}

    @impl true
    def execute(_config, %{"input" => %{"title" => "broken-execution"}}, _resources, _context),
      do: raise("a handler error")

    def execute(%{"queue" => queue}, request, resources, _context) do
      entry = %{"id" => request["id"], "input" => request["input"]}
      {:ok, %{"queue" => queue}, Map.update(resources, queue, [entry], &[entry | &1])}
    end
  end

  defmodule Policy do
    @behaviour ExGIP.Governance

    @impl true
    def disclose?(_document, _context), do: true

    @impl true
    def review(_proposal, _context), do: %{"permit" => true}
  end

  setup context do
    {peer_key, peer_seed} = :crypto.generate_key(:eddsa, :ed25519)
    registry = {:global, {__MODULE__, context.test, :registry}}
    gateway = {:global, {__MODULE__, context.test, :gateway}}

    options = [
      name: gateway,
      secret: :crypto.strong_rand_bytes(32),
      peers: %{@peer => peer_key},
      clock: fn -> @now end,
      binding_adapters: %{"queue" => AssignedQueue},
      registry: [name: registry, authorization: &authorize_edit/3]
    ]

    runtime = [registry: registry, authorization: Authorization]

    %{
      options: options,
      registry: registry,
      gateway: gateway,
      peer_seed: peer_seed,
      runtime: runtime
    }
  end

  test "retirement keeps the exact historical contract while new requests use the new version",
       ctx do
    start_node(ctx)
    assert {:ok, %{"status" => "awaiting_approval"}} = submit(ctx, "1.0", @input, "old")

    snapshot = Registry.snapshot(ctx.registry)
    draft = draft!(ctx, 1)
    assert :ok = Registry.retire_capability(ctx.registry, draft, @reference, :admin)

    updated =
      next_version(snapshot.definition,
        input_schema: %{
          "type" => "object",
          "properties" => %{"priority" => %{"type" => "integer"}},
          "required" => ["priority"]
        }
      )

    assert :ok = Registry.add_capability(ctx.registry, draft, updated, :admin)
    assert {:ok, %Revision{number: 2}} = publish(ctx, draft, 1)
    assert [%{id: "reports.file", version: "2.0"}] = Runtime.capabilities(ctx.runtime, "alice")
    assert {:ok, %{"capabilities" => [%{"version" => "2.0"}]}} = ExGIP.manifest(ctx.gateway)
    assert :request = ExGIP.interaction_kind(ctx.gateway, @owner, @reference)
    assert :request = ExGIP.interaction_kind(ctx.gateway, @owner, "reports.file@2.0")
    assert nil == ExGIP.interaction_kind(ctx.gateway, @owner, "reports.file@3.0")
    assert nil == ExGIP.interaction_kind(ctx.gateway, @peer, @reference)
    assert {:error, :unknown_capability} = submit(ctx, "1.0", @input, "new-old")
    assert {:error, :invalid_contract} = submit(ctx, "2.0", @input, "invalid-new")

    assert {:ok, %{"status" => "awaiting_approval"}} = Runtime.status(ctx.runtime, "alice", "old")
    assert :ok = Runtime.put_review(ctx.runtime, "alice", "old", @approval)

    assert {:ok,
            %{"status" => "completed", "output" => %{"reference" => @reference, "count" => 1}}} =
             submit(ctx, "1.0", @input, "old")

    assert {:ok, %{"status" => "awaiting_approval"}} =
             submit(ctx, "2.0", %{"priority" => 1}, "new")

    assert :ok = Runtime.put_review(ctx.runtime, "alice", "new", @approval)

    assert {:ok,
            %{
              "status" => "completed",
              "output" => %{"reference" => "reports.file@2.0", "count" => 2}
            }} =
             submit(ctx, "2.0", %{"priority" => 1}, "new")
  end

  test "a disabled capability still accepts confirmation of an already released attempt", ctx do
    start_node(ctx, Reports, context: :external, external_worker: self())
    id = "released-before-revocation"
    {bytes, packet} = signed(ctx, @reference, id)
    assert {:ok, %{"status" => "received"}} = ExGIP.ingest(ctx.gateway, packet)
    assert :ok = ExGIP.put_review(ctx.gateway, bytes, @approval)
    assert {:ok, %{"status" => "admitted"}} = ExGIP.advance(ctx.gateway, @peer, id)
    assert {:ok, %{effect_id: digest}} = ExGIP.release_external(ctx.gateway, @peer, id)

    pending = "not-released"
    {pending_bytes, pending_packet} = signed(ctx, @reference, pending)
    assert {:ok, %{"status" => "received"}} = ExGIP.ingest(ctx.gateway, pending_packet)
    assert :ok = ExGIP.put_review(ctx.gateway, pending_bytes, @approval)
    assert {:ok, %{"status" => "admitted"}} = ExGIP.advance(ctx.gateway, @peer, pending)

    draft = draft!(ctx, 1)
    assert :ok = Registry.disable_capability(ctx.registry, draft, @reference, :admin)
    assert {:ok, %Revision{number: 2}} = publish(ctx, draft, 1)
    assert {:error, :not_admitted} = ExGIP.release_external(ctx.gateway, @peer, pending)

    assert {:ok, %{"status" => "declined", "reason" => "capability_revoked"}} =
             ExGIP.advance(ctx.gateway, @peer, pending)

    assert {:error, :invalid_transition} = ExGIP.release_external(ctx.gateway, @peer, id)
    result = {:ok, %{"reference" => @reference, "count" => 1}}

    assert {:ok, %{"status" => "completed", "sequence" => 4}} =
             ExGIP.reconcile_external(ctx.gateway, @peer, id, digest, result)

    assert [] == ExGIP.uncertain(ctx.gateway)
  end

  test "revocation blocks an already admitted effect and retains its outcome", ctx do
    start_node(ctx)
    {bytes, packet} = signed(ctx, @reference, "before-revocation")
    assert {:ok, %{"status" => "received"}} = ExGIP.ingest(ctx.gateway, packet)
    assert :ok = ExGIP.put_review(ctx.gateway, bytes, @approval)

    assert {:ok, %{"status" => "admitted"}} =
             ExGIP.advance(ctx.gateway, @peer, "before-revocation")

    draft = draft!(ctx, 1)
    assert :ok = Registry.disable_capability(ctx.registry, draft, @reference, :admin)
    assert {:ok, %Revision{number: 2}} = publish(ctx, draft, 1)

    assert {:ok, %{"status" => "declined", "reason" => "capability_revoked"}} =
             ExGIP.advance(ctx.gateway, @peer, "before-revocation")

    {_, later_packet} = signed(ctx, @reference, "after-revocation")

    assert {:ok, %{"status" => "declined", "reason" => "capability_revoked"}} =
             ExGIP.ingest(ctx.gateway, later_packet)

    assert {:ok, %{"status" => "declined"}} =
             ExGIP.status(ctx.gateway, :inbound, @peer, "before-revocation")

    assert {:error, :unknown_capability} = submit(ctx, "1.0", @input, "local-disabled")

    draft = draft!(ctx, 2)
    assert :ok = Registry.enable_capability(ctx.registry, draft, @reference, :admin)
    assert {:ok, %Revision{number: 3}} = publish(ctx, draft, 2)
    assert {:ok, %{"status" => "awaiting_approval"}} = submit(ctx, "1.0", @input, "enabled")
    assert :ok = Runtime.put_review(ctx.runtime, "alice", "enabled", @approval)
    assert {:ok, %{"output" => %{"count" => 1}}} = submit(ctx, "1.0", @input, "enabled")
    assert {:ok, %{"status" => "declined"}} = ExGIP.ingest(ctx.gateway, packet)
  end

  test "an unknown signed request stays declined even after its capability is published", ctx do
    start_node(ctx)
    {_, packet} = signed(ctx, "reports.file@2.0", "early")

    assert {:ok, %{"status" => "declined", "reason" => "unknown_capability"}} =
             ExGIP.ingest(ctx.gateway, packet)

    draft = draft!(ctx, 1)
    updated = next_version(Registry.get(ctx.registry))
    assert :ok = Registry.add_capability(ctx.registry, draft, updated, :admin)
    assert {:ok, %Revision{number: 2}} = publish(ctx, draft, 1)
    assert {:ok, %{"status" => "declined"}} = ExGIP.advance(ctx.gateway, @peer, "early")
  end

  test "rejects stale projection submissions and publication attempts outside the registry",
       ctx do
    start_node(ctx)
    snapshot = Registry.snapshot(ctx.registry)
    assert {:error, :forbidden} = ExGIP.publish_service(ctx.gateway, snapshot, fn -> flunk() end)

    draft = draft!(ctx, 1)

    assert :ok =
             Registry.update_capability(
               ctx.registry,
               draft,
               @reference,
               [description: "Updated"],
               :admin
             )

    assert {:ok, %Revision{number: 2}} = publish(ctx, draft, 1)

    assert {:error, :revision_conflict} =
             Runtime.submit(
               [snapshot: snapshot] ++ ctx.runtime,
               "alice",
               "reports.file",
               "1.0",
               @input,
               "stale"
             )

    assert {:error, :unknown_request} = Runtime.status(ctx.runtime, "alice", "stale")
  end

  test "a definition loaded from JSON uses only bindings explicitly registered by the host",
       ctx do
    definition =
      Reports.definition()
      |> Definition.to_map()
      |> put_in(["capabilities", @reference, "binding"], %{
        "type" => "queue",
        "queue" => "reviewed-reports"
      })
      |> JSON.encode!()

    assert {:ok, definition} = Definition.decode(definition)
    start_node(ctx, definition, adapter: Policy)
    assert {:ok, %{"status" => "awaiting_approval"}} = submit(ctx, "1.0", @input, "queue")
    assert :ok = Runtime.put_review(ctx.runtime, "alice", "queue", @approval)

    assert {:ok, %{"output" => %{"queue" => "reviewed-reports"}}} =
             submit(ctx, "1.0", @input, "queue")

    before_failure = GenServer.whereis(ctx.gateway)

    assert {:ok, %{"status" => "awaiting_approval"}} =
             submit(ctx, "1.0", %{"title" => "broken-execution"}, "broken-handler")

    assert :ok = Runtime.put_review(ctx.runtime, "alice", "broken-handler", @approval)

    assert {:ok, %{"status" => "failed", "reason" => "local_failure"}} =
             submit(ctx, "1.0", %{"title" => "broken-execution"}, "broken-handler")

    assert GenServer.whereis(ctx.gateway) == before_failure

    for {binding, reason} <- [
          {%{"type" => "missing"}, :unknown_binding},
          {%{"type" => "local", "handler" => "absent"}, :unknown_binding},
          {%{"type" => "queue", "queue" => "unapproved"}, :unknown_queue},
          {%{"type" => "queue", "queue" => "broken-validation"}, :invalid_binding_validation}
        ] do
      ref = "reports.file@2.0"
      draft = draft!(ctx, 1)
      updated = next_version(Registry.get(ctx.registry), binding: binding)
      assert :ok = Registry.add_capability(ctx.registry, draft, updated, :admin)
      assert {:error, {:invalid_binding, ^ref, ^reason}} = publish(ctx, draft, 1)
      assert %Revision{number: 1} = Registry.snapshot(ctx.registry)
      assert {:ok, %{"capabilities" => [%{"version" => "1.0"}]}} = ExGIP.manifest(ctx.gateway)
    end
  end

  test "a second registry cannot submit to or inspect another registry's gateway", ctx do
    start_node(ctx)
    {:ok, %{"status" => "awaiting_approval"}} = submit(ctx, "1.0", @input, "registered")
    other_registry = start_supervised!({Registry, definition: Reports.definition()})
    runtime = [registry: other_registry, gateway: ctx.gateway, authorization: Authorization]

    assert {:error, :unavailable} = Runtime.status(runtime, "alice", "registered")

    assert {:error, :unavailable} =
             Runtime.submit(runtime, "alice", "reports.file", "1.0", @input, "wrong-registry")

    assert {:error, :unknown_request} = Runtime.status(ctx.runtime, "alice", "wrong-registry")
  end

  test "the node reloads an in-memory revision after a registry child restart", ctx do
    owner = self()

    validate = fn revision ->
      send(owner, {:checked_revision, revision.number})
      :ok
    end

    options = Keyword.update!(ctx.options, :registry, &Keyword.put(&1, :validate, validate))
    supervisor = start_supervised!({Node, {Reports, options}})
    assert_receive {:checked_revision, 1}

    draft = draft!(ctx, 1)
    assert :ok = Registry.retire_capability(ctx.registry, draft, @reference, :admin)
    assert {:ok, %Revision{number: 2}} = publish(ctx, draft, 1)
    assert_receive {:checked_revision, 2}

    Process.exit(GenServer.whereis(ctx.registry), :kill)
    assert_receive {:checked_revision, 1}
    assert_receive {:checked_revision, 2}
    assert length(Supervisor.which_children(supervisor)) == 2
    assert %Revision{number: 2} = Registry.snapshot(ctx.registry)
    assert {:error, :unknown_manifest} = ExGIP.manifest(ctx.gateway)

    draft = draft!(ctx, 2)
    assert :ok = Registry.enable_capability(ctx.registry, draft, @reference, :admin)
    assert {:ok, %Revision{number: 3}} = publish(ctx, draft, 2)
    assert {:ok, %{"capabilities" => [%{"version" => "1.0"}]}} = ExGIP.manifest(ctx.gateway)
  end

  @tag tmp_dir: true
  test "restarts a persisted definition and journal with a retired pending version", ctx do
    store = {FileStore, directory: ctx.tmp_dir}
    database = Path.join(ctx.tmp_dir, "journal.sqlite")
    options = Keyword.update!(ctx.options, :registry, &Keyword.put(&1, :store, store))
    ctx = %{ctx | options: options}
    start_node(ctx, Reports, database: database)
    assert {:ok, %{"status" => "awaiting_approval"}} = submit(ctx, "1.0", @input, "saved")

    draft = draft!(ctx, 1)
    assert :ok = Registry.retire_capability(ctx.registry, draft, @reference, :admin)
    assert {:ok, %Revision{number: 2}} = publish(ctx, draft, 1)
    :ok = stop_supervised({Node, ctx.gateway})
    start_node(ctx, Reports, database: database)

    assert %Revision{number: 2} = Registry.snapshot(ctx.registry)
    assert [] = Runtime.capabilities(ctx.runtime, "alice")

    assert {:ok, %{"status" => "awaiting_approval"}} =
             Runtime.status(ctx.runtime, "alice", "saved")

    assert :ok = Runtime.put_review(ctx.runtime, "alice", "saved", @approval)
    assert {:ok, %{"status" => "completed"}} = submit(ctx, "1.0", @input, "saved")
  end

  @tag tmp_dir: true
  test "enabling a registry preserves known legacy work without activating unknown receipts",
       ctx do
    database = Path.join(ctx.tmp_dir, "legacy.sqlite")
    static = %{ctx | options: Keyword.delete(ctx.options, :registry)}
    start_node(static, Reports, database: database)
    {known_bytes, known} = signed(ctx, @reference, "legacy-known")
    {_, unknown} = signed(ctx, "reports.file@2.0", "legacy-unknown")
    assert {:ok, %{"status" => "received"}} = ExGIP.ingest(ctx.gateway, known)
    assert {:ok, %{"status" => "received"}} = ExGIP.ingest(ctx.gateway, unknown)

    :ok = stop_supervised({Node, ctx.gateway})
    start_node(ctx, Reports, database: database)
    draft = draft!(ctx, 1)

    assert :ok =
             Registry.add_capability(
               ctx.registry,
               draft,
               next_version(Registry.get(ctx.registry)),
               :admin
             )

    assert {:ok, %Revision{number: 2}} = publish(ctx, draft, 1)

    assert {:ok, %{"status" => "declined", "reason" => "unknown_capability"}} =
             ExGIP.advance(ctx.gateway, @peer, "legacy-unknown")

    assert :ok = ExGIP.put_review(ctx.gateway, known_bytes, @approval)
    assert {:ok, %{"status" => "admitted"}} = ExGIP.advance(ctx.gateway, @peer, "legacy-known")
    assert {:ok, %{"status" => "completed"}} = ExGIP.advance(ctx.gateway, @peer, "legacy-known")

    {_, new} = signed(ctx, "reports.file@2.0", "fresh")

    assert {:ok, %{"status" => "received", "reason" => "service_revision.2"}} =
             ExGIP.ingest(ctx.gateway, new)

    assert {:ok, %{"status" => "awaiting_approval"}} = ExGIP.advance(ctx.gateway, @peer, "fresh")
  end

  defp start_node(ctx, definition \\ Reports, options \\ []) do
    start_supervised!({Node, {definition, Keyword.merge(ctx.options, options)}})

    :ok =
      ExGIP.put_relation(
        ctx.gateway,
        Map.merge(@relation, %{
          "kind" => "reporter",
          "state" => "active",
          "parties" => [@owner, @peer]
        })
      )
  end

  defp authorize_edit(:admin, _action, _definition), do: {:ok, "operator"}
  defp authorize_edit(_, _, _), do: {:error, :forbidden}

  defp draft!(ctx, revision) do
    assert {:ok, draft, ^revision} = Registry.open_draft(ctx.registry, :admin)
    draft
  end

  defp publish(ctx, draft, revision),
    do: Registry.publish(ctx.registry, draft, :admin, expected_revision: revision)

  defp submit(ctx, version, input, id),
    do: Runtime.submit(ctx.runtime, "alice", "reports.file", version, input, id)

  defp next_version(definition, changes \\ []) do
    definition.capabilities[@reference]
    |> Map.from_struct()
    |> Map.merge(Map.new([version: "2.0"] ++ changes))
    |> Map.update!(:input_schema, &Map.drop(&1, ["$id", "$schema"]))
    |> Map.update!(:output_schema, &Map.drop(&1, ["$id", "$schema"]))
    |> Capability.new()
  end

  defp signed(ctx, reference, id) do
    raw =
      Request.new(
        from: @peer,
        to: @owner,
        id: id,
        capability: reference,
        input: @input,
        purpose: "file_report",
        relation: @relation,
        expires_at: DateTime.add(@now, 300)
      )
      |> Request.encode()

    {raw, Wire.sign(raw, ctx.peer_seed)}
  end
end
