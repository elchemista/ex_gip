defmodule ExGIP.EventRequest do
  @moduledoc false

  alias ExGIP.{Contract, Request, Store, Wire}

  @lifetime_seconds 60

  @spec sign(map(), ExGIP.identity(), String.t(), pos_integer()) ::
          {:ok, Wire.packet()} | {:error, atom()}
  def sign(state, peer, id, sequence) do
    case Store.request(state.store, [state.owner, peer, id]) do
      nil -> {:error, :unknown_request}
      :pruned -> {:error, :retired_request}
      raw -> sign_query(state, peer, id, sequence, Wire.digest(raw))
    end
  end

  defp sign_query(state, peer, id, sequence, digest) do
    query = %{
      "gip" => "0.1",
      "type" => "event_request",
      "from" => state.owner,
      "to" => peer,
      "relates_to" => id,
      "request_digest" => digest,
      "sequence" => sequence,
      "expires_at" => state.clock.() |> DateTime.add(@lifetime_seconds) |> Request.format_time()
    }

    with :ok <- validate(state, query) do
      ExGIP.Interaction.disclose(state, query, JSON.encode!(query))
    end
  end

  @spec fetch(map(), map()) :: ExGIP.Transport.response()
  def fetch(state, query) do
    with :ok <- validate(state, query),
         true <- fresh?(state.clock.(), query["expires_at"]),
         raw when is_binary(raw) <-
           Store.request(state.store, [query["from"], state.owner, query["relates_to"]]),
         true <- Wire.digest(raw) == query["request_digest"],
         {:ok, packet} <-
           ExGIP.Interaction.send_event(
             state,
             query["from"],
             query["relates_to"],
             query["sequence"]
           ) do
      {:ok, Wire.pack(packet)}
    else
      {:error, _} = error -> error
      _ -> {:error, :unknown_event}
    end
  end

  defp validate(state, query),
    do: Contract.validate(state.schemas, Contract.core("event-request"), query)

  defp fresh?(now, expires_at) do
    case DateTime.from_iso8601(expires_at) do
      {:ok, deadline, 0} ->
        remaining = DateTime.diff(deadline, now, :microsecond)
        remaining > 0 and remaining <= 2 * @lifetime_seconds * 1_000_000

      _ ->
        false
    end
  end
end
