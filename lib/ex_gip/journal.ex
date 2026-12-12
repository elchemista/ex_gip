defmodule ExGIP.Journal do
  @moduledoc false

  @defaults [
    max_requests: 100_000,
    max_live_requests: :infinity,
    max_reviews: 100_000,
    max_events: 256,
    max_document_bytes: 1_048_576
  ]
  @type limits :: %{
          max_requests: pos_integer() | :infinity,
          max_live_requests: pos_integer() | :infinity,
          max_reviews: pos_integer() | :infinity,
          max_events: pos_integer(),
          max_document_bytes: pos_integer()
        }

  @spec configure(keyword()) :: limits()
  def configure(options) do
    limits = @defaults |> Keyword.merge(options) |> Map.new()

    %{max_requests: requests, max_reviews: reviews, max_events: events, max_document_bytes: bytes} =
      limits

    unless valid_capacity?(requests) and valid_capacity?(limits.max_live_requests) and
             valid_capacity?(reviews) and
             is_integer(events) and events >= 3 and
             is_integer(bytes) and bytes >= 1024 do
      raise ArgumentError, "invalid journal limits"
    end

    limits
  end

  defp valid_capacity?(:infinity), do: true
  defp valid_capacity?(limit), do: is_integer(limit) and limit > 0

  @spec store_review(ExGIP.Store.t(), limits(), String.t(), binary(), integer()) ::
          :ok | {:error, :review_limit}
  def store_review(store, limits, digest, raw, expires_at) do
    if limits.max_reviews == :infinity or ExGIP.Store.review_count(store) < limits.max_reviews or
         is_binary(ExGIP.Store.review(store, digest)) do
      ExGIP.Store.put_review(store, digest, raw, expires_at)
    else
      {:error, :review_limit}
    end
  end

  @spec remember(ExGIP.Store.t(), limits(), ExGIP.Store.key(), binary()) ::
          :ok | {:error, :journal_full}
  def remember(store, limits, key, raw) do
    # Called only for a new identity, inside the same transaction as the write.
    # Existing requests can still advance or reconcile while either limit is full.
    cond do
      limits.max_requests != :infinity and
          ExGIP.Store.request_count(store) >= limits.max_requests ->
        {:error, :journal_full}

      limits.max_live_requests != :infinity and
          ExGIP.Store.live_request_count(store) >= limits.max_live_requests ->
        {:error, :journal_full}

      true ->
        ExGIP.Store.remember(store, key, raw)
    end
  end

  @spec document(limits(), binary()) :: :ok | {:error, :document_too_large}
  def document(limits, bytes) do
    if byte_size(bytes) <= limits.max_document_bytes, do: :ok, else: {:error, :document_too_large}
  end

  @spec packet(limits(), binary()) :: :ok | {:error, :document_too_large}
  def packet(limits, bytes) do
    # Base64 rounds to groups of four. The rest holds the detached signature
    # and framing overhead. The decoded body has its own exact byte limit.
    max_bytes = div(limits.max_document_bytes + 2, 3) * 4 + 256
    if byte_size(bytes) <= max_bytes, do: :ok, else: {:error, :document_too_large}
  end

  @spec capacity(ExGIP.Store.t(), limits()) :: map()
  def capacity(store, limits) do
    stats = ExGIP.Store.stats(store)

    %{
      requests: usage(stats.requests, limits.max_requests),
      live_requests: usage(stats.requests - stats.tombstones, limits.max_live_requests),
      tombstones: stats.tombstones,
      reviews: usage(stats.reviews, limits.max_reviews)
    }
  end

  defp usage(used, :infinity),
    do: %{used: used, remaining: :infinity, limit: :infinity, status: :ok}

  defp usage(used, limit) do
    status =
      cond do
        used >= limit -> :full
        used * 5 >= limit * 4 -> :warning
        true -> :ok
      end

    %{used: used, remaining: max(limit - used, 0), limit: limit, status: status}
  end
end
