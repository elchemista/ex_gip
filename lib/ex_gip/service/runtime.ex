defmodule ExGIP.Service.Runtime do
  @moduledoc """
  Submits authenticated REST and MCP proposals to the service's GIP gateway.

  Calls take an already authenticated subject from `ExGIP.Service.Authorization`.
  The gateway stores local requests under that subject's stable principal and
  applies its configured governance policy and normal capability handler.
  Pass the same request ID, capability version and input to resume a submission.
  """

  alias ExGIP.{Service, Wire}
  alias ExGIP.Service.{Journal, Registry, Revision}

  @typedoc "Configuration for routing authenticated commands to a service gateway."
  @type option ::
          {:service, module()}
          | {:registry, GenServer.server()}
          | {:snapshot, Revision.t()}
          | {:authorization, module()}
          | {:gateway, ExGIP.gateway()}
          | {:context, term()}
          | {:request_ttl, pos_integer()}

  @typedoc "A local projection with `request_id`, `status`, `sequence` and optional output or reason."
  @type result :: ExGIP.result(ExGIP.document())
  @default_request_ttl 300
  @request_id ~r/\A[A-Za-z0-9][A-Za-z0-9._:-]{0,127}\z/

  @doc "Lists capabilities that the authenticated subject is authorized to discover."
  @spec capabilities([option()], Service.Authorization.subject()) :: [Service.capability()]
  def capabilities(opts, subject) do
    opts
    |> source()
    |> catalog()
    |> Enum.filter(&(authorize(opts, subject, :discover, &1) == :ok))
  end

  @doc """
  Records and advances a proposal under the authenticated caller's stable principal.

  Supply a capability ID, its pinned version, the input object and a caller-chosen
  request ID. Reusing the ID with the same version and input resumes the original
  request. Changing the proposal with that ID returns `{:error, :id_conflict}`.
  A caller with only submission permission receives the original `received`
  receipt. A caller with status permission can receive a later projection under
  the gateway's disclosure policy.
  """
  @spec submit(
          [option()],
          Service.Authorization.subject(),
          String.t(),
          String.t(),
          map(),
          String.t()
        ) ::
          result()
  def submit(opts, subject, id, version, input, request_id) do
    opts = pin(opts)

    with :ok <- validate_id(request_id),
         {:ok, input} <- object(input),
         {:ok, cap} <- find_capability(opts, id, version),
         :ok <- authorize(opts, subject, :submit, cap),
         {:ok, scope} <- scope(opts, subject),
         reference = cap.id <> "@" <> cap.version,
         ttl = Keyword.get(opts, :request_ttl, @default_request_ttl),
         proposal = authorization(opts).proposal(subject, cap, opts[:context]),
         revision = if(opts[:snapshot], do: opts[:snapshot].number),
         :ok <-
           call(opts, {:submit, scope, request_id, reference, input, proposal, ttl, revision}),
         {:ok, _} <- advance(opts, scope, request_id) do
      submission_outcome(opts, subject, cap, scope, request_id)
    end
  end

  defp submission_outcome(opts, subject, cap, scope, request_id) do
    case authorize(opts, subject, :status, cap) do
      :ok ->
        with {:ok, _, event} <- call(opts, {:status, scope, request_id}) do
          {:ok, outcome(event, request_id)}
        end

      {:error, :forbidden} ->
        {:ok, %{"request_id" => request_id, "status" => "received", "sequence" => 1}}
    end
  end

  @doc """
  Returns the subject's latest authorized outcome for an existing request ID.

  Status is a read operation. After a transport timeout, use the same request ID
  to find out which state the gateway recorded.
  """
  @spec status([option()], Service.Authorization.subject(), String.t()) :: result()
  def status(opts, subject, request_id) do
    opts = pin(opts)

    with :ok <- validate_id(request_id),
         {:ok, scope} <- scope(opts, subject),
         {:ok, capability, event} <- call(opts, {:status, scope, request_id}),
         {:ok, cap} <- status_capability(opts, capability),
         :ok <- authorize(opts, subject, :status, cap) do
      {:ok, outcome(event, request_id)}
    end
  end

  @doc """
  Stores review facts for the subject's exact saved proposal.

  Call this from a trusted local approval workflow. The inbox worker or a repeat
  submission can advance the request after the decision is saved.
  """
  @spec put_review(
          [option()],
          Service.Authorization.subject(),
          String.t(),
          ExGIP.Governance.review()
        ) ::
          :ok | {:error, atom()}
  def put_review(opts, subject, request_id, facts) do
    with :ok <- validate_id(request_id), {:ok, scope} <- scope(opts, subject) do
      call(pin(opts), {:review, scope, request_id, facts})
    end
  end

  defp advance(opts, scope, request_id) do
    operation = {:advance, scope, request_id}

    case call(opts, operation) do
      {:ok, %{"status" => "admitted"}} -> call(opts, operation)
      result -> result
    end
  end

  defp authorize(opts, subject, action, cap) do
    case authorization(opts).authorize(subject, action, cap, opts[:context]) do
      :ok -> :ok
      _ -> {:error, :forbidden}
    end
  end

  defp scope(opts, subject) do
    case authorization(opts).principal(subject, opts[:context]) do
      {:ok, key} when is_binary(key) and byte_size(key) > 0 -> {:ok, Journal.scope(key)}
      _ -> {:error, :forbidden}
    end
  end

  defp find_capability(opts, id, version) do
    capability = Enum.find(catalog(source(opts)), &(&1.id == id and &1.version == version))

    cond do
      capability ->
        {:ok, capability}

      opts[:snapshot] && is_binary(id) && is_binary(version) ->
        call(opts, {:capability, id <> "@" <> version})

      true ->
        {:error, :unknown_capability}
    end
  end

  defp status_capability(_, capability) when is_map(capability), do: {:ok, capability}

  defp status_capability(opts, reference) do
    [id, version] = String.split(reference, "@", parts: 2)
    find_capability(opts, id, version)
  end

  defp pin(opts) do
    case source(opts) do
      %Revision{} = snapshot -> Keyword.put(opts, :snapshot, snapshot)
      _service -> opts
    end
  end

  defp source(opts) do
    cond do
      opts[:snapshot] -> opts[:snapshot]
      opts[:registry] -> Registry.snapshot(opts[:registry])
      true -> Keyword.fetch!(opts, :service)
    end
  end

  defp catalog(%Revision{bundle: bundle}), do: bundle.catalog
  defp catalog(service), do: Service.catalog(service)

  defp validate_id(id) do
    if is_binary(id) and Regex.match?(@request_id, id), do: :ok, else: {:error, :invalid_request}
  end

  defp object(input) do
    case Wire.encode_object(input) do
      {:ok, _bytes, object} -> {:ok, object}
      _ -> {:error, :invalid_request}
    end
  end

  defp authorization(opts), do: Keyword.fetch!(opts, :authorization)

  defp gateway(opts) do
    Keyword.get_lazy(opts, :gateway, fn ->
      if opts[:registry],
        do: Registry.gateway(opts[:registry]),
        else: Keyword.fetch!(opts, :service)
    end)
  end

  defp identity(%Revision{definition: definition}), do: definition.identity
  defp identity(service), do: service.identity()

  defp call(opts, operation) do
    owner = identity(source(opts))

    message =
      if opts[:registry],
        do: {:local_service, owner, opts[:registry], operation},
        else: {:local_service, owner, operation}

    GenServer.call(gateway(opts), message)
  catch
    :exit, _ -> {:error, :unavailable}
  end

  defp outcome(event, request_id) do
    event
    |> Map.take(~w(status sequence reason output))
    |> Map.put("request_id", request_id)
  end
end
