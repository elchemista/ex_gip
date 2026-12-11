defmodule ExGIP.Service.Runtime do
  @moduledoc """
  Submits authenticated REST and MCP proposals to the service's GIP gateway.

  Calls take an already authenticated subject from `ExGIP.Service.Authorization`.
  The gateway stores local requests under that subject's stable principal and
  applies its configured governance policy and normal capability handler.
  Pass the same request ID, capability version and input to resume a submission.
  """

  alias ExGIP.{Service, Wire}
  alias ExGIP.Service.Journal

  @type result :: ExGIP.result(ExGIP.document())
  @default_request_ttl 300
  @request_id ~r/\A[A-Za-z0-9][A-Za-z0-9._:-]{0,127}\z/

  @doc "Lists capabilities that the authenticated subject is authorized to discover."
  @spec capabilities(keyword(), term()) :: [Service.capability()]
  def capabilities(opts, subject) do
    opts
    |> Keyword.fetch!(:service)
    |> Service.catalog()
    |> Enum.filter(&(authorize(opts, subject, :discover, &1) == :ok))
  end

  @doc "Records a proposal and advances it through the available governance steps."
  @spec submit(keyword(), term(), String.t(), String.t(), map(), String.t()) :: result()
  def submit(opts, subject, id, version, input, request_id) do
    with :ok <- validate_id(request_id),
         {:ok, input} <- object(input),
         {:ok, cap} <- find_capability(opts, id, version),
         :ok <- authorize(opts, subject, :submit, cap),
         {:ok, scope} <- scope(opts, subject),
         reference = cap.id <> "@" <> cap.version,
         ttl = Keyword.get(opts, :request_ttl, @default_request_ttl),
         proposal = authorization(opts).proposal(subject, cap, opts[:context]),
         :ok <- call(opts, {:submit, scope, request_id, reference, input, proposal, ttl}),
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

  @doc "Returns the subject's latest authorized outcome for a request ID."
  @spec status(keyword(), term(), String.t()) :: result()
  def status(opts, subject, request_id) do
    with :ok <- validate_id(request_id),
         {:ok, scope} <- scope(opts, subject),
         {:ok, reference, event} <- call(opts, {:status, scope, request_id}),
         [id, version] = String.split(reference, "@", parts: 2),
         {:ok, cap} <- find_capability(opts, id, version),
         :ok <- authorize(opts, subject, :status, cap) do
      {:ok, outcome(event, request_id)}
    end
  end

  @doc "Stores review facts from a trusted local approval workflow for the subject's request."
  @spec put_review(keyword(), term(), String.t(), ExGIP.Governance.review()) ::
          :ok | {:error, atom()}
  def put_review(opts, subject, request_id, facts) do
    with :ok <- validate_id(request_id), {:ok, scope} <- scope(opts, subject) do
      call(opts, {:review, scope, request_id, facts})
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
    case Enum.find(
           Service.catalog(Keyword.fetch!(opts, :service)),
           &(&1.id == id and &1.version == version)
         ) do
      nil -> {:error, :unknown_capability}
      capability -> {:ok, capability}
    end
  end

  defp validate_id(id) do
    if is_binary(id) and Regex.match?(@request_id, id), do: :ok, else: {:error, :invalid_request}
  end

  defp object(input) when is_map(input) do
    case Wire.decode(JSON.encode!(input)) do
      {:ok, object} -> {:ok, object}
      _ -> {:error, :invalid_request}
    end
  rescue
    _ in [ArgumentError, Protocol.UndefinedError] -> {:error, :invalid_request}
  end

  defp object(_), do: {:error, :invalid_request}

  defp authorization(opts), do: Keyword.fetch!(opts, :authorization)

  defp gateway(opts),
    do: Keyword.get_lazy(opts, :gateway, fn -> Keyword.fetch!(opts, :service) end)

  defp call(opts, operation) do
    service = Keyword.fetch!(opts, :service)
    GenServer.call(gateway(opts), {:local_service, service.identity(), operation})
  catch
    :exit, _ -> {:error, :unavailable}
  end

  defp outcome(event, request_id) do
    event
    |> Map.take(~w(status sequence reason output))
    |> Map.put("request_id", request_id)
  end
end
