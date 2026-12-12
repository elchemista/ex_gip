defmodule ExGIP.MCP do
  @moduledoc """
  MCP 2025-11-25 tools server for a single stdio session.

  Register tools in trusted application code and bind each process to an
  operator-defined caller context. Standard output carries only JSON-RPC.
  Create a fresh session per connected client.
  """

  alias ExGIP.{MCP.Tool, Wire}

  @protocol_version "2025-11-25"
  @max_message_bytes 1_048_576

  @type options :: [
          name: String.t(),
          version: String.t(),
          tools: [Tool.t()],
          max_calls: pos_integer(),
          window_ms: pos_integer()
        ]
  @type io_options :: [
          input: IO.device(),
          output: IO.device()
        ]
  @opaque t :: %__MODULE__{
            server_info: map(),
            tools: %{String.t() => Tool.t()},
            phase: :new | :initializing | :ready,
            max_calls: pos_integer(),
            window_ms: pos_integer(),
            window_end: integer(),
            calls: non_neg_integer()
          }

  @enforce_keys [:server_info, :tools, :max_calls, :window_ms, :window_end]
  defstruct @enforce_keys ++ [phase: :new, calls: 0]

  @doc "Start a fresh session with a fixed set of tools and a per-session invocation budget."
  @spec new(options()) :: t()
  def new(opts) do
    tools = Keyword.fetch!(opts, :tools)
    indexed = Map.new(tools, &{Tool.name(&1), &1})
    max_calls = Keyword.get(opts, :max_calls, 60)
    window_ms = Keyword.get(opts, :window_ms, 60_000)

    if length(tools) != map_size(indexed), do: raise(ArgumentError, "duplicate MCP tool name")

    unless is_integer(max_calls) and max_calls > 0 and is_integer(window_ms) and window_ms > 0,
      do: raise(ArgumentError, "MCP invocation limits must be positive integers")

    %__MODULE__{
      server_info: %{
        "name" => Keyword.get(opts, :name, "ex_gip"),
        "version" => Keyword.get(opts, :version, ExGIP.version())
      },
      tools: indexed,
      max_calls: max_calls,
      window_ms: window_ms,
      window_end: System.monotonic_time(:millisecond) + window_ms
    }
  end

  @doc "Process a decoded JSON-RPC message. Notifications return nil and emit no reply."
  @spec handle(t(), term()) :: {t(), map() | nil}
  def handle(state, %{"jsonrpc" => "2.0", "method" => method} = message)
      when is_binary(method) do
    case Map.fetch(message, "id") do
      :error ->
        {notification(state, method, params(message)), nil}

      {:ok, id} when is_binary(id) or is_integer(id) ->
        {next, reply} = request(state, method, params(message))
        {next, Map.merge(reply, %{"jsonrpc" => "2.0", "id" => id})}

      _ ->
        {state, invalid_request()}
    end
  end

  def handle(state, _), do: {state, invalid_request()}

  @doc "Decode one newline-delimited message and return the updated session and optional reply."
  @spec handle_line(t(), binary()) :: {t(), map() | nil}
  def handle_line(state, bytes) when byte_size(bytes) > @max_message_bytes do
    {state, rpc_error(nil, -32_600, "MCP message exceeds the size limit.")}
  end

  def handle_line(state, bytes) do
    case Wire.decode(bytes) do
      {:ok, message} ->
        handle(state, message)

      {:error, :duplicate_key} ->
        {state, invalid_request()}

      {:error, _} ->
        case JSON.decode(bytes) do
          {:ok, _} -> {state, invalid_request()}
          {:error, _} -> {state, rpc_error(nil, -32_700, "Parse error.")}
        end
    end
  end

  @doc """
  Serve a stdio session until the client closes its input stream.

  Optional input and output IO devices make the same loop embeddable in a
  process with a dedicated channel. Returns an error if writing fails.
  """
  @spec run_stdio(t(), io_options()) :: :ok | {:error, term()}
  def run_stdio(state, opts \\ []) do
    input = Keyword.get(opts, :input, :stdio)
    output = Keyword.get(opts, :output, :stdio)

    _final_session =
      input
      |> IO.stream(:line)
      |> Enum.reduce(state, fn line, session ->
        case handle_line(session, line) do
          {next, nil} ->
            next

          {next, reply} ->
            :ok = IO.write(output, [JSON.encode_to_iodata!(reply), "\n"])
            next
        end
      end)

    :ok
  rescue
    error in IO.StreamError -> {:error, error.reason}
    error in ErlangError -> {:error, error.original}
  end

  defp params(message), do: Map.get(message, "params", %{})

  defp notification(%{phase: :initializing} = state, "notifications/initialized", params)
       when is_map(params),
       do: %{state | phase: :ready}

  defp notification(state, _, _), do: state

  defp request(state, _, params) when not is_map(params),
    do: {state, error(-32_602, "Expected an object for params.")}

  defp request(state, "ping", _params), do: {state, success(%{})}

  defp request(%{phase: :new} = state, "initialize", params) do
    case params do
      %{
        "protocolVersion" => version,
        "clientInfo" => %{"name" => client_name, "version" => client_version},
        "capabilities" => capabilities
      }
      when is_binary(version) and is_binary(client_name) and is_binary(client_version) and
             is_map(capabilities) ->
        result = %{
          "protocolVersion" => @protocol_version,
          "serverInfo" => state.server_info,
          "capabilities" => %{"tools" => %{}}
        }

        {%{state | phase: :initializing}, success(result)}

      _ ->
        {state,
         error(-32_602, "Initialize requires protocolVersion, clientInfo and capabilities.")}
    end
  end

  defp request(state, "initialize", _params),
    do: {state, error(-32_600, "The session has already been initialized.")}

  defp request(%{phase: phase} = state, _, _params) when phase != :ready,
    do: {state, error(-32_002, "The session is not ready.")}

  defp request(state, "tools/list", %{"cursor" => _}),
    do: {state, error(-32_602, "Invalid cursor.")}

  defp request(state, "tools/list", _params) do
    tools =
      state.tools |> Map.values() |> Enum.sort_by(&Tool.name/1) |> Enum.map(&Tool.describe/1)

    {state, success(%{"tools" => tools})}
  end

  defp request(state, "tools/call", %{"name" => name} = params) when is_binary(name) do
    with arguments when is_map(arguments) <- Map.get(params, "arguments", %{}),
         {:ok, tool} <- Map.fetch(state.tools, name) do
      dispatch(state, tool, arguments)
    else
      :error -> {state, error(-32_602, "Unknown tool.")}
      _ -> {state, error(-32_602, "Expected an object for arguments.")}
    end
  end

  defp request(state, "tools/call", _params),
    do: {state, error(-32_602, "A tool name is required.")}

  defp request(state, _, _params), do: {state, error(-32_601, "Method not found.")}

  defp dispatch(state, tool, arguments) do
    now = System.monotonic_time(:millisecond)

    session =
      if now >= state.window_end,
        do: %{state | calls: 0, window_end: now + state.window_ms},
        else: state

    if session.calls < session.max_calls do
      {%{session | calls: session.calls + 1}, call(tool, arguments)}
    else
      {session,
       success(Tool.failure("The session invocation limit was reached. Try again later."))}
    end
  end

  defp call(tool, arguments) do
    success(Tool.call(tool, arguments))
  catch
    kind, _reason ->
      # Log the failure class without including arguments, exceptions or callbacks.
      IO.puts(:stderr, "MCP tool #{Tool.name(tool)} failed (#{kind})")
      error(-32_603, "Internal tool error.")
  end

  defp success(result), do: %{"result" => result}
  defp error(code, message), do: %{"error" => %{"code" => code, "message" => message}}

  defp rpc_error(id, code, message),
    do: Map.merge(error(code, message), %{"jsonrpc" => "2.0", "id" => id})

  defp invalid_request, do: rpc_error(nil, -32_600, "Invalid request.")
end
