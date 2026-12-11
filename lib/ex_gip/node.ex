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

  @typedoc "A service module with optional overrides for one supervised deployment."
  @type options :: module() | {module(), keyword()}

  @doc """
  Starts the service gateway and its configured listener and inbox worker.

  Deployment options supply the signing seed, governance adapter and peer keys.
  Pin contracts under `:imports` using service modules, offline directories or
  bundles returned by `ExGIP.Service.Discovery.fetch/2`.
  """
  @spec start_link(options()) :: Supervisor.on_start()
  def start_link(arg), do: Supervisor.start_link(__MODULE__, arg)

  @doc "Builds a child specification keyed by the configured gateway name."
  @spec child_spec(options()) :: Supervisor.child_spec()
  def child_spec(arg) do
    {service, options} = configuration(arg)
    name = Keyword.get(options, :name, service)
    start = fn -> start_link(arg) end
    %{id: {__MODULE__, name}, start: {:erlang, :apply, [start, []]}, type: :supervisor}
  end

  @doc false
  @impl true
  @spec init(options()) :: {:ok, {Supervisor.sup_flags(), [Supervisor.child_spec()]}}
  def init(arg) do
    {service, options} = configuration(arg)
    name = Keyword.get(options, :name, service)
    local = service_bundle!(service)
    owner = service.identity()
    bundles = [local | Enum.map(Keyword.get(options, :imports, []), &import!(&1, owner))]

    gateway_options =
      options
      |> Keyword.drop([:imports, :listener, :worker])
      |> Keyword.put_new(:adapter, service)
      |> Keyword.put_new(:peers, %{})
      |> Keyword.merge(
        name: name,
        owner: owner,
        published_manifest: Service.public_manifest(service),
        manifests: bundles |> Enum.map(& &1.manifest) |> Enum.reject(&is_nil/1) |> Enum.uniq(),
        payload_schemas: bundles |> Enum.flat_map(& &1.schemas) |> Enum.uniq()
      )

    check_policy!(gateway_options[:adapter])
    check_keys!(gateway_options)

    children =
      [gateway_child(gateway_options)] ++
        worker_children(options[:worker], name) ++ listener_children(options[:listener], name)

    Supervisor.init(children, strategy: :rest_for_one)
  end

  defp configuration(service) when is_atom(service), do: configuration({service, []})

  defp configuration({service, overrides}) when is_atom(service) and is_list(overrides) do
    {service, Keyword.merge(Application.get_env(:ex_gip, service, []), overrides)}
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

  defp check_policy!(adapter) do
    with {:module, ^adapter} <- Code.ensure_loaded(adapter),
         true <- function_exported?(adapter, :disclose?, 2),
         true <- function_exported?(adapter, :execute, 3) do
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
