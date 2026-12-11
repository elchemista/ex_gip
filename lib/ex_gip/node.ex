defmodule ExGIP.Node do
  @moduledoc """
  Supervises the gateway declared by an `ExGIP.Service` module, optionally with
  a listener and inbox worker.

  Set deployment options with `config :ex_gip, MyService, ...` and add
  `{ExGIP.Node, MyService}` to your supervision tree. The service module is
  the default gateway name. Use `{MyService, opts}` to override configuration
  for this child. Runtime signing keys and peer trust are configuration inputs.
  """

  use Supervisor

  alias ExGIP.{Bundle, HTTP, Service, Worker}
  alias ExGIP.Service.{Definition, HandlerRegistry, Registry}
  alias ExGIP.Service.Store.ETS, as: ServiceMemory

  @typedoc "A service module or runtime definition with options for one supervised deployment."
  @type options :: module() | {module() | Definition.t(), keyword()}

  @doc """
  Starts the service gateway and its configured listener and inbox worker.

  Deployment options supply the signing seed, governance adapter and peer keys.
  Pin contracts under `:imports` using service modules, offline directories or
  bundles returned by `ExGIP.Service.Discovery.fetch/2`.

  To publish changes at runtime, pass `registry: [name: MyRegistry, ...]`.
  The registry and gateway share one publication boundary. Use a DSL module
  for the initial definition or pass a `ExGIP.Service.Definition` directly
  with an explicit gateway `:name` and governance `:adapter`.
  Options `:handlers` and `:binding_adapters` name the trusted executable
  implementations available to definitions.
  """
  @spec start_link(options()) :: Supervisor.on_start()
  def start_link(arg), do: Supervisor.start_link(__MODULE__, arg)

  @doc "Builds a child specification keyed by the configured gateway name."
  @spec child_spec(options()) :: Supervisor.child_spec()
  def child_spec(arg) do
    {service, options} = configuration(arg)
    name = gateway_name(service, options)
    start = fn -> start_link(arg) end
    %{id: {__MODULE__, name}, start: {:erlang, :apply, [start, []]}, type: :supervisor}
  end

  @doc false
  @impl true
  @spec init(options()) :: {:ok, {Supervisor.sup_flags(), [Supervisor.child_spec()]}}
  def init(arg) do
    {service, options} = configuration(arg)
    name = gateway_name(service, options)

    {owner, local, published, registry_children, activation_options} =
      local_service(service, options, name)

    bundles = local ++ Enum.map(Keyword.get(options, :imports, []), &import!(&1, owner))

    gateway_options =
      options
      |> Keyword.drop([:imports, :listener, :worker, :registry, :handlers, :binding_adapters])
      |> Keyword.put_new(:adapter, service)
      |> Keyword.put_new(:peers, %{})
      |> Keyword.merge(activation_options)
      |> Keyword.merge(
        name: name,
        owner: owner,
        published_manifest: published,
        manifests: bundles |> Enum.map(& &1.manifest) |> Enum.reject(&is_nil/1) |> Enum.uniq(),
        payload_schemas: bundles |> Enum.flat_map(& &1.schemas) |> Enum.uniq()
      )

    check_policy!(gateway_options[:adapter], registry_children != [])
    check_keys!(gateway_options)

    children =
      registry_children ++
        [gateway_child(gateway_options)] ++
        worker_children(options[:worker], name) ++ listener_children(options[:listener], name)

    Supervisor.init(children, strategy: :rest_for_one)
  end

  defp configuration(service) when is_atom(service), do: configuration({service, []})

  defp configuration({service, overrides}) when is_atom(service) and is_list(overrides) do
    {service, Keyword.merge(Application.get_env(:ex_gip, service, []), overrides)}
  end

  defp configuration({%Definition{} = definition, options}) when is_list(options),
    do: {definition, options}

  defp gateway_name(service, options) when is_atom(service),
    do: Keyword.get(options, :name, service)

  defp gateway_name(%Definition{}, options), do: Keyword.fetch!(options, :name)

  defp local_service(service, options, gateway) do
    case Keyword.get(options, :registry) do
      nil when is_atom(service) ->
        bundle = service_bundle!(service)
        {service.identity(), [bundle], Service.public_manifest(service), [], []}

      registry when is_list(registry) ->
        runtime_service(service, options, gateway, registry)

      _ ->
        raise ArgumentError, "configure the runtime service registry under :registry"
    end
  end

  defp runtime_service(service, options, gateway, registry_options) do
    {definition, defaults} = runtime_definition(service)
    registry = Keyword.fetch!(registry_options, :name)

    if registry == gateway,
      do: raise(ArgumentError, "the registry and gateway require distinct names")

    handlers =
      HandlerRegistry.new(
        handlers: Map.merge(defaults, Map.new(Keyword.get(options, :handlers, %{}))),
        adapters: Keyword.get(options, :binding_adapters, %{})
      )

    registry_options =
      registry_options
      |> Keyword.put_new_lazy(:store, fn -> {ServiceMemory, ServiceMemory.new()} end)
      |> Keyword.update(:validate, runtime_validator(handlers), &runtime_validator(handlers, &1))
      |> Keyword.merge(definition: definition, gateway: gateway)

    {definition.identity, [], nil, [{Registry, registry_options}],
     [registry_server: registry, handler_registry: handlers]}
  end

  defp runtime_validator(handlers, validate \\ fn _ -> :ok end) do
    fn revision ->
      with :ok <- HandlerRegistry.validate_catalog(handlers, revision.bundle.catalog),
           do: validate.(revision)
    end
  end

  defp runtime_definition(%Definition{} = definition), do: {definition, %{}}

  defp runtime_definition(service) do
    definition = service.definition()

    handlers =
      for {reference, %{binding: %{"type" => "local", "handler" => handler}}} <-
            definition.capabilities,
          into: %{} do
        {handler,
         fn request, resources, context ->
           service.__ex_gip_execute_binding__(reference, request, resources, context)
         end}
      end

    {definition, handlers}
  end

  defp service_bundle!(module) do
    with {:module, ^module} <- Code.ensure_loaded(module),
         true <- Enum.all?([:identity, :manifest, :schemas], &function_exported?(module, &1, 0)) do
      %{manifest: module.manifest(), schemas: module.schemas()}
    else
      _ -> raise ArgumentError, "expected an ExGIP.Service module, got #{inspect(module)}"
    end
  end

  defp import!({:directory, path}, _owner) when is_binary(path) do
    case Bundle.load(path) do
      {:ok, bundle} ->
        bundle

      {:error, reason} ->
        raise ArgumentError, "cannot import GIP bundle #{path}: #{inspect(reason)}"
    end
  end

  defp import!(module, _owner) when is_atom(module), do: service_bundle!(module)

  defp import!(%{manifest: %{"identity" => %{"id" => owner}}}, owner),
    do: raise(ArgumentError, "a remote bundle cannot use the local GIP identity")

  defp import!(%{manifest: manifest, schemas: schemas}, _owner)
       when is_map(manifest) and is_list(schemas),
       do: %{manifest: manifest, schemas: schemas}

  defp check_policy!(adapter, runtime?) do
    with true <- is_atom(adapter),
         {:module, ^adapter} <- Code.ensure_loaded(adapter),
         true <- function_exported?(adapter, :disclose?, 2),
         true <- runtime? or function_exported?(adapter, :execute, 3) do
      :ok
    else
      _ ->
        raise ArgumentError,
              "configure an ExGIP.Governance adapter or implement it in the service"
    end
  end

  defp check_keys!(opts) do
    unless is_binary(opts[:secret]) and byte_size(opts[:secret]) == 32 do
      raise ArgumentError, "configure a 32-byte Ed25519 signing seed under :secret"
    end

    peers = opts[:peers]

    unless is_map(peers) and
             Enum.all?(peers, fn {id, key} ->
               is_binary(id) and is_binary(key) and byte_size(key) == 32
             end) do
      raise ArgumentError,
            "configure :peers as a map from domain IDs to 32-byte Ed25519 public keys"
    end
  end

  defp gateway_child(options) do
    # OTP supervisor reports can print child MFA arguments after a crash.
    # A closure keeps the signing seed out of the printable child specification.
    start = fn -> ExGIP.start_link(options) end
    %{id: ExGIP, start: {:erlang, :apply, [start, []]}}
  end

  defp listener_children(value, _) when value in [false, nil], do: []

  defp listener_children(opts, gateway) when is_list(opts),
    do: listener_children({HTTP, opts}, gateway)

  defp listener_children({module, opts}, gateway),
    do: [{module, Keyword.put(opts, :gateway, gateway)}]

  defp worker_children(value, _) when value in [false, nil], do: []
  defp worker_children(true, gateway), do: worker_children([], gateway)
  defp worker_children(opts, gateway), do: [{Worker, Keyword.put(opts, :gateway, gateway)}]
end
