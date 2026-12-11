defmodule ExGIP.Bundle do
  @moduledoc """
  Reads and writes a directory of public contracts. A bundle contains the
  manifest and its declared payload schemas. The default HTTP-compatible
  binding also produces an OpenAPI description.
  Runtime configuration, keys and governance decisions remain with the gateway.
  """

  alias ExGIP.{Contract, Service, Wire}
  alias ExGIP.HTTP.OpenAPI

  @type t :: %{manifest: ExGIP.document(), schemas: [ExGIP.document()]}
  @type error ::
          :invalid_service
          | :no_manifest
          | {:file, Path.t(), term()}
          | {:schema_id, Path.t(), String.t()}
          | {:contract, String.t()}
          | {:drift, [Path.t()]}

  @doc "Reads a manifest and its pinned payload schemas from disk and validates them offline."
  @spec load(Path.t()) :: {:ok, t()} | {:error, error()}
  def load(directory) do
    with {:ok, manifest} <- read_json(directory, "manifest.json"),
         :ok <- validate_manifest(manifest),
         {:ok, schemas} <- read_schemas(directory, references(manifest)),
         schemas = Enum.uniq(schemas),
         :ok <- validate_contract(manifest, schemas) do
      {:ok, %{manifest: manifest, schemas: schemas}}
    end
  end

  @doc "Writes deterministic JSON for the service and returns the generated paths."
  @spec export(module(), Path.t()) :: {:ok, [Path.t()]} | {:error, error()}
  def export(service, directory) do
    with {:ok, artifacts} <- artifacts(service),
         :ok <- describe(File.mkdir_p(directory), directory) do
      write_files(artifacts, directory)
    end
  end

  @doc "Checks that the generated files match the current declaration without writing to disk."
  @spec check(module(), Path.t()) :: :ok | {:error, error()}
  def check(service, directory) do
    with {:ok, artifacts} <- artifacts(service) do
      changed =
        for {relative, expected} <- artifacts,
            read_file(directory, relative) != {:ok, expected},
            do: relative

      case changed do
        [] -> :ok
        paths -> {:error, {:drift, paths}}
      end
    end
  end

  defp artifacts(service) do
    with {:ok, %{manifest: manifest, schemas: schemas}} <- declaration(service),
         :ok <- validate_contract(manifest, schemas) do
      indexed = Map.new(schemas, &{&1["$id"], &1})

      artifacts =
        for {path, id} <- references(manifest), do: {path, encode(Map.fetch!(indexed, id))}

      # Publish the manifest after the files it names.
      {:ok, artifacts ++ openapi_artifacts(manifest) ++ [{"manifest.json", encode(manifest)}]}
    end
  end

  defp openapi_artifacts(%{"endpoint" => %{"binding" => "gip.detached.v1"}} = manifest) do
    openapi = OpenAPI.document(manifest, openapi_options(manifest))
    [{"openapi.json", encode(openapi)}]
  end

  defp openapi_artifacts(_manifest), do: []

  defp declaration(service) do
    if Code.ensure_loaded?(service) and function_exported?(service, :manifest, 0) and
         function_exported?(service, :schemas, 0) do
      case Service.public_manifest(service) do
        nil -> {:error, :no_manifest}
        manifest -> {:ok, %{manifest: manifest, schemas: service.schemas()}}
      end
    else
      {:error, :invalid_service}
    end
  end

  defp validate_manifest(manifest) do
    case Contract.validate(Contract.new([]), Contract.core("manifest"), manifest) do
      :ok -> :ok
      {:error, _} -> {:error, {:contract, "invalid manifest"}}
    end
  end

  defp validate_contract(manifest, schemas) do
    Contract.capabilities!(Contract.new(schemas), manifest)
    :ok
  rescue
    error in [ArgumentError, KeyError, MatchError, JSV.BuildError] ->
      {:error, {:contract, Exception.message(error)}}
  end

  defp references(manifest) do
    for capability <- manifest["capabilities"], direction <- [:input, :output] do
      {Service.schema_path(capability["id"], capability["version"], direction),
       capability[Atom.to_string(direction)]}
    end
  end

  defp read_schemas(directory, references) do
    references
    |> Enum.reduce_while({:ok, []}, fn {relative, id}, {:ok, schemas} ->
      case read_schema(directory, relative, id) do
        {:ok, schema} -> {:cont, {:ok, [schema | schemas]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, schemas} -> {:ok, Enum.reverse(schemas)}
      error -> error
    end
  end

  defp read_schema(directory, relative, id) do
    case read_json(directory, relative) do
      {:ok, %{"$id" => ^id} = schema} -> {:ok, schema}
      {:ok, _} -> {:error, {:schema_id, Path.join(directory, relative), id}}
      error -> error
    end
  end

  defp read_json(directory, relative) do
    with {:ok, bytes} <- read_file(directory, relative) do
      describe(Wire.decode(bytes), Path.join(directory, relative))
    end
  end

  defp read_file(directory, relative) do
    with {:ok, path} <- safe_path(directory, relative, :read), do: describe(File.read(path), path)
  end

  defp write_files(artifacts, directory) do
    Enum.reduce_while(artifacts, {:ok, []}, fn {relative, body}, {:ok, written} ->
      case write_file(directory, relative, body) do
        :ok -> {:cont, {:ok, [relative | written]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, written} -> {:ok, Enum.reverse(written)}
      error -> error
    end
  end

  defp write_file(directory, relative, body) do
    with {:ok, path} <- safe_path(directory, relative, :write),
         do: describe(replace_file(path, body), path)
  end

  defp replace_file(path, body) do
    temporary = path <> "." <> Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)

    with :ok <- File.write(temporary, body, [:binary, :exclusive]) do
      try do
        File.rename(temporary, path)
      after
        File.rm(temporary)
      end
    end
  end

  defp safe_path(directory, relative, mode) do
    [file | parents] = relative |> Path.split() |> Enum.reverse()

    with {:ok, parent} <- ensure_directories(directory, Enum.reverse(parents), mode),
         path = Path.join(parent, file),
         :ok <- describe(ordinary_file(path), path) do
      {:ok, path}
    end
  end

  defp ensure_directories(directory, [segment | rest], mode) do
    path = Path.join(directory, segment)

    with :ok <- describe(ordinary_directory(path, mode), path) do
      ensure_directories(path, rest, mode)
    end
  end

  defp ensure_directories(directory, [], _mode), do: {:ok, directory}

  defp ordinary_directory(path, mode) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :directory}} -> :ok
      {:ok, _} -> {:error, :unsafe_path}
      {:error, :enoent} when mode == :write -> create_directory(path)
      error -> error
    end
  end

  defp create_directory(path) do
    case File.mkdir(path) do
      {:error, :eexist} -> ordinary_directory(path, :read)
      result -> result
    end
  end

  defp ordinary_file(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular}} -> :ok
      {:error, :enoent} -> :ok
      {:ok, _} -> {:error, :unsafe_path}
      error -> error
    end
  end

  defp describe({:error, reason}, path), do: {:error, {:file, path, reason}}
  defp describe(result, _path), do: result

  defp openapi_options(manifest) do
    endpoint = URI.parse(get_in(manifest, ["endpoint", "url"]))
    path = endpoint.path || "/"
    base = %{endpoint | query: nil, fragment: nil}

    if String.ends_with?(path, "/gip") do
      base_path = URI.to_string(%{base | path: String.replace_suffix(path, "/gip", "")})
      [base_path: base_path]
    else
      [base_path: URI.to_string(%{base | path: nil}), packet_path: path, carriers: [:http]]
    end
  end

  defp encode(value), do: IO.iodata_to_binary([encode(value, 0), "\n"])

  defp encode(value, depth) when is_map(value) do
    entries =
      for {key, item} <- Enum.sort(value) do
        [JSON.encode!(key), ": ", encode(item, depth + 1)]
      end

    join("{", "}", entries, depth)
  end

  defp encode(value, depth) when is_list(value) do
    join("[", "]", Enum.map(value, &encode(&1, depth + 1)), depth)
  end

  defp encode(value, _depth), do: JSON.encode!(value)

  defp join(opening, closing, [], _depth), do: [opening, closing]

  defp join(opening, closing, entries, depth) do
    indent = String.duplicate("  ", depth)
    next_line = ["\n", indent, "  "]
    [opening, next_line, Enum.intersperse(entries, [",", next_line]), "\n", indent, closing]
  end
end
