defmodule ExGIP.ServiceDefinitionTest do
  use ExUnit.Case, async: true

  alias ExGIP.Contract
  alias ExGIP.Service.{Capability, Definition}

  defmodule Animalia do
    use ExGIP.Service

    identity("https://animalia.example", name: "Animalia")
    description("Animal welfare service")
    domains([:animals])
    expose(:rest)
    expose(:mcp, mode: :kinetic, adapter: __MODULE__)

    capability "animals.report" do
      input(%{type: "object"})

      governance do
        purpose(:animal_welfare)
        relation(:community)
        effect(:report_created)
      end

      language do
        canonical("REPORT ANIMAL")
        aliases(["REPORT STRAY"])
        example("REPORT ANIMAL")
      end

      handler(:report)
    end

    defp report(request, resources, _context),
      do: {:ok, %{"capability" => request["capability"]}, resources}
  end

  defmodule Manual do
    use ExGIP.Service

    identity("https://manual.example")

    capability("animals.search",
      input: %{"type" => "object"},
      purpose: :search,
      relation: :community
    )

    def execute(request, resources, _context), do: {:ok, request, resources}
  end

  defmodule Package do
    def capabilities,
      do: [
        %{
          id: "animals.search",
          version: "2.0",
          input_schema: %{"type" => "object"},
          output_schema: %{"type" => "object"},
          governance: %{"purposes" => ["search"], "relation" => "community"},
          binding: %{"type" => "local", "handler" => "search"},
          status: :active
        }
      ]
  end

  test "DSL and JSON definitions use the same validated contracts and no adapter modules" do
    definition = Animalia.definition()
    assert definition.domains == ["animals"]

    assert definition.interfaces == [
             %{"protocol" => "rest"},
             %{"protocol" => "mcp", "mode" => "kinetic", "path" => "/mcp"}
           ]

    assert definition.capabilities["animals.report@1.0"].binding ==
             %{"type" => "local", "handler" => "animals.report@1.0"}

    assert {:ok, bytes} = Definition.encode(definition)
    refute bytes =~ "Elixir."
    assert {:ok, ^definition} = Definition.decode(bytes)
    assert {:ok, projection} = Definition.compile(definition)
    assert projection.manifest == Animalia.manifest()
    assert projection.public_manifest == projection.manifest
    assert projection.schemas == Animalia.schemas()
    assert [{:rest, []}, {:mcp, [mode: :kinetic, path: "/mcp"]}] = projection.interfaces
    assert [%{language: %{canonical: "REPORT ANIMAL"}}] = projection.catalog
  end

  test "registered DSL bindings preserve the actual request through handler reuse" do
    request = %{"capability" => "animals.report@2.0"}
    assert Animalia.execute(request, %{}, nil) == {:error, :unknown_capability}

    assert Animalia.__ex_gip_execute_binding__("animals.report@1.0", request, %{}, nil) ==
             {:ok, request, %{}}

    assert Animalia.__ex_gip_execute_binding__("animals.missing@1.0", request, %{}, nil) ==
             {:error, :unknown_capability}

    assert Manual.definition().capabilities["animals.search@1.0"].binding["handler"] ==
             "animals.search@1.0"

    assert Manual.__ex_gip_execute_binding__("animals.search@1.0", request, %{}, nil) ==
             {:ok, request, %{}}
  end

  test "programmatic construction composes packages and assigns root schema IDs" do
    definition =
      Definition.new(identity: "https://new-animalia.example", metadata: %{environment: "test"})
      |> Definition.include(Package)
      |> Definition.expose(:mcp, mode: :kinetic)
      |> Definition.expose(:mcp, mode: :standard)
      |> Definition.expose(:openapi)

    assert definition.metadata == %{"environment" => "test"}
    assert Map.has_key?(definition.capabilities, "animals.search@2.0")
    assert {:ok, projection} = Definition.compile(definition)
    refute projection.public_manifest
    assert [{:mcp, kinetic}, {:mcp, standard}, {:rest, []}] = projection.interfaces
    assert kinetic[:path] == "/mcp/kinetic"
    assert standard[:path] == "/mcp"

    assert [operation] = projection.catalog
    input_id = "https://new-animalia.example/schemas/animals.search/2.0/input.schema.json"
    assert operation.input_schema["$id"] == input_id
    assert :ok = Contract.validate(Contract.new(projection.schemas), input_id, %{})

    assert_raise ArgumentError, "duplicate capability animals.search@2.0", fn ->
      Definition.include(definition, Package)
    end
  end

  test "draft, retired and disabled capabilities have distinct visibility" do
    definition = Animalia.definition()
    draft = Capability.new(id: "animals.draft", version: "1.0")
    definition = Definition.add_capability(definition, draft)

    assert {:ok, retired} =
             Definition.update_capability(definition, "animals.report@1.0", status: :retired)

    assert {:ok, bundle} = Definition.compile(retired)
    assert bundle.catalog == []
    assert bundle.manifest == nil
    assert bundle.all_schemas == Animalia.schemas()

    assert {:ok, disabled} =
             Definition.update_capability(definition, "animals.report@1.0", status: :disabled)

    assert {:ok, %{all_schemas: [_ | _], schemas: []}} = Definition.compile(disabled)

    assert {:ok, invalid} =
             Definition.update_capability(definition, "animals.draft@1.0", status: :active)

    assert {:error, {:invalid_definition, _reason}} = Definition.compile(invalid)

    assert {:error, :unknown_capability} =
             Definition.update_capability(definition, "missing@1.0", %{})
  end

  test "presentation changes keep contracts while bindings and schemas are versioned" do
    original = Animalia.definition().capabilities["animals.report@1.0"]

    assert {:ok, updated} =
             Capability.update(original,
               description: "Report an injured or lost animal",
               visibility: :private,
               language: %{canonical: "REPORT ANIMAL", aliases: ["REQUEST ANIMAL RESCUE"]},
               input_schema: %{"type" => "object"}
             )

    assert Capability.contract(original) == Capability.contract(updated)

    assert {:ok, changed} =
             Capability.update(updated, binding: %{"type" => "local", "handler" => "another"})

    refute Capability.contract(original) == Capability.contract(changed)
    assert {:error, {:invalid_capability, _}} = Capability.update(original, version: "2.0")

    effects = Map.put(updated.governance, "effects", ["report_created", "notify_rescue"])
    assert {:ok, changed_effects} = Capability.update(updated, governance: effects)
    refute Capability.contract(original) == Capability.contract(changed_effects)
  end

  test "invalid references, colliding mounts and executable values are rejected" do
    assert {:error, :duplicate_key} = Definition.decode(~s({"identity":"a","identity":"b"}))
    assert {:error, {:invalid_definition, _}} = Definition.from_map(%{"unrecognized" => 1})

    assert {:error, {:invalid_definition, _}} =
             Definition.from_map(%{identity: "animalia", metadata: %{module: Animalia}})

    assert {:error, {:invalid_capability, _}} =
             Capability.from_map(%{
               id: "animals.test",
               version: "1.0",
               binding: %{type: "local", handler: fn -> :ok end}
             })

    assert {:error, {:invalid_capability, _}} =
             Capability.from_map(%{id: "invalid/id", version: "1.0"})

    definition = Animalia.definition()

    assert_raise ArgumentError, "service interfaces must have distinct routes", fn ->
      Definition.expose(definition, :mcp, mode: :standard)
    end

    assert_raise ArgumentError, ~r/outside reserved routes/, fn ->
      Definition.expose(definition, :mcp, mode: :standard, path: "/api/tools")
    end

    assert {:ok, incompatible} =
             Definition.update_capability(definition, "animals.report@1.0",
               input_schema: %{"$id" => "https://elsewhere.example/schema", "type" => "object"}
             )

    assert {:error, {:invalid_definition, "expected $id" <> _}} = Definition.compile(incompatible)
  end

  test "retained contracts resolve stable schema IDs and cannot be active through retired schemas" do
    identity = "https://animalia.example"
    [base] = Package.capabilities()
    ref = identity <> "/schemas/animals.search/2.0/input.schema.json"
    dependent = %{base | id: "animals.filter", input_schema: %{"$ref" => ref}}

    definition =
      Definition.new(identity: identity, capabilities: [base, dependent])

    assert {:ok, %{schemas: schemas}} = Definition.compile(definition)
    [first | _] = schemas
    assert :ok = Contract.validate(Contract.new(schemas), first["$id"], %{})

    assert {:ok, retired_schema} =
             Definition.update_capability(definition, "animals.search@2.0", status: :retired)

    assert {:error, {:invalid_definition, _reason}} = Definition.compile(retired_schema)

    assert {:ok, retired} =
             Definition.update_capability(retired_schema, "animals.filter@2.0", status: :retired)

    assert {:ok, %{schemas: [], all_schemas: ^schemas}} = Definition.compile(retired)
  end

  test "invalid stored values return errors through the decoding and compilation APIs" do
    assert {:error, :invalid_json} = Definition.decode(<<123, 34, 128, 34, 58, 49, 125>>)
    assert {:error, {:invalid_definition, _}} = Definition.decode(~s({"revision":0}))

    assert {:error, {:invalid_definition, _}} =
             Definition.from_map(
               identity: "https://animals.example",
               domains: ["animals" | :invalid]
             )

    assert {:error, {:invalid_definition, _}} =
             Definition.from_map(%{
               identity: "https://animals.example",
               capabilities: %{"wrong-key" => hd(Package.capabilities())}
             })

    definition = Animalia.definition()
    invalid = %{definition | capabilities: %{"animals.report@1.0" => fn -> :ok end}}
    assert {:error, {:invalid_definition, _}} = Definition.compile(invalid)
    assert {:error, {:invalid_definition, _}} = Definition.encode(invalid)
  end
end
