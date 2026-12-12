defmodule ExGIP.ServicePlug do
  @moduledoc """
  Mounts the interfaces declared by an `ExGIP.Service` under one Plug prefix.

  Pass `:service` and the running `:gateway` (defaults to the service module),
  or pass `:registry` for a service published at runtime. A dynamic mount reads
  the registry's active revision and uses its attached gateway. The optional
  `:interfaces` list limits a dynamic mount to selected protocols. Each
  revision decides which of those protocols to expose.

  REST and MCP use the application's `:authorization` module and optional
  `:context`. Configure a Kinetic module for a dynamic MCP mount through
  `:mcp_adapters`, for example `[kinetic: {MyApp.Kinetic, [dictionary: :animals]}]`.
  You can also pass `:service` to reuse a DSL module's adapter configuration.
  The mount exposes a Kinetic route when both the revision and the host opt in.
  The gateway owns governance, lifecycle, disclosure and handler execution.

  Signed HTTP and WebSocket exchanges retain their native routes and packet
  format. Mount the Plug before a parser consumes a signed GIP request. REST
  and MCP also accept JSON decoded by an upstream Plug parser.

  Set `:allowed_origins` to the exact browser origins you trust, and arrange
  cross-origin headers in the host application when needed. Requests without an
  Origin header still require authentication on REST and MCP routes.
  """

  @behaviour Plug

  import Plug.Conn

  alias ExGIP.HTTP.OpenAPI, as: CarrierOpenAPI
  alias ExGIP.MCP.{HTTP, Standard}
  alias ExGIP.Service
  alias ExGIP.Service.{OpenAPI, Registry, Revision, Runtime}
  alias ExGIP.Wire
  alias Plug.Conn.Utils

  @typedoc "A named service interface or one with endpoint-specific options."
  @type interface ::
          :gip
          | :openapi
          | :rest
          | :websocket
          | :mcp
          | {:gip | :openapi | :rest | :websocket | :mcp, keyword()}
          | {:mcp, module()}

  @typedoc "Options used to mount a declarative service in a Plug router."
  @type option ::
          {:service, module()}
          | {:registry, GenServer.server()}
          | {:mcp_adapters, [{:kinetic, module() | {module(), keyword()}}]}
          | {:interfaces, [interface()]}
          | {:authorization, module()}
          | {:context, term()}
          | {:request_ttl, pos_integer()}
          | {:max_request_bytes, pos_integer()}
          | {:allowed_origins, [String.t()]}
          | {:authentication_challenge, String.t()}
          | ExGIP.Plug.plug_option()

  @typedoc "The initialized configuration passed to the Plug callbacks."
  @type config :: mounted_config() | dynamic_config()

  @typep mounted_config :: %{
           service: module() | nil,
           service_identity: String.t(),
           revision: Revision.t() | nil,
           authorization: module() | nil,
           context: term(),
           runtime: keyword(),
           selections: [{atom(), map() | keyword()}],
           gateway_plug: ExGIP.Plug.config() | nil,
           rest: boolean(),
           mcp: %{[String.t()] => map()},
           max_request_bytes: pos_integer(),
           read_timeout: pos_integer(),
           allowed_origins: [String.t()],
           authentication_challenge: String.t() | nil,
           resolver: ExGIP.MCP.Tool.resolver()
         }

  @typep dynamic_config :: %{
           registry: GenServer.server(),
           options: [option()],
           base: map()
         }

  @pending ~w(received needs_information awaiting_approval admitted)
  @reserved_paths [".well-known", "api", "gip", "openapi.json"]
  @errors %{
    invalid_request: 400,
    unsupported_version: 400,
    unauthenticated: 401,
    forbidden: 403,
    invalid_origin: 403,
    not_found: 404,
    unknown_capability: 404,
    unknown_request: 404,
    method_not_allowed: 405,
    id_conflict: 409,
    revision_conflict: 409,
    retired_request: 410,
    request_too_large: 413,
    document_too_large: 413,
    unsupported_media_type: 415,
    invalid_contract: 422,
    journal_full: 503,
    unavailable: 503,
    rejected: 422
  }

  @doc "Configures the deployment and selects a module or runtime registry as its source."
  @impl Plug
  @spec init([option()]) :: config()
  def init(opts) do
    case Keyword.fetch(opts, :registry) do
      {:ok, registry} -> dynamic_config(opts, registry)
      :error -> static_config(opts)
    end
  end

  defp static_config(opts) do
    service = Keyword.fetch!(opts, :service)
    Code.ensure_compiled!(service)
    selections = selected_interfaces(opts, service)

    authorization = opts[:authorization]
    if local_interfaces?(selections), do: validate_authorization!(authorization)
    Enum.each(Keyword.get_values(selections, :mcp), &validate_adapter!/1)

    gateway = Keyword.get(opts, :gateway, service)
    runtime = [service: service, gateway: gateway] ++ runtime_options(opts)

    init_base(opts)
    |> Map.merge(%{
      service: service,
      service_identity: service.identity(),
      revision: nil,
      runtime: runtime,
      resolver: resolver(service.schemas())
    })
    |> mount_interfaces(selections, gateway_config(opts, gateway, carriers(selections)))
  end

  defp dynamic_config(opts, registry) do
    if opts[:authorization], do: validate_authorization!(opts[:authorization])
    mcp_adapters = opts |> mcp_adapters() |> validate_mcp_adapters!()
    options = Keyword.put(opts, :mcp_adapters, mcp_adapters)
    validate_dynamic_interfaces!(options)
    base = Map.put(init_base(options), :runtime, runtime_options(options))
    %{registry: registry, options: options, base: base}
  end

  defp init_base(opts) do
    %{
      authorization: opts[:authorization],
      context: opts[:context],
      max_request_bytes: positive_option!(opts, :max_request_bytes, 1_048_576),
      read_timeout: positive_option!(opts, :read_timeout, 5_000),
      allowed_origins: allowed_origins!(opts),
      authentication_challenge: opts[:authentication_challenge]
    }
  end

  defp runtime_options(opts) do
    [
      authorization: opts[:authorization],
      context: opts[:context],
      request_ttl: positive_option!(opts, :request_ttl, 300)
    ]
  end

  defp resolver(schemas),
    do: {ExGIP.Contract, Map.new(schemas, &{Map.fetch!(&1, "$id"), &1})}

  defp mount_interfaces(config, selections, gateway_plug) do
    Map.merge(config, %{
      selections: selections,
      gateway_plug: gateway_plug,
      rest: Keyword.has_key?(selections, :rest),
      mcp: Map.new(Keyword.get_values(selections, :mcp), &{&1.path, &1})
    })
  end

  defp carriers(selections) do
    for {interface, _} <- selections,
        interface in [:gip, :websocket],
        do: if(interface == :gip, do: :http, else: :websocket)
  end

  @doc "Returns Service Card interface descriptors for the selected routes and mount path."
  @spec interfaces(config() | [option()], String.t()) :: [ExGIP.document()]
  def interfaces(config, mount \\ "/")

  def interfaces(%{registry: registry, options: opts}, mount),
    do: revision_interfaces(Registry.snapshot(registry), opts, mount)

  def interfaces(opts, mount) when is_list(opts) do
    case Keyword.fetch(opts, :registry) do
      {:ok, registry} ->
        revision_interfaces(Registry.snapshot(registry), opts, mount)

      :error ->
        service = Keyword.fetch!(opts, :service)
        describe_interfaces(selected_interfaces(opts, service), mount)
    end
  end

  def interfaces(%{selections: selections}, mount), do: describe_interfaces(selections, mount)

  @doc """
  Describes the mounted protocols using a previously fetched service revision.

  Pass the same `:interfaces`, `:mcp_adapters` and optional DSL `:service`
  used by the dynamic ServicePlug.
  """
  @spec revision_interfaces(Revision.t(), [option()], String.t()) :: [ExGIP.document()]
  def revision_interfaces(%Revision{} = revision, opts, mount),
    do: describe_interfaces(revision_selections(revision, opts), mount)

  @doc "Dispatches a mounted request and authenticates callers of REST and MCP operations."
  @impl Plug
  @spec call(Plug.Conn.t(), config()) :: Plug.Conn.t()
  def call(conn, %{registry: registry} = config) do
    case active_revision(registry, config.options[:gateway]) do
      {:ok, revision, gateway} ->
        conn
        |> ExGIP.Plug.put_revision_header(revision.number)
        |> call(activate_mount(config, revision, gateway))

      :error ->
        send_error(conn, :unavailable)
    end
  end

  def call(%{path_info: path} = conn, %{gateway_plug: config})
      when path in [["gip"], ["gip", "ws"]] and is_map(config) do
    ExGIP.Plug.call(conn, config)
  end

  def call(%{path_info: [".well-known", "gip-manifest"]} = conn, config),
    do: public_manifest(conn, manifest(config))

  def call(%{path_info: ["openapi.json"]} = conn, %{gateway_plug: gateway} = config)
      when is_map(gateway),
      do: carrier_openapi(conn, config)

  def call(%{path_info: ["api" | _]} = conn, %{rest: true} = config),
    do: authenticate(conn, config, &rest/3)

  def call(%{path_info: path} = conn, config) do
    case Map.fetch(config.mcp, path) do
      {:ok, endpoint} -> authenticate(conn, config, &mcp(&1, &2, &3, endpoint))
      :error -> send_error(conn, :not_found)
    end
  end

  defp activate_mount(%{registry: registry, base: base, options: opts}, revision, gateway) do
    selections = revision_selections(revision, opts)
    %{bundle: bundle} = revision
    identity = bundle.discovery.identity

    runtime =
      [registry: registry, snapshot: revision, gateway: gateway] ++ base.runtime

    gateway_plug = gateway_config(opts, gateway, carriers(selections))

    base
    |> Map.merge(%{
      service: opts[:service],
      service_identity: identity["id"],
      revision: revision,
      runtime: runtime,
      resolver: resolver(bundle.schemas)
    })
    |> mount_interfaces(selections, gateway_plug)
  end

  defp active_revision(registry, gateway) do
    revision = Registry.snapshot(registry)

    with {:ok, gateway} <- matching_gateway(gateway, Registry.gateway(registry)) do
      {:ok, revision, gateway}
    end
  catch
    :exit, _ -> :error
  end

  defp matching_gateway(nil, configured), do: {:ok, configured}
  defp matching_gateway(configured, configured), do: {:ok, configured}

  defp matching_gateway(gateway, configured) do
    with pid when is_pid(pid) <- GenServer.whereis(configured),
         ^pid <- GenServer.whereis(gateway) do
      {:ok, configured}
    else
      _ -> :error
    end
  end

  defp public_manifest(%{method: "GET"} = conn, manifest) do
    case manifest do
      nil -> send_error(conn, :not_found)
      manifest -> json(conn, 200, manifest)
    end
  end

  defp public_manifest(conn, _manifest), do: method_not_allowed(conn, "GET")

  defp manifest(%{revision: nil, service: service}), do: Service.public_manifest(service)
  defp manifest(%{revision: revision}), do: revision.bundle.public_manifest

  defp carrier_openapi(%{method: "GET"} = conn, config) do
    document =
      CarrierOpenAPI.document(manifest(config),
        base_path: mount_path(conn),
        carriers: config.gateway_plug.carriers
      )

    json(conn, 200, document)
  end

  defp carrier_openapi(conn, _config), do: method_not_allowed(conn, "GET")

  defp authenticate(conn, %{authorization: nil}, _dispatch), do: send_error(conn, :unavailable)

  defp authenticate(conn, config, dispatch) do
    if valid_origin?(conn, config.allowed_origins) do
      case config.authorization.authenticate(conn, config.context) do
        {:ok, subject} -> dispatch.(conn, config, subject)
        {:error, _reason} -> unauthenticated(conn, config.authentication_challenge)
      end
    else
      send_error(conn, :invalid_origin)
    end
  end

  defp rest(%{method: "GET", path_info: ["api", "openapi.json"]} = conn, config, subject) do
    document =
      OpenAPI.document(
        title(config),
        Runtime.capabilities(config.runtime, subject),
        String.trim_trailing(mount_path(conn), "/") <> "/api"
      )

    json(conn, 200, document)
  end

  defp rest(%{method: "GET", path_info: ["api", "capabilities"]} = conn, config, subject) do
    capabilities =
      config.runtime
      |> Runtime.capabilities(subject)
      |> Enum.map(&Map.take(&1, [:id, :version, :description]))

    json(conn, 200, %{"capabilities" => capabilities})
  end

  defp rest(
         %{method: "POST", path_info: ["api", "capabilities", id, version]} = conn,
         config,
         subject
       ) do
    case read_json(conn, config) do
      {:ok, %{"request_id" => request_id, "input" => input} = envelope, conn}
      when map_size(envelope) == 2 and is_binary(request_id) and is_map(input) ->
        case Runtime.submit(
               config.runtime,
               subject,
               URI.decode(id),
               URI.decode(version),
               input,
               request_id
             ) do
          {:ok, %{"status" => status} = outcome} when status in @pending ->
            location =
              String.trim_trailing(mount_path(conn), "/") <>
                "/api/requests/" <>
                URI.encode(request_id, &URI.char_unreserved?/1)

            conn |> put_resp_header("location", location) |> json(202, outcome)

          result ->
            respond(conn, result)
        end

      {:ok, _invalid, conn} ->
        send_error(conn, :invalid_request)

      {:error, reason, conn} ->
        send_error(conn, reason)
    end
  end

  defp rest(%{method: "GET", path_info: ["api", "requests", request_id]} = conn, config, subject) do
    respond(conn, Runtime.status(config.runtime, subject, URI.decode(request_id)))
  end

  defp rest(%{path_info: ["api", route]} = conn, _config, _subject)
       when route in ["openapi.json", "capabilities"],
       do: method_not_allowed(conn, "GET")

  defp rest(%{path_info: ["api", "requests", _]} = conn, _config, _subject),
    do: method_not_allowed(conn, "GET")

  defp rest(%{path_info: ["api", "capabilities", _, _]} = conn, _config, _subject),
    do: method_not_allowed(conn, "POST")

  defp rest(conn, _config, _subject), do: send_error(conn, :not_found)

  defp mcp(%{method: "POST"} = conn, config, subject, endpoint) do
    with true <- HTTP.supported_version?(get_req_header(conn, "mcp-protocol-version")),
         {:ok, message, conn} <- read_json(conn, config, :mcp) do
      context = %{
        service: config.service,
        service_identity: config.service_identity,
        revision: config.revision && config.revision.number,
        capabilities: Runtime.capabilities(config.runtime, subject),
        adapter_options: endpoint.adapter_options,
        submit: &Runtime.submit(config.runtime, subject, &1, &2, &3, &4),
        status: &Runtime.status(config.runtime, subject, &1)
      }

      {status, reply} =
        HTTP.handle(message, %{
          adapter: endpoint.adapter,
          context: context,
          resolver: config.resolver,
          server_info: %{"name" => title(config), "version" => ExGIP.version()}
        })

      if is_nil(reply),
        do: conn |> put_resp_header("cache-control", "no-store") |> send_resp(status, ""),
        else: json(conn, status, reply)
    else
      false ->
        send_error(conn, :unsupported_version)

      {:error, reason, conn} when reason in [:parse_error, :invalid_request] ->
        json(conn, 400, HTTP.malformed(reason))

      {:error, reason, conn} ->
        send_error(conn, reason)
    end
  end

  defp mcp(conn, _config, _subject, _endpoint), do: method_not_allowed(conn, "POST")

  defp read_json(conn, config, protocol \\ :rest) do
    case get_req_header(conn, "content-type") do
      [header] ->
        case Utils.media_type(header) do
          {:ok, "application", "json", _params} -> read_json_body(conn, config, protocol)
          _ -> {:error, :unsupported_media_type, conn}
        end

      _ ->
        {:error, :unsupported_media_type, conn}
    end
  end

  # Plug.Parsers has already applied the application's raw body size limit
  # when forwarding an object; enforce our own bound on its JSON representation.
  defp read_json_body(%{body_params: params} = conn, config, _protocol)
       when is_map(params) and not is_struct(params) do
    if IO.iodata_length(JSON.encode_to_iodata!(params)) <= config.max_request_bytes,
      do: {:ok, params, conn},
      else: {:error, :request_too_large, conn}
  end

  defp read_json_body(conn, config, protocol) do
    length = config.max_request_bytes + 1

    case read_body(conn,
           length: length,
           read_length: min(length, 64_000),
           read_timeout: config.read_timeout
         ) do
      {:ok, bytes, conn} when byte_size(bytes) < length ->
        case Wire.decode(bytes) do
          {:ok, body} -> {:ok, body, conn}
          {:error, reason} -> {:error, body_error(protocol, reason, bytes), conn}
        end

      {state, _bytes, conn} when state in [:more, :ok] ->
        {:error, :request_too_large, conn}

      {:error, _} ->
        {:error, :invalid_request, conn}
    end
  end

  defp body_error(:mcp, :invalid_json, bytes) do
    case JSON.decode(bytes) do
      {:error, _} -> :parse_error
      {:ok, _} -> :invalid_request
    end
  end

  defp body_error(_protocol, _reason, _bytes), do: :invalid_request

  defp respond(conn, {:ok, outcome}), do: json(conn, 200, outcome)
  defp respond(conn, {:error, reason}), do: send_error(conn, reason)

  defp send_error(conn, reason) do
    status = Map.get(@errors, reason)

    json(conn, status || @errors.rejected, %{
      "error" => Atom.to_string(if status, do: reason, else: :rejected)
    })
  end

  defp unauthenticated(conn, nil), do: send_error(conn, :unauthenticated)

  defp unauthenticated(conn, challenge),
    do: conn |> put_resp_header("www-authenticate", challenge) |> send_error(:unauthenticated)

  defp method_not_allowed(conn, allowed),
    do: conn |> put_resp_header("allow", allowed) |> send_error(:method_not_allowed)

  defp valid_origin?(conn, allowed) do
    case get_req_header(conn, "origin") do
      [] -> true
      [origin] -> origin in allowed
      _ -> false
    end
  end

  defp allowed_origins!(opts) do
    origins = Keyword.get(opts, :allowed_origins, [])

    if is_list(origins) and Enum.all?(origins, &is_binary/1),
      do: origins,
      else: raise(ArgumentError, ":allowed_origins must be a list of strings")
  end

  defp json(conn, status, data) do
    conn
    |> put_resp_content_type("application/json")
    |> put_resp_header("cache-control", "no-store")
    |> send_resp(status, JSON.encode!(data))
  end

  defp mount_path(conn), do: "/" <> Enum.join(conn.script_name, "/")

  defp title(%{revision: nil, service: service}),
    do:
      get_in(service.manifest() || %{}, ["identity", "name"]) || List.last(Module.split(service))

  defp title(%{revision: revision}), do: revision.bundle.discovery.identity["name"]

  defp describe_interfaces(selections, mount) do
    prefix = String.trim_trailing(mount, "/")
    Enum.map(selections, &descriptor(&1, prefix))
  end

  defp descriptor({:gip, _}, mount) do
    %{"protocol" => "gip", "transport" => "https", "url" => mount <> "/gip"}
  end

  defp descriptor({:websocket, _}, mount) do
    %{"protocol" => "gip", "transport" => "websocket", "url" => mount <> "/gip/ws"}
  end

  defp descriptor({:rest, _}, mount) do
    %{
      "protocol" => "rest",
      "transport" => "https",
      "url" => mount <> "/api",
      "schema" => mount <> "/api/openapi.json"
    }
  end

  defp descriptor({:mcp, endpoint}, mount) do
    %{
      "protocol" => "mcp",
      "transport" => "streamable-http",
      "url" => mount <> endpoint.url,
      "profile" => Atom.to_string(endpoint.mode)
    }
  end

  defp selected_interfaces(opts, service) do
    declarations = Service.interfaces(service)

    case Keyword.fetch(opts, :interfaces) do
      {:ok, selections} ->
        selections
        |> Enum.flat_map(&declared_interface(&1, declarations))
        |> normalize_interfaces()

      :error ->
        normalize_interfaces(declarations)
    end
  end

  defp revision_selections(%Revision{bundle: bundle}, opts) do
    adapters = mcp_adapters(opts)

    case Keyword.get(opts, :interfaces) do
      nil -> bundle.interfaces
      protocols -> Enum.filter(bundle.interfaces, &selected_protocol?(&1, protocols))
    end
    |> Enum.flat_map(&bind_interface(&1, adapters))
    |> normalize_interfaces()
  end

  defp selected_protocol?({:rest, _}, protocols), do: :rest in protocols or :openapi in protocols
  defp selected_protocol?({protocol, _}, protocols), do: protocol in protocols

  defp bind_interface({:mcp, opts} = selection, adapters) do
    case {opts[:mode], adapters[:kinetic]} do
      {:standard, _} ->
        [selection]

      {:kinetic, nil} ->
        []

      {:kinetic, {adapter, options}} ->
        [{:mcp, Keyword.merge(opts, adapter: adapter, adapter_options: options)}]

      {:kinetic, adapter} ->
        [{:mcp, Keyword.put(opts, :adapter, adapter)}]
    end
  end

  defp bind_interface(selection, _adapters), do: [selection]

  defp mcp_adapters(opts),
    do: Keyword.get_lazy(opts, :mcp_adapters, fn -> declared_mcp_adapters(opts[:service]) end)

  defp declared_mcp_adapters(nil), do: []

  defp declared_mcp_adapters(service) do
    for opts <- Keyword.get_values(Service.interfaces(service), :mcp),
        opts[:mode] == :kinetic,
        do: {:kinetic, {Keyword.fetch!(opts, :adapter), Keyword.get(opts, :adapter_options, [])}}
  end

  defp validate_dynamic_interfaces!(opts) do
    allowed = [:gip, :rest, :openapi, :websocket, :mcp]

    case Keyword.get(opts, :interfaces) do
      nil ->
        :ok

      protocols when is_list(protocols) ->
        unless Enum.all?(protocols, &(&1 in allowed)),
          do: raise(ArgumentError, "dynamic :interfaces must list declared protocol names")

      _ ->
        raise ArgumentError, "dynamic :interfaces must list declared protocol names"
    end
  end

  defp validate_mcp_adapters!(adapters) do
    adapters = Keyword.validate!(adapters, [:kinetic])

    Enum.each(adapters, fn {:kinetic, spec} ->
      {adapter, opts} =
        case spec do
          {module, options} -> {module, options}
          module -> {module, []}
        end

      unless is_atom(adapter) and not is_nil(adapter) and Keyword.keyword?(opts),
        do: raise(ArgumentError, "Kinetic adapter must be a module with optional keyword options")

      validate_adapter!(%{adapter: adapter})
    end)

    adapters
  end

  defp declared_interface(:openapi, declarations), do: declared_interface(:rest, declarations)

  defp declared_interface(interface, declarations) when is_atom(interface) do
    case Keyword.take(declarations, [interface]) do
      [] -> [interface]
      matches -> matches
    end
  end

  defp declared_interface(selection, _declarations), do: [selection]

  defp normalize_interfaces(interfaces) when is_list(interfaces) do
    selections = Enum.map(interfaces, &interface_option!/1)
    mcp_count = Enum.count(selections, &(elem(&1, 0) == :mcp))

    selections =
      Enum.map(selections, fn
        {:mcp, opts} -> {:mcp, mcp_endpoint!(opts, mcp_count)}
        selection -> selection
      end)

    if Enum.uniq_by(selections, &interface_key/1) != selections,
      do: raise(ArgumentError, "service interfaces must have distinct routes")

    selections
  end

  defp interface_option!(interface) when is_atom(interface),
    do: interface_option!({interface, []})

  defp interface_option!({:openapi, opts}), do: interface_option!({:rest, opts})

  defp interface_option!({:mcp, adapter}) when is_atom(adapter),
    do: {:mcp, [mode: :kinetic, adapter: adapter]}

  defp interface_option!({interface, opts})
       when interface in [:gip, :websocket, :rest, :mcp] and is_list(opts) do
    if Keyword.keyword?(opts), do: {interface, opts}, else: invalid_interface!({interface, opts})
  end

  defp interface_option!(value), do: invalid_interface!(value)

  defp invalid_interface!(value),
    do: raise(ArgumentError, "invalid ServicePlug interface: #{inspect(value)}")

  defp interface_key({:mcp, endpoint}), do: {:mcp, endpoint.path}
  defp interface_key({interface, _}), do: interface

  defp mcp_endpoint!(opts, count) do
    mode = Keyword.get(opts, :mode, if(opts[:adapter], do: :kinetic, else: :standard))

    default =
      case mode do
        :standard -> Standard
        :kinetic -> Keyword.fetch!(opts, :adapter)
        _ -> raise ArgumentError, "MCP mode must be :standard or :kinetic"
      end

    default_path = if(mode == :kinetic and count > 1, do: "/mcp/kinetic", else: "/mcp")
    url = Keyword.get(opts, :path, default_path)
    path = mcp_path!(url)
    adapter_opts = Keyword.drop(opts, [:mode, :adapter, :path, :adapter_options])
    adapter_opts = Keyword.merge(adapter_opts, Keyword.get(opts, :adapter_options, []))

    %{
      url: url,
      path: path,
      mode: mode,
      adapter: Keyword.get(opts, :adapter, default),
      adapter_options: adapter_opts
    }
  end

  defp validate_adapter!(endpoint) do
    adapter = endpoint.adapter
    Code.ensure_compiled!(adapter)

    unless function_exported?(adapter, :tools, 1) and function_exported?(adapter, :call, 3),
      do: raise(ArgumentError, "MCP adapter must implement ExGIP.MCP.Adapter")

    endpoint
  end

  defp mcp_path!(url) do
    with true <- is_binary(url) and Regex.match?(~r/\A(?:\/[A-Za-z0-9_-]+)+\z/, url),
         [first | _] = path <- String.split(url, "/", trim: true),
         false <- first in @reserved_paths do
      path
    else
      _ -> raise ArgumentError, "MCP :path must be an absolute mount path outside reserved routes"
    end
  end

  defp local_interfaces?(selections),
    do: Keyword.has_key?(selections, :rest) or Keyword.has_key?(selections, :mcp)

  defp validate_authorization!(authorization) do
    with true <- is_atom(authorization),
         {:module, ^authorization} <- Code.ensure_compiled(authorization),
         true <-
           Enum.all?([authenticate: 2, authorize: 4, principal: 2, proposal: 3], fn
             {name, arity} -> function_exported?(authorization, name, arity)
           end) do
      :ok
    else
      _ -> raise ArgumentError, "REST and MCP require an ExGIP.Service.Authorization module"
    end
  end

  defp gateway_config(_opts, _gateway, []), do: nil

  defp gateway_config(opts, gateway, carriers) do
    {plug_opts, _other} = ExGIP.Plug.split_options(opts)
    ExGIP.Plug.init(Keyword.merge(plug_opts, gateway: gateway, carriers: carriers))
  end

  defp positive_option!(opts, key, default) do
    case Keyword.get(opts, key, default) do
      number when is_integer(number) and number > 0 -> number
      _ -> raise ArgumentError, "#{key} must be a positive integer"
    end
  end
end
