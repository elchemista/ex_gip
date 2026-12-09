defmodule ExGIP.Transport do
  @moduledoc """
  Exchanges exact packed bytes with one gateway.

  A carrier acknowledgement indicates intake only. Outcome packets still require
  cryptographic and causal verification by the caller gateway.
  """

  @type t :: {module(), term()}
  @type response :: {:ok, :accepted | binary()} | {:error, term()}
  @callback exchange(binary(), term()) :: response()
end
