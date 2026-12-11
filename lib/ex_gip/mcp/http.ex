defmodule ExGIP.MCP.HTTP do
  @moduledoc false

  alias ExGIP.MCP.{Adapter, Tool}

  @type config :: %{
          adapter: module(),
          context: Adapter.context(),
          resolver: Tool.resolver(),
          server_info: ExGIP.document()
        }

  @latest "2025-11-25"
  @versions [@latest, "2025-06-18", "2025-03-26"]
  @public_errors %{
    id_conflict: "This request ID is bound to different content.",
    revision_conflict: "The service revision changed. Refresh discovery and try again.",
    retired_request: "Request history is no longer available.",
    unknown_request: "Request unavailable.",
    unknown_capability: "Capability unavailable.",
    forbidden: "The service refused this operation.",
    invalid_contract: "Input does not match the capability contract.",
    invalid_request: "Invalid request.",
    document_too_large: "Request exceeds the configured limit.",
    journal_full: "Service unavailable. The request journal is at capacity.",
    unavailable: "Service unavailable. Check status with the same request ID."
  }

  @doc "Checks the protocol-version header for the stateless MCP endpoint."
  @spec supported_version?([String.t()]) :: boolean()
  def supported_version?([]), do: true
  def supported_version?([version]), do: version in @versions
  def supported_version?(_headers), do: false

  @doc "Handles one decoded JSON-RPC message and returns the HTTP status and optional response."
  @spec handle(term(), config()) :: {pos_integer(), ExGIP.document() | nil}
  def handle(%{"jsonrpc" => "2.0", "method" => method} = message, config)
      when is_binary(method) do
    params = Map.get(message, "params", %{})

    case Map.fetch(message, "id") do
      {:ok, id} when is_binary(id) or is_integer(id) ->
        {200, reply(id, request(method, params, config))}

      :error when is_map(params) ->
        {202, nil}

      _ ->
        {400, malformed(:invalid_request)}
    end
  catch
    _kind, _reason ->
      {200, reply(Map.get(message, "id"), error(-32_603, "Internal error."))}
  end

  def handle(_message, _config), do: {400, malformed(:invalid_request)}

  @doc "Builds the JSON-RPC error for an invalid or undecodable request."
  @spec malformed(:parse_error | :invalid_request) :: ExGIP.document()
  def malformed(:parse_error), do: reply(nil, error(-32_700, "Parse error."))
  def malformed(:invalid_request), do: reply(nil, error(-32_600, "Invalid request."))

  defp request(_method, params, _config) when not is_map(params),
    do: error(-32_602, "Expected an object for params.")

  defp request(
         "initialize",
         %{
           "protocolVersion" => version,
           "clientInfo" => %{"name" => name, "version" => client_version},
           "capabilities" => capabilities
         },
         config
       )
       when is_binary(version) and is_binary(name) and is_binary(client_version) and
              is_map(capabilities) do
    success(%{
      "protocolVersion" => if(version in @versions, do: version, else: @latest),
      "serverInfo" => config.server_info,
      "capabilities" => %{"tools" => %{}}
    })
  end

  defp request("initialize", _params, _config),
    do: error(-32_602, "Initialize requires protocolVersion, clientInfo and capabilities.")

  defp request("ping", _params, _config), do: success(%{})

  defp request("tools/list", %{"cursor" => _cursor}, _config),
    do: error(-32_602, "Invalid cursor.")

  defp request("tools/list", _params, config) do
    descriptors = config.adapter.tools(config.context) |> Enum.sort_by(&Map.fetch!(&1, "name"))
    success(%{"tools" => descriptors})
  end

  defp request("tools/call", %{"name" => name} = params, config) when is_binary(name) do
    with arguments when is_map(arguments) <- Map.get(params, "arguments", %{}),
         descriptor when is_map(descriptor) <- find_tool(config, name) do
      success(call_tool(config, descriptor, arguments))
    else
      nil -> error(-32_602, "Unknown tool or invalid arguments.")
      _ -> error(-32_602, "Expected an object for arguments.")
    end
  end

  defp request("tools/call", _params, _config), do: error(-32_602, "A tool name is required.")
  defp request(_method, _params, _config), do: error(-32_601, "Method not found.")

  defp find_tool(config, name),
    do: Enum.find(config.adapter.tools(config.context), &(&1["name"] == name))

  defp call_tool(config, descriptor, arguments) do
    name = Map.fetch!(descriptor, "name")

    tool =
      Tool.new(
        name: name,
        description: Map.get(descriptor, "description", name),
        input_schema: Map.fetch!(descriptor, "inputSchema"),
        output_schema: Map.get(descriptor, "outputSchema"),
        resolver: config.resolver,
        handler: fn input ->
          case config.adapter.call(name, input, config.context) do
            {:error, reason} -> {:error, public_error(reason)}
            result -> result
          end
        end
      )

    Tool.call(tool, arguments)
  end

  defp public_error(reason) when is_binary(reason), do: reason

  defp public_error(reason),
    do: Map.get(@public_errors, reason, "The service could not process this operation.")

  defp success(result), do: %{"result" => result}
  defp error(code, message), do: %{"error" => %{"code" => code, "message" => message}}
  defp reply(id, body), do: Map.merge(body, %{"jsonrpc" => "2.0", "id" => id})
end
