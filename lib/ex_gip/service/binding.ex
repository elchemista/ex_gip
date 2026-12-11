defmodule ExGIP.Service.Binding do
  @moduledoc """
  Connects a published capability to a host-registered implementation.

  A definition supplies JSON configuration and a registered binding type. The
  deploying application selects the adapter module. Treat the configuration as
  untrusted data and validate every destination and operation against host policy.

  Execution stages JSON resources inside the gateway transaction. For a remote
  GIP, HTTP or agent operation, stage an instruction in the local resources and
  let an application worker handle delivery and reconciliation after commit.
  """

  @doc "Validates the configuration of a capability before publication."
  @callback validate(config :: ExGIP.document()) :: :ok | {:error, term()}

  @doc "Stages the output and resources for one admitted request without external I/O."
  @callback execute(
              config :: ExGIP.document(),
              request :: ExGIP.document(),
              resources :: ExGIP.document(),
              context :: term()
            ) :: {:ok, ExGIP.document(), ExGIP.document()} | {:error, term()}
end
