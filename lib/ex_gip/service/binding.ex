defmodule ExGIP.Service.Binding do
  @moduledoc """
  Connects a published capability to a host-registered implementation.

  A definition supplies JSON configuration and a registered binding type. The
  deploying application selects the adapter module. Treat the configuration as
  untrusted data and validate every destination and operation against host policy.

  Execution stages JSON resources inside the gateway transaction. A remote
  GIP request with declared effects can return `:external` so the configured
  application worker can call `ExGIP.release_external/3` after admission.
  Local service requests must stage their work in the local resources.
  """

  @doc "Validates the configuration of a capability before publication."
  @callback validate(config :: ExGIP.document()) :: :ok | {:error, term()}

  @doc "Stages the output and resources for one admitted request without external I/O."
  @callback execute(
              config :: ExGIP.document(),
              request :: ExGIP.document(),
              resources :: ExGIP.document(),
              context :: term()
            ) :: {:ok, ExGIP.document(), ExGIP.document()} | {:error, term()} | :external
end
