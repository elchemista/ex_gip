defmodule ExGIP.Plug do
  @moduledoc """
  Mounts an ExGIP gateway in a Plug router or web server.

  The Plug serves discovery documents, accepts signed HTTP packets and upgrades
  WebSocket connections through WebSockAdapter. Select the exchange endpoints
  with `:carriers`, which defaults to `[:http, :websocket]`.

  Mount this Plug before any body parser that consumes the GIP request. The
  recipient validates the signed bytes and authorizes outcome disclosure.
  """

  @behaviour Plug

  import Plug.Conn

  alias ExGIP.HTTP.{OpenAPI, Response}
  alias Plug.Conn.Utils

  @default_max_bytes 1_048_576
  @default_read_timeout 5_000
  @carriers [:http, :websocket]
  @options [:gateway, :max_packet_bytes, :read_timeout, :websocket_idle_timeout, :carriers]

  @typedoc "An exchange protocol that the Plug can expose."
  @type carrier :: :http | :websocket

  @typedoc "Options accepted when this module is used as a Plug."
  @type plug_option ::
          {:gateway, GenServer.server()}
          | {:max_packet_bytes, pos_integer()}
          | {:read_timeout, pos_integer()}
          | {:websocket_idle_timeout, pos_integer()}
          | {:carriers, [carrier()]}

  @typedoc "Initialized Plug configuration."
  @type config :: %{
          gateway: GenServer.server(),
          max_packet_bytes: pos_integer(),
          read_timeout: pos_integer(),
          websocket_idle_timeout: pos_integer(),
          carriers: [carrier()]
        }

  @doc false
  @spec split_options(keyword()) :: {[plug_option()], keyword()}
  def split_options(opts), do: Keyword.split(opts, @options)

  @impl Plug
  @spec init([plug_option()]) :: config()
  def init(opts) do
    %{
      gateway: Keyword.fetch!(opts, :gateway),
      max_packet_bytes: positive_option!(opts, :max_packet_bytes, @default_max_bytes),
      read_timeout: positive_option!(opts, :read_timeout, @default_read_timeout),
      websocket_idle_timeout: positive_option!(opts, :websocket_idle_timeout, 60_000),
      carriers: carriers!(Keyword.get(opts, :carriers, @carriers))
    }
  end

  @impl Plug
  @spec call(Plug.Conn.t(), config()) :: Plug.Conn.t()
  def call(%{method: "GET", path_info: ["openapi.json"]} = conn, config) do
    case Response.discovery(config.gateway) do
      {:ok, discovery} -> send_open_api(conn, config, discovery)
      {:error, reason} -> send_error(conn, reason)
    end
  end

  def call(%{method: "GET", path_info: [".well-known", "gip-manifest"]} = conn, config) do
    case Response.discovery(config.gateway) do
      {:ok, discovery} -> send_manifest(conn, discovery)
      {:error, reason} -> send_error(conn, reason)
    end
  end

  def call(%{method: "POST", path_info: ["gip"]} = conn, config) do
    if :http in config.carriers, do: dispatch_http(conn, config), else: not_found(conn)
  end

  def call(%{method: "GET", path_info: ["gip", "ws"]} = conn, config) do
    if :websocket in config.carriers, do: upgrade_active(conn, config), else: not_found(conn)
  end

  def call(conn, _config), do: not_found(conn)

  @doc false
  @spec put_revision_header(Plug.Conn.t(), pos_integer() | nil) :: Plug.Conn.t()
  def put_revision_header(conn, nil), do: conn

  def put_revision_header(conn, number),
    do: put_resp_header(conn, "x-gip-service-revision", Integer.to_string(number))

  defp send_open_api(conn, config, discovery) do
    mount = "/" <> Enum.join(conn.script_name, "/")
    carriers = active_carriers(config.carriers, discovery.interfaces)

    body =
      JSON.encode!(OpenAPI.document(discovery.manifest, base_path: mount, carriers: carriers))

    conn |> put_revision_header(discovery.revision) |> send_json(200, body)
  end

  defp send_manifest(conn, discovery) do
    conn = put_revision_header(conn, discovery.revision)

    case discovery.manifest do
      nil -> send_json(conn, 404, ~s({"error":"unknown_manifest"}))
      manifest -> send_json(conn, 200, JSON.encode!(manifest))
    end
  end

  defp active_carriers(carriers, nil), do: carriers

  defp active_carriers(carriers, interfaces) do
    Enum.filter(carriers, fn
      :http -> Keyword.has_key?(interfaces, :gip)
      :websocket -> Keyword.has_key?(interfaces, :websocket)
    end)
  end

  defp dispatch_http(conn, config) do
    with [header] <- get_req_header(conn, "content-type"),
         {:ok, "application", "json", _params} <- Utils.media_type(header) do
      read_and_dispatch(conn, config)
    else
      _other -> send_error(conn, :unsupported_media_type)
    end
  end

  defp upgrade_active(conn, config) do
    case Response.discovery(config.gateway) do
      {:ok, discovery} ->
        conn = put_revision_header(conn, discovery.revision)

        if :websocket in active_carriers(config.carriers, discovery.interfaces),
          do: upgrade(conn, config),
          else: send_error(conn, :carrier_disabled)

      {:error, :gateway_unavailable} ->
        # Retain frame-level gateway errors through service restarts.
        upgrade(conn, config)
    end
  end

  defp upgrade(conn, config) do
    WebSockAdapter.upgrade(conn, ExGIP.WebSocket, config,
      timeout: config.websocket_idle_timeout,
      compress: false,
      max_frame_size: config.max_packet_bytes + 14
    )
  rescue
    WebSockAdapter.UpgradeError ->
      send_json(conn, 400, ~s({"error":"invalid_upgrade"}))
  end

  defp not_found(conn), do: send_json(conn, 404, ~s({"error":"not_found"}))

  defp read_and_dispatch(conn, config) do
    limits = [
      length: config.max_packet_bytes + 1,
      read_length: min(config.max_packet_bytes + 1, 64_000),
      read_timeout: config.read_timeout
    ]

    case read_body(conn, limits) do
      {:ok, data, conn} when byte_size(data) <= config.max_packet_bytes ->
        {status, body} = Response.dispatch(config.gateway, data, :gip)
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

  defp carriers!(carriers) do
    case carriers do
      [_ | _] when is_list(carriers) ->
        if Enum.all?(carriers, &(&1 in @carriers)) do
          Enum.uniq(carriers)
        else
          raise ArgumentError, "carriers must select :http, :websocket, or both"
        end

      _other ->
        raise ArgumentError, "carriers must be a non-empty list"
    end
  end

  defp positive_option!(options, name, default) do
    case Keyword.get(options, name, default) do
      value when is_integer(value) and value > 0 -> value
      _other -> raise ArgumentError, "#{name} must be a positive integer"
    end
  end
end
