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

  @impl true
  @spec exchange(binary(), keyword()) :: ExGIP.Transport.response()
  def exchange(packet, opts) do
    send_rpc = Keyword.fetch!(opts, :send)
    id = Request.new_id()

    with {:ok, response} <- send_rpc.(A2A.request(packet, id, opts)) do
      A2A.decode_response(response, id, opts)
    end
  end
end
