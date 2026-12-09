defmodule ExGIP.Contract do
  @moduledoc "Compiles the bundled GIP schemas and a deployment's pinned payload schemas."
  @behaviour JSV.Resolver

  @type catalog :: %{String.t() => JSV.Root.t()}

  @schema_locations ~w($ref $dynamicRef $recursiveRef $id id $schema) ++
                      ~w($ref $dynamicRef $recursiveRef $id id $schema)a

  @doc false
  @impl true
  @spec resolve(String.t(), map()) ::
          {:normal, ExGIP.document()} | {:error, {:unknown_schema, String.t()}}
  def resolve(id, catalog) do
    case Map.fetch(catalog, id) do
      {:ok, schema} -> {:normal, schema}
      :error -> {:error, {:unknown_schema, id}}
    end
  end

  @doc "Compiles the core schemas alongside the caller's locally pinned payload schemas."
  @spec new([ExGIP.document()]) :: catalog()
  def new(payload_schemas) do
    files = Application.app_dir(:ex_gip, "priv/schemas/*.json") |> Path.wildcard()
    core = Enum.map(files, &(File.read!(&1) |> JSON.decode!()))
    schemas = core ++ payload_schemas
    Enum.each(schemas, &ensure_data_only!/1)
    index = Map.new(schemas, &{Map.fetch!(&1, "$id"), &1})
    if map_size(index) != length(schemas), do: raise(ArgumentError, "duplicate schema ID")

    Map.new(index, fn {id, schema} ->
      {id, JSV.build!(schema, resolver: {__MODULE__, index}, formats: true)}
    end)
  end

  # JSV adds its module resolver even when an offline resolver is configured.
  # Keep wire and file contracts data-only. Explicit DSL providers are resolved
  # before their returned schema reaches this catalog.
  defp ensure_data_only!(map) when is_map(map) do
    Enum.each(map, fn
      {keyword, uri} when keyword in @schema_locations and is_binary(uri) ->
        if Regex.match?(~r/\A\s*jsv:/i, uri),
          do: raise(ArgumentError, "JSV internal URIs are unavailable in GIP schemas")

      {_, child} ->
        ensure_data_only!(child)
    end)
  end

  defp ensure_data_only!(list) when is_list(list), do: Enum.each(list, &ensure_data_only!/1)
  defp ensure_data_only!(_), do: :ok

  @doc "Returns the absolute ID of a bundled schema by its name."
  @spec core(String.t()) :: String.t()
  def core(name), do: "https://schemas.gip.example/0.1/" <> name <> ".schema.json"

  @doc "Checks a document against a compiled schema with format validation enabled."
  @spec validate(catalog(), String.t(), term()) ::
          :ok | {:error, :unknown_schema | :invalid_contract}
  def validate(catalog, id, data) do
    with {:ok, root} <- Map.fetch(catalog, id),
         {:ok, _} <- JSV.validate(data, root) do
      :ok
    else
      :error -> {:error, :unknown_schema}
      {:error, _} -> {:error, :invalid_contract}
    end
  end

  @doc "Validates the manifest and indexes capabilities by immutable ID and version."
  @spec capabilities!(catalog(), ExGIP.document()) :: %{String.t() => ExGIP.document()}
  def capabilities!(catalog, manifest) do
    :ok = validate(catalog, core("manifest"), manifest)
    caps = manifest["capabilities"]

    entries =
      Map.new(caps, fn cap ->
        Enum.each([cap["input"], cap["output"]], &Map.fetch!(catalog, &1))
        {cap["id"] <> "@" <> cap["version"], cap}
      end)

    if map_size(entries) != length(caps), do: raise(ArgumentError, "duplicate capability version")
    entries
  end
end
