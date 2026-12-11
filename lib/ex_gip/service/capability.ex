defmodule ExGIP.Service.Capability do
  @moduledoc """
  A capability version described by data.

  A binding names an adapter configured by the host application. The capability
  holds the binding's JSON configuration and the contracts that the gateway can
  validate before asking that adapter to execute.
  """

  alias ExGIP.Service
  alias ExGIP.Service.Data

  @fields ~w(id version description input_schema output_schema governance language binding interaction visibility status)a
  @interactions [:request, :query]
  @statuses [:draft, :active, :retired, :disabled]
  @governance_defaults %{
    "effects" => [],
    "evidence" => [],
    "approval" => "none",
    "idempotency" => "required"
  }

  @enforce_keys [:id, :version]
  defstruct [
    :id,
    :version,
    :description,
    :input_schema,
    :output_schema,
    :governance,
    :language,
    :binding,
    interaction: :request,
    visibility: :private,
    status: :draft
  ]

  @typedoc """
  A capability's availability in a service revision.

  Active versions accept new proposals. Drafts are unpublished. Retired
  versions keep their historical contracts for existing proposals. Disabled
  versions also revoke the ability to execute pending proposals.
  """
  @type status :: :draft | :active | :retired | :disabled
  @typedoc "A version of one capability with its execution and discovery requirements."
  @type t :: %__MODULE__{
          id: String.t(),
          version: String.t(),
          description: String.t(),
          input_schema: ExGIP.document() | nil,
          output_schema: ExGIP.document() | nil,
          governance: ExGIP.document(),
          language: Service.language() | nil,
          binding: ExGIP.document() | nil,
          interaction: :request | :query,
          visibility: :public | :private,
          status: status()
        }

  @doc "Builds a capability from keyword options or a map, raising on invalid data."
  @spec new(keyword() | map()) :: t()
  def new(options) do
    fields = Data.fields!(options, @fields)
    id = token!(fields[:id], ~r/\A[A-Za-z0-9][A-Za-z0-9._:-]{0,127}\z/, "capability ID")
    version = token!(fields[:version], ~r/\A[0-9]+\.[0-9]+\z/, "capability version")

    %__MODULE__{
      id: id,
      version: version,
      description: Data.string!(Map.get(fields, :description, id), "capability description"),
      input_schema: schema!(fields[:input_schema]),
      output_schema: schema!(fields[:output_schema]),
      governance:
        Map.merge(@governance_defaults, Data.object!(Map.get(fields, :governance, %{}))),
      language: language!(fields[:language]),
      binding: binding!(fields[:binding]),
      interaction:
        Data.enum!(Map.get(fields, :interaction, :request), @interactions, "interaction"),
      visibility:
        Data.enum!(Map.get(fields, :visibility, :private), [:public, :private], "visibility"),
      status: Data.enum!(Map.get(fields, :status, :draft), @statuses, "capability status")
    }
  end

  @doc "Reads a capability from stored JSON data."
  @spec from_map(term()) :: {:ok, t()} | {:error, {:invalid_capability, String.t()}}
  def from_map(document) do
    {:ok, new(document)}
  rescue
    error in ArgumentError -> {:error, {:invalid_capability, Exception.message(error)}}
  end

  @doc "Exports a capability as a string-keyed JSON object."
  @spec to_map(t()) :: ExGIP.document()
  def to_map(%__MODULE__{} = capability) do
    capability
    |> Map.from_struct()
    |> Map.update!(:interaction, &Atom.to_string/1)
    |> Map.update!(:visibility, &Atom.to_string/1)
    |> Map.update!(:status, &Atom.to_string/1)
    |> Data.object!()
  end

  @doc "Returns the exact reference recognized by request documents."
  @spec reference(t()) :: String.t()
  def reference(%__MODULE__{id: id, version: version}), do: id <> "@" <> version

  @doc """
  Returns the fields that a published capability version must retain.

  Publication validates the root schema IDs and dialect against the service
  identity. The comparison treats implicit and explicit defaults alike.
  """
  @spec contract(t()) :: map()
  def contract(%__MODULE__{} = capability) do
    capability
    |> Map.take([
      :id,
      :version,
      :input_schema,
      :output_schema,
      :governance,
      :binding,
      :interaction
    ])
    |> Map.update!(:input_schema, &schema_contract/1)
    |> Map.update!(:output_schema, &schema_contract/1)
  end

  @doc "Applies changes to data while preserving the capability ID and version."
  @spec update(t(), keyword() | map()) :: {:ok, t()} | {:error, {:invalid_capability, String.t()}}
  def update(%__MODULE__{} = capability, changes) do
    updated =
      capability |> Map.from_struct() |> Map.merge(Data.fields!(changes, @fields)) |> new()

    if reference(updated) != reference(capability),
      do: raise(ArgumentError, "add a separate capability for a new ID or version")

    {:ok, updated}
  rescue
    error in ArgumentError -> {:error, {:invalid_capability, Exception.message(error)}}
  end

  defp schema_contract(nil), do: nil
  defp schema_contract(schema), do: Map.drop(schema, ["$id", "$schema"])

  defp schema!(nil), do: nil
  defp schema!(object), do: Data.object!(object)

  defp binding!(nil), do: nil

  defp binding!(value) do
    binding = Data.object!(value)
    token!(binding["type"], ~r/\A[A-Za-z0-9][A-Za-z0-9._:-]{0,127}\z/, "binding type")
    binding
  end

  defp language!(nil), do: nil

  defp language!(value) do
    fields = Data.fields!(value, [:canonical, :aliases, :examples])

    %{
      canonical: Data.string!(fields[:canonical], "canonical action"),
      aliases: Data.strings!(Map.get(fields, :aliases, []), "action aliases"),
      examples: Data.strings!(Map.get(fields, :examples, []), "action examples")
    }
  end

  defp token!(value, pattern, field) do
    if is_binary(value) and Regex.match?(pattern, value),
      do: value,
      else: raise(ArgumentError, "invalid #{field}")
  end
end
