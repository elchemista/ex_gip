defmodule ExGIP.Store.KeyValue do
  @moduledoc false

  alias ExGIP.{Handle, Wire}
  alias ExGIP.Store.Archive

  @enforce_keys [:adapter, :location, :owner]
  defstruct [:adapter, :location, :owner, compact: false, hot_requests: :infinity]

  @type key :: {atom(), term(), term()}
  @type t :: %__MODULE__{
          adapter: module(),
          location: reference() | atom(),
          owner: String.t(),
          compact: boolean(),
          hot_requests: pos_integer() | :infinity
        }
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
      live_request_count: 1,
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

  @inline_events 8
  @inline_bytes 8192

  @spec request(t(), [String.t()]) :: binary() | :pruned | nil
  def request(store, key) do
    case get(store, {:request, key, nil}) do
      nil -> archived_request(get(store, {:latest, key, nil}))
      value -> value
    end
  end

  defp archived_request({:archive, _, data}), do: elem(Archive.unpack(data), 0)
  defp archived_request(_), do: nil

  defp read_head(store, key) do
    case get(store, {:latest, key, nil}) do
      {:archive, head, data} -> {:inline, head, 0, elem(Archive.unpack(data), 1)}
      previous -> previous
    end
  end

  # Most terminal records are immutable. If the storage contract is used
  # to append a correction, restore the exact body and indexes atomically.
  defp writable_head(store, key) do
    case get(store, {:latest, key, nil}) do
      {:archive, head, data} ->
        {raw, events} = Archive.unpack(data)
        :ok = put(store, {:request, key, nil}, raw)
        {:inline, head, @inline_bytes, events}

      previous ->
        previous
    end
  end

  @spec remember(t(), [String.t()], binary()) :: :ok
  def remember(store, key, raw) do
    :ok = put(store, {:request, detach_key(key), nil}, detach(raw))
    count(store, :requests, 1)
  end

  @spec request_count(t()) :: non_neg_integer()
  def request_count(store), do: counters(store).requests

  @spec live_request_count(t()) :: non_neg_integer()
  def live_request_count(store) do
    counts = counters(store)
    counts.requests - counts.tombstones
  end

  @spec review_count(t()) :: non_neg_integer()
  def review_count(store), do: counters(store).reviews

  # Small transcripts share a single row with the head. Cap both copying
  # and lookup costs. Large or legacy transcripts keep the indexed layout.

  @spec event(t(), [String.t()], pos_integer()) :: binary() | nil
  def event(store, key, sequence) do
    position = trunc(sequence)

    case read_head(store, key) do
      {:inline, {last, _, _}, _, events} when position in 1..last//1 ->
        elem(Enum.at(events, last - position), 0)

      {_, _, _} ->
        indexed_event(store, key, position)

      _ ->
        nil
    end
  end

  defp indexed_event(store, key, position) do
    case get(store, {:event, key, position}) do
      {raw, _id} -> raw
      nil -> nil
    end
  end

  @spec event_id?(t(), [String.t()], String.t()) :: boolean()
  def event_id?(store, key, id) do
    case read_head(store, key) do
      {:inline, _, _, events} -> List.keymember?(events, id, 1)
      _ -> get(store, {:event_id, key, id}) == true
    end
  end

  @spec latest(t(), [String.t()]) :: binary() | nil
  def latest(store, key) do
    case read_head(store, key) do
      {:inline, _, _, [{raw, _} | _]} -> raw
      {sequence, _, _} -> indexed_event(store, key, sequence)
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
    previous = writable_head(store, key)

    update_pending(store, key, header(previous), status)
    update_terminal(store, key, header(previous), status, observed_at)
    head = {sequence, status, observed_at}
    :ok = save_event(store, key, previous, head, {detach(raw), id})
    count(store, :events, 1)
  end

  defp header({:archive, head, _}), do: head
  defp header({:inline, head, _, _}), do: head
  defp header(head), do: head

  defp save_event(%{compact: true} = store, key, nil, {1, _, _} = head, item) do
    save_event(store, key, {:inline, {0, nil, nil}, 0, []}, head, item)
  end

  defp save_event(
         store,
         key,
         {:inline, {last, _, _}, bytes, events},
         {seq, _, _} = head,
         {raw, id} = item
       ) do
    size = bytes + byte_size(raw) + byte_size(id)

    if store.compact and seq == last + 1 and seq <= @inline_events and size <= @inline_bytes do
      put(store, {:latest, key, nil}, {:inline, head, size, [item | events]})
    else
      # In the same adapter transaction, spill once. Future appends update
      # only the new event, its identity and the head, regardless of length.
      events
      |> Enum.reverse()
      |> Enum.with_index(1)
      |> Enum.each(fn {event, n} ->
        write_indexed(store, key, n, event)
      end)

      save_event(store, key, :indexed, head, item)
    end
  end

  defp save_event(store, key, _, {sequence, _, _} = head, item) do
    :ok = write_indexed(store, key, sequence, item)
    put(store, {:latest, key, nil}, head)
  end

  defp write_indexed(store, key, position, {_raw, id} = item) do
    :ok = put(store, {:event, key, position}, item)
    put(store, {:event_id, key, id}, true)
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

    # Expire independent reviews first. If none remain we can retire a whole
    # archive without unpacking or hashing its body. Update the shared row
    # of counters just once for the whole transaction.
    unless rows == [] and reviews == [] do
      counts =
        Enum.reduce(reviews, counters(store), fn {:review_expiry, {_, digest}, nil}, counts ->
          delete_review(store, digest, counts)
        end)

      counts = Enum.reduce(rows, counts, &purge_transcript(store, &1, &2))
      :ok = put(store, @counters, counts)
    end

    length(rows)
  end

  @spec stats(t()) :: map()
  def stats(store),
    do: counters(store) |> Map.merge(store.adapter.size(store)) |> Map.merge(Archive.stats(store))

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

  defp delete_review(store, digest, counts) do
    case review_record(store, digest) do
      {_, expires_at} ->
        :ok = delete(store, {:review, digest, nil})
        :ok = delete(store, review_index(expires_at, digest))
        %{counts | reviews: counts.reviews - 1}

      nil ->
        counts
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
    entry = {recipient, [sender, id]}
    was_uncertain = match?({_, "uncertain", _}, previous)
    was_open = match?({_, old, _} when old in @open, previous)

    update_index(store, {:uncertain, entry, nil}, was_uncertain, status == "uncertain")
    update_index(store, {:pending, entry, nil}, was_open, status in @open)
  end

  defp update_pending(_, _, _, _), do: :ok

  defp update_index(store, key, false, true), do: put(store, key, true)
  defp update_index(store, key, true, false), do: delete(store, key)
  defp update_index(_, _, _, _), do: :ok

  defp update_terminal(store, key, previous, status, observed_at) do
    case previous do
      {_, old, time} when old in @terminal -> Archive.forget(store, {:prune, {time, key}, nil})
      _ -> :ok
    end

    if status in @terminal, do: Archive.track(store, {:prune, {observed_at, key}, nil})
  end

  defp purge_transcript(store, {:prune, {_, key}, nil} = index, counts) do
    latest = get(store, {:latest, key, nil})
    counts = purge_review(store, key, latest, counts)
    {sequence, _, _} = header(latest)
    if match?({n, _, _} when is_integer(n), latest), do: purge_indexed(store, key, sequence)

    :ok = delete(store, {:latest, key, nil})
    :ok = Archive.forget(store, index)
    :ok = put(store, {:request, key, nil}, :pruned)
    %{counts | events: counts.events - sequence, tombstones: counts.tombstones + 1}
  end

  defp purge_review(_, _, _, %{reviews: 0} = counts), do: counts

  defp purge_review(store, key, latest, counts) do
    body = archived_request(latest) || get(store, {:request, key, nil})
    delete_review(store, Wire.digest(body), counts)
  end

  defp purge_indexed(store, key, sequence) do
    # GIP journals only contiguous observations. Point deletes keep cleanup
    # proportional to the number of retained events for this request.
    Enum.each(1..sequence, fn position ->
      event_key = {:event, key, position}
      {_raw, id} = get(store, event_key)
      :ok = delete(store, {:event_id, key, id})
      :ok = delete(store, event_key)
    end)
  end
end
