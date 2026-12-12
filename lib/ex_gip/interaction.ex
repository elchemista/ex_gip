defmodule ExGIP.Interaction do
  @moduledoc false
  alias ExGIP.{Contract, Governance, Journal, Request, Store, Wire}
  alias ExGIP.Service.Activation

  @open ~w(received needs_information awaiting_approval admitted)
  @review ~w(needs_information awaiting_approval alternative declined expired admitted)

  @spec dispatch(map(), binary()) :: ExGIP.Transport.response()
  def dispatch(state, serialized) do
    with {:ok, packet} <- unpack(state, serialized),
         {:ok, doc} <- verify(state, packet) do
      dispatch_document(state, doc, packet.body)
    end
  end

  defp dispatch_document(state, %{"type" => "request"} = doc, raw) do
    with {:ok, _local_observation} <- receive_request(state, doc, raw), do: {:ok, :accepted}
  end

  defp dispatch_document(state, %{"type" => "event_request"} = doc, _raw),
    do: ExGIP.EventRequest.fetch(state, doc)

  defp dispatch_document(_, _, _), do: {:error, :unknown_type}

  @spec ingest(map(), Wire.packet() | binary()) :: ExGIP.result(ExGIP.document())
  def ingest(s, serialized) when is_binary(serialized) do
    with {:ok, packet} <- unpack(s, serialized), do: ingest(s, packet)
  end

  def ingest(s, packet) do
    with {:ok, doc} <- verify(s, packet) do
      case doc["type"] do
        "request" -> receive_request(s, doc, packet.body)
        "outcome" -> receive_outcome(s, doc, packet.body)
        _ -> {:error, :unknown_type}
      end
    end
  end

  # Check the packed size before decoding and bind the signed response to
  # the exact query before it can change any journal.
  @spec ingest_event(map(), binary(), ExGIP.identity(), String.t(), pos_integer()) ::
          ExGIP.result(ExGIP.document())
  def ingest_event(state, packed, peer, id, sequence) do
    with {:ok, packet} <- unpack(state, packed),
         {:ok, doc} <- verify(state, packet) do
      case doc do
        %{"type" => "outcome", "from" => ^peer, "relates_to" => ^id, "sequence" => ^sequence} ->
          receive_outcome(state, doc, packet.body)

        _ ->
          {:error, :unexpected_transport_response}
      end
    end
  end

  @spec receipt_status(map(), Store.key(), binary()) :: ExGIP.result(ExGIP.document() | nil)
  def receipt_status(state, key, digest) do
    case Store.request(state.store, key) do
      nil ->
        {:error, :unknown_request}

      :pruned ->
        {:error, :retired_request}

      raw ->
        if Wire.digest(raw) == digest do
          latest = Store.latest(state.store, key)
          {:ok, latest && JSON.decode!(latest)}
        else
          {:error, :receipt_mismatch}
        end
    end
  end

  defp unpack(state, bytes) do
    with :ok <- Journal.packet(state.limits, bytes), do: Wire.unpack(bytes)
  end

  defp verify(state, %{body: raw} = packet) when is_binary(raw) do
    with :ok <- Journal.document(state.limits, raw),
         do: Wire.verify(packet, state.owner, state.peers)
  end

  defp verify(_, _), do: {:error, :invalid_packet}

  defp receive_request(s, r, raw) do
    key = journal_key(s, r)

    with :ok <- Contract.validate(s.schemas, Contract.core("request"), r),
         {:ok, binding} <- bind_request(s, key, raw) do
      case binding do
        :new -> record_intake(s, r, raw)
        :existing -> {:ok, JSON.decode!(Store.latest(s.store, key))}
      end
    end
  end

  defp record_intake(state, request, raw) do
    reference = request["capability"]

    case Activation.intake_reason(state, reference) do
      nil ->
        record(state, request, raw, 1, "received", Activation.receipt_reason(state, reference))

      reason ->
        with {:ok, _} <- record(state, request, raw, 1, "received"),
             do: record(state, request, raw, 2, "declined", reason)
    end
  end

  @doc false
  @spec receive_local(map(), ExGIP.Store.key(), ExGIP.document()) ::
          ExGIP.result(ExGIP.document())
  def receive_local(state, key, request) do
    with {:ok, raw, request} <- Wire.encode_object(request),
         :ok <- Journal.document(state.limits, raw) do
      receive_request(Map.put(state, :local_service_key, key), request, raw)
    else
      {:error, reason} when reason in [:invalid_json, :duplicate_key] ->
        {:error, :invalid_contract}

      error ->
        error
    end
  end

  defp bind_request(s, key, raw) do
    case Store.request(s.store, key) do
      nil ->
        with :ok <- Journal.remember(s.store, s.limits, key, raw), do: {:ok, :new}

      :pruned ->
        {:error, :retired_request}

      ^raw ->
        {:ok, :existing}

      _ ->
        {:error, :id_conflict}
    end
  end

  @spec status(map(), [String.t()]) :: ExGIP.result(ExGIP.document() | nil)
  def status(s, key) do
    case Store.latest(s.store, key) do
      nil ->
        case Store.request(s.store, key) do
          :pruned -> {:error, :retired_request}
          nil -> {:error, :unknown_request}
          _ -> {:ok, nil}
        end

      raw ->
        {:ok, JSON.decode!(raw)}
    end
  end

  @spec advance(map(), ExGIP.identity(), String.t()) :: ExGIP.result(ExGIP.document())
  def advance(state, sender, id) do
    key = [sender, state.owner, id]

    case Store.request(state.store, key) do
      nil ->
        {:error, :unknown_request}

      :pruned ->
        {:error, :retired_request}

      raw ->
        previous = state.store |> Store.latest(key) |> JSON.decode!()

        state =
          if String.starts_with?(sender, "local-service:"),
            do: Map.put(state, :local_service_key, key),
            else: state

        advance_open(state, raw, previous)
    end
  end

  defp advance_open(state, raw, %{"status" => previous_status} = previous)
       when previous_status in @open do
    request = JSON.decode!(raw)
    {status, reason} = evaluate_intake(state, request, raw, previous)
    sequence = previous["sequence"] + 1

    cond do
      status == "admitted" and previous_status == "admitted" ->
        execute(state, request, raw, sequence, previous)

      status == previous_status and reason == previous["reason"] ->
        {:ok, previous}

      status in @open and sequence >= state.limits.max_events ->
        record(state, request, raw, sequence, "declined", "history_limit")

      true ->
        record(state, request, raw, sequence, status, reason)
    end
  end

  defp advance_open(_, _, previous), do: {:ok, previous}

  # A receipt signed before activation could have referred to a version that did not exist.
  defp evaluate_intake(state, request, raw, %{"status" => "received"} = receipt) do
    reference = request["capability"]

    state =
      if is_nil(receipt["reason"]) and Activation.introduced_after_bootstrap?(state, reference),
        do: update_in(state.caps, &Map.delete(&1, reference)),
        else: state

    Governance.evaluate(state, request, raw)
  end

  defp evaluate_intake(state, request, raw, _), do: Governance.evaluate(state, request, raw)

  defp execute(s, r, raw, seq, previous) do
    resources = s.store |> Store.resources() |> JSON.decode!()

    cap = s.caps[r["capability"]]

    case Activation.execute(s, r, resources) do
      :external when seq >= s.limits.max_events ->
        # A release still needs an uncertain event and a terminal observation.
        record(s, r, raw, seq, "declined", "history_limit")

      :external ->
        if cap["governance"]["effects"] == [] or Map.has_key?(s, :local_service_key),
          do: {:error, :external_effect_unavailable},
          else: {:ok, previous}

      {:ok, output, next} when is_map(next) ->
        with {:ok, output} <- validated_output(s.schemas, cap["output"], output),
             {:ok, staged} <- staged_resources(cap["governance"]["effects"], resources, next) do
          commit_output(s, r, raw, seq, output, staged)
        else
          {:error, reason} -> record(s, r, raw, seq, "failed", reason)
        end

      {:error, _} ->
        record(s, r, raw, seq, "failed", "local_failure")

      _ ->
        record(s, r, raw, seq, "failed", "invalid_handler_result")
    end
  end

  @spec external(map(), tuple()) :: ExGIP.result(map())
  def external(_, {_, "local-service:" <> _, _}), do: {:error, :external_effect_unavailable}

  def external(_, {:resolve, "local-service:" <> _, _, _, _}),
    do: {:error, :external_effect_unavailable}

  def external(s, {:release, sender, id}) do
    with {:ok, event, raw, request} <- admitted_request(s, sender, id),
         :ok <- authorize_release(s, request, raw, event),
         {:ok, attempt} <-
           record(s, request, raw, event["sequence"] + 1, "uncertain", "awaiting_observation") do
      {:ok, %{request: request, effect_id: attempt["request_digest"]}}
    end
  end

  def external(s, {:resolve, sender, id, digest, result}) do
    key = [sender, s.owner, id]

    case status(s, key) do
      {:ok, %{"status" => state, "request_digest" => stored}}
      when state in ["uncertain", "completed", "failed"] and stored != digest ->
        {:error, :receipt_mismatch}

      {:ok, %{"status" => "uncertain", "sequence" => sequence}} ->
        raw = Store.request(s.store, key)
        settle(s, JSON.decode!(raw), raw, sequence + 1, result)

      {:ok, %{"status" => terminal} = event} when terminal in ["completed", "failed"] ->
        replay_settlement(s.store, key, event, result)

      {:ok, _} ->
        {:error, :invalid_transition}

      error ->
        error
    end
  end

  # A repeated acknowledgement can outlive the handler and the active contract.
  # Only an actual handoff followed by this exact result is a replay.
  defp replay_settlement(store, key, event, result) do
    digest = event["request_digest"]

    with true <- same_result?(event, result),
         raw when is_binary(raw) <- Store.event(store, key, event["sequence"] - 1),
         %{
           "status" => "uncertain",
           "reason" => "awaiting_observation",
           "request_digest" => ^digest
         } <-
           JSON.decode!(raw) do
      {:ok, event}
    else
      _ -> {:error, :invalid_transition}
    end
  end

  defp same_result?(%{"status" => "failed", "reason" => "provider_failure"}, :failed), do: true

  defp same_result?(%{"status" => "completed", "output" => original}, {:ok, output}),
    do: match?({:ok, _, ^original}, Wire.encode_object(output))

  defp same_result?(_, _), do: false

  defp admitted_request(s, sender, id) do
    key = [sender, s.owner, id]

    case status(s, key) do
      {:ok, %{"status" => "admitted"} = event} ->
        raw = Store.request(s.store, key)
        {:ok, event, raw, JSON.decode!(raw)}

      {:ok, _} ->
        {:error, :invalid_transition}

      error ->
        error
    end
  end

  defp authorize_release(s, r, raw, event) do
    cond do
      event["sequence"] + 2 > s.limits.max_events ->
        {:error, :history_limit}

      not match?({"admitted", _}, Governance.evaluate(s, r, raw)) ->
        {:error, :not_admitted}

      not match?([_ | _], s.caps[r["capability"]]["governance"]["effects"]) ->
        {:error, :undeclared_effect}

      Activation.execute(s, r, JSON.decode!(Store.resources(s.store))) != :external ->
        {:error, :not_external}

      true ->
        :ok
    end
  end

  defp settle(s, request, raw, seq, {:ok, output}) do
    # The historical contract remains valid for an effect already handed off.
    # Retirement or revocation blocks new releases, never a provider receipt.
    with {:ok, cap} <- Map.fetch(s.caps, request["capability"]),
         {:ok, validated} <- validated_output(s.schemas, cap["output"], output) do
      record(s, request, raw, seq, "completed", nil, validated)
    else
      :error -> {:error, :unknown_capability}
      {:error, "invalid_output"} -> {:error, :invalid_output}
      error -> error
    end
  end

  defp settle(s, request, raw, seq, :failed),
    do: record(s, request, raw, seq, "failed", "provider_failure")

  defp settle(_, _, _, _, _), do: {:error, :unconfirmed_result}

  defp validated_output(schemas, schema, output) do
    with {:ok, _bytes, document} <- Wire.encode_object(output),
         :ok <- Contract.validate(schemas, schema, document) do
      {:ok, document}
    else
      _ -> {:error, "invalid_output"}
    end
  end

  defp staged_resources(_effects, resources, resources), do: {:ok, nil}
  defp staged_resources([], _resources, _next), do: {:error, "undeclared_effect"}

  defp staged_resources(_effects, _resources, next) do
    case Wire.encode_object(next) do
      {:ok, bytes, _document} -> {:ok, bytes}
      {:error, _reason} -> {:error, "invalid_handler_result"}
    end
  end

  defp commit_output(s, r, raw, seq, output, staged) do
    case record(s, r, raw, seq, "completed", nil, output) do
      {:ok, _} = success when is_binary(staged) ->
        :ok = Store.put_resources(s.store, staged)
        success

      {:error, :document_too_large} ->
        record(s, r, raw, seq, "failed", "output_too_large")

      error ->
        error
    end
  end

  defp record(s, r, raw, seq, status, reason \\ nil, output \\ nil) do
    digest = Wire.digest(raw)

    event = %{
      "gip" => "0.1",
      "type" => "outcome",
      "id" => "#{digest}.#{seq}",
      "from" => s.owner,
      "to" => r["from"],
      "relates_to" => r["id"],
      "request_digest" => digest,
      "sequence" => seq,
      "status" => status
    }

    event = if reason, do: Map.put(event, "reason", reason), else: event
    event = if output, do: Map.put(event, "output", output), else: event

    bytes = JSON.encode!(event)

    with :ok <- Journal.document(s.limits, bytes),
         :ok <- Contract.validate(s.schemas, Contract.core("outcome"), event) do
      append(s, journal_key(s, r), event, bytes)
    end
  end

  @spec send_event(map(), ExGIP.identity(), String.t(), pos_integer()) ::
          ExGIP.result(Wire.packet())
  def send_event(_state, "local-service:" <> _principal, _id, _seq), do: {:error, :unknown_event}

  def send_event(s, peer, id, seq) do
    case Store.event(s.store, [peer, s.owner, id], seq) do
      nil -> {:error, :unknown_event}
      raw -> disclose(s, JSON.decode!(raw), raw)
    end
  end

  @spec send_request(map(), binary()) :: ExGIP.result(Wire.packet())
  def send_request(s, raw) do
    with :ok <- Journal.document(s.limits, raw),
         {:ok, r} <- Wire.decode(raw),
         :ok <- Contract.validate(s.schemas, Contract.core("request"), r),
         true <- r["from"] == s.owner and r["to"] != s.owner and Map.has_key?(s.peers, r["to"]),
         {:ok, cap} <- lookup(s, r),
         :ok <- Contract.validate(s.schemas, cap["input"], r["input"]),
         {:ok, packet} <- disclose(s, r, raw),
         {:ok, _binding} <- bind_request(s, key(r), raw) do
      {:ok, packet}
    else
      false -> {:error, :invalid_peer}
      err -> err
    end
  end

  @spec submit(map(), Request.t(), :default_deadline | :explicit_deadline) ::
          ExGIP.result(Wire.packet())
  def submit(state, request, mode) do
    with {:ok, raw} <- encode_submission(request) do
      submit_body(state, [request.from, request.to, request.id], raw, mode)
    end
  end

  defp encode_submission(request) do
    {:ok, Request.encode(request)}
  rescue
    _encoding_failure -> {:error, :invalid_submission}
  end

  defp submit_body(state, key, raw, mode) do
    case Store.request(state.store, key) do
      nil -> send_request(state, raw)
      :pruned -> {:error, :retired_request}
      original -> submit_existing(state, original, raw, mode)
    end
  end

  defp submit_existing(state, original, raw, mode) do
    with :ok <- Journal.document(state.limits, raw),
         {:ok, previous} <- Wire.decode(original),
         {:ok, current} <- Wire.decode(raw) do
      current =
        case mode do
          :default_deadline -> Map.put(current, "expires_at", previous["expires_at"])
          :explicit_deadline -> current
        end

      if current === previous, do: send_request(state, original), else: {:error, :id_conflict}
    end
  end

  @spec retry(map(), ExGIP.identity(), String.t()) :: ExGIP.result(Wire.packet())
  def retry(s, peer, id) do
    case Store.request(s.store, [s.owner, peer, id]) do
      nil -> {:error, :unknown_request}
      :pruned -> {:error, :retired_request}
      raw -> send_request(s, raw)
    end
  end

  @spec disclose(map(), ExGIP.document(), binary()) ::
          {:ok, Wire.packet()} | {:error, :disclosure_denied}
  def disclose(s, doc, raw) do
    if s.adapter.disclose?(doc, s.context) === true do
      {:ok, Wire.sign(raw, s.secret)}
    else
      {:error, :disclosure_denied}
    end
  end

  defp key(r), do: [r["from"], r["to"], r["id"]]

  defp journal_key(state, request),
    do: Map.get_lazy(state, :local_service_key, fn -> key(request) end)

  defp lookup(s, r) do
    case get_in(s.directory, [r["to"], r["capability"]]) do
      nil -> {:error, :unknown_capability}
      cap -> {:ok, cap}
    end
  end

  defp receive_outcome(s, e, raw) do
    key = [s.owner, e["from"], e["relates_to"]]

    with :ok <- Contract.validate(s.schemas, Contract.core("outcome"), e),
         request when is_binary(request) <- Store.request(s.store, key),
         true <- Wire.digest(request) == e["request_digest"],
         :ok <- check_output(s, JSON.decode!(request), e) do
      case Store.event(s.store, key, e["sequence"]) do
        ^raw -> {:ok, e}
        nil -> append_next(s, key, e, raw)
        _ -> {:error, :event_conflict}
      end
    else
      nil -> {:error, :unknown_request}
      :pruned -> {:error, :retired_request}
      false -> {:error, :wrong_digest}
      err -> err
    end
  end

  defp check_output(s, r, %{"status" => "completed", "output" => out}) do
    with {:ok, cap} <- lookup(s, r), do: Contract.validate(s.schemas, cap["output"], out)
  end

  defp check_output(_, _, _), do: :ok

  defp append_next(s, key, e, raw) do
    prev =
      case Store.latest(s.store, key) do
        nil -> %{"sequence" => 0}
        bytes -> JSON.decode!(bytes)
      end

    cond do
      e["sequence"] > s.limits.max_events ->
        {:error, :history_limit}

      e["sequence"] != prev["sequence"] + 1 ->
        {:error, :sequence_gap}

      Store.event_id?(s.store, key, e["id"]) ->
        {:error, :event_conflict}

      !transition?(prev["status"], e["status"]) ->
        {:error, :invalid_transition}

      true ->
        append(s, key, e, raw)
    end
  end

  defp append(state, key, event, raw) do
    observed_at = state.clock.() |> DateTime.to_unix()
    :ok = Store.append(state.store, key, event, raw, observed_at)
    {:ok, event}
  end

  defp transition?(nil, next), do: next == "received"

  defp transition?("admitted", next),
    do: next in @review or next in ~w(completed failed uncertain)

  defp transition?("uncertain", next), do: next in ~w(completed failed)
  defp transition?(prev, next), do: prev in @open and next in @review
end
