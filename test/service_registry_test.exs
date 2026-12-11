defmodule ExGIP.ServiceRegistryTest do
  use ExUnit.Case, async: true

  alias ExGIP.Service.{Administration, Capability, Definition, Registry, Revision, Store}

  @reference "animals.report@1.0"
  @admin {:admin, "admin-42"}
  @editor {:editor, "editor-12"}
  @clock ~U[2026-12-11 10:30:00Z]

  defmodule Policy do
    @behaviour Administration

    @impl true
    def authorize({:admin, actor}, _action, _definition, :local), do: {:ok, actor}

    def authorize({:editor, actor}, action, _definition, :local)
        when action not in [:publish, :rollback],
        do: {:ok, actor}

    def authorize(_context, _action, _definition, _options), do: {:error, :forbidden}
  end

  defmodule ReadOnlyAfterBootstrap do
    @behaviour Store

    @impl true
    def load(identity, table), do: Store.ETS.load(identity, table)

    @impl true
    def commit(identity, 0, document, table), do: Store.ETS.commit(identity, 0, document, table)
    def commit(_identity, _expected, _document, _table), do: {:error, :read_only}
  end

  test "keeps authorized edits in the draft and records each actor at publication" do
    registry = start_registry()
    assert %Revision{number: 1, definition: %{revision: 1}} = Registry.snapshot(registry)
    assert [] == Registry.list_capabilities(registry)
    assert {:error, :forbidden} = Registry.open_draft(registry, :stranger)
    assert {:error, :unknown_draft} = Registry.get_draft(registry, "missing", @admin)

    assert {:ok, draft, 1} = Registry.open_draft(registry, @editor)

    assert {:error, :forbidden} =
             Registry.add_capability(registry, draft, capability(), :stranger)

    assert :ok = Registry.add_capability(registry, draft, capability(), @editor)

    assert :ok =
             Registry.update_capability(
               registry,
               draft,
               @reference,
               %{description: "Report an animal"},
               @editor
             )

    assert :ok = Registry.set_interfaces(registry, draft, [%{"protocol" => "rest"}], @admin)

    assert {:error, {:duplicate_capability, @reference}} =
             Registry.add_capability(registry, draft, capability(), @editor)

    assert {:ok, %{audit: [opened, added, edited, interfaces], base_revision: 1}} =
             Registry.get_draft(registry, draft, @admin)

    assert opened["action"] == "open_draft"
    assert added["capability"] == @reference
    assert edited["actor"] == "editor-12"
    assert interfaces["action"] == "set_interfaces"
    assert [] == Registry.list_capabilities(registry)
    assert {:error, :expected_revision_required} = Registry.publish(registry, draft, @admin, [])

    assert {:error, :invalid_expected_revision} =
             Registry.publish(registry, draft, @admin, expected_revision: 1.0)

    assert {:error, :forbidden} = Registry.publish(registry, draft, @editor, expected_revision: 1)

    assert {:ok, %Revision{number: 2, audit: audit, bundle: bundle}} =
             Registry.publish(registry, draft, @admin, expected_revision: 1)

    assert [rest: []] == bundle.interfaces
    assert [%{description: "Report an animal"}] = bundle.catalog
    assert audit["action"] == "publish"
    assert audit["actor"] == "admin-42"
    assert audit["at"] == DateTime.to_iso8601(@clock)
    assert audit["events"] == [opened, added, edited, interfaces]
    assert [%Capability{id: "animals.report"}] = Registry.list_capabilities(registry)
    assert {:error, :unknown_draft} = Registry.get_draft(registry, draft, @admin)
    assert {:error, :unknown_revision} = Registry.revision(registry, 3)
  end

  test "denies administration by default and rejects a different definition identity" do
    registry = start_registry(authorization: nil)
    assert {:error, :administration_denied} = Registry.open_draft(registry, @admin)

    registry = start_registry([], :other)
    assert {:ok, draft, 1} = Registry.open_draft(registry, @admin)
    other_identity = Definition.new(identity: "https://another.example", name: "Another")

    assert {:error, :service_identity_changed} =
             Registry.replace_definition(registry, draft, other_identity, @admin)

    assert {:error, :unknown_capability} =
             Registry.enable_capability(registry, draft, @reference, @admin)

    assert {:error, {:invalid_definition, _}} =
             Registry.set_interfaces(registry, draft, [%{"protocol" => "unknown"}], @admin)
  end

  test "rejects a stale draft even if the caller learns the new revision number" do
    registry = start_registry()
    assert {:ok, first, 1} = Registry.open_draft(registry, @admin)
    assert {:ok, second, 1} = Registry.open_draft(registry, @admin)

    assert {:ok, %Revision{number: 2}} =
             Registry.publish(registry, first, @admin, expected_revision: 1)

    assert {:error, {:revision_conflict, 2}} =
             Registry.publish(registry, second, @admin, expected_revision: 1)

    assert {:error, :draft_base_changed} =
             Registry.publish(registry, second, @admin, expected_revision: 2)

    assert {:ok, %{base_revision: 1}} = Registry.get_draft(registry, second, @admin)
  end

  test "imports a declarative package in one authorized edit" do
    registry = start_registry(definition: Definition.add_capability(seed(), capability()))
    assert {:ok, draft, 1} = Registry.open_draft(registry, @admin)
    first = Capability.to_map(capability(id: "appointments.book"))
    second = Capability.to_map(capability(id: "appointments.find"))

    assert {:error, {:duplicate_capability, @reference}} =
             Registry.include_capabilities(registry, draft, [first, capability()], @admin)

    assert {:ok, %{definition: %{capabilities: unchanged}}} =
             Registry.get_draft(registry, draft, @admin)

    assert Map.keys(unchanged) == [@reference]
    assert :ok = Registry.include_capabilities(registry, draft, [first, second], @admin)

    assert {:ok, %Revision{bundle: %{catalog: catalog}, audit: audit}} =
             Registry.publish(registry, draft, @admin, expected_revision: 1)

    assert Enum.map(catalog, & &1.id) == [
             "animals.report",
             "appointments.book",
             "appointments.find"
           ]

    assert List.last(audit["events"])["action"] == "include_capabilities"
  end

  test "an edit to definition data cannot bypass the permission to lift a revocation" do
    initial = Definition.add_capability(seed(), capability())
    registry = start_registry(definition: initial)
    assert {:ok, first, 1} = Registry.open_draft(registry, @admin)
    assert :ok = Registry.disable_capability(registry, first, @reference, @admin)

    assert {:ok, %Revision{number: 2}} =
             Registry.publish(registry, first, @admin, expected_revision: 1)

    assert {:ok, second, 2} = Registry.open_draft(registry, @admin)
    assert :ok = Registry.replace_definition(registry, second, initial, @admin)

    assert {:ok, %Revision{number: 3}} =
             Registry.publish(registry, second, @admin, expected_revision: 2)

    assert [%Capability{status: :disabled}] = Registry.list_capabilities(registry)

    assert {:ok, third, 3} = Registry.open_draft(registry, @admin)
    assert :ok = Registry.enable_capability(registry, third, @reference, @admin)

    assert {:ok, %Revision{number: 4}} =
             Registry.publish(registry, third, @admin, expected_revision: 3)

    assert [%Capability{status: :active}] = Registry.list_capabilities(registry)
  end

  test "returns stable errors when an administration or validation callback raises" do
    authorize = fn
      :raise, _, _ -> raise "invalid context"
      @admin, _, _ -> {:ok, "admin-42"}
    end

    validate = fn
      %Revision{number: 1} -> :ok
      %Revision{number: 2} -> raise "invalid publication"
    end

    registry = start_registry(authorization: authorize, validate: validate)
    assert {:error, :invalid_administration_decision} = Registry.open_draft(registry, :raise)
    assert {:ok, draft, 1} = Registry.open_draft(registry, @admin)

    assert {:error, :invalid_revision_validation} =
             Registry.publish(registry, draft, @admin, expected_revision: 1)

    assert %Revision{number: 1} = Registry.snapshot(registry)
    assert {:ok, %{base_revision: 1}} = Registry.get_draft(registry, draft, @admin)
  end

  test "checks contract version changes even after a capability was removed" do
    registry = start_registry(definition: Definition.add_capability(seed(), capability()))
    assert {:ok, first, 1} = Registry.open_draft(registry, @admin)
    assert :ok = Registry.replace_definition(registry, first, seed(), @admin)

    assert {:ok, %Revision{number: 2}} =
             Registry.publish(registry, first, @admin, expected_revision: 1)

    assert {:ok, second, 2} = Registry.open_draft(registry, @admin)

    assert :ok =
             Registry.add_capability(
               registry,
               second,
               capability(input_schema: %{type: "string"}),
               @admin
             )

    assert {:error, {:contract_version_required, @reference}} =
             Registry.publish(registry, second, @admin, expected_revision: 2)

    assert Registry.snapshot(registry).number == 2

    assert :ok =
             Registry.replace_definition(
               registry,
               second,
               Definition.add_capability(seed(), capability(version: "2.0")),
               @admin
             )

    assert {:ok, %Revision{number: 3}} =
             Registry.publish(registry, second, @admin, expected_revision: 2)

    assert {:ok, %Revision{definition: %{capabilities: %{@reference => %Capability{}}}}} =
             Registry.revision(registry, 1)

    assert [%{version: "2.0"}] = Registry.list_capabilities(registry)
  end

  test "validates the full proposal and keeps the previous revision when a commit fails" do
    table = Store.ETS.new()
    registry = start_registry(store: {ReadOnlyAfterBootstrap, table})
    assert {:ok, draft, 1} = Registry.open_draft(registry, @admin)
    assert :ok = Registry.add_capability(registry, draft, capability(input_schema: nil), @admin)

    assert {:error, {:invalid_definition, _}} =
             Registry.publish(registry, draft, @admin, expected_revision: 1)

    assert :ok =
             Registry.update_capability(
               registry,
               draft,
               @reference,
               %{input_schema: %{type: "object"}},
               @admin
             )

    assert {:error, :read_only} = Registry.publish(registry, draft, @admin, expected_revision: 1)
    assert [%Revision{number: 1}] = Registry.history(registry)
    assert {:ok, _} = Registry.get_draft(registry, draft, @admin)
  end

  @tag :tmp_dir
  test "rebuilds the publication history from disk and preserves revocation on rollback", %{
    tmp_dir: dir
  } do
    definition = Definition.add_capability(seed(), capability())
    store = {Store.File, directory: dir}
    registry = start_registry(definition: definition, store: store)

    assert {:ok, %{number: 2}} =
             edit(registry, &Registry.disable_capability(&1, &2, @reference, @admin))

    assert [%Capability{status: :disabled}] = Registry.list_capabilities(registry)

    assert {:ok, %{number: 3}} =
             edit(registry, &Registry.retire_capability(&1, &2, @reference, @admin))

    assert [%Capability{status: :disabled}] = Registry.list_capabilities(registry)
    assert :ok = stop_supervised(Registry)

    registry = start_registry(store: store)
    assert [1, 2, 3] == Enum.map(Registry.history(registry), & &1.number)
    assert [%Capability{status: :disabled}] = Registry.list_capabilities(registry)
    assert {:error, :forbidden} = Registry.rollback(registry, 1, @editor, expected_revision: 3)

    assert {:ok, %Revision{number: 4, audit: %{"action" => "rollback", "source_revision" => 1}}} =
             Registry.rollback(registry, 1, @admin, expected_revision: 3)

    assert [%Capability{status: :disabled}] = Registry.list_capabilities(registry)

    assert {:ok, %{number: 5}} =
             edit(registry, &Registry.enable_capability(&1, &2, @reference, @admin))

    assert [%Capability{status: :active}] = Registry.list_capabilities(registry)

    assert {:ok, %{number: 6}} =
             edit(registry, &Registry.retire_capability(&1, &2, @reference, @admin))

    assert [%Capability{status: :retired}] = Registry.list_capabilities(registry)
  end

  @tag :tmp_dir
  test "both stores allow only one concurrent writer with the same revision", %{tmp_dir: dir} do
    for store <- [{Store.ETS, Store.ETS.new()}, {Store.File, directory: dir}] do
      first = start_registry([store: store], :first_writer)
      second = start_registry([store: store], :second_writer)
      assert {:ok, first_draft, 1} = Registry.open_draft(first, @admin)
      assert {:ok, second_draft, 1} = Registry.open_draft(second, @admin)

      results =
        [{first, first_draft}, {second, second_draft}]
        |> Task.async_stream(fn {registry, draft} ->
          Registry.publish(registry, draft, @admin, expected_revision: 1)
        end)
        |> Enum.map(fn {:ok, result} -> result end)

      assert Enum.count(results, &match?({:ok, %Revision{number: 2}}, &1)) == 1
      assert Enum.count(results, &match?({:error, {:revision_conflict, 2}}, &1)) == 1
      assert :ok = stop_supervised(:first_writer)
      assert :ok = stop_supervised(:second_writer)
    end
  end

  test "holds a publication until the attached gateway is ready" do
    registry = start_registry(gateway: :missing_registry_gateway)
    assert Registry.gateway(registry) == :missing_registry_gateway
    assert {:ok, draft, 1} = Registry.open_draft(registry, @admin)

    assert {:error, :gateway_unavailable} =
             Registry.publish(registry, draft, @admin, expected_revision: 1)

    assert [%Revision{number: 1}] = Registry.history(registry)
  end

  defp start_registry(options \\ [], id \\ Registry) do
    defaults = [definition: seed(), authorization: {Policy, :local}, clock: fn -> @clock end]
    start_supervised!({Registry, Keyword.merge(defaults, options)}, id: id)
  end

  defp edit(registry, change) do
    with {:ok, draft, base} <- Registry.open_draft(registry, @admin),
         :ok <- change.(registry, draft) do
      Registry.publish(registry, draft, @admin, expected_revision: base)
    end
  end

  defp seed, do: Definition.new(identity: "https://animalia.example", name: "Animalia")

  defp capability(options \\ []) do
    defaults = [
      id: "animals.report",
      version: "1.0",
      status: :active,
      visibility: :public,
      input_schema: %{type: "object"},
      output_schema: %{type: "object"},
      governance: %{purposes: ["animal_welfare"], relation: "volunteer"},
      binding: %{type: "local", handler: "report"}
    ]

    Capability.new(Keyword.merge(defaults, options))
  end
end
