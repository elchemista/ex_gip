defmodule ExGIP.HTTP.Response do
  @moduledoc false

  alias ExGIP.Wire

  @accepted ~s({"accepted":true})

  # This list is the public error vocabulary of the carriers. Internal reasons stay local.
  @errors %{
    invalid_packet: 400,
    invalid_contract: 400,
    invalid_fetch: 400,
    unknown_type: 400,
    unauthenticated_or_misaddressed: 401,
    expired_fetch: 401,
    disclosure_denied: 403,
    unknown_request: 404,
    unknown_event: 404,
    id_conflict: 409,
    event_conflict: 409,
    wrong_digest: 409,
    sequence_gap: 409,
    invalid_transition: 409,
    retired_request: 410,
    document_too_large: 413,
    packet_too_large: 413,
    journal_full: 503,
    gateway_unavailable: 503,
    unsupported_media_type: 415,
    rejected: 422
  }

  @spec dispatch(GenServer.server(), binary()) :: {pos_integer(), binary()}
  def dispatch(gateway, serialized) do
    case call_gateway(fn -> ExGIP.dispatch(gateway, serialized) end) do
      {:ok, :accepted} -> {202, @accepted}
      {:ok, packet} -> {200, packet}
      {:error, reason} -> error(reason)
    end
  end

  @spec manifest(GenServer.server()) :: ExGIP.result(map())
  def manifest(gateway), do: call_gateway(fn -> ExGIP.published_manifest(gateway) end)

  defp call_gateway(function) do
    function.()
  catch
    :exit, _reason -> {:error, :gateway_unavailable}
  end

  @spec error(term()) :: {pos_integer(), binary()}
  def error(reason) do
    case Map.fetch(@errors, reason) do
      {:ok, status} -> {status, JSON.encode!(%{"error" => Atom.to_string(reason)})}
      :error -> error(:rejected)
    end
  end

  @spec decode(binary()) :: {:ok, :accepted | binary()} | {:error, atom()}
  def decode(body) do
    case Wire.decode(body) do
      {:ok, %{"accepted" => true} = message} when map_size(message) == 1 ->
        {:ok, :accepted}

      {:ok, %{"error" => code} = message} when map_size(message) == 1 ->
        {:error, decode_error(code)}

      {:ok, _message} ->
        with {:ok, _packet} <- Wire.unpack(body), do: {:ok, body}

      _ ->
        {:error, :invalid_response}
    end
  end

  @spec status_matches?(integer(), atom()) :: boolean()
  def status_matches?(status, reason), do: @errors[reason] == status

  defp decode_error(code) do
    Enum.find(Map.keys(@errors), :invalid_response, &(Atom.to_string(&1) == code))
  end
end
