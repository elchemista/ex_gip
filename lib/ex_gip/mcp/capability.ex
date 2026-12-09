defmodule ExGIP.MCP.Capability do
  @moduledoc """
  Expose one GIP capability as a pair of MCP tools: submit and status.

  Trusted configuration binds the caller, destination, relationship, purpose,
  evidence references and deadline. The tool caller supplies a stable operation
  ID and application input. The GIP gateways still decide disclosure and effects.
  """

  alias ExGIP.{Client, Handle, MCP.Tool, Request}

  @type options :: [
          name: String.t(),
          description: String.t(),
          request: keyword(),
          input_schema: map(),
          scope_key: binary(),
          authorize: (:submit | :status, map() -> boolean()),
          project_output: (map() -> map())
        ]

  @request_id %{"type" => "string", "minLength" => 1, "maxLength" => 128}

  @doc """
  Builds `<name>.submit` and `<name>.status` for one configured capability.

  Set `:request` to the fixed options for `ExGIP.Request.new/1` apart from the
  tool-supplied ID and input. Reuse the same `:scope_key` for the same trusted
  caller context across restarts. The key must contain at least 32 bytes.
  By default the status tool exposes progress fields. Supply
  `:project_output` to allow selected completed output.
  """
  @spec tools(Client.t(), options()) :: [Tool.t()]
  def tools(%Client{} = client, opts) do
    name = Keyword.fetch!(opts, :name)
    secret = Keyword.fetch!(opts, :scope_key)
    request = Keyword.fetch!(opts, :request)
    input_schema = Keyword.fetch!(opts, :input_schema)

    unless is_binary(secret) and byte_size(secret) >= 32 and
             match?(%{"type" => "object"}, input_schema) and
             not Keyword.has_key?(request, :input) and not Keyword.has_key?(request, :id) do
      raise ArgumentError, "expected a scoped key, object schema and fixed request configuration"
    end

    template = Request.new(Keyword.merge(request, id: "mcp-template", input: %{}))
    authorize = Keyword.get(opts, :authorize, fn _, _ -> true end)
    project = Keyword.get(opts, :project_output)

    unless is_function(authorize, 2) and (is_nil(project) or is_function(project, 1)),
      do: raise(ArgumentError, "expected authorization and output projection callbacks")

    handle = handle_builder(secret, name, template)

    [
      Tool.new(
        name: name <> ".submit",
        description: Keyword.fetch!(opts, :description),
        input_schema: argument_schema(%{"request_id" => @request_id, "input" => input_schema}),
        handler: fn args ->
          with :ok <- authorize(authorize, :submit, args) do
            ref = handle.(args["request_id"])
            submit(client, %{template | id: ref.id, input: args["input"]}, args["request_id"])
          end
        end
      ),
      Tool.new(
        name: name <> ".status",
        description: "Fetch verified observations for this capability and operation ID.",
        input_schema: argument_schema(%{"request_id" => @request_id}),
        handler: fn args ->
          with :ok <- authorize(authorize, :status, args) do
            status(client, handle.(args["request_id"]), args["request_id"], project)
          end
        end
      )
    ]
  end

  defp authorize(callback, action, args) do
    if callback.(action, args) === true, do: :ok, else: {:error, "Tool access denied."}
  end

  defp argument_schema(properties) do
    %{
      "type" => "object",
      "properties" => properties,
      "required" => properties |> Map.keys() |> Enum.sort(),
      "additionalProperties" => false
    }
  end

  defp handle_builder(secret, name, request) do
    scope = [
      "gip-mcp-tool-v1",
      name,
      request.from,
      request.to,
      request.capability,
      request.relation["id"],
      request.purpose
    ]

    fn id ->
      digest = :crypto.mac(:hmac, :sha256, secret, JSON.encode!([scope, id]))
      %Handle{peer: request.to, id: "mcp-" <> Base.url_encode64(digest, padding: false)}
    end
  end

  defp submit(client, request, id) do
    case Client.submit(client, request) do
      {:ok, _handle} ->
        {:ok, %{"request_id" => id, "status" => "submitted"}}

      {:error, {:delivery_failed, _handle, _reason}} ->
        {:error, "Delivery was unconfirmed. Check status or retry with the same ID and input."}

      {:error, :id_conflict} ->
        {:error, "The operation ID is already bound to another request."}

      {:error, _reason} ->
        {:error, "The local gateway declined to send this request."}
    end
  end

  defp status(client, handle, id, project) do
    case Client.sync(client, handle) do
      {:ok, nil} ->
        {:ok, %{"request_id" => id, "status" => "pending_receipt"}}

      {:ok, %{"status" => "completed", "output" => output} = event}
      when is_function(project, 1) ->
        {:ok, Map.put(progress(event, id), "output", project.(output))}

      {:ok, event} ->
        {:ok, progress(event, id)}

      {:error, :unknown_request} ->
        {:error, "Unknown operation ID."}

      {:error, _reason} ->
        {:error, "Could not verify more observations. Try status again with the same ID."}
    end
  end

  defp progress(event, id) do
    event |> Map.take(["status", "sequence"]) |> Map.put("request_id", id)
  end
end
