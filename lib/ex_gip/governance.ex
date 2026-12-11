defmodule ExGIP.Governance do
  @moduledoc """
  Trusted local callbacks. Disclosure is evaluated on every send, including retries.
  Execution computes a new local JSON resource map and output without performing I/O.
  An error means that the staged local effect has been discarded. Keep callbacks
  free of external side effects so a store can retry an aborted transaction.
  """
  @typedoc "A local decision and verified evidence for the exact request being reviewed."
  @type review :: ExGIP.document()

  @doc "Authorizes a specific outgoing request, event retrieval or outcome."
  @callback disclose?(ExGIP.document(), term()) :: boolean()
  @doc """
  Stages the outcome and new local resources for an admitted request.

  Static services implement this callback. Runtime services select an
  implementation through their published `ExGIP.Service.Binding`.

  Return JSON objects for the output and resources. The gateway validates the
  serialized output against the capability schema and commits both objects in
  the same transaction. For a remote request requiring an external effect,
  return `:external` and use `ExGIP.release_external/3` from the worker.
  Keep external I/O outside this callback.
  """
  @callback execute(ExGIP.document(), map(), term()) ::
              {:ok, ExGIP.document(), map()} | {:error, atom()} | :external
  @doc "Supplies current local review facts when an operator has not installed a durable review."
  @callback review(ExGIP.document(), term()) :: review()
  @optional_callbacks review: 2, execute: 3

  alias ExGIP.{Contract, Journal, Store, Wire}
  alias ExGIP.Service.Activation

  @doc false
  @spec relation(Store.t(), String.t()) :: ExGIP.document() | nil
  def relation(store, id) do
    case Store.relation(store, id) do
      nil -> nil
      raw -> JSON.decode!(raw)
    end
  end

  @doc false
  @spec install_relation(map(), ExGIP.document()) :: :ok | {:error, atom()}
  def install_relation(s, r) do
    with :ok <- Contract.validate(s.schemas, Contract.core("relation"), r),
         true <- s.owner in r["parties"],
         true <- successor?(relation(s.store, r["id"]), r) do
      Store.put_relation(s.store, r["id"], JSON.encode!(r))
    else
      false -> {:error, :invalid_relation_change}
      err -> err
    end
  end

  defp successor?(nil, _), do: true

  defp successor?(old, new) do
    same = old["kind"] == new["kind"] and Enum.sort(old["parties"]) == Enum.sort(new["parties"])

    same and
      (old == new or
         (new["generation"] == old["generation"] and
            {old["state"], new["state"]} in [
              {"proposed", "active"},
              {"proposed", "closed"},
              {"active", "closed"}
            ]) or
         (old["state"] == "closed" and new["generation"] > old["generation"] and
            new["state"] in ["proposed", "active"]))
  end

  @doc false
  @spec put_review(map(), binary(), review()) :: :ok | {:error, atom()}
  def put_review(state, raw, facts) do
    with :ok <- Journal.document(state.limits, raw),
         {:ok, request} <- Wire.decode(raw),
         :ok <- Contract.validate(state.schemas, Contract.core("request"), request),
         true <- request["to"] == state.owner and valid_review?(state.schemas, facts),
         :ok <- review_key(state, request, raw),
         {:ok, expires_at, 0} <- DateTime.from_iso8601(request["expires_at"]),
         {:ok, bytes} <- encode_review(facts),
         :ok <- Journal.document(state.limits, bytes) do
      Journal.store_review(
        state.store,
        state.limits,
        Wire.digest(raw),
        bytes,
        DateTime.to_unix(expires_at)
      )
    else
      false -> {:error, :invalid_review}
      error -> error
    end
  end

  defp encode_review(facts) do
    case Wire.encode_object(facts) do
      {:ok, bytes, _document} -> {:ok, bytes}
      {:error, _reason} -> {:error, :invalid_review}
    end
  end

  defp review_key(state, request, raw) do
    key =
      Map.get_lazy(state, :local_service_key, fn ->
        [request["from"], request["to"], request["id"]]
      end)

    case Store.request(state.store, key) do
      :pruned -> {:error, :retired_request}
      nil -> :ok
      ^raw -> :ok
      _ -> {:error, :id_conflict}
    end
  end

  @doc false
  @spec evaluate(map(), ExGIP.document(), binary()) :: {String.t(), String.t() | nil}
  def evaluate(s, r, raw) do
    now = s.clock.() |> DateTime.to_unix()
    cap = s.caps[r["capability"]]
    access = cap && cap["governance"]
    rel = relation(s.store, r["relation"]["id"])

    cond do
      !fresh?(r, now) ->
        {"expired", "deadline_passed"}

      Activation.revoked?(s, r["capability"]) ->
        {"declined", "capability_revoked"}

      is_nil(cap) ->
        {"declined", "unknown_capability"}

      Contract.validate(s.schemas, cap["input"], r["input"]) != :ok ->
        {"declined", "invalid_input"}

      r["purpose"] not in access["purposes"] ->
        {"declined", "purpose_mismatch"}

      !active?(rel, r, access) ->
        {"declined", "inactive_relation"}

      true ->
        facts = review_facts(s, r, raw)
        decision(r, access, facts, now)
    end
  end

  defp review_facts(state, request, raw) do
    case Store.review(state.store, Wire.digest(raw)) do
      nil -> callback_review(state, request)
      stored -> JSON.decode!(stored)
    end
  end

  defp callback_review(state, request) do
    facts =
      if function_exported?(state.adapter, :review, 2),
        do: state.adapter.review(request, state.context),
        else: %{}

    if valid_review?(state.schemas, facts), do: facts, else: %{}
  end

  defp valid_review?(catalog, facts) when is_map(facts) do
    evidence = Map.get(facts, "evidence", [])

    is_list(evidence) and
      Enum.all?(evidence, &(Contract.validate(catalog, Contract.core("evidence"), &1) == :ok)) and
      length(Enum.uniq_by(evidence, & &1["id"])) == length(evidence) and
      Map.get(facts, "permit", false) in [true, false] and
      Map.get(facts, "alternative", false) in [true, false] and
      facts["approval"] in [nil, "approved", "denied", "pending", "waived"]
  end

  defp valid_review?(_, _), do: false

  defp decision(r, access, facts, now) do
    cond do
      facts["permit"] !== true ->
        {"declined", "local_denial"}

      facts["approval"] == "denied" ->
        {"declined", "approval_denied"}

      facts["alternative"] == true ->
        {"alternative", "alternative_available"}

      !evidence?(r, access, facts, now) ->
        {"needs_information", "missing_evidence"}

      !approved?(access["approval"], facts["approval"]) ->
        {"awaiting_approval", nil}

      true ->
        {"admitted", nil}
    end
  end

  defp active?(nil, _, _), do: false

  defp active?(rel, r, access) do
    rel["state"] == "active" and rel["kind"] == access["relation"] and
      rel["generation"] == r["relation"]["generation"] and
      Enum.sort(rel["parties"]) == Enum.sort([r["from"], r["to"]])
  end

  defp evidence?(r, access, facts, now) do
    kinds =
      for e <- Map.get(facts, "evidence", []),
          e["id"] in r["evidence_refs"],
          fresh?(e, now),
          do: e["kind"]

    Enum.all?(access["evidence"], &(&1 in kinds))
  end

  defp fresh?(doc, now) do
    case DateTime.from_iso8601(doc["expires_at"]) do
      {:ok, time, 0} -> DateTime.to_unix(time) > now
      _ -> false
    end
  end

  defp approved?("none", _), do: true
  defp approved?("conditional", value), do: value in ["waived", "approved"]
  defp approved?("required", value), do: value == "approved"
end
