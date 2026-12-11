defmodule ExGIP.Service.Definition do
  @moduledoc """
  A serializable description of a governed service.

  Build a definition with the Elixir API, use the value exported by a
  DSL service, or load the same shape from JSON. The service registry
  publishes a definition as one revision. Compiled schema validators
  and executable handler implementations live in the host runtime.
  """

  alias ExGIP.Service
  alias ExGIP.Service.{Capability, Data}
  alias ExGIP.Wire

  @fields ~w(identity name description type endpoint binding profile revision domains capabilities interfaces metadata)a
  @types [:service, :organization, :person, :agent, :device]
  @protocols [:gip, :rest, :websocket, :mcp]
  @mcp_modes [:standard, :kinetic]
  @reserved_paths [".well-known", "api", "gip", "openapi.json"]

  @enforce_keys [:identity, :name]
  defstruct [
    :identity,
    :name,
    :description,
    :endpoint,
    type: :service,
    binding: "gip.detached.v1",
    profile: "local",
    revision: 1,
    domains: [],
    capabilities: %{},
    interfaces: [],
    metadata: %{}
  ]

  @type t :: %__MODULE__{
          identity: String.t(),
          name: String.t(),
          description: String.t() | nil,
          type: :service | :organization | :person | :agent | :device,
          endpoint: String.t() | nil,
          binding: String.t(),
          profile: String.t(),
          revision: pos_integer(),
          domains: [String.t()],
          capabilities: %{String.t() => Capability.t()},
          interfaces: [ExGIP.document()],
          metadata: ExGIP.document()
        }

  @typedoc "A projection of a definition with its active contracts and discovery metadata."
  @type bundle :: %{
          revision: pos_integer(),
          manifest: ExGIP.document() | nil,
          public_manifest: ExGIP.document() | nil,
          schemas: [ExGIP.document()],
          all_schemas: [ExGIP.document()],
          discovery: Service.discovery(),
          catalog: [Service.capability()],
          interfaces: [Service.interface()]
        }

  @doc "Builds a definition from keyword options or a map, raising on invalid data."
  @spec new(keyword() | map()) :: t()
  def new(options) do
    fields = Data.fields!(options, @fields)
    identity = Data.string!(fields[:identity], "service identity")
    revision = Map.get(fields, :revision, 1)

    unless is_integer(revision) and revision > 0,
      do: raise(ArgumentError, "service revision must be a positive integer")

    %__MODULE__{
      identity: identity,
      name: Data.string!(Map.get(fields, :name, identity), "service name"),
      description: optional_string!(fields[:description], "service description"),
      type: Data.enum!(Map.get(fields, :type, :service), @types, "service type"),
      endpoint: optional_string!(fields[:endpoint], "service endpoint"),
      binding: binding_token!(Map.get(fields, :binding, "gip.detached.v1"), "wire binding"),
      profile: binding_token!(Map.get(fields, :profile, "local"), "governance profile"),
      revision: revision,
      domains: Data.strings!(Map.get(fields, :domains, []), "service domains"),
      capabilities: capabilities!(Map.get(fields, :capabilities, %{})),
      interfaces: interfaces!(Map.get(fields, :interfaces, [])),
      metadata: Data.object!(Map.get(fields, :metadata, %{}))
    }
  end

  @doc "Reads a definition from a stored JSON object."
  @spec from_map(term()) :: {:ok, t()} | {:error, {:invalid_definition, String.t()}}
  def from_map(document) do
    {:ok, new(document)}
  rescue
    error in ArgumentError -> {:error, {:invalid_definition, Exception.message(error)}}
  end

  @doc "Exports a definition as a string-keyed JSON object."
  @spec to_map(t()) :: ExGIP.document()
  def to_map(%__MODULE__{} = definition) do
    definition
    |> Map.from_struct()
    |> Map.update!(:type, &Atom.to_string/1)
    |> Map.update!(
      :capabilities,
      &Map.new(&1, fn {ref, cap} -> {ref, Capability.to_map(cap)} end)
    )
    |> Data.object!()
  end

  @doc "Decodes a JSON definition, rejecting duplicate keys."
  @spec decode(binary()) :: {:ok, t()} | {:error, term()}
  def decode(bytes) do
    with {:ok, document} <- Wire.decode(bytes), do: from_map(document)
  end

  @doc "Encodes a definition as JSON."
  @spec encode(t()) :: {:ok, binary()} | {:error, term()}
  def encode(%__MODULE__{} = definition) do
    encoded = definition |> Map.from_struct() |> new() |> to_map() |> Wire.encode_object()
    with {:ok, bytes, _document} <- encoded, do: {:ok, bytes}
  rescue
    error in ArgumentError -> {:error, {:invalid_definition, Exception.message(error)}}
  end

  @doc "Adds a capability version, raising if that reference is already present."
  @spec add_capability(t(), Capability.t() | map() | keyword()) :: t()
  def add_capability(%__MODULE__{} = definition, capability) do
    case put_capability(definition, capability) do
      {:ok, updated} -> updated
      {:error, {:duplicate_capability, ref}} -> raise ArgumentError, "duplicate capability #{ref}"
      {:error, {:invalid_capability, reason}} -> raise ArgumentError, reason
    end
  end

  @doc "Inserts a capability into a draft if its exact reference is unused."
  @spec put_capability(t(), Capability.t() | map() | keyword()) :: {:ok, t()} | {:error, term()}
  def put_capability(%__MODULE__{} = definition, capability) do
    with {:ok, normalized} <- parse_capability(capability) do
      ref = Capability.reference(normalized)

      if Map.has_key?(definition.capabilities, ref),
        do: {:error, {:duplicate_capability, ref}},
        else:
          {:ok, %{definition | capabilities: Map.put(definition.capabilities, ref, normalized)}}
    end
  end

  @doc "Edits one capability in a draft. The ID and version stay fixed."
  @spec update_capability(t(), String.t(), map() | keyword()) :: {:ok, t()} | {:error, term()}
  def update_capability(%__MODULE__{} = definition, ref, changes) do
    with {:ok, capability} <- Map.fetch(definition.capabilities, ref),
         {:ok, updated} <- Capability.update(capability, changes) do
      {:ok, %{definition | capabilities: Map.put(definition.capabilities, ref, updated)}}
    else
      :error -> {:error, :unknown_capability}
      {:error, _} = error -> error
    end
  end

  @doc """
  Includes a package of capabilities from a list, a definition or a trusted
  module exporting `capabilities/0`.

  Portable packages can omit root schema IDs so the receiving service can
  assign its own. Duplicate capability references raise an error.
  """
  @spec include(t(), [Capability.t() | map()] | t() | module()) :: t()
  def include(%__MODULE__{} = definition, %__MODULE__{capabilities: capabilities}),
    do: include(definition, Map.values(capabilities))

  def include(%__MODULE__{} = definition, package) when is_atom(package),
    do: include(definition, package.capabilities())

  def include(%__MODULE__{} = definition, capabilities) when is_list(capabilities),
    do: Enum.reduce(capabilities, definition, &add_capability(&2, &1))

  @doc "Adds an enabled interface to the definition in preference order."
  @spec expose(t(), atom(), keyword()) :: t()
  def expose(%__MODULE__{} = definition, interface, opts \\ []) do
    %{definition | interfaces: interfaces!(definition.interfaces ++ [{interface, opts}])}
  end

  @doc """
  Validates the definition and projects its active revision into the gateway's
  manifest, catalogs and discovery data.

  Draft capabilities can be incomplete. Active, retired and disabled
  capabilities must have valid contracts.
  """
  @spec compile(t()) :: {:ok, bundle()} | {:error, term()}
  def compile(%__MODULE__{} = definition) do
    validated = definition |> Map.from_struct() |> new()
    {:ok, Service.compile_definition!(validated, Enum.map(validated.interfaces, &projection/1))}
  rescue
    error in [ArgumentError, JSV.BuildError] ->
      {:error, {:invalid_definition, Exception.message(error)}}
  end

  defp capabilities!(list) when is_list(list) do
    unless Data.proper_list?(list), do: raise(ArgumentError, "capabilities must be an array")

    Enum.reduce(list, %{}, fn value, capabilities ->
      capability = capability!(value)
      ref = Capability.reference(capability)

      if Map.has_key?(capabilities, ref),
        do: raise(ArgumentError, "duplicate capability #{ref}")

      Map.put(capabilities, ref, capability)
    end)
  end

  defp capabilities!(%{} = map) when not is_struct(map) do
    Map.new(map, fn {ref, value} ->
      capability = capability!(value)

      if ref != Capability.reference(capability),
        do: raise(ArgumentError, "capability key must match its ID and version")

      {ref, capability}
    end)
  end

  defp capabilities!(_), do: raise(ArgumentError, "capabilities must be an object or array")

  defp capability!(%Capability{} = capability),
    do: capability |> Map.from_struct() |> Capability.new()

  defp capability!(value), do: Capability.new(value)

  defp parse_capability(%Capability{} = capability),
    do: Capability.from_map(Map.from_struct(capability))

  defp parse_capability(value), do: Capability.from_map(value)

  defp interfaces!(interfaces) when is_list(interfaces) do
    unless Data.proper_list?(interfaces), do: raise(ArgumentError, "interfaces must be an array")

    normalized = Enum.map(interfaces, &interface!/1)

    unless Enum.uniq_by(normalized, &{&1["protocol"], &1["mode"]}) == normalized,
      do: raise(ArgumentError, "declare each interface or MCP mode once per service mount")

    paths = normalized |> Enum.map(& &1["path"]) |> Enum.reject(&is_nil/1)

    if Enum.uniq(paths) != paths,
      do: raise(ArgumentError, "service interfaces must have distinct routes")

    normalized
  end

  defp interfaces!(_), do: raise(ArgumentError, "interfaces must be an array")

  defp interface!({protocol, opts}),
    do: opts |> Data.fields!([:mode, :path]) |> Map.put(:protocol, protocol) |> interface!()

  defp interface!(protocol) when is_atom(protocol), do: interface!(%{protocol: protocol})

  defp interface!(value) do
    fields = Data.fields!(value, [:protocol, :mode, :path])
    protocol = Data.enum!(fields[:protocol], @protocols ++ [:openapi], "interface protocol")

    case protocol do
      :mcp ->
        mode = Data.enum!(Map.get(fields, :mode, :standard), @mcp_modes, "MCP mode")
        path = Map.get(fields, :path, default_mcp_path(mode)) |> mcp_path!()
        %{"protocol" => "mcp", "mode" => Atom.to_string(mode), "path" => path}

      protocol when map_size(fields) == 1 ->
        %{"protocol" => if(protocol == :openapi, do: "rest", else: Atom.to_string(protocol))}

      _ ->
        raise ArgumentError, "MCP mode and paths only apply to MCP interfaces"
    end
  end

  defp projection(%{"protocol" => "mcp", "mode" => mode, "path" => path}),
    do: {:mcp, [mode: Data.enum!(mode, @mcp_modes, "MCP mode"), path: path]}

  defp projection(%{"protocol" => protocol}),
    do: {Data.enum!(protocol, @protocols, "interface protocol"), []}

  defp default_mcp_path(:standard), do: "/mcp"
  defp default_mcp_path(:kinetic), do: "/mcp/kinetic"

  defp mcp_path!(path) do
    with true <- is_binary(path) and Regex.match?(~r/\A(?:\/[A-Za-z0-9_-]+)+\z/, path),
         [first | _] <- String.split(path, "/", trim: true),
         false <- first in @reserved_paths do
      path
    else
      _ -> raise ArgumentError, "MCP path must be an absolute mount path outside reserved routes"
    end
  end

  defp optional_string!(nil, _field), do: nil
  defp optional_string!(value, field), do: Data.string!(value, field)

  defp binding_token!(value, field) do
    if is_binary(value) and Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9._:-]{0,127}\z/, value),
      do: value,
      else: raise(ArgumentError, "invalid #{field}")
  end
end
