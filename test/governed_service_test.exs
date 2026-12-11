defmodule ExGIP.GovernedServiceTest do
  use ExUnit.Case, async: true

  alias ExGIP.{Request, Service, Wire}
  alias ExGIP.Service.{Card, CardPlug, Discovery, Runtime}

  @peer "https://identity.example"
  @origin "https://intake.example"
  @relation %{"id" => "trusted.reporter", "generation" => 1}
  @manifest "/services/.well-known/gip-manifest"

  defmodule Intake do
    use Service
    @behaviour ExGIP.Governance

    identity("https://intake.example", name: "Intake")
    description("Request intake")
    domains([:community])
    endpoint("https://intake.example/services/gip")
    expose(:gip)
    expose(:openapi)
    expose(:websocket)
    expose(:mcp, mode: :standard)

    governance do
      purpose(:report)
      relation(:reporter)
    end

    capability "report.submit" do
      input(%{type: "object", properties: %{title: %{type: "string"}}, required: ["title"]})
      output(%{type: "object", properties: %{number: %{type: "integer"}}, required: ["number"]})

      language do
        canonical("SUBMIT REPORT")
        aliases(["SEND REPORT"])
        example("SUBMIT REPORT WITH: TITLE=\"Bridge\"")
      end

      governance do
        approval(:required)
        effect(:record)
      end

      handler(:submit)
    end

    capability "report.admin" do
      visibility(:private)
      input(%{type: "object"})
      handler(:admin)
    end

    @impl true
    def disclose?(_event, :hide), do: false
    def disclose?(_event, _context), do: true

    @impl true
    def review(_proposal, _context), do: %{"permit" => true}

    defp submit(_request, resources, _) do
      number = Map.get(resources, "number", 0) + 1
      {:ok, %{"number" => number}, Map.put(resources, "number", number)}
    end

    defp admin(_request, resources, _context), do: {:ok, %{}, resources}
  end

  defmodule Auth do
    @behaviour ExGIP.Service.Authorization

    @impl true
    def authenticate(conn, _), do: {:ok, conn.assigns.reporter}

    @impl true
    def principal({:blocked, _}, _), do: {:error, :blocked}
    def principal({_role, account}, _), do: {:ok, account}

    @impl true
    def authorize({:admin, _}, _, _, _), do: :ok
    def authorize({:submit_only, _}, :status, _, _), do: {:error, :forbidden}
    def authorize(_subject, _action, %{visibility: :public}, _), do: :ok
    def authorize(_subject, _action, _cap, _), do: {:error, :forbidden}

    @impl true
    def proposal(_, _, :no_binding), do: {:error, :no_binding}

    def proposal(_, _, _) do
      {:ok,
       %{
         from: "https://identity.example",
         purpose: "report",
         relation: %{"id" => "trusted.reporter", "generation" => 1}
       }}
    end
  end

  defmodule Legacy do
    defdelegate identity(), to: Intake
    defdelegate manifest(), to: Intake
    defdelegate schemas(), to: Intake
  end

  defmodule CallerOnly do
    def identity, do: "https://discovery-client.example"
    def manifest, do: nil
    def schemas, do: []
  end

  setup do
    {key, secret} = :crypto.generate_key(:eddsa, :ed25519)
    opts = [secret: :crypto.strong_rand_bytes(32), peers: %{@peer => key}]
    start_supervised!({ExGIP.Node, {Intake, opts}})

    assert :ok =
             ExGIP.put_relation(
               Intake,
               Map.merge(@relation, %{
                 "kind" => "reporter",
                 "state" => "active",
                 "parties" => [@origin, @peer]
               })
             )

    %{runtime: [service: Intake, authorization: Auth], peer_secret: secret}
  end

  test "card, manifest and contracts are served from matched public declarations" do
    opts = [service: Intake, mount: "/services", manifest: @manifest, type: "platform"]
    config = CardPlug.init(opts)
    conn = CardPlug.call(Plug.Test.conn(:get, Card.path()), config)
    assert conn.status == 200 and conn.halted
    card = JSON.decode!(conn.resp_body)
    assert card["description"] == "Request intake"
    assert card["domains"] == ["community"]
    assert card["type"] == "platform"
    assert [%{"id" => "report.submit"}] = card["capabilities"]

    assert ["/services/gip", "/services/api", "/services/gip/ws", "/services/mcp"] ==
             Enum.map(card["interfaces"], & &1["url"])

    assert [public, private] = Service.catalog(Intake)
    assert public.language.aliases == ["SEND REPORT"]
    assert private.visibility == :private

    assert {:ok, %{"capabilities" => [_, _]}} = ExGIP.manifest(Intake)
    assert {:ok, %{"capabilities" => [visible]} = manifest} = ExGIP.published_manifest(Intake)

    assert CardPlug.call(
             Plug.Test.conn(:get, URI.parse(private.input_schema["$id"]).path),
             config
           ).status == nil

    assert CardPlug.call(Plug.Test.conn(:post, Card.path()), config).status == nil

    get = fn url ->
      case URI.parse(url).path do
        @manifest ->
          {:ok, JSON.encode!(manifest)}

        path ->
          case CardPlug.call(Plug.Test.conn(:get, path), config) do
            %{status: 200, resp_body: body} -> {:ok, body}
            _ -> {:error, :not_found}
          end
      end
    end

    assert {:ok, bundle} = Discovery.fetch(@origin, expected_identity: @origin, get: get)
    refute Map.has_key?(bundle, :revision)

    versioned_get = fn revisions ->
      fn url ->
        {:ok, body} = get.(url)

        case Map.get(revisions, URI.parse(url).path, 3) do
          nil -> {:ok, body}
          revision -> {:ok, body, revision}
        end
      end
    end

    assert {:ok, %{revision: 3}} = Discovery.fetch(@origin, get: versioned_get.(%{}))

    for revisions <- [
          %{@manifest => 4},
          %{URI.parse(visible["input"]).path => 4},
          %{@manifest => nil},
          %{Card.path() => nil}
        ] do
      assert {:error, :service_revision_changed} =
               Discovery.fetch(@origin, get: versioned_get.(revisions))
    end

    assert {:error, :invalid_service_revision} =
             Discovery.fetch(@origin, get: versioned_get.(%{Card.path() => 0}))

    assert Enum.sort(Enum.map(bundle.schemas, & &1["$id"])) ==
             Enum.sort([visible["input"], visible["output"]])

    assert Enum.at(bundle.interfaces, 2)["url"] == "wss://intake.example/services/gip/ws"
    assert Enum.at(bundle.interfaces, 1)["schema"] == @origin <> "/services/api/openapi.json"

    assert {:error, :identity_mismatch} =
             Discovery.fetch(@origin, expected_identity: @peer, get: get)

    assert {:error, :too_many_schemas} =
             Discovery.fetch(@origin, get: get, max_schema_documents: 1)

    assert {:error, :invalid_origin} = Discovery.fetch("http://intake.example", get: get)

    for port <- [0, 65_536] do
      assert {:error, :invalid_origin} =
               Discovery.fetch("#{@origin}:#{port}",
                 get: fn _ -> flunk("invalid origin sent a request") end
               )
    end
  end

  test "discovery rejects untrusted contract origins and inconsistent advertisements" do
    card = Card.build(Intake, manifest: @manifest)
    manifest = Service.public_manifest(Intake)

    request = fn document, pinned ->
      Discovery.fetch(@origin,
        get: fn url ->
          case URI.parse(url).path do
            "/.well-known/gip-service.json" -> {:ok, JSON.encode!(document)}
            @manifest -> {:ok, JSON.encode!(pinned)}
            _ -> {:ok, ~s({"$id":"https://unrelated.example/schema"})}
          end
        end
      )
    end

    assert {:error, :untrusted_contract_origin} =
             request.(%{card | "manifest" => @peer <> @manifest}, manifest)

    assert {:error, :capability_mismatch} =
             request.(
               %{
                 card
                 | "capabilities" => [
                     %{"id" => "unrelated", "version" => "1.0", "description" => "Example"}
                   ]
               },
               manifest
             )

    assert {:error, :schema_id_mismatch} = request.(card, manifest)

    assert {:error, :invalid_service_card} =
             request.(%{card | "manifest" => "#{@origin}:0#{@manifest}"}, manifest)

    assert {:error, :invalid_service_card} =
             Card.validate(%{
               card
               | "capabilities" =>
                   card["capabilities"] ++
                     [
                       %{
                         "id" => "report.submit",
                         "version" => "1.0",
                         "description" => "Duplicate"
                       }
                     ]
             })

    rest = Enum.at(card["interfaces"], 1)

    assert {:error, :invalid_service_card} =
             Card.validate(%{
               card
               | "interfaces" => [rest, %{rest | "schema" => "/different.json"}]
             })
  end

  test "card defaults and legacy service modules remain usable with explicit deployment interfaces" do
    assert Card.build(Intake)["manifest"] == "/.well-known/gip-manifest"
    interfaces = [%{"protocol" => "gip", "transport" => "https", "url" => "/gip"}]
    assert [_, _] = Card.build(Legacy, interfaces: interfaces)["capabilities"]

    assert Card.build(CallerOnly, interfaces: interfaces, manifest: "/protected-manifest")[
             "capabilities"
           ] == []

    assert Service.public_manifest(CallerOnly) == nil

    assert_raise ArgumentError, ~r/explicit manifest URL/, fn ->
      Card.build(CallerOnly, interfaces: interfaces)
    end

    assert_raise ArgumentError, ~r/invalid GIP Service Card/, fn -> Card.build(Legacy) end
    assert {:error, :invalid_service_card} = Card.validate(%{"interfaces" => interfaces})

    assert [{:rest, []}, {:mcp, options}] =
             Service.normalize_interfaces!([:openapi, {:mcp, Auth}])

    assert options[:mode] == :kinetic

    for {definitions, message} <- [
          {"expose :openapi\nexpose :rest", "declare each interface"},
          {"expose :mcp, mode: :kinetic", "MCP requires"},
          {"expose :unknown", "invalid service interface"},
          {"domains [:animals, :animals]", "distinct non-empty strings"},
          {"domains :animals", "distinct non-empty strings"},
          {"capability \"public\", input: %{type: \"object\"}, visibility: :shared",
           "visibility must be"},
          {"capability \"public\" do\ninput %{type: \"object\"}\nlanguage do\ninvalid\nend\nend",
           "unknown GIP declaration"}
        ] do
      assert_raise CompileError, ~r/#{message}/, fn ->
        Code.compile_string("""
        defmodule ExGIP.GovernedServiceTest.Invalid do
          use ExGIP.Service, id: "https://invalid.example"
          governance do
            purpose :example
            relation :example
          end
          #{definitions}
        end
        """)
      end
    end
  end

  test "discovery preserves transport errors and rejects schema sets that cannot be pinned" do
    card = Card.build(Intake)
    manifest = Service.public_manifest(Intake)
    docs = %{Card.path() => card, card["manifest"] => manifest}

    get = fn url ->
      case Map.fetch(docs, URI.parse(url).path) do
        {:ok, document} -> {:ok, JSON.encode!(document)}
        :error -> {:error, :missing_schema}
      end
    end

    assert {:error, :invalid_origin} = Discovery.fetch(nil)
    assert {:error, :missing_schema} = Discovery.fetch(@origin, get: get)

    assert {:error, :invalid_document} =
             Discovery.fetch(@origin, get: get, max_document_bytes: 10)

    get_invalid = fn url ->
      case get.(url) do
        {:error, :missing_schema} ->
          {:ok, JSON.encode!(%{"$id" => url, "$ref" => "https://unlisted.example/schema"})}

        result ->
          result
      end
    end

    assert {:error, :invalid_contract} = Discovery.fetch(@origin, get: get_invalid)

    assert_raise ArgumentError, ~r/invalid GIP Service Card/, fn ->
      Card.build(Intake,
        interfaces: [%{"protocol" => "gip", "transport" => "https", "url" => "https://:443/path"}]
      )
    end
  end

  @tag capture_log: true
  test "default discovery verifies HTTPS, bounds documents and refuses redirects" do
    card = Card.build(Intake)
    manifest = Service.public_manifest(Intake)
    public = List.first(Service.catalog(Intake))

    handler = fn conn ->
      origin = "https://#{conn.host}:#{conn.port}"
      rewrite = fn url -> origin <> URI.parse(url).path end

      case conn.request_path do
        "/.well-known/gip-service.json" ->
          send_json(conn, card)

        "/.well-known/gip-manifest" ->
          published =
            Enum.map(manifest["capabilities"], fn capability ->
              capability |> Map.update!("input", rewrite) |> Map.update!("output", rewrite)
            end)

          send_json(conn, %{manifest | "capabilities" => published})

        path ->
          schema =
            Enum.find(
              [public.input_schema, public.output_schema],
              &(URI.parse(&1["$id"]).path == path)
            )

          send_json(conn, Map.update!(schema, "$id", rewrite))
      end
    end

    {url, tls} = https_server(handler)
    assert {:error, {:connection, _}} = Discovery.fetch(url)
    assert {:ok, bundle} = Discovery.fetch(url, transport_opts: tls)
    assert length(bundle.schemas) == 2

    marker = :atomics.new(1, [])

    {versioned, versioned_tls} =
      https_server(fn conn ->
        header =
          case :atomics.get(marker, 1) do
            0 -> "7"
            1 -> "7, 8"
            2 -> "unset"
          end

        conn |> Plug.Conn.put_resp_header("x-gip-service-revision", header) |> handler.()
      end)

    assert {:ok, %{revision: 7}} = Discovery.fetch(versioned, transport_opts: versioned_tls)

    for malformed <- [1, 2] do
      :ok = :atomics.put(marker, 1, malformed)

      assert {:error, :invalid_service_revision} =
               Discovery.fetch(versioned, transport_opts: versioned_tls)
    end

    assert {:error, :response_too_large} =
             Discovery.fetch(url, transport_opts: tls, max_document_bytes: 16)

    {redirect, tls} =
      https_server(fn conn ->
        conn
        |> Plug.Conn.put_resp_header("location", url <> Card.path())
        |> Plug.Conn.send_resp(307, "")
      end)

    assert {:error, {:http_status, 307}} = Discovery.fetch(redirect, transport_opts: tls)

    assert_raise ArgumentError, ~r/remote bundle cannot use the local GIP identity/, fn ->
      ExGIP.Node.init({Intake, [imports: [bundle]]})
    end

    start_supervised!(
      {ExGIP.Node,
       {CallerOnly,
        [
          name: :discovered_contracts,
          adapter: Intake,
          secret: :crypto.strong_rand_bytes(32),
          imports: [bundle],
          worker: true
        ]}}
    )
  end

  test "review, retries and a signed native request with the same ID use their proper scopes", %{
    runtime: runtime,
    peer_secret: secret
  } do
    access = {:reporter, "tenant-a/alice"}
    other = {:reporter, "tenant-a/bob"}
    report = %{"title" => "Bridge"}
    assert [%{id: "report.submit"}] = Runtime.capabilities(runtime, access)
    assert length(Runtime.capabilities(runtime, {:admin, "admin"})) == 2

    assert {:error, :forbidden} =
             Runtime.submit(runtime, access, "report.admin", "1.0", %{}, "report-1")

    assert {:error, :invalid_contract} =
             Runtime.submit(runtime, access, "report.submit", "1.0", %{}, "report-1")

    assert {:error, :invalid_request} =
             Runtime.submit(runtime, access, "report.submit", "1.0", report, "*")

    assert {:error, :forbidden} =
             Runtime.submit(
               runtime,
               {:blocked, "alice"},
               "report.submit",
               "1.0",
               report,
               "report-1"
             )

    assert {:error, :forbidden} =
             Runtime.submit(
               Keyword.put(runtime, :context, :no_binding),
               access,
               "report.submit",
               "1.0",
               report,
               "report-1"
             )

    assert {:ok, %{"status" => "awaiting_approval", "sequence" => 2}} =
             Runtime.submit(runtime, access, "report.submit", "1.0", report, "report-1")

    assert [%ExGIP.Handle{peer: local_scope, id: "report-1"}] = ExGIP.pending(Intake)
    assert {:error, :unknown_event} = ExGIP.send_event(Intake, local_scope, "report-1", 2)

    assert {:error, :id_conflict} =
             Runtime.submit(runtime, access, "report.submit", "1.0", %{}, "report-1")

    assert {:error, :unknown_request} = Runtime.status(runtime, other, "report-1")

    assert {:error, :forbidden} =
             Runtime.status(runtime, {:submit_only, "tenant-a/alice"}, "report-1")

    raw =
      Request.new(
        from: @peer,
        to: @origin,
        id: "report-1",
        capability: "report.submit@1.0",
        relation: @relation,
        purpose: "report",
        input: report,
        expires_at: DateTime.add(DateTime.utc_now(), 60)
      )
      |> Request.encode()

    assert {:ok, :accepted} = ExGIP.dispatch(Intake, raw |> Wire.sign(secret) |> Wire.pack())
    assert {:ok, %{"status" => "received"}} = ExGIP.status(Intake, :inbound, @peer, "report-1")

    assert :ok =
             Runtime.put_review(runtime, access, "report-1", %{
               "permit" => true,
               "approval" => "approved"
             })

    results =
      1..8
      |> Task.async_stream(fn _ ->
        Runtime.submit(runtime, access, "report.submit", "1.0", report, "report-1")
      end)
      |> Enum.map(fn {:ok, result} -> result end)

    assert [
             {:ok, %{"status" => "completed", "output" => %{"number" => 1}, "sequence" => 4}} =
               completed
           ] = Enum.uniq(results)

    assert completed == Runtime.status(runtime, access, "report-1")

    assert {:ok, %{"request_id" => "report-1", "status" => "received", "sequence" => 1}} ==
             Runtime.submit(
               runtime,
               {:submit_only, "tenant-a/alice"},
               "report.submit",
               "1.0",
               report,
               "report-1"
             )

    assert {:ok, %{"status" => "awaiting_approval"}} = ExGIP.advance(Intake, @peer, "report-1")

    assert completed ==
             Runtime.submit(
               Keyword.put(runtime, :context, :no_binding),
               access,
               "report.submit",
               "1.0",
               report,
               "report-1"
             )
  end

  defp send_json(conn, document) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(200, JSON.encode!(document))
  end

  defp https_server(handler) do
    options = [digest: :sha256, key: {:rsa, 2048, 65_537}]
    root = :public_key.pkix_test_root_cert(~c"ExGIP discovery test CA", options)
    san = {:Extension, {2, 5, 29, 17}, false, [{:iPAddress, <<127, 0, 0, 1>>}]}
    cert = :public_key.pkix_test_data(%{root: root, peer: [extensions: [san]] ++ options})

    spec =
      Supervisor.child_spec(
        {Bandit,
         scheme: :https,
         plug: fn conn, _opts -> handler.(conn) end,
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false,
         thousand_island_options: [transport_options: [cert: cert[:cert], key: cert[:key]]]},
        id: make_ref()
      )

    {:ok, {{127, 0, 0, 1}, port}} = spec |> start_supervised!() |> ExGIP.HTTP.address()
    {"https://127.0.0.1:#{port}", [cacerts: [root.cert]]}
  end
end
