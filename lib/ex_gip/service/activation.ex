defmodule ExGIP.Service.Activation do
  @moduledoc false

  alias ExGIP.Contract
  alias ExGIP.Service.{HandlerRegistry, Registry, Revision}

  @type t :: %__MODULE__{
          snapshot: Revision.t() | nil,
          handlers: HandlerRegistry.t(),
          documents: [ExGIP.document()],
          schemas: Contract.catalog(),
          contracts: %{String.t() => ExGIP.document()},
          catalog: %{String.t() => ExGIP.Service.capability()},
          active: %{String.t() => ExGIP.document()},
          initial: MapSet.t(String.t()) | nil,
          revoked: MapSet.t(String.t())
        }

  defstruct [
    :snapshot,
    :handlers,
    :documents,
    :schemas,
    :initial,
    contracts: %{},
    catalog: %{},
    active: %{},
    revoked: MapSet.new()
  ]

  @spec load(GenServer.server(), HandlerRegistry.t(), [ExGIP.document()], Contract.catalog()) ::
          {:ok, t()} | {:error, term()}
  def load(registry, handlers, documents, schemas) do
    empty = %__MODULE__{handlers: handlers, documents: documents, schemas: schemas}

    registry
    |> Registry.history()
    |> Enum.reduce_while({:ok, empty}, fn revision, {:ok, activation} ->
      case prepare(activation, revision) do
        {:ok, next} -> {:cont, {:ok, next}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  @spec prepare(t(), Revision.t()) :: {:ok, t()} | {:error, term()}
  def prepare(current, revision) do
    bundle = revision.bundle
    documents = Enum.uniq(current.documents ++ bundle.schemas)

    schemas =
      if documents == current.documents, do: current.schemas, else: extend(documents, current)

    active = if bundle.manifest, do: Contract.capabilities!(schemas, bundle.manifest), else: %{}
    catalog = Map.new(bundle.catalog, &{&1.id <> "@" <> &1.version, &1})

    {:ok,
     %{
       current
       | snapshot: revision,
         documents: documents,
         schemas: schemas,
         contracts: Map.merge(current.contracts, active),
         catalog: Map.merge(current.catalog, catalog),
         active: active,
         initial: current.initial || MapSet.new(Map.keys(active)),
         revoked: revoked(current.revoked, revision.definition.capabilities)
     }}
  rescue
    error -> {:error, {:invalid_catalog, Exception.message(error)}}
  end

  # Existing validators keep the resolver environment in which their contract was published.
  defp extend(documents, current), do: Map.merge(Contract.new(documents), current.schemas)

  defp revoked(previous, capabilities) do
    Enum.reduce(capabilities, previous, fn
      {reference, %{status: :disabled}}, set -> MapSet.put(set, reference)
      {reference, %{status: :active}}, set -> MapSet.delete(set, reference)
      _, set -> set
    end)
  end

  @spec install(map(), t()) :: map()
  def install(state, activation) do
    bundle = activation.snapshot.bundle

    %{
      state
      | activation: activation,
        schemas: activation.schemas,
        caps: activation.contracts,
        directory: Map.put(state.directory, state.owner, activation.active),
        manifest: bundle.manifest,
        published_manifest: bundle.public_manifest
    }
  end

  @spec intake_reason(map(), String.t()) :: String.t() | nil
  def intake_reason(%{activation: %__MODULE__{} = activation}, reference) do
    cond do
      MapSet.member?(activation.revoked, reference) -> "capability_revoked"
      Map.has_key?(activation.active, reference) -> nil
      Map.has_key?(activation.contracts, reference) -> "capability_retired"
      true -> "unknown_capability"
    end
  end

  def intake_reason(_, _), do: nil

  @spec receipt_reason(map(), String.t()) :: String.t() | nil
  def receipt_reason(state, reference) do
    if introduced_after_bootstrap?(state, reference),
      do: "service_revision.#{state.activation.snapshot.number}"
  end

  @spec introduced_after_bootstrap?(map(), String.t()) :: boolean()
  def introduced_after_bootstrap?(%{activation: %__MODULE__{} = activation}, ref),
    do: Map.has_key?(activation.contracts, ref) and not MapSet.member?(activation.initial, ref)

  def introduced_after_bootstrap?(_, _), do: false

  @spec revoked?(map(), String.t()) :: boolean()
  def revoked?(%{activation: %__MODULE__{revoked: revoked}}, reference),
    do: MapSet.member?(revoked, reference)

  def revoked?(_, _), do: false

  @spec carrier_enabled?(map(), atom()) :: boolean()
  def carrier_enabled?(%{activation: %__MODULE__{snapshot: snapshot}}, carrier),
    do: Keyword.has_key?(snapshot.bundle.interfaces, carrier)

  def carrier_enabled?(_, _), do: true

  @spec execute(map(), ExGIP.document(), ExGIP.document()) :: term()
  def execute(%{activation: %__MODULE__{} = activation} = state, request, resources) do
    capability = Map.fetch!(activation.catalog, request["capability"])

    HandlerRegistry.execute(
      activation.handlers,
      capability.binding,
      request,
      resources,
      state.context
    )
  end

  def execute(state, request, resources),
    do: state.adapter.execute(request, resources, state.context)
end
