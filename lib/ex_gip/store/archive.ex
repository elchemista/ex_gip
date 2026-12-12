defmodule ExGIP.Store.Archive do
  @moduledoc false

  alias ExGIP.Store.KeyValue

  @state {:history, nil, nil}
  @max_events 32
  @max_bytes 256 * 1024

  # Arrival order is independent of the wall clock, including ties. The
  # expiry index also holds the back pointer for early pruning or correction.
  @spec track(KeyValue.t(), KeyValue.key()) :: :ok
  def track(%{hot_requests: :infinity} = store, index),
    do: store.adapter.put(store, index, true)

  def track(store, index) do
    state = state(store)
    # A reduced limit on reopen drains gradually, without a table scan.
    state = evict(store, state)
    state = evict(store, state)
    serial = state.serial + 1
    :ok = store.adapter.put(store, {:recent, serial, nil}, index)
    :ok = store.adapter.put(store, index, serial)
    save(store, %{state | serial: serial, recent: state.recent + 1})
  end

  @spec forget(KeyValue.t(), KeyValue.key()) :: :ok
  def forget(store, index) do
    case store.adapter.get(store, index) do
      serial when is_integer(serial) ->
        :ok = store.adapter.delete(store, {:recent, serial, nil})
        state = state(store)
        :ok = save(store, %{state | recent: state.recent - 1})

      {:archived, bytes} ->
        state = state(store)
        :ok = save(store, %{state | packed: state.packed - 1, bytes: state.bytes - bytes})

      _ ->
        :ok
    end

    store.adapter.delete(store, index)
  end

  @spec stats(KeyValue.t()) :: map()
  def stats(store) do
    state = state(store)
    %{archived_requests: state.packed, archive_bytes: state.bytes}
  end

  defp state(store) do
    store.adapter.get(store, @state) || %{recent: 0, serial: 0, packed: 0, bytes: 0}
  end

  defp save(store, state), do: store.adapter.put(store, @state, state)

  defp evict(store, state) when state.recent < store.hot_requests, do: state

  defp evict(store, state) do
    slot = store.adapter.next(store, {:recent, 0, nil})
    {:prune, {_, key}, nil} = index = store.adapter.get(store, slot)
    :ok = store.adapter.delete(store, slot)
    state = %{state | recent: state.recent - 1}

    case pack(store, key) do
      :skip ->
        :ok = store.adapter.put(store, index, true)
        state

      {:ok, bytes} ->
        :ok = store.adapter.put(store, index, {:archived, bytes})
        %{state | packed: state.packed + 1, bytes: state.bytes + bytes}
    end
  end

  # Bound the amount of data an unrelated completion can move. Large
  # histories keep their point indexes and follow normal retention.
  defp pack(store, key) do
    raw = store.adapter.get(store, {:request, key, nil})
    latest = store.adapter.get(store, {:latest, key, nil})

    with true <- is_binary(raw) and byte_size(raw) <= @max_bytes,
         {:ok, head, events} <- events(store, key, latest),
         {:ok, data} <- encode(raw, events) do
      if match?({_, _, _}, latest), do: remove_indexes(store, key, events)
      :ok = store.adapter.delete(store, {:request, key, nil})
      :ok = store.adapter.put(store, {:latest, key, nil}, {:archive, head, data})
      {:ok, byte_size(data)}
    else
      _ -> :skip
    end
  end

  defp events(_, _, {:inline, {count, _, _} = head, _, items}) when length(items) == count,
    do: {:ok, head, items}

  defp events(store, key, {count, _, _} = head) when count in 1..@max_events do
    gather(store, key, head, 1, @max_bytes, [])
  end

  defp events(_, _, _), do: :skip

  defp gather(_, _, _, _, budget, _) when budget < 0, do: :skip

  defp gather(_, _, {count, _, _} = head, n, _, acc) when n > count, do: {:ok, head, acc}

  defp gather(store, key, head, n, budget, acc) do
    case store.adapter.get(store, {:event, key, n}) do
      {raw, id} = item when is_binary(raw) and is_binary(id) ->
        gather(store, key, head, n + 1, budget - byte_size(raw) - byte_size(id), [item | acc])

      _ ->
        # An incomplete older transcript must not block an unrelated completion.
        :skip
    end
  end

  defp remove_indexes(store, key, events) do
    events
    |> Enum.reverse()
    |> Enum.with_index(1)
    |> Enum.each(fn {{_, id}, n} ->
      :ok = store.adapter.delete(store, {:event, key, n})
      :ok = store.adapter.delete(store, {:event_id, key, id})
    end)
  end

  @spec encode(binary(), [{binary(), binary()}]) :: {:ok, binary()} | :skip
  def encode(raw, events) do
    with true <- valid?(raw, events),
         true <- :erlang.external_size({raw, events}) <= @max_bytes,
         <<131, 80, _::binary>> = data <- :erlang.term_to_binary({raw, events}, compressed: 3) do
      {:ok, data}
    else
      _ -> :skip
    end
  end

  # Only adapter-generated compressed external terms of binaries and lists
  # enter this path. Never process incoming wire bytes as an external term.
  @spec unpack(binary()) :: {binary(), [{binary(), binary()}]}
  def unpack(<<131, 80, size::32, _::binary>> = data)
      when size <= @max_bytes and byte_size(data) <= @max_bytes do
    with {{raw, events}, used} when used == byte_size(data) <-
           :erlang.binary_to_term(data, [:safe, :used]),
         true <- valid?(raw, events) do
      {raw, events}
    else
      _ -> raise ArgumentError, "invalid journal archive"
    end
  end

  def unpack(_), do: raise(ArgumentError, "invalid journal archive")

  defp valid?(raw, events) when is_binary(raw) and length(events) in 1..@max_events do
    Enum.all?(events, &match?({body, id} when is_binary(body) and is_binary(id), &1))
  end

  defp valid?(_, _), do: false
end
