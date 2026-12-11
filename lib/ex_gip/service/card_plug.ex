defmodule ExGIP.Service.CardPlug do
  @moduledoc """
  Publishes a Service Card and its public payload schemas at their declared paths.
  Install at the Endpoint before the main router and configure the manifest URL
  to point to the deployed manifest route. Passing `publish_schemas: false`
  delegates public schema serving to the application.

  Use `:registry` in place of `:service` when publishing revisions at runtime.
  The card and public schemas are read from the active revision. Pass the
  same ServicePlug options in `:service_options` to describe the actual
  mounted protocols and any configured Kinetic adapter.
  """

  @behaviour Plug
  import Plug.Conn

  alias ExGIP.{Service, ServicePlug}
  alias ExGIP.Service.{Card, Registry}

  @typedoc "Card options plus the service source and optional schema publication flag."
  @type option ::
          Card.option()
          | {:service, module()}
          | {:registry, GenServer.server()}
          | {:publish_schemas, boolean()}

  @typedoc "Pre-encoded public documents or the dynamic registry to read."
  @opaque config :: %{String.t() => binary()} | {:registry, GenServer.server(), [option()]}

  @doc "Indexes the static documents or configures the runtime registry to resolve each GET."
  @impl Plug
  @spec init([option()]) :: config()
  def init(opts) do
    case Keyword.fetch(opts, :registry) do
      {:ok, registry} -> {:registry, registry, opts}
      :error -> static_documents(opts)
    end
  end

  defp static_documents(opts) do
    service = Keyword.fetch!(opts, :service)
    card = Card.build(service, opts)
    schemas = if publish_schemas?(opts), do: public_schemas(Service.catalog(service)), else: %{}
    Map.put(schemas, Card.path(), JSON.encode!(card))
  end

  @doc "Serves a matching public GET request, or passes the connection to the next Plug."
  @impl Plug
  @spec call(Plug.Conn.t(), config()) :: Plug.Conn.t()
  def call(%{method: "GET", request_path: path} = conn, {:registry, registry, opts}) do
    if path == Card.path() or (publish_schemas?(opts) and String.starts_with?(path, "/schemas/")) do
      case active_revision(registry) do
        {:ok, revision} -> serve_revision(conn, revision, path, opts)
        :error -> unavailable(conn, path)
      end
    else
      conn
    end
  end

  def call(%{method: "GET", request_path: path} = conn, config) do
    case Map.fetch(config, path) do
      {:ok, body} -> send_document(conn, body)
      :error -> conn
    end
  end

  def call(conn, _config), do: conn

  defp active_revision(registry) do
    {:ok, Registry.snapshot(registry)}
  catch
    :exit, _ -> :error
  end

  defp serve_revision(conn, revision, path, opts) do
    case revision_document(revision, path, opts) do
      nil -> conn
      body -> conn |> ExGIP.Plug.put_revision_header(revision.number) |> send_document(body)
    end
  end

  defp revision_document(revision, path, opts) do
    if path == Card.path(),
      do: revision_card(revision, opts),
      else: revision_schema(revision, path)
  end

  defp revision_card(revision, opts) do
    interfaces =
      ServicePlug.revision_interfaces(
        revision,
        Keyword.get(opts, :service_options, []),
        Keyword.get(opts, :mount, "/")
      )

    if interfaces != [] do
      revision
      |> Card.build(Keyword.put(opts, :interfaces, interfaces))
      |> JSON.encode!()
    end
  end

  defp revision_schema(revision, path) do
    Enum.find_value(schema_documents(revision.bundle.catalog), fn
      {^path, schema} -> JSON.encode!(schema)
      _ -> nil
    end)
  end

  defp unavailable(conn, path) do
    if path == Card.path() do
      conn
      |> put_resp_content_type("application/json")
      |> put_resp_header("cache-control", "no-store")
      |> send_resp(503, ~s({"error":"unavailable"}))
      |> halt()
    else
      conn
    end
  end

  defp send_document(conn, body) do
    conn
    |> put_resp_content_type("application/json")
    |> put_resp_header("cache-control", "no-cache")
    |> send_resp(200, body)
    |> halt()
  end

  defp publish_schemas?(opts), do: Keyword.get(opts, :publish_schemas, true)

  defp public_schemas(catalog) do
    Map.new(schema_documents(catalog), fn {path, schema} -> {path, JSON.encode!(schema)} end)
  end

  defp schema_documents(catalog) do
    for cap <- catalog,
        cap.visibility == :public,
        schema <- [cap.input_schema, cap.output_schema],
        is_map(schema),
        %URI{path: path} <- [URI.parse(schema["$id"])],
        is_binary(path) do
      {path, schema}
    end
  end
end
