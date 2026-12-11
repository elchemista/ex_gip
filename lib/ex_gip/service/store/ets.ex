defmodule ExGIP.Service.Store.ETS do
  @moduledoc """
  An in-memory service store. The table lives as long as its owner.

  A registry started with this module owns its table. To share a table or
  keep it across registry restarts, create it in a longer-lived process and
  use `store: {ExGIP.Service.Store.ETS, table}`. For restart persistence
  across nodes, use a durable adapter.
  """

  @behaviour ExGIP.Service.Store

  @doc "Creates an empty service store owned by the calling process."
  @spec new() :: :ets.tid()
  def new do
    :ets.new(__MODULE__, [:set, :public, read_concurrency: true])
  end

  @impl true
  @spec load(String.t(), :ets.tid()) :: {:ok, [ExGIP.document()]}
  def load(service_id, table) do
    {_revision, newest_first} = read(table, service_id)
    {:ok, Enum.reverse(newest_first)}
  end

  @impl true
  @spec commit(String.t(), non_neg_integer(), ExGIP.document(), :ets.tid()) ::
          :ok | {:error, term()}
  def commit(service_id, expected, %{"number" => next} = document, table)
      when is_integer(expected) and expected >= 0 and next === expected + 1 do
    {actual, newest_first} = read(table, service_id)
    record = {service_id, next, [document | newest_first]}

    cond do
      actual != expected -> conflict(actual)
      insert(table, record, expected) -> :ok
      true -> table |> read(service_id) |> elem(0) |> conflict()
    end
  end

  def commit(_service_id, _expected, _document, _table), do: {:error, :invalid_revision}

  defp read(table, service_id) do
    case :ets.lookup(table, service_id) do
      [{^service_id, revision, newest_first}] -> {revision, newest_first}
      [] -> {0, []}
    end
  end

  defp insert(table, record, 0), do: :ets.insert_new(table, record)

  defp insert(table, {service_id, _, _} = record, expected) do
    :ets.select_replace(table, [{{service_id, expected, :_}, [], [{:const, record}]}]) == 1
  end

  defp conflict(actual), do: {:error, {:revision_conflict, actual}}
end
