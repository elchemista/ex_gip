defmodule ExGIP.HTTP do
  @moduledoc """
  Starts a Bandit listener for ExGIP.

  Add `{ExGIP.HTTP, gateway: gateway, port: 8000}` to a supervisor. The listener
  binds to loopback by default and exposes HTTP and WebSocket exchanges. Pass
  `carriers: [:websocket]` or `carriers: [:http]` to enable one exchange endpoint.
  The remaining options configure Bandit, including TLS when needed.

  Mount `ExGIP.Plug` to use an existing server or router.
  """

  @behaviour Plug
  alias ExGIP.Plug, as: GatewayPlug

  @type plug_option :: GatewayPlug.plug_option()
  @type config :: GatewayPlug.config()

  @doc "Starts a supervised Bandit listener with the supplied Plug and Bandit options."
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts) do
    {plug_options, bandit_options} = GatewayPlug.split_options(opts)
    packet_limit = GatewayPlug.init(plug_options).max_packet_bytes

    frame_limits = [
      # The frame limit includes framing overhead. The handler enforces payload length.
      max_frame_size: packet_limit + 14,
      max_fragmented_message_size: packet_limit
    ]

    bandit_options =
      Keyword.update(
        bandit_options,
        :websocket_options,
        frame_limits,
        &Keyword.merge(frame_limits, &1)
      )

    [plug: {GatewayPlug, plug_options}, ip: {127, 0, 0, 1}, port: 0, startup_log: false]
    |> Keyword.merge(bandit_options)
    |> Bandit.start_link()
  end

  @doc "Returns the child specification for a supervised listener."
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}, type: :supervisor}
  end

  @doc "Returns the address and port of a running listener, including an assigned port."
  @spec address(Supervisor.supervisor()) ::
          {:ok, {:inet.ip_address(), :inet.port_number()}} | :error
  defdelegate address(listener), to: ThousandIsland, as: :listener_info

  @impl Plug
  @spec init([plug_option()]) :: config()
  defdelegate init(opts), to: GatewayPlug

  @impl Plug
  @spec call(Plug.Conn.t(), config()) :: Plug.Conn.t()
  defdelegate call(conn, config), to: GatewayPlug
end
