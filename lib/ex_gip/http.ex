defmodule ExGIP.HTTP do
  @moduledoc """
  Plug carrier for signed GIP packets with OpenAPI discovery and WebSocket upgrade.

  Add `{ExGIP.HTTP, gateway: gateway, port: 8000}` to a supervisor or mount this
  Plug in an existing router. The listener defaults to loopback. Supply Bandit
  TLS options or deploy behind a TLS terminator for confidential exchanges.

  Each request passes through the gateway's normal authentication and disclosure
  rules. An accepted POST reports transport acceptance. A signed fetch addressed
  to the recipient is required to retrieve a signed outcome.
  """

  @behaviour Plug

  import Plug.Conn

  alias ExGIP.HTTP.{OpenAPI, Response}
  alias Plug.Conn.Utils

  @default_max_bytes 1_048_576
  @default_read_timeout 5_000

  @typedoc "Options accepted when this module is used as a Plug."
  @type plug_option ::
          {:gateway, GenServer.server()}
          | {:max_packet_bytes, pos_integer()}
          | {:read_timeout, pos_integer()}
          | {:websocket_idle_timeout, pos_integer()}

  @typedoc "Initialized Plug configuration."
  @type config :: %{
          gateway: GenServer.server(),
          max_packet_bytes: pos_integer(),
          read_timeout: pos_integer(),
          websocket_idle_timeout: pos_integer()
        }

  @doc "Start a supervised Bandit listener with this Plug and the supplied Bandit options."
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts) do
    {plug_options, bandit_options} =
      Keyword.split(opts, [:gateway, :max_packet_bytes, :read_timeout, :websocket_idle_timeout])

    packet_limit = Keyword.get(plug_options, :max_packet_bytes, @default_max_bytes)

    [
      plug: {__MODULE__, plug_options},
      ip: {127, 0, 0, 1},
      port: 0,
      startup_log: false,
      websocket_options: [
        # The frame limit includes framing overhead. The handler enforces payload length.
        max_frame_size: packet_limit + 14,
        max_fragmented_message_size: packet_limit
      ]
    ]
    |> Keyword.merge(bandit_options)
    |> Bandit.start_link()
  end

  @doc "Return the child specification for a supervised listener."
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}, type: :supervisor}
  end

  @doc "Return the address and port of a running listener, including an assigned port."
  @spec address(Supervisor.supervisor()) ::
          {:ok, {:inet.ip_address(), :inet.port_number()}} | :error
  defdelegate address(listener), to: ThousandIsland, as: :listener_info

  @impl Plug
  @spec init([plug_option()]) :: config()
  def init(opts) do
    %{
      gateway: Keyword.fetch!(opts, :gateway),
      max_packet_bytes: positive_option!(opts, :max_packet_bytes, @default_max_bytes),
      read_timeout: positive_option!(opts, :read_timeout, @default_read_timeout),
      websocket_idle_timeout: positive_option!(opts, :websocket_idle_timeout, 60_000)
    }
  end

  @impl Plug
  @spec call(Plug.Conn.t(), config()) :: Plug.Conn.t()
  def call(%{method: "GET", path_info: ["openapi.json"]} = conn, config) do
    mount = "/" <> Enum.join(conn.script_name, "/")

    manifest =
      case ExGIP.manifest(config.gateway) do
        {:ok, value} -> value
        {:error, :unknown_manifest} -> nil
      end

    send_json(conn, 200, JSON.encode!(OpenAPI.document(manifest, base_path: mount)))
  end

  def call(%{method: "GET", path_info: [".well-known", "gip-manifest"]} = conn, config) do
    case ExGIP.manifest(config.gateway) do
      {:ok, manifest} -> send_json(conn, 200, JSON.encode!(manifest))
      {:error, :unknown_manifest} -> send_json(conn, 404, ~s({"error":"unknown_manifest"}))
    end
  end

  def call(%{method: "POST", path_info: ["gip"]} = conn, config) do
    with [header] <- get_req_header(conn, "content-type"),
         {:ok, "application", "json", _params} <- Utils.media_type(header) do
      read_and_dispatch(conn, config)
    else
      _other -> send_error(conn, :unsupported_media_type)
    end
  end

  def call(%{method: "GET", path_info: ["gip", "ws"]} = conn, config) do
    WebSockAdapter.upgrade(conn, ExGIP.WebSocket, config,
      timeout: config.websocket_idle_timeout,
      compress: false,
      max_frame_size: config.max_packet_bytes + 14
    )
  rescue
    WebSockAdapter.UpgradeError ->
      send_json(conn, 400, ~s({"error":"invalid_upgrade"}))
  end

  def call(conn, _config), do: send_json(conn, 404, ~s({"error":"not_found"}))

  defp read_and_dispatch(conn, config) do
    limits = [
      length: config.max_packet_bytes + 1,
      read_length: min(config.max_packet_bytes + 1, 64_000),
      read_timeout: config.read_timeout
    ]

    case read_body(conn, limits) do
      {:ok, data, conn} when byte_size(data) <= config.max_packet_bytes ->
        {status, body} = Response.dispatch(config.gateway, data)
        send_json(conn, status, body)

      {shape, _data, conn} when shape in [:more, :ok] ->
        send_error(conn, :packet_too_large)

      {:error, _reason} ->
        send_error(conn, :invalid_packet)
    end
  end

  defp send_error(conn, reason) do
    {status, body} = Response.error(reason)
    send_json(conn, status, body)
  end

  defp send_json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> put_resp_header("cache-control", "no-store")
    |> send_resp(status, body)
  end

  defp positive_option!(options, name, default) do
    case Keyword.get(options, name, default) do
      value when is_integer(value) and value > 0 -> value
      _other -> raise ArgumentError, "#{name} must be a positive integer"
    end
  end
end
