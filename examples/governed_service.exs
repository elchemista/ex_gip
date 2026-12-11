defmodule ExGIP.GovernedServiceExample.Alice do
  @moduledoc "The sender of the demo's signed GIP request."
  use ExGIP.Service
  @behaviour ExGIP.Governance

  identity("https://alice.example")

  @doc "Allows sending requests and observation queries to Animalia."
  @impl true
  @spec disclose?(ExGIP.document(), term()) :: boolean()
  def disclose?(doc, _context) do
    doc["to"] == "https://animalia.example" and doc["type"] in ~w(request event_request)
  end
end

defmodule ExGIP.GovernedServiceExample.Animalia do
  @moduledoc "Receives animal reports and stages their effects after local approval."
  use ExGIP.Service
  @behaviour ExGIP.Governance

  identity("https://animalia.example", name: "Animalia")
  description("Reports about animals that need help")
  domains([:animals])
  endpoint("https://animalia.example/services/gip")

  expose(:rest)
  expose(:mcp, mode: :standard)
  expose(:gip)
  expose(:websocket)

  capability "animals.report" do
    description("Report an animal in need")

    input(%{
      type: "object",
      properties: %{description: %{type: "string"}, location: %{type: "string"}},
      required: ["description", "location"],
      additionalProperties: false
    })

    output(%{
      type: "object",
      properties: %{report_count: %{type: "integer"}},
      required: ["report_count"],
      additionalProperties: false
    })

    governance do
      purpose(:animal_welfare)
      relation(:community_member)
      approval(:required)
      effect(:report_created)
    end

    handler(:record_report)
  end

  @doc "Allows authenticated callers to read their outcome under the demo policy."
  @impl true
  @spec disclose?(ExGIP.document(), term()) :: boolean()
  def disclose?(doc, _context), do: doc["type"] == "outcome"

  @doc "Allows Alice's proposal to enter the approval workflow."
  @impl true
  @spec review(ExGIP.document(), term()) :: ExGIP.Governance.review()
  def review(proposal, _context), do: %{"permit" => proposal["from"] == "https://alice.example"}

  defp record_report(request, resources, _context) do
    reports = [request["input"] | Map.get(resources, "reports", [])]

    {:ok, %{"report_count" => length(reports)}, Map.put(resources, "reports", reports)}
  end
end

defmodule ExGIP.GovernedServiceExample.Authorization do
  @moduledoc "Two demo credentials for the loopback example."

  @behaviour ExGIP.Service.Authorization

  @typep subject :: :alice | :bob

  @doc "Recognizes the two loopback-only bearer tokens printed by the demo."
  @impl true
  @spec authenticate(Plug.Conn.t(), term()) :: {:ok, subject()} | {:error, :unknown_token}
  def authenticate(conn, _context) do
    case Plug.Conn.get_req_header(conn, "authorization") do
      ["Bearer alice-demo"] -> {:ok, :alice}
      ["Bearer bob-demo"] -> {:ok, :bob}
      _ -> {:error, :unknown_token}
    end
  end

  @doc "Uses the demo account name to keep Alice and Bob's request IDs in separate scopes."
  @impl true
  @spec principal(subject(), term()) :: {:ok, String.t()}
  def principal(subject, _context), do: {:ok, Atom.to_string(subject)}

  @doc "Allows both accounts to discover the route, and gives Alice submission permission."
  @impl true
  @spec authorize(
          subject(),
          ExGIP.Service.Authorization.action(),
          ExGIP.Service.capability(),
          term()
        ) ::
          :ok | {:error, :forbidden}
  def authorize(:bob, :submit, _capability, _context), do: {:error, :forbidden}
  def authorize(_subject, _operation, _capability, _context), do: :ok

  @doc "Resolves Alice's domain identity and her installed relationship with Animalia."
  @impl true
  @spec proposal(subject(), ExGIP.Service.capability(), term()) ::
          {:ok, ExGIP.Service.Authorization.proposal()} | {:error, :forbidden}
  def proposal(:alice, _capability, _context) do
    {:ok,
     %{
       from: "https://alice.example",
       purpose: "animal_welfare",
       relation: %{"id" => "animalia-community", "generation" => 1}
     }}
  end

  def proposal(:bob, _capability, _context), do: {:error, :forbidden}
end

defmodule ExGIP.GovernedServiceExample.Endpoint do
  @moduledoc "Mounts public discovery and the governed interfaces on the loopback server."
  use Plug.Router

  alias ExGIP.GovernedServiceExample.{Animalia, Authorization}

  plug(ExGIP.Service.CardPlug, service: Animalia, mount: "/services")
  plug(:match)
  plug(:dispatch)

  forward("/services",
    to: ExGIP.ServicePlug,
    init_opts: [service: Animalia, authorization: Authorization]
  )

  match _ do
    send_resp(conn, 404, "Not found")
  end
end

defmodule ExGIP.GovernedServiceExample do
  @moduledoc """
  Runs real HTTP and WebSocket exchanges on an ephemeral loopback port.
  Pass `--serve` to keep the service available for manual HTTP requests.
  """

  alias ExGIP.{Client, HTTP, Node, Request}
  alias ExGIP.GovernedServiceExample.{Alice, Animalia, Authorization, Endpoint}
  alias ExGIP.Service.{Discovery, Runtime}
  alias ExGIP.Transport.HTTP, as: HTTPTransport
  alias ExGIP.Transport.WebSocket, as: WebSocketTransport

  @alice_headers [{"authorization", "Bearer alice-demo"}]
  @bob_headers [{"authorization", "Bearer bob-demo"}]
  @approve %{"permit" => true, "approval" => "approved"}
  @report_policy %{"id" => "animalia-community", "generation" => 1}

  @doc "Starts Animalia and runs the script or the interactive approval terminal."
  @spec run([String.t()]) :: :ok
  def run(args) do
    interactive? = "--serve" in args
    {alice_key, alice_seed} = :crypto.generate_key(:eddsa, :ed25519)
    {animalia_key, animalia_seed} = :crypto.generate_key(:eddsa, :ed25519)

    children = [
      {Node,
       {Animalia,
        [
          secret: animalia_seed,
          peers: %{Alice.identity() => alice_key},
          worker: if(interactive?, do: [interval: 100], else: false)
        ]}},
      Supervisor.child_spec(
        {Bandit, plug: Endpoint, ip: {127, 0, 0, 1}, port: 0, startup_log: false},
        id: Bandit
      )
    ]

    {:ok, supervisor} = Supervisor.start_link(children, strategy: :one_for_one)

    try do
      {Bandit, listener, _type, _modules} =
        List.keyfind!(Supervisor.which_children(supervisor), Bandit, 0)

      {:ok, {{127, 0, 0, 1}, port}} = HTTP.address(listener)
      base = "http://127.0.0.1:#{port}"
      :ok = install_relation()
      IO.puts("URL #{base}")

      if interactive? do
        IO.puts("Authorization: Bearer alice-demo")
        operator_terminal()
      else
        bundle = discover(base)
        report_over_rest_and_mcp(base)
        report_over_signed_gip(base, supervisor, bundle, alice_seed, animalia_key)
        IO.puts("Demo completata. Tutte le verifiche sono passate.")
      end
    after
      Supervisor.stop(supervisor)
    end
  end

  defp install_relation do
    relation =
      Map.merge(@report_policy, %{
        "kind" => "community_member",
        "state" => "active",
        "parties" => [Alice.identity(), Animalia.identity()]
      })

    ExGIP.put_relation(Animalia, relation)
  end

  defp discover(base) do
    # The demo serves its canonical domain's documents from loopback.
    # At deployment the default Discovery transport verifies HTTPS.
    get = fn url ->
      %Req.Response{status: 200, body: body} =
        Req.get!(base <> URI.parse(url).path, decode_body: false)

      {:ok, body}
    end

    {:ok, bundle} =
      Discovery.fetch(Animalia.identity(), expected_identity: Animalia.identity(), get: get)

    [%{"id" => "animals.report", "version" => "1.0"}] = bundle.card["capabilities"]
    2 = length(bundle.schemas)

    IO.puts("Service Card pubblica di Animalia. Discovery verifica manifest e due schemi.")
    bundle
  end

  defp report_over_rest_and_mcp(base) do
    api = base <> "/services/api"
    mcp = base <> "/services/mcp"
    submit_url = api <> "/capabilities/animals.report/1.0"
    status_url = api <> "/requests/report-42"
    report = %{"description" => "Injured dog", "location" => "Como"}
    envelope = %{"request_id" => "report-42", "input" => report}

    %Req.Response{status: 401} = Req.post!(submit_url, json: envelope)

    %Req.Response{status: 200, body: %{"paths" => paths}} =
      Req.get!(api <> "/openapi.json", headers: @alice_headers)

    %{"post" => _operation} = paths["/capabilities/animals.report/1.0"]

    %Req.Response{status: 202, body: pending} =
      Req.post!(submit_url, json: envelope, headers: @alice_headers)

    %{"status" => "awaiting_approval", "sequence" => 2} = pending
    IO.puts("REST 202 per report-42. Animalia aspetta l'approvazione.")

    mcp_headers = initialize_mcp(mcp)
    %{"tools" => tools} = rpc(mcp, mcp_headers, "tools/list", %{})
    ["animals.report.v1.0", "gip.request.status"] = Enum.map(tools, & &1["name"])
    ^pending = tool(mcp, mcp_headers, "gip.request.status", %{"request_id" => "report-42"})

    :ok = Runtime.put_review(runtime(), :alice, "report-42", @approve)
    IO.puts("L'operatore di Animalia approva report-42.")

    completed = tool(mcp, mcp_headers, "animals.report.v1.0", envelope)
    %{"status" => "completed", "sequence" => 4, "output" => %{"report_count" => 1}} = completed

    %Req.Response{status: 200, body: ^completed} = Req.get!(status_url, headers: @alice_headers)
    %Req.Response{status: 404} = Req.get!(status_url, headers: @bob_headers)

    %Req.Response{status: 200, body: ^completed} =
      Req.post!(submit_url, json: envelope, headers: @alice_headers)

    changed = put_in(envelope, ["input", "location"], "Lecco")

    %Req.Response{status: 409, body: %{"error" => "id_conflict"}} =
      Req.post!(submit_url, json: changed, headers: @alice_headers)

    IO.puts("MCP e REST leggono completed per report-42. Una sola segnalazione registrata.")
    IO.puts("Bob riceve HTTP 404. Cambiare il contenuto sotto report-42 restituisce HTTP 409.")
  end

  defp initialize_mcp(url) do
    headers = [{"accept", "application/json, text/event-stream"} | @alice_headers]

    %{"protocolVersion" => version} =
      rpc(url, headers, "initialize", %{
        "protocolVersion" => "2025-11-25",
        "clientInfo" => %{"name" => "Animalia example", "version" => "1.0"},
        "capabilities" => %{}
      })

    headers = [{"mcp-protocol-version", version} | headers]
    notification = %{"jsonrpc" => "2.0", "method" => "notifications/initialized"}
    %Req.Response{status: 202} = Req.post!(url, headers: headers, json: notification)
    headers
  end

  defp rpc(url, headers, method, params) do
    id = System.unique_integer([:positive, :monotonic])
    call = %{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params}

    %Req.Response{status: 200, body: %{"id" => ^id, "result" => result}} =
      Req.post!(url, headers: headers, json: call)

    result
  end

  defp tool(url, headers, name, arguments) do
    %{"structuredContent" => outcome} =
      rpc(url, headers, "tools/call", %{"name" => name, "arguments" => arguments})

    outcome
  end

  defp report_over_signed_gip(base, supervisor, bundle, alice_seed, animalia_key) do
    {:ok, _caller} =
      Supervisor.start_child(
        supervisor,
        {Node,
         {Alice,
          [secret: alice_seed, peers: %{Animalia.identity() => animalia_key}, imports: [bundle]]}}
      )

    ws_base = String.replace_prefix(base, "http://", "ws://")
    http = Client.new(Alice, {HTTPTransport, [url: base <> "/services/gip"]})
    ws = Client.new(Alice, {WebSocketTransport, [url: ws_base <> "/services/gip/ws"]})

    raw =
      Request.new(
        id: "gip-report-43",
        from: Alice.identity(),
        to: Animalia.identity(),
        capability: "animals.report@1.0",
        relation: @report_policy,
        purpose: "animal_welfare",
        input: %{"description" => "Lost cat", "location" => "Como"},
        expires_at: DateTime.add(DateTime.utc_now(), 60)
      )
      |> Request.encode()

    {:ok, handle} = Client.submit(http, raw)
    {:ok, %{"status" => "received"}} = Client.sync(ws, handle)

    {:ok, %{"status" => "awaiting_approval"}} =
      ExGIP.advance(Animalia, Alice.identity(), handle.id)

    :ok = ExGIP.put_review(Animalia, raw, @approve)
    {:ok, %{"status" => "admitted"}} = ExGIP.advance(Animalia, Alice.identity(), handle.id)

    {:ok, %{"status" => "completed", "output" => %{"report_count" => 2}}} =
      ExGIP.advance(Animalia, Alice.identity(), handle.id)

    {:ok, %{"status" => "completed", "sequence" => 4}} = Client.sync(ws, handle)

    IO.puts(
      "GIP nativo. Alice firma gip-report-43, la invia via HTTP e verifica completed via WebSocket."
    )
  end

  defp operator_terminal do
    case IO.gets("ID da approvare per Alice, oppure quit > ") do
      :eof -> :ok
      {:error, _reason} -> :ok
      line -> handle_operator_command(String.trim(line))
    end
  end

  defp handle_operator_command("quit"), do: :ok

  defp handle_operator_command(request_id) do
    case Runtime.put_review(runtime(), :alice, request_id, @approve) do
      :ok -> IO.puts("Approvazione registrata per #{request_id}. Il worker avanza la richiesta.")
      {:error, reason} -> IO.puts("Approvazione rifiutata. Motivo #{reason}.")
    end

    operator_terminal()
  end

  defp runtime, do: [service: Animalia, authorization: Authorization]
end

ExGIP.GovernedServiceExample.run(System.argv())
