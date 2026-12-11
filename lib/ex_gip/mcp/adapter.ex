defmodule ExGIP.MCP.Adapter do
  @moduledoc """
  Provides tools for an authenticated ServicePlug MCP endpoint.

  The context is rebuilt for each call. Its capability list is filtered by
  local discovery policy. Submit and status always pass through the governed
  service runtime using the authority established by the host application.

  A registry-backed service provides its active revision number and identity.
  The service module is optional when the definition comes from data.
  """

  @typedoc "A structured tool result or diagnostic supplied by the adapter."
  @type result :: {:ok, ExGIP.document()} | {:error, term()}

  @typedoc "Capabilities and governed operations bound to one authenticated request."
  @type context :: %{
          optional(:service_identity) => String.t(),
          optional(:revision) => pos_integer() | nil,
          service: module() | nil,
          capabilities: [ExGIP.Service.capability()],
          adapter_options: keyword(),
          submit: (String.t(), String.t(), ExGIP.document(), String.t() -> result()),
          status: (String.t() -> result())
        }

  @doc "Returns MCP tool descriptors with JSON object argument and optional result schemas."
  @callback tools(context()) :: [ExGIP.document()]

  @doc "Invokes a tool with validated arguments. A binary error is public text."
  @callback call(String.t(), ExGIP.document(), context()) :: result()
end
