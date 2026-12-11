defmodule ExGIP.Transport.A2A do
  @moduledoc """
  Uses an application's A2A JSON-RPC client to exchange signed GIP packets.

  Route options include `:send`, a function that sends a JSON-RPC request map
  and returns `{:ok, response_map}` or `{:error, reason}`. The function binds
  the endpoint, credentials and A2A request headers. Optional `:tenant` selects
  the host's configured Agent Interface.
  """

  @behaviour ExGIP.Transport

  alias ExGIP.{A2A, Request}

  @typedoc "A2A transport configuration supplied by the caller's host."
  @type options :: [
          send: (ExGIP.document() -> {:ok, ExGIP.document()} | {:error, term()}),
          tenant: String.t(),
          max_packet_bytes: pos_integer()
        ]

  @doc "Exchanges a packed request and verifies its JSON-RPC and GIP context correlation."
  @impl true
  @spec exchange(binary(), options()) :: ExGIP.Transport.response()
  def exchange(packet, opts) do
    send_rpc = Keyword.fetch!(opts, :send)
    id = Request.new_id()

    with {:ok, context_id} <- A2A.context_id(packet),
         {:ok, response} <- send_rpc.(A2A.request(packet, id, opts)) do
      response_options = Keyword.take(opts, [:max_packet_bytes]) ++ [context_id: context_id]
      A2A.decode_response(response, id, response_options)
    end
  end
end
