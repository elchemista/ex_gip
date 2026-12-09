defmodule ExGIP.Contract do
  @moduledoc "Compiles the bundled GIP schemas and a deployment's pinned payload schemas."
  @behaviour JSV.Resolver

  @type catalog :: %{String.t() => JSV.Root.t()}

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
    index = Map.new(schemas, &{Map.fetch!(&1, "$id"), &1})
    if map_size(index) != length(schemas), do: raise(ArgumentError, "duplicate schema ID")

    Map.new(index, fn {id, schema} ->
      {id, JSV.build!(schema, resolver: {__MODULE__, index}, formats: true)}
    end)
  end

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
