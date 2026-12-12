defmodule ExGIP.Store.Mnesia do
  @moduledoc """
  Transactional Mnesia journal namespaced by domain identity.

  Use `:storage` to choose `:ram_copies` or `:disc_copies`. The latter requires
  a disk schema initialized on this node before Mnesia starts. `:table` selects
  an existing compatible table or a table to create. Mnesia is node-wide.

  Set `compact: true` only after every reader of the table supports compact
  transcripts. New readers accept both layouts. The default is `false`.
  Creating a table with `compact: true` also enables OTP row compression
  in RAM for all domains on that table. Reopening preserves this property.
  """

  use ExGIP.Store.KeyValue

  @typedoc "A handle returned by this adapter."
  @opaque journal :: KeyValue.t()

  @table :ex_gip_journal
  @attributes [:key, :value]

  @doc "Opens a journal in Mnesia and waits for its local ordered table."
  @impl ExGIP.Store
  @spec open(keyword(), String.t()) :: {:ok, journal()} | {:error, term()}
  def open(options, owner) do
    compact = Keyword.get(options, :compact, false)
    hot = Keyword.get(options, :hot_requests, :infinity)
    table = Keyword.get(options, :table, @table)
    storage = Keyword.get(options, :storage, :ram_copies)
    timeout = Keyword.get(options, :timeout, 5_000)

    with :ok <- validate_options(table, storage, timeout, compact, hot),
         {:ok, _apps} <- Application.ensure_all_started(:mnesia),
         :ok <- create_table(table, storage, compact),
         :ok <- wait_for_table(table, timeout),
         :ok <- validate_table(table, storage) do
      {:ok,
       %KeyValue{
         adapter: __MODULE__,
         location: table,
         owner: :binary.copy(owner),
         compact: compact,
         hot_requests: hot
       }}
    end
  end

  @doc "Closes the domain's reference while Mnesia remains available to other gateways."
  @impl ExGIP.Store
  @spec close(journal()) :: :ok
  def close(_store), do: :ok

  @doc "Runs one atomic gateway operation under the domain lock."
  @impl ExGIP.Store
  @spec transaction(journal(), (-> result)) :: result when result: var
  def transaction(store, function) do
    case :mnesia.sync_transaction(fn ->
           :mnesia.lock({:record, store.location, {store.owner, :lock}}, :write)
           attempt(function)
         end) do
      {:atomic, result} -> result
      {:aborted, {:ex_gip_return, error}} -> error
      {:aborted, {:ex_gip_raise, kind, reason, trace}} -> :erlang.raise(kind, reason, trace)
      {:aborted, reason} -> exit({:mnesia_transaction_failed, reason})
    end
  end

  @doc false
  @impl KeyValue
  @spec get(KeyValue.t(), KeyValue.key()) :: term()
  def get(store, key) do
    case :mnesia.read(store.location, scoped_key(store, key)) do
      [{_table, _key, value}] -> value
      [] -> nil
    end
  end

  @doc false
  @impl KeyValue
  @spec put(KeyValue.t(), KeyValue.key(), term()) :: :ok
  def put(store, key, value), do: :mnesia.write({store.location, scoped_key(store, key), value})

  @doc false
  @impl KeyValue
  @spec delete(KeyValue.t(), KeyValue.key()) :: :ok
  def delete(store, key), do: :mnesia.delete({store.location, scoped_key(store, key)})

  @doc false
  @impl KeyValue
  @spec next(KeyValue.t(), KeyValue.key()) :: KeyValue.key() | nil
  def next(store, key) do
    case :mnesia.next(store.location, scoped_key(store, key)) do
      {owner, next_key} when owner == store.owner -> next_key
      _ -> nil
    end
  end

  @doc false
  @impl KeyValue
  @spec size(KeyValue.t()) :: KeyValue.size()
  def size(store) do
    %{
      memory_bytes: :mnesia.table_info(store.location, :memory) * :erlang.system_info(:wordsize),
      disk_bytes: disk_bytes(store.location)
    }
  end

  defp validate_options(table, storage, timeout, compact, hot)
       when is_boolean(compact) and (hot == :infinity or (is_integer(hot) and hot > 0)) and
              is_atom(table) and table not in [nil, :schema] and
              storage in [:ram_copies, :disc_copies] and is_integer(timeout) and timeout > 0,
       do: :ok

  defp validate_options(_, _, _, _, _), do: {:error, :invalid_mnesia_options}

  defp create_table(table, storage, compact) do
    options = [
      {storage, [node()]},
      {:type, :ordered_set},
      {:attributes, @attributes},
      {:majority, true}
    ]

    # This applies only to first creation. Reopening a shared table never
    # changes its RAM layout or requires rewriting the persistent schema.
    options =
      if compact, do: [{:storage_properties, [ets: [:compressed]]} | options], else: options

    case :mnesia.create_table(table, options) do
      {:atomic, :ok} -> :ok
      {:aborted, {:already_exists, ^table}} -> :ok
      {:aborted, reason} -> {:error, {:mnesia_table, reason}}
    end
  end

  defp wait_for_table(table, timeout) do
    case :mnesia.wait_for_tables([table], timeout) do
      :ok -> :ok
      {:timeout, _} -> {:error, :mnesia_table_timeout}
      {:error, reason} -> {:error, {:mnesia_table, reason}}
    end
  end

  defp validate_table(table, storage) do
    if :mnesia.table_info(table, :type) == :ordered_set and
         :mnesia.table_info(table, :attributes) == @attributes and
         :mnesia.table_info(table, :record_name) == table and
         :mnesia.table_info(table, :storage_type) == storage do
      :ok
    else
      {:error, :incompatible_mnesia_table}
    end
  end

  defp scoped_key(store, key), do: {store.owner, key}

  defp attempt(function) do
    result = run_operation(function)

    case result do
      {:error, _} -> :mnesia.abort({:ex_gip_return, result})
      _ -> result
    end
  end

  defp run_operation(function) do
    function.()
  catch
    # Mnesia uses exits for lock conflicts. Let OTP handle transaction restarts.
    :exit, {:aborted, _} = reason -> exit(reason)
    kind, reason -> :mnesia.abort({:ex_gip_raise, kind, reason, __STACKTRACE__})
  end

  defp disk_bytes(table) do
    directory = List.to_string(:mnesia.system_info(:directory))

    Enum.reduce([".DCD", ".DCL", ".DAT"], 0, fn suffix, total ->
      path = Path.join(directory, Atom.to_string(table) <> suffix)

      case File.stat(path) do
        {:ok, file} -> total + file.size
        {:error, _} -> total
      end
    end)
  end
end
