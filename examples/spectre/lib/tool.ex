defmodule ExGIP.Spectre.Tool do
  @moduledoc """
  Translates Spectre tool arguments into immutable GIP requests for the bound capability.

  Peer identity, purpose, relationship and capability come from the Stack. The
  authenticated Spectre subject selects a runtime client and scopes every request
  reference. This keeps observation calls within the interaction namespace of the
  subject who originated them.
  """

  @behaviour Spectre.Server.GAM.EffectAdapter

  alias ExGIP.{Client, Handle, Request, Wire}
  alias Spectre.Stack.Runtime

  @type prepared :: %{required(String.t()) => term()}

  @binding_keys [:from, :to, :capability, :relation, :purpose, :evidence_refs]

  @doc "Validates portable tool inputs before Spectre stages work."
  @spec prepare(:submit | :observe, term(), map()) :: {:ok, prepared()} | {:error, atom()}
  def prepare(:submit, %{request_ref: ref, input: input, expires_at: expiry} = args, trusted)
      when map_size(args) == 3,
      do:
        prepare(
          :submit,
          %{"request_ref" => ref, "input" => input, "expires_at" => expiry},
          trusted
        )

  def prepare(
        :submit,
        %{"request_ref" => ref, "input" => input, "expires_at" => expiry} = args,
        %{config: config}
      )
      when map_size(args) == 3 and is_map(input) and is_binary(expiry) do
    with :ok <- validate_ref(ref),
         {:ok, timestamp, 0} <- DateTime.from_iso8601(expiry),
         true <- Request.format_time(timestamp) == expiry do
      {:ok, Map.put(args, "binding", binding_material(config))}
    else
      _ -> {:error, :invalid_request_arguments}
    end
  end

  def prepare(:observe, %{request_ref: ref} = args, trusted) when map_size(args) == 1,
    do: prepare(:observe, %{"request_ref" => ref}, trusted)

  def prepare(:observe, %{"request_ref" => ref} = args, _trusted) when map_size(args) == 1 do
    with :ok <- validate_ref(ref), do: {:ok, args}
  end

  def prepare(_operation, _args, _trusted), do: {:error, :invalid_request_arguments}

  @doc "Submits the approved proposal through the caller gateway and its disclosure policy."
  @impl Spectre.Server.GAM.EffectAdapter
  @spec execute_effect(:submit, prepared(), map()) :: Spectre.Server.GAM.EffectAdapter.result()
  def execute_effect(:submit, args, context) do
    config = context.effect_config

    with true <- args["binding"] == binding_material(config),
         {:ok, client, subject} <- scoped_client(context),
         {:ok, expires_at, 0} <- DateTime.from_iso8601(args["expires_at"]) do
      config
      |> build_request(subject, args, expires_at)
      |> submit(client, args["request_ref"])
    else
      _ -> {:error, :definitive_no_effect, :missing_execution_scope}
    end
  end

  @doc "Returns a caller-verified observation for this subject's request reference."
  @spec invoke(:observe, prepared(), map()) :: {:ok, map()} | {:error, atom()}
  def invoke(:observe, %{"request_ref" => ref}, %{service_context: context, config: config}) do
    with {:ok, client, subject} <- scoped_client(context) do
      handle = handle(config, subject, ref)

      case Client.sync(client, handle) do
        {:ok, nil} -> {:ok, %{"status" => "pending"}}
        {:ok, outcome} -> {:ok, Map.take(outcome, ["status", "sequence", "reason", "output"])}
        {:error, _} -> {:error, :observation_unavailable}
      end
    end
  end

  @doc "Keeps the bounded portable result of the observer tool."
  @spec project(:observe, {:ok, map()} | {:error, atom()}) ::
          {:ok, {:ok, map()} | {:error, atom()}}
  def project(:observe, result), do: {:ok, result}

  defp validate_ref(ref) when is_binary(ref) do
    if Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9._-]{0,63}\z/, ref) do
      :ok
    else
      {:error, :invalid_request_ref}
    end
  end

  defp validate_ref(_), do: {:error, :invalid_request_ref}

  defp scoped_client(%{agent: agent, identity: %{subject: subject}, options: opts})
       when is_binary(subject) do
    with runtime when not is_nil(runtime) <- opts[:stack_runtime],
         {:ok, %{stack: stack}} <- Spectre.Definition.fetch(agent),
         {:ok, ref} <- Spectre.Stack.resolve(stack, :resource, :gip_clients),
         {:ok, resource} <- Runtime.resolve(runtime, ref),
         %Client{} = client <- Agent.get(resource, &Map.get(&1, subject)) do
      {:ok, client, subject}
    else
      _ -> {:error, :missing_execution_scope}
    end
  end

  defp scoped_client(_), do: {:error, :missing_execution_scope}

  @doc "Builds the exact proposal for a validated subject and prepared tool arguments."
  @spec build_request(map() | keyword(), String.t(), prepared(), DateTime.t()) :: Request.t()
  def build_request(config, subject, args, expiry) do
    Request.new(
      id: handle(config, subject, args["request_ref"]).id,
      from: option(config, :from),
      to: option(config, :to),
      capability: option(config, :capability),
      relation: option(config, :relation),
      purpose: option(config, :purpose),
      evidence_refs: option(config, :evidence_refs) || [],
      input: args["input"],
      expires_at: expiry
    )
  end

  @doc "Derives the stable GIP handle for a local subject and request reference."
  @spec handle(map() | keyword(), String.t(), String.t()) :: Handle.t()
  def handle(config, subject, ref) do
    peer = option(config, :to)

    id =
      [option(config, :from), peer, option(config, :capability), subject, ref]
      |> JSON.encode!()
      |> Wire.digest()

    %Handle{peer: peer, id: id}
  end

  # Present the complete public binding at consent time and compare it before sending.
  defp binding_material(config) do
    Map.new(@binding_keys, fn key -> {Atom.to_string(key), option(config, key)} end)
  end

  defp option(config, key) when is_map(config) do
    Map.get(config, key) || Map.get(config, Atom.to_string(key))
  end

  defp option(config, key), do: Keyword.get(config, key)

  defp submit(request, client, ref) do
    case Client.submit(client, request) do
      {:ok, %Handle{id: wire_id}} ->
        {:ok, %{"request_ref" => ref, "request_id" => wire_id, "status" => "submitted"}}

      # A carrier failure can occur after the receiver durably accepts the proposal.
      {:error, {:delivery_failed, _, _}} ->
        {:error, :ambiguous, :submission_unconfirmed}

      {:error, _} ->
        {:error, :definitive_no_effect, :submission_refused}
    end
  end
end
