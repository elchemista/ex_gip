defmodule ExGIP.MCP.Tool do
  @moduledoc """
  A locally configured MCP tool with an object-shaped JSON Schema.

  The callback receives validated application arguments. Its closure can bind a
  GIP client and deployment policy. The optional output schema validates
  successful structured content before disclosure. Callback error text is
  public.
  """

  alias ExGIP.Wire

  @typedoc "A local callback whose successful output is a JSON object."
  @type handler :: (ExGIP.document() -> {:ok, ExGIP.document()} | {:error, String.t()})
  @typedoc "A resolver for locally configured JSON Schema references."
  @type resolver :: module() | {module(), term()}
  @type options :: [
          name: String.t(),
          description: String.t(),
          input_schema: ExGIP.document(),
          output_schema: ExGIP.document() | nil,
          handler: handler(),
          resolver: resolver()
        ]
  @opaque t :: %__MODULE__{
            name: String.t(),
            description: String.t(),
            input_schema: ExGIP.document(),
            output_schema: ExGIP.document() | nil,
            validator: JSV.Root.t(),
            output_validator: JSV.Root.t() | nil,
            handler: handler()
          }

  @enforce_keys [:name, :description, :input_schema, :validator, :handler]
  defstruct @enforce_keys ++ [:output_schema, :output_validator]

  @doc "Registers a tool and compiles its argument and optional result schemas."
  @spec new(options()) :: t()
  def new(opts) do
    name = Keyword.fetch!(opts, :name)
    description = Keyword.fetch!(opts, :description)
    schema = Keyword.fetch!(opts, :input_schema)
    output_schema = Keyword.get(opts, :output_schema)
    handler = Keyword.fetch!(opts, :handler)

    unless is_binary(name) and Regex.match?(~r/\A[A-Za-z0-9._-]{1,128}\z/, name) and
             is_binary(description) and match?(%{"type" => "object"}, schema) and
             is_function(handler, 1) do
      raise ArgumentError,
            "expected a valid MCP tool name, description, object schema and handler"
    end

    build_options = [formats: true, resolver: Keyword.get(opts, :resolver, [])]

    %__MODULE__{
      name: name,
      description: description,
      input_schema: schema,
      output_schema: output_schema,
      validator: JSV.build!(schema, build_options),
      output_validator: output_validator(output_schema, build_options),
      handler: handler
    }
  end

  @doc "Return the registered name used for MCP tool lookup."
  @spec name(t()) :: String.t()
  def name(tool), do: tool.name

  @doc "Return the public MCP tools/list descriptor."
  @spec describe(t()) :: ExGIP.document()
  def describe(tool) do
    descriptor = %{
      "name" => tool.name,
      "description" => tool.description,
      "inputSchema" => tool.input_schema
    }

    case Map.get(tool, :output_schema) do
      nil -> descriptor
      schema -> Map.put(descriptor, "outputSchema", schema)
    end
  end

  @doc "Validates arguments, runs the handler and returns a public CallToolResult."
  @spec call(t(), ExGIP.document()) :: ExGIP.document()
  def call(tool, arguments) do
    with {:ok, _validated} <- JSV.validate(arguments, tool.validator),
         {:ok, output} <- tool.handler.(arguments),
         {:ok, encoded, object} <- Wire.encode_object(output),
         :ok <- validate_output(object, Map.get(tool, :output_validator)) do
      %{"content" => text_content(encoded), "structuredContent" => object}
    else
      {:error, %JSV.ValidationError{}} -> failure("Arguments did not match the tool schema.")
      {:error, :invalid_output} -> failure("The tool result did not match its output schema.")
      {:error, public_message} when is_binary(public_message) -> failure(public_message)
      _ -> failure("The tool returned an invalid result.")
    end
  end

  @doc "Return a tool execution error using public text."
  @spec failure(String.t()) :: ExGIP.document()
  def failure(public_message), do: %{"content" => text_content(public_message), "isError" => true}

  defp output_validator(nil, _options), do: nil

  defp output_validator(%{"type" => "object"} = schema, options),
    do: JSV.build!(schema, options)

  defp output_validator(_schema, _options),
    do: raise(ArgumentError, "expected an object schema for MCP tool output")

  defp validate_output(_output, nil), do: :ok

  defp validate_output(output, validator) do
    case JSV.validate(output, validator) do
      {:ok, _} -> :ok
      {:error, _} -> {:error, :invalid_output}
    end
  end

  defp text_content(message), do: [%{"type" => "text", "text" => message}]
end
