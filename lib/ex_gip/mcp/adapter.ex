defmodule ExGIP.MCP.Adapter do
  @moduledoc """
  Provides tools for an authenticated ServicePlug MCP endpoint.

  The context is rebuilt for each call. Its capability list is filtered by
  local discovery policy. Submit and status always pass through the governed
  service runtime using the authority established by the host application.
  """

  @type result :: {:ok, map()} | {:error, term()}

  @type context :: %{
          service: module(),
          capabilities: [map()],
          adapter_options: keyword(),
          submit: (String.t(), String.t(), map(), String.t() -> result()),
          status: (String.t() -> result())
        }

  @doc "Returns MCP tool descriptors with JSON object argument schemas."
  @callback tools(context()) :: [map()]

  @doc "Invokes a tool with validated arguments. A binary error is public text."
  @callback call(String.t(), map(), context()) :: result()
end
