defmodule ExGIP.MCP.Standard do
  @moduledoc "Exposes each discoverable capability as an MCP tool, plus request status."

  @behaviour ExGIP.MCP.Adapter

  alias ExGIP.MCP.Adapter
  alias ExGIP.Service.OpenAPI
  alias ExGIP.Wire

  @status_tool "gip.request.status"
  @hash_namespace "gip.capability."

  @doc "Returns the MCP tool name for a versioned capability."
  @spec tool_name(String.t(), String.t()) :: String.t()
  def tool_name(id, version) do
    name = id <> ".v" <> version

    if Regex.match?(~r/\A[A-Za-z0-9._-]{1,128}\z/, name) and
         not String.starts_with?(name, @hash_namespace) do
      name
    else
      @hash_namespace <> Wire.digest(id <> "@" <> version)
    end
  end

  @impl true
  @doc "Lists tools for the visible capability versions and the shared request status tool."
  @spec tools(Adapter.context()) :: [ExGIP.document()]
  def tools(context) do
    [status_tool() | Enum.map(context.capabilities, &capability_tool/1)]
  end

  @impl true
  @doc "Submits validated arguments or reads a request's status through the governed context."
  @spec call(String.t(), ExGIP.document(), Adapter.context()) :: Adapter.result()
  def call(@status_tool, %{"request_id" => request_id}, context),
    do: context.status.(request_id)

  def call(name, %{"request_id" => request_id, "input" => input}, context) do
    case Enum.find(context.capabilities, &(tool_name(&1.id, &1.version) == name)) do
      nil -> {:error, :unknown_capability}
      capability -> context.submit.(capability.id, capability.version, input, request_id)
    end
  end

  def call(_name, _arguments, _context), do: {:error, :invalid_request}

  defp status_tool do
    %{
      "name" => @status_tool,
      "description" => "Retrieve the latest outcome of a submitted GIP request.",
      "inputSchema" => OpenAPI.status_schema(),
      "outputSchema" => OpenAPI.outcome_schema()
    }
  end

  defp capability_tool(capability) do
    %{
      "name" => tool_name(capability.id, capability.version),
      "description" => capability.description || capability.id,
      "inputSchema" => OpenAPI.request_schema(capability.input_schema),
      "outputSchema" => OpenAPI.outcome_schema(capability.output_schema)
    }
  end
end
