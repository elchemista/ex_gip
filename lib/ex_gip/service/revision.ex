defmodule ExGIP.Service.Revision do
  @moduledoc """
  An immutable publication of a service definition.

  The definition and administrative audit are stored as JSON data. The
  gateway and discovery adapters use the compiled projections in `bundle`.
  The registry reconstructs those projections when it loads a saved revision.
  """

  alias ExGIP.Service.Definition

  @enforce_keys [:number, :definition, :bundle, :audit]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          number: pos_integer(),
          definition: Definition.t(),
          bundle: Definition.bundle(),
          audit: ExGIP.document()
        }

  @doc "Validates and compiles a definition into an immutable publication."
  @spec build(Definition.t(), ExGIP.document()) :: {:ok, t()} | {:error, term()}
  def build(%Definition{revision: number} = definition, audit)
      when is_integer(number) and number > 0 and is_map(audit) do
    with {:ok, normalized} <- Definition.from_map(Map.from_struct(definition)) do
      compile(normalized, audit)
    end
  end

  @doc "Returns the JSON document a service store retains for this publication."
  @spec to_document(t()) :: ExGIP.document()
  def to_document(%__MODULE__{} = revision) do
    %{
      "number" => revision.number,
      "definition" => Definition.to_map(revision.definition),
      "audit" => revision.audit
    }
  end

  @doc "Validates a stored publication and rebuilds its projections."
  @spec from_document(ExGIP.document()) :: {:ok, t()} | {:error, term()}
  def from_document(%{"number" => number, "definition" => data, "audit" => audit})
      when is_integer(number) and number > 0 and is_map(audit) do
    case Definition.from_map(data) do
      {:ok, %Definition{revision: ^number} = definition} -> compile(definition, audit)
      {:ok, _} -> {:error, :invalid_revision_number}
      {:error, _} = error -> error
    end
  end

  def from_document(_document), do: {:error, :invalid_revision}

  defp compile(definition, audit) do
    with {:ok, _, audit} <- ExGIP.Wire.encode_object(audit),
         {:ok, bundle} <- Definition.compile(definition) do
      {:ok,
       %__MODULE__{
         number: definition.revision,
         definition: definition,
         bundle: bundle,
         audit: audit
       }}
    end
  end
end
