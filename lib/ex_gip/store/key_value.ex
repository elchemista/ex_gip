defmodule ExGIP.Store.KeyValue do
  @moduledoc false

  alias ExGIP.{Handle, Wire}

  @enforce_keys [:adapter, :location, :owner]
  defstruct [:adapter, :location, :owner]

  @type key :: {atom(), term(), term()}
  @type t :: %__MODULE__{adapter: module(), location: reference() | atom(), owner: String.t()}
  @type size :: %{memory_bytes: non_neg_integer() | nil, disk_bytes: non_neg_integer() | nil}

  @callback get(t(), key()) :: term()
  @callback put(t(), key(), term()) :: :ok
  @callback delete(t(), key()) :: :ok
  @callback next(t(), key()) :: key() | nil
  @callback size(t()) :: size()

  @open ~w(received needs_information awaiting_approval admitted)
  @terminal ~w(alternative declined expired completed failed)
  @counters {:stats, nil, nil}

  # Both ordered stores share the same logical indexes and transactional updates.
  defmacro __using__(_options) do
    shared = [
      request: 2,
      remember: 3,
      request_count: 1,
      review_count: 1,
      event: 3,
      event_id?: 3,
      latest: 2,
      append: 5,
      pending: 4,
      uncertain: 4,
      relation: 2,
      put_relation: 3,
      review: 2,
      put_review: 4,
      resources: 1,
      put_resources: 2,
      prune: 3,
      stats: 1
    ]

    delegates =
      for {name, arity} <- shared do
        params = Macro.generate_arguments(arity, __MODULE__)

        quote do
          @impl ExGIP.Store
          defdelegate unquote(name)(unquote_splicing(params)), to: ExGIP.Store.KeyValue
        end
      end

    quote do
      @behaviour ExGIP.Store
      @behaviour ExGIP.Store.KeyValue
      alias ExGIP.Store.KeyValue
      unquote_splicing(delegates)
    end
  end

  @spec request(t(), [String.t()]) :: binary() | :pruned | nil
  def request(store, key), do: get(store, {:request, key, nil})

  @spec remember(t(), [String.t()], binary()) :: :ok
  def remember(store, key, raw) do
    :ok = put(store, {:request, detach_key(key), nil}, detach(raw))
    count(store, :requests, 1)
  end

  @spec request_count(t()) :: non_neg_integer()
  def request_count(store), do: counters(store).requests

  @spec review_count(t()) :: non_neg_integer()
  def review_count(store), do: counters(store).reviews

  @spec event(t(), [String.t()], pos_integer()) :: binary() | nil
  def event(store, key, sequence) do
    case get(store, {:event, key, trunc(sequence)}) do
      {raw, _id} -> raw
      nil -> nil
    end
  end

  @spec event_id?(t(), [String.t()], String.t()) :: boolean()
  def event_id?(store, key, id), do: get(store, {:event_id, key, id}) == true

  @spec latest(t(), [String.t()]) :: binary() | nil
  def latest(store, key) do
    case get(store, {:latest, key, nil}) do
      {sequence, _, _} -> event(store, key, sequence)
      nil -> nil
    end
  end

  @spec append(t(), [String.t()], ExGIP.document(), binary(), integer()) :: :ok
  def append(store, key, event, raw, observed_at) do
    key = detach_key(key)
    status = event |> Map.fetch!("status") |> detach()
    # JSON Schema accepts integral floats. The index has one key per position.
    sequence = event |> Map.fetch!("sequence") |> trunc()
    id = event |> Map.fetch!("id") |> detach()
    previous = get(store, {:latest, key, nil})

    update_pending(store, key, previous, status)
    update_terminal(store, key, previous, status, observed_at)
    :ok = put(store, {:event, key, sequence}, {detach(raw), id})
    :ok = put(store, {:event_id, key, id}, true)
    :ok = put(store, {:latest, key, nil}, {sequence, status, observed_at})
    count(store, :events, 1)
  end

  @spec pending(t(), String.t(), Handle.t() | nil, pos_integer()) :: [Handle.t()]
  def pending(store, owner, cursor, limit), do: page(store, :pending, owner, cursor, limit)

  @spec uncertain(t(), String.t(), Handle.t() | nil, pos_integer()) :: [Handle.t()]
  def uncertain(store, owner, cursor, limit), do: page(store, :uncertain, owner, cursor, limit)

  defp page(store, index, owner, cursor, limit) do
    after_key = if cursor, do: [cursor.peer, cursor.id], else: []

    store
    |> forward({index, {owner, after_key}, nil})
    |> Stream.take_while(&match?({^index, {^owner, _}, nil}, &1))
    |> Stream.map(fn {^index, {^owner, [peer, id]}, nil} -> %Handle{peer: peer, id: id} end)
    |> Enum.take(limit)
  end

  @spec relation(t(), String.t()) :: binary() | nil
  def relation(store, id), do: get(store, {:relation, id, nil})

  @spec put_relation(t(), String.t(), binary()) :: :ok
  def put_relation(store, id, raw), do: put(store, {:relation, detach(id), nil}, detach(raw))

  @spec review(t(), String.t()) :: binary() | nil
  def review(store, digest) do
    case review_record(store, digest) do
      {raw, _expiry} -> raw
      nil -> nil
    end
  end

  @spec put_review(t(), String.t(), binary(), integer()) :: :ok
  def put_review(store, digest, raw, expires_at) do
    digest = detach(digest)

    case review_record(store, digest) do
      {_, ^expires_at} -> :ok
      {_, previous} -> delete(store, review_index(previous, digest))
      nil -> count(store, :reviews, 1)
    end

    :ok = put(store, review_index(expires_at, digest), true)
    put(store, {:review, digest, nil}, {detach(raw), expires_at})
  end

  @spec resources(t()) :: binary()
  def resources(store), do: get(store, {:resources, nil, nil}) || "{}"

  @spec put_resources(t(), binary()) :: :ok
  def put_resources(store, raw), do: put(store, {:resources, nil, nil}, detach(raw))

  @spec prune(t(), integer(), pos_integer()) :: non_neg_integer()
  def prune(store, before, limit) do
    # Read both index pages before deleting anything. Mnesia otherwise merges
    # every next/2 call with the growing transaction write set.
    rows = due(store, :prune, before, limit)
    reviews = due(store, :review_expiry, before, limit)
    Enum.each(rows, &purge_transcript(store, &1))
    Enum.each(reviews, fn {:review_expiry, {_, digest}, nil} -> delete_review(store, digest) end)
    length(rows)
  end

  @spec stats(t()) :: map()
  def stats(store), do: Map.merge(counters(store), store.adapter.size(store))

  # Retained keys must not pin the original packet through a sub-binary.
  defp detach_key(key), do: Enum.map(key, &detach/1)

  defp detach(bytes) do
    if :binary.referenced_byte_size(bytes) > byte_size(bytes),
      do: :binary.copy(bytes),
      else: bytes
  end

  defp get(store, key), do: store.adapter.get(store, key)
  defp put(store, key, value), do: store.adapter.put(store, key, value)
  defp delete(store, key), do: store.adapter.delete(store, key)

  defp forward(store, cursor) do
    Stream.unfold(cursor, fn key ->
      case store.adapter.next(store, key) do
        nil -> nil
        next_key -> {next_key, next_key}
      end
    end)
  end

  defp due(store, index, before, limit) do
    store
    |> forward({index, {}, nil})
    |> Stream.take_while(fn
      {^index, {timestamp, _key}, nil} -> timestamp <= before
      _ -> false
    end)
    |> Enum.take(limit)
  end

  defp review_record(store, digest), do: get(store, {:review, digest, nil})
  defp review_index(expires_at, digest), do: {:review_expiry, {expires_at, digest}, nil}

  defp delete_review(store, digest) do
    case review_record(store, digest) do
      {_, expires_at} ->
        :ok = delete(store, {:review, digest, nil})
        :ok = delete(store, review_index(expires_at, digest))
        count(store, :reviews, -1)

      nil ->
        :ok
    end
  end

  defp counters(store) do
    get(store, @counters) || %{requests: 0, tombstones: 0, reviews: 0, events: 0}
  end

  defp count(store, counter, delta) do
    put(store, @counters, Map.update!(counters(store), counter, &(&1 + delta)))
  end

  defp update_pending(store, [sender, recipient, id], previous, status)
       when recipient == store.owner do
    uncertain = {:uncertain, {recipient, [sender, id]}, nil}
    if status == "uncertain", do: put(store, uncertain, true)
    if match?({_, "uncertain", _}, previous), do: delete(store, uncertain)
    key = {:pending, {recipient, [sender, id]}, nil}
    was_open = match?({_, old, _} when old in @open, previous)

    case {was_open, status in @open} do
      {false, true} -> put(store, key, true)
      {true, false} -> delete(store, key)
      _ -> :ok
    end
  end

  defp update_pending(_, _, _, _), do: :ok

  defp update_terminal(store, key, previous, status, observed_at) do
    case previous do
      {_, old, time} when old in @terminal -> delete(store, {:prune, {time, key}, nil})
      _ -> :ok
    end

    if status in @terminal, do: put(store, {:prune, {observed_at, key}, nil}, true)
  end

  defp purge_transcript(store, {:prune, {_, key}, nil} = index) do
    digest = store |> request(key) |> Wire.digest()

    :ok = delete_review(store, digest)

    {sequence, _, _} = get(store, {:latest, key, nil})

    # GIP journals only contiguous observations. Point deletes keep cleanup
    # proportional to the number of retained events for this request.
    Enum.each(1..sequence, fn position ->
      event_key = {:event, key, position}
      {_raw, id} = get(store, event_key)
      :ok = delete(store, {:event_id, key, id})
      :ok = delete(store, event_key)
    end)

    :ok = delete(store, {:latest, key, nil})
    :ok = delete(store, index)
    :ok = put(store, {:request, key, nil}, :pruned)
    :ok = count(store, :events, -sequence)
    count(store, :tombstones, 1)
  end
end
