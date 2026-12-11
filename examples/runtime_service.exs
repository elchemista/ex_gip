defmodule ExGIP.RuntimeServiceExample.Animalia do
  @moduledoc "Animalia's first published capability and trusted local handler."
  use ExGIP.Service
  @behaviour ExGIP.Governance

  identity("https://animalia-runtime.example", name: "Animalia")
  description("Reports about animals that need help")
  expose(:rest)
  expose(:mcp)
  expose(:gip)

  capability "animals.report" do
    description("Report an animal in need")
    input(%{type: "object", properties: %{location: %{type: "string"}}, required: ["location"]})

    governance do
      purpose(:animal_welfare)
      relation(:community_member)
      approval(:required)
      effect(:report_created)
    end

    handler(:record_report)
  end

  @doc "Allows the demo gateway to disclose its own outcomes."
  @impl true
  @spec disclose?(ExGIP.document(), term()) :: boolean()
  def disclose?(doc, _context), do: doc["type"] == "outcome"

  @doc "Allows Alice to submit a proposal for human approval."
  @impl true
  @spec review(ExGIP.document(), term()) :: ExGIP.Governance.review()
  def review(proposal, _context), do: %{"permit" => proposal["from"] == "https://alice.example"}

  defp record_report(request, resources, _context) do
    reports = [request["input"] | Map.get(resources, "reports", [])]
    output = %{"reference" => request["capability"], "report_count" => length(reports)}
    {:ok, output, Map.put(resources, "reports", reports)}
  end
end

defmodule ExGIP.RuntimeServiceExample.Authorization do
  @moduledoc "Binds the loopback credential to Alice's local authority."
  @behaviour ExGIP.Service.Authorization

  @doc "Authenticates the demo bearer token."
  @impl true
  @spec authenticate(Plug.Conn.t(), term()) :: {:ok, :alice} | {:error, :unknown_token}
  def authenticate(conn, _context) do
    case Plug.Conn.get_req_header(conn, "authorization") do
      ["Bearer alice-demo"] -> {:ok, :alice}
      _ -> {:error, :unknown_token}
    end
  end

  @doc "Selects Alice's stable principal for request status and retries."
  @impl true
  @spec principal(:alice, term()) :: {:ok, String.t()}
  def principal(:alice, _context), do: {:ok, "alice"}

  @doc "Authorizes Alice to discover and use the demo's public capability."
  @impl true
  @spec authorize(
          :alice,
          ExGIP.Service.Authorization.action(),
          ExGIP.Service.capability(),
          term()
        ) ::
          :ok | {:error, :forbidden}
  def authorize(:alice, _operation, %{visibility: :public}, _context), do: :ok
  def authorize(_, _, _, _), do: {:error, :forbidden}

  @doc "Binds the authenticated identity to an installed relationship and purpose."
  @impl true
  @spec proposal(:alice, ExGIP.Service.capability(), term()) ::
          {:ok, ExGIP.Service.Authorization.proposal()}
  def proposal(:alice, _capability, _context) do
    {:ok,
     %{
       from: "https://alice.example",
       purpose: "animal_welfare",
       relation: %{"id" => "animalia-community", "generation" => 1}
     }}
  end
end

defmodule ExGIP.RuntimeServiceExample.Endpoint do
  @moduledoc "Mounts discovery and the service against a registry with a live catalog."
  use Plug.Router

  alias ExGIP.RuntimeServiceExample.{Authorization, Registry}

  @service [registry: Registry, authorization: Authorization]
  plug(ExGIP.Service.CardPlug, registry: Registry, mount: "/services", service_options: @service)
  plug(:match)
  plug(:dispatch)

  forward("/services", to: ExGIP.ServicePlug, init_opts: @service)
  match(_, do: send_resp(conn, 404, "Not found"))
end

defmodule ExGIP.RuntimeServiceExample do
  @moduledoc "Runs a runtime publication and observes each step over loopback HTTP."
  alias ExGIP.{HTTP, Node}
  alias ExGIP.RuntimeServiceExample.{Animalia, Authorization, Endpoint}
  alias ExGIP.RuntimeServiceExample.Registry, as: AnimaliaRegistry
  alias ExGIP.Service.{Capability, Definition, Registry, Revision, Runtime}

  @headers [{"authorization", "Bearer alice-demo"}]
  @admin :animalia_operator
  @reference "animals.report@1.0"
  @report %{"request_id" => "report-42", "input" => %{"location" => "Como"}}

  @doc "Starts Animalia, publishes revision two and finishes the waiting request from revision one."
  @spec run() :: :ok
  def run do
    {:ok, json} = Definition.encode(Animalia.definition())
    {:ok, %Definition{revision: 1}} = Definition.decode(json)
    IO.puts("La DSL ha prodotto una definizione leggibile come JSON.")

    children = [
      {Node,
       {Animalia,
        secret: :crypto.strong_rand_bytes(32),
        registry: [name: AnimaliaRegistry, authorization: &authorize_admin/3]}},
      Supervisor.child_spec(
        {Bandit, plug: Endpoint, ip: {127, 0, 0, 1}, port: 0, startup_log: false},
        id: Bandit
      )
    ]

    {:ok, supervisor} = Supervisor.start_link(children, strategy: :one_for_one)

    try do
      {Bandit, listener, _, _} = List.keyfind!(Supervisor.which_children(supervisor), Bandit, 0)
      {:ok, {{127, 0, 0, 1}, port}} = HTTP.address(listener)
      base = "http://127.0.0.1:#{port}"
      :ok = install_relation()
      gateway = Process.whereis(Animalia)
      submit_revision_one(base)
      publish_revision_two(base)
      finish_historical_request(base)
      ^gateway = Process.whereis(Animalia)

      IO.puts(
        "Lo stesso gateway ha servito entrambe le revisioni. Tutte le verifiche sono passate."
      )
    after
      Supervisor.stop(supervisor)
    end
  end

  defp authorize_admin(@admin, _action, _definition), do: {:ok, "animalia-operator"}
  defp authorize_admin(_, _, _), do: {:error, :forbidden}

  defp install_relation do
    ExGIP.put_relation(Animalia, %{
      "id" => "animalia-community",
      "generation" => 1,
      "kind" => "community_member",
      "state" => "active",
      "parties" => ["https://alice.example", Animalia.identity()]
    })
  end

  defp submit_revision_one(base) do
    assert_card(base, "1.0", "1")
    post_report(base, "1.0", @report, 202, "awaiting_approval")
    IO.puts("Rev. 1. report-42 aspetta l'approvazione.")
  end

  defp publish_revision_two(base) do
    assert_card(base, "1.0", "1")
    {:error, :forbidden} = Registry.open_draft(AnimaliaRegistry, :alice)
    {:ok, draft, 1} = Registry.open_draft(AnimaliaRegistry, @admin)
    :ok = Registry.retire_capability(AnimaliaRegistry, draft, @reference, @admin)
    :ok = Registry.add_capability(AnimaliaRegistry, draft, next_version(), @admin)
    assert_card(base, "1.0", "1")

    {:ok, %Revision{number: 2}} =
      Registry.publish(AnimaliaRegistry, draft, @admin, expected_revision: 1)

    assert_card(base, "2.0", "2")

    %Req.Response{status: 200, body: %{"paths" => paths}} =
      Req.get!(base <> "/services/api/openapi.json", headers: @headers)

    %{"post" => _operation} = paths["/capabilities/animals.report/2.0"]
    nil = paths["/capabilities/animals.report/1.0"]
    IO.puts("Rev. 2. La Service Card e OpenAPI mostrano animals.report@2.0.")
  end

  defp next_version do
    old = Animalia.definition().capabilities[@reference]

    Capability.new(
      id: old.id,
      version: "2.0",
      description: "Report an animal in need and specify the urgency",
      binding: old.binding,
      governance: old.governance,
      status: :active,
      visibility: :public,
      input_schema: %{
        "type" => "object",
        "properties" => %{"location" => %{"type" => "string"}, "urgent" => %{"type" => "boolean"}},
        "required" => ["location", "urgent"]
      },
      output_schema: %{"type" => "object"}
    )
  end

  defp finish_historical_request(base) do
    status_url = base <> "/services/api/requests/report-42"

    %Req.Response{status: 200, body: %{"status" => "awaiting_approval"}} =
      Req.get!(status_url, headers: @headers)

    :ok =
      Runtime.put_review(
        [registry: AnimaliaRegistry, authorization: Authorization],
        :alice,
        "report-42",
        %{
          "permit" => true,
          "approval" => "approved"
        }
      )

    %{"output" => %{"reference" => @reference, "report_count" => 1}} =
      post_report(base, "1.0", @report, 200, "completed")

    post_report(
      base,
      "2.0",
      %{"request_id" => "report-43", "input" => %{"location" => "Como", "urgent" => true}},
      202,
      "awaiting_approval"
    )

    IO.puts("report-42 termina con 1.0. report-43 entra con il nuovo campo richiesto da 2.0.")
  end

  defp assert_card(base, capability_version, revision) do
    %Req.Response{
      status: 200,
      headers: %{"x-gip-service-revision" => [^revision]},
      body: %{"capabilities" => [%{"id" => "animals.report", "version" => ^capability_version}]}
    } = Req.get!(base <> "/.well-known/gip-service.json")
  end

  defp post_report(base, version, body, status, result) do
    %Req.Response{status: ^status, body: %{"status" => ^result} = outcome} =
      Req.post!(base <> "/services/api/capabilities/animals.report/" <> version,
        headers: @headers,
        json: body
      )

    outcome
  end
end

ExGIP.RuntimeServiceExample.run()
