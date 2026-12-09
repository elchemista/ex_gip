defmodule ExGIP.Transport.Local do
  @moduledoc "Transfers packed packets to another gateway in the same BEAM."
  @behaviour ExGIP.Transport

  @doc "Dispatches packed bytes to the receiving gateway."
  @impl true
  @spec exchange(binary(), GenServer.server()) :: ExGIP.Transport.response()
  def exchange(packet, gateway) do
    ExGIP.dispatch(gateway, packet)
  catch
    :exit, reason -> {:error, {:gateway_unavailable, reason}}
  end
end
