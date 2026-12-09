defmodule ExGIP.Transport.WebSocket do
  @moduledoc """
  WebSocket client for a GIP endpoint. Set the full `ws://` or `wss://` URL.
  Each exchange opens one connection and sends one text frame. A long-lived
  client can use the same endpoint by sending request and fetch frames in order.
  """

  @behaviour ExGIP.Transport

  alias ExGIP.Transport.WebSocket.Connection

  @typedoc "WebSocket exchange options. Use DER CA certificates to override system trust."
  @type option ::
          {:url, String.t()}
          | {:timeout, pos_integer()}
          | {:max_response_bytes, pos_integer()}
          | {:cacerts, [binary()]}

  @doc "Exchange one serialized packet with a WebSocket listener."
  @impl ExGIP.Transport
  @spec exchange(binary(), [option()]) ::
          {:ok, :accepted | binary()} | {:error, atom() | {:connection, term()}}
  def exchange(packet, opts) do
    timeout = Keyword.get(opts, :timeout, 5_000)

    with url when is_binary(url) <- Keyword.get(opts, :url),
         {:ok, %URI{scheme: scheme, host: host, userinfo: nil, fragment: nil}}
         when scheme in ["ws", "wss"] and is_binary(host) and host != "" <- URI.new(url) do
      alias_ref = Process.alias()
      limit = Keyword.get(opts, :max_response_bytes, 1_048_576)

      try do
        websocket_options =
          [
            async: true,
            handle_initial_conn_failure: true,
            socket_connect_timeout: timeout,
            socket_recv_timeout: timeout
          ]
          |> Keyword.merge(Keyword.take(opts, [:cacerts]))

        case WebSockex.start(url, Connection, {alias_ref, packet, limit}, websocket_options) do
          {:ok, socket} -> await(socket, alias_ref, timeout)
          {:error, reason} -> {:error, {:connection, reason}}
        end
      after
        Process.unalias(alias_ref)
      end
    else
      _other -> {:error, :invalid_endpoint}
    end
  end

  defp await(socket, alias_ref, timeout) do
    monitor = Process.monitor(socket)

    try do
      receive do
        {^alias_ref, response} -> response
        {:DOWN, ^monitor, :process, ^socket, reason} -> {:error, {:connection, reason}}
      after
        timeout ->
          Process.exit(socket, :kill)
          {:error, :timeout}
      end
    after
      Process.demonitor(monitor, [:flush])
    end
  end
end

defmodule ExGIP.Transport.WebSocket.Connection do
  @moduledoc false

  use WebSockex

  alias ExGIP.HTTP.Response

  @typep state :: {reference(), binary(), pos_integer()}

  @impl WebSockex
  @spec handle_connect(WebSockex.Conn.t(), state()) :: {:ok, state()}
  def handle_connect(_connection, {_reply_to, packet, limit} = state) do
    # Bound mailbox and decode allocations even when the peer sends a fragmented frame.
    heap_limit = 32_768 + div(4 * limit + byte_size(packet), :erlang.system_info(:wordsize))

    Process.flag(:max_heap_size, %{
      size: heap_limit,
      include_shared_binaries: true,
      kill: true,
      error_logger: false
    })

    WebSockex.cast(self(), :send_packet)
    {:ok, state}
  end

  @impl WebSockex
  @spec handle_cast(:send_packet, state()) :: {:reply, {:text, binary()}, state()}
  def handle_cast(:send_packet, {_reply_to, packet, _limit} = state) do
    {:reply, {:text, packet}, state}
  end

  @impl WebSockex
  @spec handle_frame(WebSockex.frame(), state()) :: {:close, state()}
  def handle_frame({:text, data}, {_reply_to, _packet, limit} = state) do
    response =
      if byte_size(data) > limit, do: {:error, :response_too_large}, else: Response.decode(data)

    finish(state, response)
  end

  def handle_frame(_frame, state), do: finish(state, {:error, :invalid_response})

  @impl WebSockex
  @spec handle_disconnect(map(), state()) :: {:ok, state()}
  def handle_disconnect(%{reason: reason}, {reply_to, _packet, _limit} = state) do
    send(reply_to, {reply_to, {:error, {:connection, reason}}})
    {:ok, state}
  end

  defp finish({reply_to, _packet, _limit} = state, result) do
    send(reply_to, {reply_to, result})
    {:close, state}
  end
end
