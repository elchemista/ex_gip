defmodule ExGIP.MCP.Tool do
  @moduledoc """
  A locally configured MCP tool with an object-shaped JSON Schema.

  The callback receives validated application arguments. Its closure can bind a
  GIP client and deployment policy. Error text and successful structured output
  returned by the callback are part of the tool's public result.
  """

  @type handler :: (map() -> {:ok, map()} | {:error, String.t()})
  @type options :: [
          name: String.t(),
          description: String.t(),
          input_schema: map(),
          handler: handler(),
          resolver: module() | {module(), term()}
        ]
  @opaque t :: %__MODULE__{
            name: String.t(),
            description: String.t(),
            input_schema: map(),
            validator: JSV.Root.t(),
            handler: handler()
          }

  @enforce_keys [:name, :description, :input_schema, :validator, :handler]
  defstruct @enforce_keys

  @doc "Build an explicitly registered tool and compile its locally supplied argument schema."
  @spec new(options()) :: t()
  def new(opts) do
    name = Keyword.fetch!(opts, :name)
    description = Keyword.fetch!(opts, :description)
    schema = Keyword.fetch!(opts, :input_schema)
    handler = Keyword.fetch!(opts, :handler)

    unless is_binary(name) and Regex.match?(~r/\A[A-Za-z0-9._-]{1,128}\z/, name) and
             is_binary(description) and match?(%{"type" => "object"}, schema) and
             is_function(handler, 1) do
      raise ArgumentError,
            "expected a valid MCP tool name, description, object schema and handler"
    end

    %__MODULE__{
      name: name,
      description: description,
      input_schema: schema,
      validator: JSV.build!(schema, formats: true, resolver: Keyword.get(opts, :resolver, [])),
      handler: handler
    }
  end

  @doc "Return the registered name used for MCP tool lookup."
  @spec name(t()) :: String.t()
  def name(tool), do: tool.name

  @doc "Return the public MCP tools/list descriptor."
  @spec describe(t()) :: map()
  def describe(tool) do
    %{
      "name" => tool.name,
      "description" => tool.description,
      "inputSchema" => tool.input_schema
    }
  end

  @doc "Validate arguments and invoke the handler. Return a public CallToolResult object."
  @spec call(t(), map()) :: map()
  def call(tool, arguments) do
    with {:ok, _validated} <- JSV.validate(arguments, tool.validator),
         {:ok, output} when is_map(output) <- tool.handler.(arguments) do
      %{"content" => text_content(JSON.encode!(output)), "structuredContent" => output}
    else
      {:error, %JSV.ValidationError{}} -> failure("Arguments did not match the tool schema.")
      {:error, public_message} when is_binary(public_message) -> failure(public_message)
      _ -> failure("The tool returned an invalid result.")
    end
  end

  @doc "Return a tool execution error using public text."
  @spec failure(String.t()) :: map()
  def failure(public_message), do: %{"content" => text_content(public_message), "isError" => true}

  defp text_content(message), do: [%{"type" => "text", "text" => message}]
end
