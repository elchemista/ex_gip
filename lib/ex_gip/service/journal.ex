defmodule ExGIP.Service.Journal do
  @moduledoc false

  alias ExGIP.{Contract, Governance, Interaction, Request, Store, Wire}
  alias ExGIP.Service.Activation

  @scope_prefix "local-service:"

  @typep proposal :: {:ok, ExGIP.Service.Authorization.proposal()} | {:error, term()}
  @typep operation ::
           {:submit, String.t(), String.t(), String.t(), ExGIP.document(), proposal(),
            pos_integer(), pos_integer() | nil}
           | {:status, String.t(), String.t()}
           | {:capability, String.t()}
           | {:advance, String.t(), String.t()}
           | {:review, String.t(), String.t(), Governance.review()}

  @doc false
  @spec scope(binary()) :: binary()
  def scope(principal), do: @scope_prefix <> Wire.digest(principal)

  @doc false
  @spec operation(map(), operation()) ::
          :ok
          | ExGIP.result(ExGIP.document())
          | {:ok, String.t() | ExGIP.Service.capability(), ExGIP.document()}
  def operation(state, {:submit, scope, id, capability, input, proposal, ttl, revision}) do
    key = [scope, state.owner, id]

    case stored(state, key) do
      {:ok, %{"capability" => ^capability, "input" => previous}} when previous === input ->
        :ok

      {:ok, _} ->
        {:error, :id_conflict}

      {:error, :unknown_request} ->
        with :ok <- current_submission(state, revision, capability),
             :ok <- validate_capability(state, capability, input) do
          create(state, key, capability, input, proposal, ttl)
        end

      error ->
        error
    end
  end

  def operation(state, {:status, scope, id}) do
    key = [scope, state.owner, id]

    with {:ok, request} <- stored(state, key), {:ok, event} <- Interaction.status(state, key) do
      if state.adapter.disclose?(event, state.context) == true,
        do: {:ok, status_capability(state, request["capability"]), event},
        else: {:error, :forbidden}
    end
  end

  def operation(%{activation: %Activation{} = activation}, {:capability, reference}) do
    case Map.fetch(activation.catalog, reference) do
      {:ok, capability} -> {:ok, capability}
      :error -> {:error, :unknown_capability}
    end
  end

  def operation(_, {:capability, _}), do: {:error, :unknown_capability}

  def operation(state, {:advance, scope, id}), do: Interaction.advance(state, scope, id)

  def operation(state, {:review, scope, id, facts}) do
    key = [scope, state.owner, id]

    case Store.request(state.store, key) do
      raw when is_binary(raw) ->
        state |> Map.put(:local_service_key, key) |> Governance.put_review(raw, facts)

      :pruned ->
        {:error, :retired_request}

      nil ->
        {:error, :unknown_request}
    end
  end

  defp create(state, [scope, owner, id] = key, capability, input, {:ok, binding}, ttl)
       when is_integer(ttl) and ttl > 0 do
    with %{from: from, purpose: purpose, relation: relation} <- binding,
         true <- is_binary(from) and is_binary(purpose) and is_map(relation) do
      request = %{
        "gip" => "0.1",
        "type" => "request",
        "id" => "svc-" <> Wire.digest(scope <> "/" <> id),
        "from" => from,
        "to" => owner,
        "capability" => capability,
        "input" => input,
        "purpose" => purpose,
        "relation" => relation,
        "evidence_refs" => Map.get(binding, :evidence_refs, []),
        "expires_at" => state.clock.() |> DateTime.add(ttl) |> Request.format_time()
      }

      case Interaction.receive_local(state, key, request) do
        {:ok, _} -> :ok
        {:error, :invalid_contract} -> {:error, :forbidden}
        error -> error
      end
    else
      _ -> {:error, :forbidden}
    end
  end

  defp create(_, _, _, _, _, _), do: {:error, :forbidden}

  defp validate_capability(state, capability, input) do
    case state.caps[capability] do
      %{"input" => schema} ->
        case Contract.validate(state.schemas, schema, input) do
          :ok -> :ok
          {:error, _} -> {:error, :invalid_contract}
        end

      nil ->
        {:error, :unknown_capability}
    end
  end

  defp current_submission(%{activation: %Activation{snapshot: snapshot}} = state, revision, ref) do
    cond do
      revision != snapshot.number -> {:error, :revision_conflict}
      Activation.intake_reason(state, ref) -> {:error, :unknown_capability}
      true -> :ok
    end
  end

  defp current_submission(_, _, _), do: :ok

  defp status_capability(%{activation: %Activation{} = activation}, reference),
    do: Map.get(activation.catalog, reference, reference)

  defp status_capability(_, reference), do: reference

  defp stored(state, key) do
    case Store.request(state.store, key) do
      nil -> {:error, :unknown_request}
      :pruned -> {:error, :retired_request}
      raw -> {:ok, JSON.decode!(raw)}
    end
  end
end
