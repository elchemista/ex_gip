defmodule ExGIP.Handle do
  @moduledoc "An outbound request reference. Save the peer and ID to resume from the local journal."

  @enforce_keys [:peer, :id]
  defstruct [:peer, :id, :route]
  @type t :: %__MODULE__{peer: ExGIP.identity(), id: String.t(), route: atom() | nil}
end
