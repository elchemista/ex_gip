defmodule ExGIP.Service.Store do
  @moduledoc """
  Persistence for service definitions and their administrative audit.

  An adapter retains every successful publication in ascending order. The
  revision number doubles as a compare-and-swap token. Two commits with the
  same expected revision can have only one winner. A new service starts at
  revision zero and has an empty history.

  `ExGIP.Store` handles a separate concern, the interaction journal. Configure
  both stores to retain published contracts and request outcomes across a
  process or node restart.
  """

  alias ExGIP.Service.Store.ETS

  @type configuration :: module() | {module(), term()}
  @type t :: {module(), term()}

  @doc "Loads the JSON publication history for a service."
  @callback load(service_id :: String.t(), opts :: term()) ::
              {:ok, [ExGIP.document()]} | {:error, term()}

  @doc """
  Appends one publication if the store's latest revision equals
  `expected_revision`. Return `{:error, {:revision_conflict, actual}}` on a
  mismatch. An error must leave the published history unchanged.
  """
  @callback commit(
              service_id :: String.t(),
              expected_revision :: non_neg_integer(),
              publication :: ExGIP.document(),
              opts :: term()
            ) :: :ok | {:error, term()}

  @doc false
  @spec configure(configuration()) :: t()
  def configure(ETS), do: {ETS, ETS.new()}
  def configure({module, options}), do: {module, options}
  def configure(module) when is_atom(module), do: {module, []}

  @doc false
  @spec load(t(), String.t()) :: {:ok, [ExGIP.document()]} | {:error, term()}
  def load({module, options}, service_id), do: module.load(service_id, options)

  @doc false
  @spec commit(t(), String.t(), non_neg_integer(), ExGIP.document()) :: :ok | {:error, term()}
  def commit({module, options}, service_id, expected, publication) do
    module.commit(service_id, expected, publication, options)
  end
end
