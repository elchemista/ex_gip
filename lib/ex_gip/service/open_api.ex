defmodule ExGIP.Service.OpenAPI do
  @moduledoc "Generates OpenAPI 3.1 for a caller's discoverable REST capabilities."

  @request_id %{
    "type" => "string",
    "minLength" => 1,
    "maxLength" => 128,
    "pattern" => "^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}(?![\\s\\S])"
  }
  @statuses ~w(received needs_information awaiting_approval alternative declined expired admitted completed failed uncertain)

  @doc "Builds an OpenAPI document for the visible capability versions under the REST mount."
  @spec document(String.t(), [ExGIP.Service.capability()], String.t()) :: ExGIP.document()
  def document(title, capabilities, mount) do
    base = %{
      "/capabilities" => %{
        "get" => %{
          "operationId" => "listCapabilities",
          "responses" =>
            responses([
              {200, "Discoverable capabilities", %{"type" => "object"}},
              {401, "Authentication required"}
            ])
        }
      },
      "/requests/{request_id}" => %{
        "get" => %{
          "operationId" => "getRequestStatus",
          "parameters" => [
            %{
              "in" => "path",
              "name" => "request_id",
              "required" => true,
              "schema" => @request_id
            }
          ],
          "responses" =>
            responses([
              {200, "Latest outcome", outcome_schema()},
              {400, "Invalid request ID"},
              {401, "Authentication required"},
              {403, "Outcome disclosure refused"},
              {404, "Request unavailable"},
              {410, "Request history retired"},
              {503, "Gateway unavailable"}
            ])
        }
      }
    }

    paths =
      Map.new(capabilities, fn capability ->
        id = URI.encode(capability.id, &URI.char_unreserved?/1)
        version = URI.encode(capability.version, &URI.char_unreserved?/1)
        {"/capabilities/#{id}/#{version}", %{"post" => operation(capability)}}
      end)

    %{
      "openapi" => "3.1.1",
      "info" => %{"title" => "#{title} capabilities", "version" => "0.1"},
      "servers" => [%{"url" => mount}],
      "paths" => Map.merge(base, paths)
    }
  end

  @doc "Returns the request envelope schema for a capability."
  @spec request_schema(ExGIP.document()) :: ExGIP.document()
  def request_schema(input_schema) do
    object(%{"request_id" => @request_id, "input" => input_schema}, ~w(input request_id))
  end

  @doc "Returns the status-request envelope schema."
  @spec status_schema() :: ExGIP.document()
  def status_schema, do: object(%{"request_id" => @request_id}, ~w(request_id))

  @doc "Returns the outcome envelope schema, with output required for a completed request."
  @spec outcome_schema(ExGIP.document()) :: ExGIP.document()
  def outcome_schema(output_schema \\ %{"type" => "object"}) do
    object(
      %{
        "request_id" => @request_id,
        "status" => %{"type" => "string", "enum" => @statuses},
        "sequence" => %{"type" => "integer", "minimum" => 1},
        "reason" => %{"type" => "string"},
        "output" => output_schema
      },
      ~w(request_id status sequence)
    )
    |> Map.merge(%{
      "if" => %{"properties" => %{"status" => %{"const" => "completed"}}},
      "then" => %{"required" => ["output"]},
      "else" => %{"not" => %{"required" => ["output"]}}
    })
  end

  defp operation(capability) do
    outcome = outcome_schema(capability.output_schema)

    %{
      "operationId" => capability.id <> "@" <> capability.version,
      "description" => capability.description || capability.id,
      "requestBody" => %{
        "required" => true,
        "content" => content(request_schema(capability.input_schema))
      },
      "responses" =>
        responses([
          {200, "Current outcome", outcome},
          {202, "Request pending", outcome},
          {400, "Invalid request envelope"},
          {401, "Authentication required"},
          {403, "Submission refused"},
          {404, "Capability unavailable"},
          {409, "Request ID already bound to different content"},
          {410, "Request history retired"},
          {413, "Request exceeds the configured limit"},
          {415, "Content-Type must be application/json"},
          {422, "Input does not match the capability contract"},
          {503, "Gateway unavailable"}
        ])
    }
  end

  defp responses(entries) do
    Map.new(entries, fn
      {status, description, schema} -> {Integer.to_string(status), response(description, schema)}
      {status, description} -> {Integer.to_string(status), response(description, error_schema())}
    end)
  end

  defp response(description, schema),
    do: %{"description" => description, "content" => content(schema)}

  defp content(schema), do: %{"application/json" => %{"schema" => schema}}

  defp error_schema, do: object(%{"error" => %{"type" => "string"}}, ["error"])

  defp object(properties, required) do
    %{
      "type" => "object",
      "properties" => properties,
      "required" => required,
      "additionalProperties" => false
    }
  end
end
