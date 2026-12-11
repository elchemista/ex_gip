defmodule ExGIP.Service.Card do
  @moduledoc "Generates and validates the optional GIP Service Card discovery profile."

  alias ExGIP.{Contract, Service, ServicePlug}
  alias ExGIP.Service.Revision

  @schema_path Path.expand("../../../priv/profiles/service/service-card.schema.json", __DIR__)
  @external_resource @schema_path
  @schema @schema_path |> File.read!() |> JSON.decode!()

  @doc "The well-known path where a service publishes its card."
  @spec path() :: String.t()
  def path, do: "/.well-known/gip-service.json"

  @typedoc "Deployment metadata used to build a public Service Card."
  @type option ::
          {:mount, String.t()}
          | {:interfaces, [ExGIP.document()]}
          | {:manifest, String.t()}
          | {:type, String.t()}
          | {:governance, ExGIP.document()}
          | {:service_options, [ServicePlug.option()]}

  @doc """
  Builds a card from the service's public catalog and deployed interfaces.

  Set `:mount` to the actual ServicePlug prefix or supply the complete list of
  public `:interfaces`. Set `:manifest` for a deployment that serves the manifest
  separately or whose static card advertises no public capabilities.

  Pass a registry revision to build a card for a dynamic service. Set
  `:service_options` to the same interface selection used by the dynamic
  ServicePlug. Raises `ArgumentError` for a document that fails the Service
  Card profile.
  """
  @spec build(module() | Revision.t(), [option()]) :: ExGIP.document()
  def build(service, opts \\ [])

  def build(%Revision{bundle: bundle} = revision, opts) do
    mount = Keyword.get(opts, :mount, "/")

    interfaces =
      Keyword.get_lazy(opts, :interfaces, fn ->
        ServicePlug.revision_interfaces(revision, Keyword.get(opts, :service_options, []), mount)
      end)

    opts = Keyword.put_new(opts, :manifest, manifest_path(mount))
    build_card(bundle.discovery, bundle.discovery.identity, interfaces, mount, opts)
  end

  def build(service, opts) do
    metadata = Service.discovery(service)
    mount = Keyword.get(opts, :mount, "/")

    identity =
      metadata.identity ||
        %{"id" => service.identity(), "name" => inspect(service), "type" => "service"}

    interfaces =
      Keyword.get_lazy(opts, :interfaces, fn ->
        ServicePlug.interfaces([service: service], mount)
      end)

    build_card(metadata, identity, interfaces, mount, opts)
  end

  defp build_card(metadata, identity, interfaces, mount, opts) do
    capabilities =
      for cap <- metadata.catalog, cap.visibility == :public do
        %{"id" => cap.id, "version" => cap.version, "description" => cap.description}
      end

    card =
      %{
        "specification" => "gip.service/0.1",
        "id" => identity["id"],
        "name" => identity["name"],
        "type" => Keyword.get(opts, :type, identity["type"]),
        "domains" => metadata.domains,
        "manifest" => manifest!(opts, mount, capabilities),
        "capabilities" => capabilities,
        "interfaces" => interfaces,
        "governance" => Keyword.get(opts, :governance, %{"authority" => "local"})
      }
      |> maybe_description(metadata.description)

    case validate(card) do
      :ok -> card
      {:error, reason} -> raise ArgumentError, "invalid GIP Service Card: #{inspect(reason)}"
    end
  end

  defp manifest!(opts, mount, capabilities) do
    case Keyword.fetch(opts, :manifest) do
      {:ok, url} ->
        url

      :error when capabilities != [] ->
        manifest_path(mount)

      :error ->
        raise ArgumentError,
              "a Service Card with no public capabilities needs an explicit manifest URL"
    end
  end

  defp manifest_path(mount), do: String.trim_trailing(mount, "/") <> "/.well-known/gip-manifest"

  @doc "Validates a card against the offline GIP schema and capability identity constraints."
  @spec validate(term()) :: :ok | {:error, :invalid_service_card}
  def validate(card) do
    with :ok <- Contract.validate(Contract.new([@schema]), @schema["$id"], card),
         caps = card["capabilities"],
         true <- Enum.uniq_by(caps, &{&1["id"], &1["version"]}) == caps,
         interfaces = card["interfaces"],
         true <-
           Enum.uniq_by(interfaces, &Map.take(&1, ~w(protocol transport profile url))) ==
             interfaces,
         true <- valid_reference?(card["manifest"], ["https"]),
         true <- Enum.all?(interfaces, &valid_interface?/1) do
      :ok
    else
      _ -> {:error, :invalid_service_card}
    end
  end

  defp valid_interface?(interface) do
    valid_reference?(interface["url"], ["https", "wss"]) and
      (not Map.has_key?(interface, "schema") or valid_reference?(interface["schema"], ["https"]))
  end

  defp valid_reference?(value, schemes) do
    case URI.new(value) do
      {:ok, %URI{scheme: nil, host: nil, query: nil, fragment: nil, path: "/" <> _}} ->
        true

      {:ok,
       %URI{scheme: scheme, userinfo: nil, host: host, port: port, query: nil, fragment: nil}} ->
        scheme in schemes and is_binary(host) and host != "" and
          (is_nil(port) or port in 1..65_535)

      _ ->
        false
    end
  end

  defp maybe_description(card, nil), do: card
  defp maybe_description(card, description), do: Map.put(card, "description", description)
end
