defmodule ExGIP.HTTP.OpenAPI do
  @moduledoc "OpenAPI 3.1 description for the GIP HTTP carrier and its domain manifest."

  @typedoc "An OpenAPI document represented as a JSON-compatible map."
  @type document :: %{String.t() => term()}

  @doc """
  Describes the mounted routes, defaulting to HTTP and WebSocket exchanges.
  A configured manifest supplies the domain title and capability list.
  Use `:packet_path` for an HTTP endpoint exposed at a different public path.
  """
  @spec document(map() | nil, keyword()) :: document()
  def document(manifest \\ nil, opts \\ []) do
    title = get_in(manifest || %{}, ["identity", "name"]) || "GIP gateway"
    base_path = Keyword.get(opts, :base_path, "/")
    carriers = Keyword.get(opts, :carriers, [:http, :websocket])
    packet_path = Keyword.get(opts, :packet_path, "/gip")

    document = %{
      "openapi" => "3.1.1",
      "info" => %{
        "title" => "#{title} HTTP carrier",
        "version" => "0.1",
        "description" =>
          "The gateway authenticates detached Ed25519 signatures against registered peer identities."
      },
      "servers" => [%{"url" => base_path}],
      "paths" => %{
        "/.well-known/gip-manifest" => %{"get" => manifest_operation()},
        "/openapi.json" => %{
          "get" => %{
            "operationId" => "getOpenApi",
            "responses" => %{
              "200" => response("OpenAPI 3.1 description", %{"type" => "object"}),
              "503" => response("Gateway unavailable", ref("Error"))
            }
          }
        }
      },
      "components" => %{
        "schemas" => %{
          "SignedPacket" =>
            object(%{
              "body" => %{"type" => "string", "contentEncoding" => "base64"},
              "signature" => %{
                "type" => "string",
                "contentEncoding" => "base64",
                "minLength" => 88,
                "maxLength" => 88
              }
            }),
          "Accepted" => object(%{"accepted" => %{"const" => true}}),
          "Error" => object(%{"error" => %{"type" => "string"}})
        }
      },
      "x-gip-capabilities" => capability_refs(manifest)
    }

    Enum.reduce(carriers, document, &add_carrier(&1, &2, packet_path))
  end

  defp add_carrier(:http, document, path) do
    put_in(document, ["paths", Access.key(path, %{}), "post"], packet_operation())
  end

  defp add_carrier(:websocket, document, _packet_path) do
    Map.put(document, "x-gip-websocket", %{
      "path" => "/gip/ws",
      "encoding" => "json-text",
      "request" => ref("SignedPacket"),
      "response" => %{"oneOf" => Enum.map(~w(Accepted SignedPacket Error), &ref/1)}
    })
  end

  defp packet_operation do
    %{
      "summary" => "Exchange one signed packet",
      "operationId" => "exchangeGipPacket",
      "requestBody" => %{"required" => true, "content" => content(ref("SignedPacket"))},
      "responses" =>
        Map.new(
          [
            {200, "Signed outcome for an authenticated fetch", "SignedPacket"},
            {202, "Packet accepted by the gateway", "Accepted"},
            {400, "Invalid packet", "Error"},
            {401, "Unrecognized signer or incorrect destination", "Error"},
            {403, "Outcome disclosure refused", "Error"},
            {404, "Observation unavailable", "Error"},
            {409, "Interaction conflict", "Error"},
            {410, "Request history retired", "Error"},
            {413, "Packet exceeds the carrier limit", "Error"},
            {415, "Content-Type must be application/json", "Error"},
            {422, "Packet rejected", "Error"},
            {503, "Gateway unavailable or request journal cannot bind a new key", "Error"}
          ],
          fn {code, description, schema} ->
            {Integer.to_string(code), response(description, ref(schema))}
          end
        )
    }
  end

  defp manifest_operation do
    %{
      "operationId" => "getCapabilityManifest",
      "responses" => %{
        "200" => response("Local capability manifest", %{"type" => "object"}),
        "404" => response("This domain has no manifest", ref("Error")),
        "503" => response("Gateway unavailable", ref("Error"))
      }
    }
  end

  defp capability_refs(nil), do: []

  defp capability_refs(manifest) do
    for capability <- manifest["capabilities"] do
      %{
        "id" => capability["id"] <> "@" <> capability["version"],
        "input" => capability["input"],
        "output" => capability["output"]
      }
    end
  end

  defp ref(name), do: %{"$ref" => "#/components/schemas/" <> name}
  defp content(schema), do: %{"application/json" => %{"schema" => schema}}

  defp response(description, schema),
    do: %{"description" => description, "content" => content(schema)}

  defp object(fields) do
    %{
      "type" => "object",
      "required" => fields |> Map.keys() |> Enum.sort(),
      "properties" => fields,
      "additionalProperties" => false
    }
  end
end
