defmodule ExGIP.Transport do
  @moduledoc """
  Behaviour for application-defined GIP carriers.

  Configure a route with `transport: {MyApp.Carrier, options}`. The options
  term can contain an endpoint, a supervised connection or any state the
  carrier needs. The same tuple works with `ExGIP.Client.new/2`.

  Implement `c:exchange/2` to send one packed binary and receive its reply.
  The carrier may wrap those bytes in its own framing or RPC message. Preserve
  the packed bytes end to end and delegate incoming packets to
  `ExGIP.dispatch/2` at the receiver. Its replies have this same shape.

  `{:ok, :accepted}` acknowledges intake only. A binary reply carries a signed
  observation. The caller verifies its signature and correlation before
  changing its projection. Map an unavailable observation to
  `{:error, :unknown_event}` so synchronization can resume at that sequence.
  Report connection failures and disclosure rejections as errors.
  """

  @typedoc "An application carrier and its options."
  @type t :: {module(), term()}
  @typedoc "Intake acknowledgement, packed signed observation or carrier error."
  @type response :: {:ok, :accepted | binary()} | {:error, term()}

  @doc "Transfers one packed packet using the carrier's configured connection."
  @callback exchange(binary(), term()) :: response()

  @doc false
  @spec exchange(t(), binary()) :: response()
  def exchange({module, options}, packet) do
    case module.exchange(packet, options) do
      {:ok, :accepted} = response -> response
      {:ok, reply} = response when is_binary(reply) -> response
      {:error, _reason} = error -> error
      _ -> {:error, :unexpected_transport_response}
    end
  catch
    :exit, reason -> {:error, {:transport_exit, reason}}
  end
end
