defmodule ExGIP.Store.ETS do
  @moduledoc """
  Volatile journal backed by a private, ordered ETS table.

  The gateway is the only transaction process and owns the table. An undo log
  restores touched records if an operation returns an error or raises. The
  table is reclaimed when the gateway exits. Short transcripts share a row
  by default and the table uses OTP row compression. Pass `compact: false`
  for separate event and identity rows in an uncompressed table.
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
      flags = if compact, do: [:compressed], else: []
      table = :ets.new(__MODULE__, [:ordered_set, :private | flags])

      {:ok,
       %KeyValue{
         adapter: __MODULE__,
         location: table,
         owner: :binary.copy(owner),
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
    parent = Process.put(journal, %{})

    try do
      case function.() do
        {:error, _} = error ->
          undo(store, journal, parent)
          error

        result ->
          commit(journal, parent)
          result
      end
    catch
      kind, reason ->
        undo(store, journal, parent)
        :erlang.raise(kind, reason, __STACKTRACE__)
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

    # Keep only the original row. Rewriting a resource or an inline history
    # must not pin all intermediate payloads until the transaction finishes.
    case Process.get(journal) do
      nil -> :ok
      entries when is_map_key(entries, key) -> :ok
      entries -> Process.put(journal, Map.put(entries, key, get(store, key)))
    end
  end

  defp commit(journal, nil), do: Process.delete(journal)

  # On a nested commit, the original outer value wins for shared keys.
  defp commit(journal, parent), do: Process.put(journal, Map.merge(Process.get(journal), parent))

  defp undo(store, journal, parent) do
    entries = if parent, do: Process.put(journal, parent), else: Process.delete(journal)

    Enum.each(entries, fn
      {key, nil} -> :ets.delete(store.location, key)
      {key, value} -> :ets.insert(store.location, {key, value})
    end)
  end
end
