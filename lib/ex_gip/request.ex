defmodule ExGIP.Request do
  @moduledoc """
  Constructs a proposal using Elixir values. Encode once and reuse the exact bytes for delivery.
  The gateway checks the shape and the pinned capability contract before signing.
  """

  @enforce_keys [:from, :to, :capability, :relation, :purpose, :input, :expires_at]
  defstruct [
    :from,
    :to,
    :capability,
    :relation,
    :purpose,
    :input,
    :expires_at,
    :id,
    evidence_refs: []
  ]

  @type t :: %__MODULE__{
          from: ExGIP.identity(),
          to: ExGIP.identity(),
          capability: String.t(),
          relation: %{required(String.t()) => String.t() | pos_integer()},
          purpose: String.t(),
          input: map(),
          expires_at: DateTime.t(),
          id: String.t(),
          evidence_refs: [String.t()]
        }

  @doc "Generates a token for a new proposal."
  @spec new_id() :: String.t()
  def new_id, do: "req-" <> Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)

  @doc "Builds a request. Supply an explicit ID to associate it with durable application work."
  @spec new(keyword()) :: t()
  def new(options), do: struct!(__MODULE__, Keyword.put_new_lazy(options, :id, &new_id/0))

  @doc "Encodes a UTF-8 request with a UTC deadline at second precision."
  @spec encode(t()) :: binary()
  def encode(%__MODULE__{} = request) do
    request
    |> Map.from_struct()
    |> Map.update!(:expires_at, &format_time/1)
    |> Map.merge(%{gip: "0.1", type: "request"})
    |> JSON.encode!()
  end

  @doc false
  @spec format_time(DateTime.t()) :: String.t()
  def format_time(time) do
    time |> DateTime.to_unix() |> DateTime.from_unix!() |> DateTime.to_iso8601()
  end
end
