defmodule ExGIP.Service.CardPlug do
  @moduledoc """
  Publishes a Service Card and its public payload schemas at their declared paths.
  Install at the Endpoint before the main router and configure the manifest URL
  to point to the deployed manifest route. Passing `publish_schemas: false`
  delegates public schema serving to the application.
  """

  @behaviour Plug
  import Plug.Conn

  alias ExGIP.Service
  alias ExGIP.Service.Card

  @impl Plug
  def init(opts) do
    service = Keyword.fetch!(opts, :service)
    card = Card.build(service, opts)
    schemas = if Keyword.get(opts, :publish_schemas, true), do: public_schemas(service), else: %{}
    Map.put(schemas, Card.path(), JSON.encode!(card))
  end

  @impl Plug
  def call(%{method: "GET", request_path: path} = conn, config) do
    case Map.fetch(config, path) do
      {:ok, body} ->
        conn
        |> put_resp_content_type("application/json")
        |> put_resp_header("cache-control", "no-cache")
        |> send_resp(200, body)
        |> halt()

      :error ->
        conn
    end
  end

  def call(conn, _config), do: conn

  defp public_schemas(service) do
    for cap <- Service.catalog(service),
        cap.visibility == :public,
        schema <- [cap.input_schema, cap.output_schema],
        is_map(schema),
        %URI{path: path} <- [URI.parse(schema["$id"])],
        is_binary(path),
        into: %{} do
      {path, JSON.encode!(schema)}
    end
  end
end
