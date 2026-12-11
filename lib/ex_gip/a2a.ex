defmodule ExGIP.A2A do
  @moduledoc """
  Exchanges signed GIP packets through the A2A 1.0 JSON-RPC `SendMessage`
  extension. An A2A host handles HTTP, extension negotiation and credentials.
  The extension replies with an A2A Message containing the GIP acknowledgement
  or a signed observation. Task lifecycles are owned by the A2A host.

  See the [A2A JSON-RPC binding](https://a2a-protocol.org/v1.0.1/specification/#9-json-rpc-protocol-binding).
  """

  alias ExGIP.HTTP.Response
  alias ExGIP.{Request, Wire}

  @extension "https://github.com/elchemista/gip/tree/main/profiles/a2a"
  @media_type "application/vnd.gip.detached+json"
  @max_packet_bytes 1_048_576
  @error_info "type.googleapis.com/google.rpc.ErrorInfo"

  @type rpc_id :: String.t() | integer()
  @type options :: [
          authenticate: (term() -> {:ok, ExGIP.identity()} | {:error, term()}),
          max_packet_bytes: pos_integer()
        ]
  @type request_options :: [tenant: String.t()]
  @type response_options :: [context_id: String.t(), max_packet_bytes: pos_integer()]

  @doc "Returns the extension URI for the Agent Card and A2A-Extensions header."
  @spec extension() :: String.t()
  def extension, do: @extension

  @doc "Builds an A2A JSON-RPC request around an already packed GIP packet."
  @spec request(binary(), rpc_id(), request_options()) :: ExGIP.document()
  def request(packet, rpc_id, opts \\ []) when is_binary(packet) do
    params = %{"message" => message("ROLE_USER", encode_packet(packet))}
    params = if tenant = opts[:tenant], do: Map.put(params, "tenant", tenant), else: params
    rpc(rpc_id, %{"method" => "SendMessage", "params" => params})
  end

  @doc """
  Handles a decoded request for the negotiated extension.

  The required `:authenticate` callback resolves the host request context to a
  verified GIP sender identity. The gateway independently verifies packet
  authenticity and recipient and applies its disclosure policy.
  """
  @spec dispatch(ExGIP.gateway(), term(), term(), options()) :: ExGIP.document()
  def dispatch(gateway, request, host_context, opts)

  def dispatch(
        gateway,
        %{"jsonrpc" => "2.0", "id" => id, "method" => "SendMessage"} = request,
        host_context,
        opts
      )
      when is_binary(id) or is_integer(id) do
    authenticate = Keyword.fetch!(opts, :authenticate)
    limit = Keyword.get(opts, :max_packet_bytes, @max_packet_bytes)

    with {:ok, peer} <- authenticate_peer(authenticate, host_context),
         {:ok, data} <- incoming_data(request),
         {:ok, packet} <- decode_packet(data, limit),
         {:ok, context_id} <- bind_sender(packet, peer),
         :ok <- bind_context(request, context_id) do
      {status, payload} = Response.dispatch(gateway, packet)
      dispatch_result(id, context_id, status, payload)
    else
      {:error, :invalid_params} ->
        rpc_error(id, -32_602, "Invalid GIP message.")

      {:error, reason} when reason in [:packet_too_large, :invalid_packet] ->
        gip_error(id, reason)

      _ ->
        gip_error(id, :unauthenticated_or_misaddressed)
    end
  end

  def dispatch(_gateway, %{"jsonrpc" => "2.0", "id" => id, "method" => method}, _context, _opts)
      when is_binary(method) and (is_integer(id) or is_binary(id)),
      do: rpc_error(id, -32_601, "Method not found.")

  def dispatch(_gateway, _request, _context, _opts),
    do: rpc_error(nil, -32_600, "Invalid request.")

  @doc "Derives the A2A context ID shared by a GIP submission and its observation queries."
  @spec context_id(binary()) :: {:ok, String.t()} | {:error, :invalid_packet}
  def context_id(packet) do
    with {:ok, _peer, context} <- packet_context(packet), do: {:ok, context}
  end

  @doc "Checks the JSON-RPC ID and optional expected `:context_id` before decoding the GIP reply."
  @spec decode_response(term(), rpc_id(), response_options()) :: ExGIP.Transport.response()
  def decode_response(response, id, opts \\ []) do
    limit = Keyword.get(opts, :max_packet_bytes, @max_packet_bytes)
    expected_context = Keyword.get(opts, :context_id)

    case response do
      %{"jsonrpc" => "2.0", "id" => ^id, "result" => %{"message" => message} = result}
      when map_size(result) == 1 and map_size(response) == 3 ->
        decode_result(message, expected_context, limit)

      %{"jsonrpc" => "2.0", "id" => ^id, "error" => error} when map_size(response) == 3 ->
        decode_error(error)

      _ ->
        {:error, :invalid_response}
    end
  end

  defp incoming_data(%{"params" => %{"message" => message}}) when is_map(message) do
    case data(message, "ROLE_USER") do
      {:ok, data} -> {:ok, data}
      _ -> {:error, :invalid_params}
    end
  end

  defp incoming_data(_request), do: {:error, :invalid_params}

  defp authenticate_peer(authenticate, host_context) do
    case authenticate.(host_context) do
      {:ok, peer} when is_binary(peer) -> {:ok, peer}
      _ -> {:error, :unauthenticated_or_misaddressed}
    end
  end

  defp data(
         %{
           "role" => role,
           "messageId" => id,
           "extensions" => extensions,
           "parts" => [%{"mediaType" => @media_type, "data" => data} = part]
         },
         role
       )
       when is_binary(id) and byte_size(id) > 0 and is_list(extensions) and is_map(data) and
              not is_map_key(part, "text") and not is_map_key(part, "url") and
              not is_map_key(part, "raw") do
    if @extension in extensions, do: {:ok, data}, else: {:error, :invalid_response}
  end

  defp data(_message, _role), do: {:error, :invalid_response}

  defp decode_result(%{"contextId" => context_id} = message, expected_context, limit)
       when is_binary(context_id) and (is_nil(expected_context) or context_id == expected_context) do
    if Regex.match?(~r/\Agip-[0-9a-f]{64}\z/, context_id) and is_nil(message["taskId"]) do
      case data(message, "ROLE_AGENT") do
        {:ok, %{"accepted" => true} = data} when map_size(data) == 1 -> {:ok, :accepted}
        {:ok, data} -> decode_observation(data, limit)
        error -> error
      end
    else
      {:error, :invalid_response}
    end
  end

  defp decode_result(_message, _expected_context, _limit), do: {:error, :invalid_response}

  defp decode_observation(data, limit) do
    with {:ok, packed} <- decode_packet(data, limit),
         {:ok, _packet} <- Wire.unpack(packed) do
      {:ok, packed}
    end
  end

  defp decode_packet(%{"packet" => encoded} = data, limit)
       when is_binary(encoded) and map_size(data) == 1 do
    with true <- byte_size(encoded) <= 4 * div(limit + 2, 3),
         {:ok, raw} <- Base.decode64(encoded),
         true <- byte_size(raw) <= limit do
      {:ok, raw}
    else
      false -> {:error, :packet_too_large}
      :error -> {:error, :invalid_packet}
    end
  end

  defp decode_packet(_data, _limit), do: {:error, :invalid_packet}

  defp bind_sender(raw, peer) do
    case packet_context(raw) do
      {:ok, ^peer, context} -> {:ok, context}
      _ -> {:error, :unauthenticated_or_misaddressed}
    end
  end

  defp packet_context(raw) do
    with {:ok, packet} <- Wire.unpack(raw),
         {:ok, %{"from" => peer, "to" => destination} = doc} <- Wire.decode(packet.body),
         request_id when is_binary(request_id) <- original_id(doc),
         true <- is_binary(peer) and is_binary(destination) do
      {:ok, peer, "gip-" <> Wire.digest(JSON.encode!([peer, destination, request_id]))}
    else
      _ -> {:error, :invalid_packet}
    end
  end

  defp original_id(%{"type" => "event_request", "relates_to" => id}), do: id
  defp original_id(document), do: document["id"] || document["relates_to"]

  defp bind_context(%{"params" => %{"message" => message}}, context_id) do
    if is_nil(message["taskId"]) and message["contextId"] in [nil, context_id],
      do: :ok,
      else: {:error, :invalid_params}
  end

  defp dispatch_result(id, context_id, 202, _body),
    do: result(id, context_id, %{"accepted" => true})

  defp dispatch_result(id, context_id, 200, body),
    do: result(id, context_id, encode_packet(body))

  defp dispatch_result(id, _context_id, _status, body) do
    {:error, reason} = Response.decode(body)
    gip_error(id, reason)
  end

  defp result(id, context_id, data) do
    message = message("ROLE_AGENT", data) |> Map.put("contextId", context_id)
    rpc(id, %{"result" => %{"message" => message}})
  end

  defp message(role, data) do
    %{
      "role" => role,
      "messageId" => Request.new_id(),
      "extensions" => [@extension],
      "parts" => [%{"mediaType" => @media_type, "data" => data}]
    }
  end

  defp encode_packet(packet), do: %{"packet" => Base.encode64(packet)}

  defp gip_error(id, reason) do
    {_status, json} = Response.error(reason)
    %{"error" => code} = JSON.decode!(json)

    details = [
      %{
        "@type" => @error_info,
        "domain" => "gip",
        "reason" => String.upcase(code),
        "metadata" => %{"code" => code}
      }
    ]

    rpc(id, %{
      "error" => %{"code" => -32_000, "message" => "GIP exchange refused.", "data" => details}
    })
  end

  defp decode_error(%{
         "code" => -32_000,
         "data" => [
           %{"@type" => @error_info, "domain" => "gip", "metadata" => %{"code" => reason}}
         ]
       })
       when is_binary(reason),
       do: Response.decode(JSON.encode!(%{"error" => reason}))

  defp decode_error(%{"code" => code}) when is_integer(code), do: {:error, {:a2a_error, code}}
  defp decode_error(_error), do: {:error, :invalid_response}

  defp rpc_error(id, code, message),
    do: rpc(id, %{"error" => %{"code" => code, "message" => message}})

  defp rpc(id, body), do: Map.merge(body, %{"jsonrpc" => "2.0", "id" => id})
end
