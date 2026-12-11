defmodule ExGIP.ServiceTest do
  use ExUnit.Case, async: true

  alias ExGIP.{Contract, Service}

  defmodule SearchInput do
    @behaviour ExGIP.Schema

    @impl true
    def json_schema do
      %{
        type: :object,
        properties: %{pool_ref: %{type: :string}},
        required: ["pool_ref"],
        additionalProperties: false
      }
    end
  end

  defmodule Beta do
    use ExGIP.Service

    identity("https://beta.example", name: "Beta", type: :organization)
    endpoint("https://beta.example/partner/gip")

    governance do
      purpose(:capacity_planning)
      relation(:resource_partner)
    end

    capability "capacity.search" do
      version("2.0")
      interaction(:query)
      input(SearchInput)
      output(%{type: "object"})

      governance do
        purpose(:audit)
        purpose(:research)
        approval(:conditional)
        evidence(:capacity_proof)
      end

      handler(:search)
    end

    capability "capacity.reserve" do
      input(%{type: "object"})

      governance do
        effect(:reserve)
        effect(:record)
      end

      handler(:reserve)
    end

    defp search(request, resources, context),
      do: {:ok, %{request: request, context: context}, resources}

    defp reserve(_request, resources, _context), do: {:ok, %{}, resources}
  end

  defmodule Alpha do
    use ExGIP.Service, id: "https://alpha.example"
  end

  defmodule CallerPolicy do
    use ExGIP.Service
    @behaviour ExGIP.Governance

    identity("https://caller-policy.example")

    @impl true
    def disclose?(_proposal, _context), do: false
  end

  defmodule KeywordService do
    use ExGIP.Service, id: "https://keyword.example"

    @input %{type: "object"}

    capability("Case:Name",
      purpose: "capacity_planning",
      relation: "resource.partner",
      input: @input,
      output: %{type: "object"}
    )
  end

  test "block DSL compiles its defaults, overrides and provider schemas" do
    manifest = Beta.manifest()
    assert Beta.identity() == "https://beta.example"

    assert manifest["identity"] == %{
             "id" => Beta.identity(),
             "name" => "Beta",
             "type" => "organization"
           }

    assert manifest["endpoint"]["url"] == "https://beta.example/partner/gip"
    assert [query, request] = manifest["capabilities"]

    assert query["id"] == "capacity.search"
    assert query["version"] == "2.0"
    assert query["interaction"] == "query"

    assert query["governance"] == %{
             "purposes" => ["audit", "research"],
             "relation" => "resource_partner",
             "approval" => "conditional",
             "evidence" => ["capacity_proof"],
             "effects" => [],
             "idempotency" => "required"
           }

    assert request["version"] == "1.0"
    assert request["interaction"] == "request"
    assert request["governance"]["effects"] == ["reserve", "record"]
    assert request["governance"]["purposes"] == ["capacity_planning"]

    catalog = Contract.new(Beta.schemas())
    assert :ok = Contract.validate(catalog, query["input"], %{"pool_ref" => "public"})
    assert {:error, :invalid_contract} = Contract.validate(catalog, query["input"], %{})
    assert :ok = Contract.validate(catalog, request["output"], %{})
  end

  test "dispatch uses the full capability ID, staged resources and context" do
    request = %{"capability" => "capacity.search@2.0"}

    assert {:ok, %{request: ^request, context: :context}, %{}} =
             Beta.execute(request, %{}, :context)

    assert {:ok, %{}, %{reservation: :set}} =
             Beta.execute(%{"capability" => "capacity.reserve@1.0"}, %{reservation: :set}, nil)

    assert {:error, :unknown_capability} =
             Beta.execute(%{"capability" => "capacity.search@1.0"}, %{}, nil)
  end

  test "keyword forms use the same schema generation and allow a caller-only declaration" do
    assert Alpha.identity() == "https://alpha.example"
    assert Alpha.manifest() == nil
    assert Alpha.schemas() == []
    assert Alpha.execute(%{}, %{}, nil) == {:error, :unknown_capability}
    assert CallerPolicy.execute(%{}, %{}, nil) == {:error, :unknown_capability}

    manifest = KeywordService.manifest()
    assert manifest["endpoint"]["url"] == "https://keyword.example/gip"
    refute function_exported?(KeywordService, :execute, 3)
    assert [cap] = manifest["capabilities"]
    assert "https://keyword.example/schemas/~" <> _ = cap["input"]
    assert "schemas/~" <> _ = Service.schema_path(String.duplicate("A", 128), "1.0", :input)
    assert "schemas/~" <> _ = Service.schema_path("nul", "1.0", :input)
  end

  test "rejects a missing handler at compilation" do
    assert_raise CompileError, ~r/declare search\/3/, fn ->
      compile("""
      capability "capacity.search" do
        input %{type: "object"}
        handler :search
      end
      """)
    end
  end

  test "rejects mixing generated handlers with a manual dispatcher" do
    assert_raise CompileError, ~r/declare capability handlers or define execute\/3/, fn ->
      compile("""
      capability "capacity.search" do
        input %{type: "object"}
        handler :search
      end
      defp search(_request, resources, _context), do: {:ok, %{}, resources}
      def execute(_request, _resources, _context), do: {:error, :unknown_capability}
      """)
    end
  end

  test "rejects unknown declaration fields and unsafe schema identifiers" do
    assert_raise CompileError, ~r/unknown GIP declaration/, fn ->
      compile("""
      capability "capacity.search" do
        unrecognized :value
      end
      """)
    end

    assert_raise CompileError, ~r/expected \$id/, fn ->
      compile("""
      capability "capacity.search" do
        input %{"$id" => "https://external.example/schema"}
      end
      """)
    end

    assert_raise CompileError, ~r/invalid capability/, fn ->
      compile("""
      capability "../../outside" do
        input %{type: "object"}
      end
      """)
    end
  end

  test "rejects undeclared schema providers, duplicate semantic keys and duplicate versions" do
    assert_raise CompileError, ~r/json_schema\/0/, fn ->
      compile("""
      capability "capacity.search" do
        input Map
      end
      """)
    end

    assert_raise CompileError, ~r/JSON objects with unique keys/, fn ->
      compile("""
      capability "capacity.search" do
        input %{"type" => "object", :type => :array}
      end
      """)
    end

    assert_raise CompileError, ~r/duplicate capability version/, fn ->
      compile("""
      capability "capacity.search" do
        input %{type: "object"}
      end
      capability "capacity.search" do
        input %{type: "object"}
      end
      """)
    end
  end

  test "query effects and undeclared relation or purpose fail closed" do
    assert_raise CompileError, ~r/invalid capability/, fn ->
      compile("""
      capability "capacity.search" do
        input %{type: "object"}
        interaction :query
        governance do
          effect :write
        end
      end
      """)
    end

    assert_raise CompileError, ~r/key :relation/, fn ->
      Code.compile_string("""
      defmodule ExGIP.ServiceTest.NoRelation do
        use ExGIP.Service, id: "https://norules.example"
        capability "capacity.search", input: %{type: "object"}, purpose: "read"
      end
      """)
    end

    assert_raise CompileError, ~r/declare either :purpose or :purposes/, fn ->
      Code.compile_string("""
      defmodule ExGIP.ServiceTest.NoPurpose do
        use ExGIP.Service, id: "https://norules.example"
        capability "capacity.search", input: %{type: "object"}, relation: "partner"
      end
      """)
    end
  end

  test "an endpoint declared for a custom binding must be a public absolute URI" do
    assert_raise CompileError, ~r/absolute URI without credentials/, fn ->
      compile("""
      use ExGIP.Service, id: "https://beta.example", binding: "gip.custom.v1"
      endpoint "private/queue"

      capability "capacity.search", input: %{type: "object"}, purpose: "search", relation: "partner"
      """)
    end
  end

  test "uses compile errors for invalid service endpoints and unknown schema dialects" do
    assert_raise CompileError, ~r/public HTTPS URL without credentials/, fn ->
      compile("""
      endpoint "https://username:secret@invalid.example/gip"
      capability "capacity.search", input: %{type: "object"}
      """)
    end

    assert_raise CompileError, ~r/expected \$schema/, fn ->
      compile("""
      capability "capacity.search" do
        input %{"$schema" => "http://json-schema.org/draft-07/schema"}
      end
      """)
    end
  end

  test "public contracts cannot depend on private payload schemas" do
    assert_raise CompileError,
                 ~r/public payload schemas must resolve within the public catalog/,
                 fn ->
                   compile("""
                   capability "capacity.internal" do
                     visibility :private
                     input %{type: "object"}
                   end

                   capability "capacity.search" do
                     input %{"$ref" => "https://invalid.example/schemas/capacity.internal/1.0/input.schema.json"}
                   end
                   """)
                 end
  end

  defp compile(body) do
    Code.compile_string("""
    defmodule ExGIP.ServiceTest.Invalid do
      use ExGIP.Service, id: "https://invalid.example"

      governance do
        purpose "capacity_planning"
        relation "resource.partner"
      end

      #{body}
    end
    """)
  end
end
