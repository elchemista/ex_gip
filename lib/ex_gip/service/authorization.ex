defmodule ExGIP.Service.Authorization do
  @moduledoc """
  Authenticates REST and MCP callers and maps verified identities to the
  application's local authority. This boundary serves both adapters.
  """

  @typedoc "An application-owned authenticated subject."
  @type subject :: term()

  @typedoc "Proposal fields derived by the application from its local policy."
  @type proposal :: %{
          required(:from) => ExGIP.identity(),
          required(:purpose) => String.t(),
          required(:relation) => %{required(String.t()) => String.t() | pos_integer()},
          optional(:evidence_refs) => [String.t()]
        }

  @doc "Verifies credentials or consumes a trusted identity assigned by an upstream Plug."
  @callback authenticate(Plug.Conn.t(), term()) :: {:ok, subject()} | {:error, term()}

  @doc "Resolves a stable, realm-scoped subject key used for request ownership and idempotency."
  @callback principal(subject(), term()) :: {:ok, String.t()} | {:error, term()}

  @doc "Checks capability discovery, submission, or status disclosure for this subject."
  @callback authorize(
              subject(),
              :discover | :submit | :status,
              ExGIP.Service.capability(),
              term()
            ) ::
              :ok | {:error, term()}

  @doc "Binds the authenticated subject to a GIP domain, purpose and a locally installed relation."
  @callback proposal(subject(), ExGIP.Service.capability(), term()) ::
              {:ok, proposal()} | {:error, term()}
end
