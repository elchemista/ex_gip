defmodule ExGIP.WebSocket do
  @moduledoc """
  WebSock handler for signed GIP packets. Send one JSON packet per text frame.

  Responses follow frame order. A connection carries multiple independent exchanges.
  Each packet is authenticated by the gateway and each fetch reevaluates disclosure.
  """

  @behaviour WebSock

  alias ExGIP.HTTP.Response

  @impl WebSock
  @spec init(ExGIP.Plug.config()) :: {:ok, ExGIP.Plug.config()}
  def init(config), do: {:ok, config}

  @impl WebSock
  @spec handle_in({binary(), keyword()}, ExGIP.Plug.config()) :: WebSock.handle_result()
  def handle_in({packet, [opcode: :text]}, config)
      when byte_size(packet) <= config.max_packet_bytes do
    {_status, body} = Response.dispatch(config.gateway, packet, :websocket)
    {:push, {:text, body}, config}
  end

  def handle_in({_packet, [opcode: :text]}, config),
    do: {:stop, :normal, 1009, config}

  def handle_in({_packet, _details}, config),
    do: {:stop, :normal, 1003, config}

  @impl WebSock
  @spec handle_info(term(), ExGIP.Plug.config()) :: {:ok, ExGIP.Plug.config()}
  def handle_info(_message, config), do: {:ok, config}
end
