defmodule ExGIP.Client do
  @moduledoc """
  Sends governed requests through a carrier and syncs verified observations.

  Save the returned handle in the application performing the interaction. The caller
  gateway retains the original request body and the last contiguous observation.
  """

  alias ExGIP.{Handle, Request, Transport, Wire}

  @enforce_keys [:gateway, :transport]
  defstruct [:gateway, :transport]

  @type t :: %__MODULE__{gateway: GenServer.server(), transport: ExGIP.Transport.t()}
  @type observation :: ExGIP.document()
  @type progress :: {:ok, observation() | nil} | {:error, term()}
  @type result :: {:ok, Handle.t()} | {:error, term()}
  @terminal ~w(alternative declined expired completed failed)

  @doc "Uses a caller gateway with a transport implementation and its options."
  @spec new(GenServer.server(), ExGIP.Transport.t()) :: t()
  def new(gateway, {module, _} = transport) when is_atom(module),
    do: %__MODULE__{gateway: gateway, transport: transport}

  @doc """
  Persists and transmits a proposal. A delivery error returns
  `{:error, {:delivery_failed, handle, reason}}` so the same proposal can be retried.
  An exception or throw inside a carrier is reported as `:transport_failure`.
  """
  @spec submit(t(), Request.t() | binary()) :: result()
  def submit(client, %Request{} = request) do
    with {:ok, raw} <- encode(request), do: submit(client, raw)
  end

  def submit(client, raw) when is_binary(raw) do
    with {:ok, packet} <- ExGIP.send_request(client.gateway, raw),
         {:ok, doc} <- Wire.decode(packet.body) do
      deliver(client, %Handle{peer: doc["to"], id: doc["id"]}, packet)
    end
  end

  defp encode(request) do
    {:ok, Request.encode(request)}
  rescue
    _encoding_failure -> {:error, :invalid_submission}
  end

  @doc "Resends the journaled bytes under current caller disclosure policy."
  @spec retry(t(), Handle.t()) :: result()
  def retry(client, %Handle{} = handle) do
    with {:ok, packet} <- ExGIP.retry(client.gateway, handle.peer, handle.id) do
      deliver(client, handle, packet)
    end
  end

  @doc """
  Proves delivery of these exact request bytes with a verified contiguous event.
  A receipt proves intake even when the receiver later declines. If needed this
  fetches the first event only. It never submits, retries or advances a request.
  """
  @spec delivery_receipt(t(), Request.t()) :: {:ok, observation()} | {:error, term()}
  def delivery_receipt(client, %Request{} = request)
      when is_binary(request.to) and is_binary(request.id) do
    handle = %Handle{peer: request.to, id: request.id}

    with {:ok, raw} <- encode(request),
         digest = Wire.digest(raw),
         {:ok, event} <- first_known(client, handle, digest) do
      verify_receipt(event, request, digest)
    end
  end

  def delivery_receipt(_, %Request{}), do: {:error, :invalid_submission}

  defp first_known(client, handle, digest) do
    # Check the saved bytes before disclosing a request digest to the peer.
    case ExGIP.receipt_status(client.gateway, handle.peer, handle.id, digest) do
      {:ok, nil} -> fetch_receipt(client, handle)
      result -> result
    end
  end

  defp fetch_receipt(client, handle) do
    case fetch(client, handle, 1) do
      {:ok, _} = result ->
        result

      {:error, reason} = error ->
        # Another synchronizer may have verified intake while the query was in flight.
        case status(client, handle) do
          {:ok, nil} when reason == :unknown_event -> {:error, :delivery_unconfirmed}
          {:ok, nil} -> error
          result -> result
        end
    end
  end

  defp verify_receipt(event, request, digest) do
    if event["from"] == request.to and event["to"] == request.from and
         event["relates_to"] == request.id and event["request_digest"] == digest do
      {:ok, Map.take(event, ~w(id from to relates_to sequence status request_digest))}
    else
      {:error, :receipt_mismatch}
    end
  end

  @doc "Returns the last verified local outcome, or nil before the first receipt."
  @spec status(t(), Handle.t()) :: progress()
  def status(client, %Handle{} = handle),
    do: ExGIP.status(client.gateway, :outbound, handle.peer, handle.id)

  @doc """
  Lazily pulls contiguous events available now. Enumeration stops at a terminal
  event, the first missing event, or after emitting a single transport or validation error.
  """
  @spec observations(t(), Handle.t()) :: Enumerable.t()
  def observations(client, %Handle{} = handle) do
    Stream.unfold({:start, client, handle}, fn
      {:start, client, handle} ->
        case status(client, handle) do
          {:ok, latest} -> unfold_next(client, handle, latest)
          {:error, _} = error -> {error, :stop}
        end

      {:next, client, handle, latest} ->
        unfold_next(client, handle, latest)

      :stop ->
        nil
    end)
  end

  @doc """
  Updates the local projection from the carrier. Pulls up to `:limit` events
  per call, defaulting to 32. Call again to continue if more events are available.
  A successful sync includes any newer observation already verified by another caller.
  """
  @spec sync(t(), Handle.t(), keyword()) :: progress()
  def sync(client, %Handle{} = handle, opts \\ []) do
    limit = Keyword.get(opts, :limit, 32)

    if not (is_integer(limit) and limit > 0),
      do: raise(ArgumentError, "expected a positive observation limit")

    client
    |> observations(handle)
    |> Stream.take(limit)
    |> Enum.reduce(nil, fn result, _previous -> result end)
    |> case do
      {:error, _} = error -> error
      {:ok, %{"status" => state}} = event when state in @terminal -> event
      _ -> status(client, handle)
    end
  end

  defp unfold_next(_, _, %{"status" => state}) when state in @terminal, do: nil

  defp unfold_next(client, handle, latest) do
    sequence = if latest, do: latest["sequence"] + 1, else: 1

    case fetch(client, handle, sequence) do
      {:ok, observation} = event -> {event, {:next, client, handle, observation}}
      {:error, :unknown_event} -> nil
      {:error, _} = error -> {error, :stop}
    end
  end

  defp fetch(client, handle, sequence) do
    with {:ok, query} <- ExGIP.event_request(client.gateway, handle.peer, handle.id, sequence),
         {:ok, packed} when is_binary(packed) <- exchange(client, query) do
      ExGIP.ingest_event(client.gateway, packed, handle.peer, handle.id, sequence)
    else
      {:error, _} = error -> error
      _ -> {:error, :unexpected_transport_response}
    end
  end

  @doc false
  @spec deliver(t(), Handle.t(), Wire.packet()) :: result()
  def deliver(client, handle, packet) do
    case exchange(client, packet) do
      {:ok, :accepted} -> {:ok, handle}
      {:error, reason} -> {:error, {:delivery_failed, handle, reason}}
      _ -> {:error, {:delivery_failed, handle, :unexpected_transport_response}}
    end
  end

  defp exchange(%{transport: adapter}, packet) do
    Transport.exchange(adapter, Wire.pack(packet))
  catch
    kind, _reason when kind in [:error, :throw] -> {:error, :transport_failure}
  end
end
