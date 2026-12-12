defmodule ExGIP.Store.ETS do
  @moduledoc """
  Volatile journal backed by a private, ordered ETS table.

  The gateway is the only transaction process and owns the table. An undo log
  restores touched records if an operation returns an error or raises. The
  table is reclaimed when the gateway exits. Short transcripts share a row
  by default. Pass `compact: false` for separate event and identity rows.
  """

  use ExGIP.Store.KeyValue

  @typedoc "A handle returned by this adapter."
  @opaque journal :: KeyValue.t()

  @doc "Creates an empty, process-owned journal."
  @impl ExGIP.Store
  @spec open(keyword(), String.t()) :: {:ok, journal()} | {:error, :invalid_ets_options}
  def open(options, owner) do
    compact = Keyword.get(options, :compact, true)

    hot = Keyword.get(options, :hot_requests, if(compact, do: 1_000, else: :infinity))

    if is_boolean(compact) and (hot == :infinity or (is_integer(hot) and hot > 0)) do
      table = :ets.new(__MODULE__, [:ordered_set, :private])

      {:ok,
       %KeyValue{
         adapter: __MODULE__,
         location: table,
         owner: owner,
         compact: compact,
         hot_requests: hot
       }}
    else
      {:error, :invalid_ets_options}
    end
  end

  @doc "Releases the gateway's ETS journal."
  @impl ExGIP.Store
  @spec close(journal()) :: :ok
  def close(store) do
    :ets.delete(store.location)
    :ok
  end

  @doc "Applies one gateway operation and restores changed records on failure."
  @impl ExGIP.Store
  @spec transaction(journal(), (-> result)) :: result when result: var
  def transaction(store, function) do
    journal = journal(store)
    Process.put(journal, [])

    try do
      case function.() do
        {:error, _} = error ->
          undo(store)
          error

        result ->
          result
      end
    catch
      kind, reason ->
        undo(store)
        :erlang.raise(kind, reason, __STACKTRACE__)
    after
      Process.delete(journal)
    end
  end

  @doc false
  @impl KeyValue
  @spec get(KeyValue.t(), KeyValue.key()) :: term()
  def get(store, key) do
    case :ets.lookup(store.location, key) do
      [{^key, value}] -> value
      [] -> nil
    end
  end

  @doc false
  @impl KeyValue
  @spec put(KeyValue.t(), KeyValue.key(), term()) :: :ok
  def put(store, key, value) do
    track(store, key)
    :ets.insert(store.location, {key, value})
    :ok
  end

  @doc false
  @impl KeyValue
  @spec delete(KeyValue.t(), KeyValue.key()) :: :ok
  def delete(store, key) do
    track(store, key)
    :ets.delete(store.location, key)
    :ok
  end

  @doc false
  @impl KeyValue
  @spec next(KeyValue.t(), KeyValue.key()) :: KeyValue.key() | nil
  def next(store, key) do
    case :ets.next(store.location, key) do
      :"$end_of_table" -> nil
      next_key -> next_key
    end
  end

  @doc false
  @impl KeyValue
  @spec size(KeyValue.t()) :: KeyValue.size()
  def size(store) do
    %{
      memory_bytes: :ets.info(store.location, :memory) * :erlang.system_info(:wordsize),
      disk_bytes: 0
    }
  end

  defp journal(store), do: {__MODULE__, store.location}

  defp track(store, key) do
    journal = journal(store)

    case Process.get(journal) do
      nil -> :ok
      entries -> Process.put(journal, [{key, get(store, key)} | entries])
    end
  end

  defp undo(store) do
    Enum.each(Process.get(journal(store)), fn
      {key, nil} -> :ets.delete(store.location, key)
      {key, value} -> :ets.insert(store.location, {key, value})
    end)
  end
end
