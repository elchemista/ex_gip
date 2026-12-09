defmodule ExGIP.Transport.HTTP do
  @moduledoc """
  Req transport for a GIP HTTP endpoint. Configure the full POST URL, including
  its mount path. TLS verifies the server according to Req's trust configuration.
  The client bounds response bytes and leaves retry decisions to the caller.
  """

  @behaviour ExGIP.Transport

  alias ExGIP.HTTP.Response

  @typedoc "HTTP exchange options. Timeouts use milliseconds."
  @type option ::
          {:url, String.t()}
          | {:timeout, pos_integer()}
          | {:max_response_bytes, pos_integer()}
          | {:transport_opts, keyword()}

  @doc "POST one serialized packet and return transport acceptance or signed outcome bytes."
  @impl ExGIP.Transport
  @spec exchange(binary(), [option()]) ::
          {:ok, :accepted | binary()}
          | {:error, atom() | {:http_status, integer()} | {:connection, term()}}
  def exchange(packet, opts) do
    timeout = Keyword.get(opts, :timeout, 5_000)
    max_bytes = Keyword.get(opts, :max_response_bytes, 1_048_576)

    tls_options =
      opts |> Keyword.get(:transport_opts, []) |> Keyword.put_new(:timeout, timeout)

    with url when is_binary(url) <- Keyword.get(opts, :url),
         {:ok, %URI{scheme: scheme, host: host, userinfo: nil, fragment: nil}}
         when scheme in ["http", "https"] and is_binary(host) and host != "" <- URI.new(url) do
      Req.post(
        url: url,
        headers: [{"content-type", "application/json"}, {"accept", "application/json"}],
        body: packet,
        retry: false,
        redirect: false,
        raw: true,
        finch: [
          pool_timeout: timeout,
          receive_timeout: timeout,
          request_timeout: timeout,
          conn_opts: [transport_opts: tls_options]
        ],
        into: fn chunk, state -> append_chunk(chunk, state, max_bytes) end
      )
      |> decode_response()
    else
      _other -> {:error, :invalid_endpoint}
    end
  end

  defp append_chunk({:data, chunk}, {request, response}, limit) do
    if byte_size(response.body) + byte_size(chunk) > limit do
      {:halt, {request, Req.Response.put_private(response, :gip_too_large, true)}}
    else
      {:cont, {request, %{response | body: response.body <> chunk}}}
    end
  end

  defp decode_response({:ok, response}) do
    case Req.Response.get_private(response, :gip_too_large) do
      true -> {:error, :response_too_large}
      _ -> decode_status(response.status, Response.decode(response.body))
    end
  end

  defp decode_response({:error, %Req.TransportError{reason: :timeout}}), do: {:error, :timeout}
  defp decode_response({:error, reason}), do: {:error, {:connection, reason}}

  defp decode_status(202, {:ok, :accepted} = response), do: response
  defp decode_status(200, {:ok, packet} = response) when is_binary(packet), do: response
  defp decode_status(status, _response) when status in 200..299, do: {:error, :invalid_response}

  defp decode_status(status, {:error, reason}) do
    if Response.status_matches?(status, reason),
      do: {:error, reason},
      else: {:error, {:http_status, status}}
  end

  defp decode_status(status, _response), do: {:error, {:http_status, status}}
end
