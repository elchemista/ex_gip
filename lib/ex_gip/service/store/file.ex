defmodule ExGIP.Service.Store.File do
  @moduledoc """
  A JSON service store for a single BEAM node.

  Configure `store: {ExGIP.Service.Store.File, directory: "/var/lib/my_app/services"}`.
  Each service has one file containing its full publication history. The
  store serializes commits to a file within the node. It syncs the complete
  replacement to a temporary file before renaming it over the old file.

  Place the directory on a local filesystem. For concurrent writers on
  different nodes, implement `ExGIP.Service.Store` using a shared database
  transaction.
  """

  @behaviour ExGIP.Service.Store

  alias ExGIP.Wire

  @impl true
  @spec load(String.t(), keyword()) :: {:ok, [ExGIP.document()]} | {:error, term()}
  def load(service_id, options) do
    with {:ok, path} <- path(service_id, options), do: read(path)
  end

  @impl true
  @spec commit(String.t(), non_neg_integer(), ExGIP.document(), keyword()) ::
          :ok | {:error, term()}
  def commit(service_id, expected, %{"number" => next} = document, options)
      when is_integer(expected) and expected >= 0 and next === expected + 1 do
    with {:ok, path} <- path(service_id, options) do
      locked_append(path, expected, document)
    end
  end

  def commit(_service_id, _expected, _document, _options), do: {:error, :invalid_revision}

  defp locked_append(path, expected, document) do
    lock = {{__MODULE__, path}, self()}

    case :global.trans(lock, fn -> append(path, expected, document) end, [node()]) do
      :aborted -> {:error, :store_lock_failed}
      result -> result
    end
  end

  defp path(service_id, options) do
    case Keyword.get(options, :directory) do
      directory when is_binary(directory) and byte_size(directory) > 0 ->
        {:ok, Path.join(Path.expand(directory), Wire.digest(service_id) <> ".json")}

      _ ->
        {:error, :invalid_store_directory}
    end
  end

  defp read(path) do
    case File.read(path) do
      {:ok, bytes} -> decode(bytes)
      {:error, :enoent} -> {:ok, []}
      {:error, _} = error -> error
    end
  end

  defp decode(bytes) do
    with {:ok, %{"revisions" => revisions}} when is_list(revisions) <- Wire.decode(bytes),
         true <- Enum.all?(revisions, &is_map/1) do
      {:ok, revisions}
    else
      _ -> {:error, :invalid_store_document}
    end
  end

  defp append(path, expected, document) do
    with {:ok, revisions} <- read(path),
         :ok <- check_expected(List.last(revisions), expected),
         {:ok, bytes, _} <- Wire.encode_object(%{"revisions" => revisions ++ [document]}),
         :ok <- File.mkdir_p(Path.dirname(path)) do
      replace(path, bytes)
    end
  end

  defp check_expected(nil, expected), do: check_expected(%{"number" => 0}, expected)
  defp check_expected(%{"number" => expected}, expected), do: :ok

  defp check_expected(%{"number" => actual}, _expected) when is_integer(actual),
    do: {:error, {:revision_conflict, actual}}

  defp check_expected(_, _expected), do: {:error, :invalid_store_document}

  defp replace(path, bytes) do
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    temp = path <> "." <> suffix <> ".tmp"

    case File.open(temp, [:write, :binary, :exclusive]) do
      {:ok, file} ->
        try do
          with :ok <- write(file, bytes), do: File.rename(temp, path)
        after
          File.rm(temp)
        end

      {:error, _} = error ->
        error
    end
  end

  defp write(file, bytes) do
    with :ok <- IO.binwrite(file, bytes), do: :file.sync(file)
  after
    File.close(file)
  end
end
