defmodule RuntimeBridges.Fixture do
  @moduledoc false

  alias ExGIP.{Handle, Node, Service}
  alias ExGIP.Service.{Capability, Definition, Registry, Revision, Runtime}

  @service "https://animalia-bridges.example"
  @peer "https://alice-bridges.example"
  @relation %{"id" => "members", "generation" => 1}
  @now ~U[2032-03-01 10:00:00Z]
  @facts %{"permit" => true, "approval" => "approved"}
  @admin :animalia_operator

  @type t :: %{
          gateway: ExGIP.gateway(),
          registry: Registry.server(),
          peer_seed: binary(),
          peer_key: binary(),
          service_key: binary()
        }

  defmodule Policy do
    @moduledoc false
    @behaviour ExGIP.Governance

    @impl true
    def disclose?(doc, _context),
      do:
        doc["to"] in [
          RuntimeBridges.Fixture.service_identity(),
          RuntimeBridges.Fixture.peer_identity()
        ]

    @impl true
    def review(doc, _context),
      do: %{"permit" => doc["from"] == RuntimeBridges.Fixture.peer_identity()}
  end

  defmodule Authorization do
    @moduledoc false
    @behaviour Service.Authorization

    @impl true
    def authenticate(conn, _context) do
      case Plug.Conn.get_req_header(conn, "authorization") do
        ["Bearer alice-test"] -> {:ok, :alice}
        _ -> {:error, :unknown_token}
      end
    end

    @impl true
    def principal(:alice, _context), do: {:ok, "alice-test"}

    @impl true
    def authorize(:alice, _action, %{visibility: :public}, _context), do: :ok
    def authorize(_, _, _, _), do: {:error, :forbidden}

    @impl true
    def proposal(:alice, _capability, _context) do
      {:ok,
       %{
         from: RuntimeBridges.Fixture.peer_identity(),
         purpose: "animal_welfare",
         relation: RuntimeBridges.Fixture.relation()
       }}
    end
  end

  @spec service_identity() :: ExGIP.identity()
  def service_identity, do: @service

  @spec peer_identity() :: ExGIP.identity()
  def peer_identity, do: @peer

  @spec now() :: DateTime.t()
  def now, do: @now

  @spec relation() :: ExGIP.document()
  def relation, do: @relation

  @spec facts() :: ExGIP.Governance.review()
  def facts, do: @facts

  @doc "Starts an isolated Animalia gateway with a publisher, member and signing keys."
  @spec start!(map(), keyword()) :: t()
  def start!(context, options \\ []) do
    {service_key, seed} = :crypto.generate_key(:eddsa, :ed25519)
    {peer_key, peer_seed} = :crypto.generate_key(:eddsa, :ed25519)
    id = {__MODULE__, context.test, make_ref()}
    gateway = {:global, {id, :gateway}}
    registry = {:global, {id, :registry}}
    definition = Keyword.get_lazy(options, :definition, &default_definition/0)

    registry_options =
      Keyword.merge(
        [name: registry, authorization: &authorize_edit/3],
        options[:registry_options] || []
      )

    ExUnit.Callbacks.start_supervised!(
      {Node,
       {definition,
        name: gateway,
        secret: seed,
        peers: %{@peer => peer_key},
        adapter: Policy,
        clock: &now/0,
        handlers: %{
          "record_report" => &record_report/3,
          "read_report_count" => &read_report_count/3
        },
        registry: registry_options}}
    )

    :ok =
      ExGIP.put_relation(
        gateway,
        Map.merge(@relation, %{
          "kind" => "member",
          "state" => "active",
          "parties" => [@service, @peer]
        })
      )

    %{
      gateway: gateway,
      registry: registry,
      peer_seed: peer_seed,
      peer_key: peer_key,
      service_key: service_key
    }
  end

  @doc "Builds the reports capability with shared schema, policy and Action Language defaults."
  @spec capability(keyword()) :: Capability.t()
  def capability(options \\ []) do
    defaults = [
      id: "animals.report",
      version: "1.0",
      status: :active,
      visibility: :public,
      description: "Report an animal in need",
      input_schema: %{
        "type" => "object",
        "properties" => %{"location" => %{"type" => "string"}},
        "required" => ["location"],
        "additionalProperties" => false
      },
      output_schema: %{
        "type" => "object",
        "properties" => %{
          "reference" => %{"type" => "string"},
          "report_count" => %{"type" => "integer"}
        },
        "required" => ["reference", "report_count"]
      },
      governance: %{
        "purposes" => ["animal_welfare"],
        "relation" => "member",
        "approval" => "required",
        "effects" => ["report_created"]
      },
      language: %{"canonical" => "REPORT ANIMAL"},
      binding: %{"type" => "local", "handler" => "record_report"}
    ]

    Capability.new(Keyword.merge(defaults, options))
  end

  @doc "Publishes the draft created and edited by the fixture administrator."
  @spec publish!(t(), (Registry.server(), String.t(), atom() -> :ok)) :: Revision.t()
  def publish!(env, change) do
    {:ok, draft, base} = Registry.open_draft(env.registry, @admin)
    :ok = change.(env.registry, draft, @admin)
    {:ok, revision} = Registry.publish(env.registry, draft, @admin, expected_revision: base)
    revision
  end

  @doc "Provides the authenticated runtime options used by local proposals."
  @spec runtime(t()) :: keyword()
  def runtime(env), do: [registry: env.registry, authorization: Authorization]

  @doc "Provides the mount options with the real Kinetic MCP adapter enabled."
  @spec service_options(t()) :: keyword()
  def service_options(env), do: [mcp_adapters: [kinetic: ExGIP.Kinetic]] ++ runtime(env)

  @doc "Installs an approval for the authenticated caller's existing request ID."
  @spec approve!(t(), String.t()) :: :ok
  def approve!(env, id) do
    :ok = Runtime.put_review(runtime(env), :alice, id, facts())
  end

  @doc "Advances the pending local request by one transition using its journal handle."
  @spec advance_local!(t(), String.t()) :: ExGIP.document()
  def advance_local!(env, id) do
    {:ok, handles} = ExGIP.pending(env.gateway)
    %Handle{peer: peer} = Enum.find(handles, &(&1.id == id))
    {:ok, outcome} = ExGIP.advance(env.gateway, peer, id)
    outcome
  end

  defp default_definition do
    Definition.new(identity: @service, name: "Animalia")
    |> Definition.expose(:rest)
    |> Definition.expose(:mcp)
    |> Definition.expose(:mcp, mode: :kinetic)
    |> Definition.expose(:gip)
    |> Definition.expose(:websocket)
  end

  defp authorize_edit(@admin, _action, _definition), do: {:ok, "fixture-operator"}
  defp authorize_edit(_, _, _), do: {:error, :forbidden}

  defp record_report(request, resources, context) do
    resources = Map.update(resources, "report_count", 1, &(&1 + 1))
    read_report_count(request, resources, context)
  end

  defp read_report_count(request, resources, _context) do
    output = %{
      "reference" => request["capability"],
      "report_count" => Map.get(resources, "report_count", 0)
    }

    {:ok, output, resources}
  end
end
