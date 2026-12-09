defmodule ExGIP.Schema do
  @moduledoc """
  Provides a reusable JSON Schema for an input or output in `ExGIP.Service`.
  The schema is read when the service compiles. The service supplies its
  versioned schema identifier.
  """

  @doc "Returns a Draft 2020-12 JSON Schema as a map."
  @callback json_schema() :: map()
end
