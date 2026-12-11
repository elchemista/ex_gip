defmodule ExGIP.Service.Administration do
  @moduledoc """
  Authorizes changes to a runtime service. The host supplies the authenticated
  context and passes it into the registry. Return a stable actor ID that can
  be recorded in the publication audit.

  Implement this behaviour and configure the registry with
  `authorization: {MyApp.ServiceAdministration, options}`. The registry
  denies edits and publications until the host configures a policy.
  """

  alias ExGIP.Service.Definition

  @type action ::
          :open_draft
          | :read_draft
          | :add_capability
          | :include_capabilities
          | :update_capability
          | :enable_capability
          | :disable_capability
          | :retire_capability
          | :replace_definition
          | :set_interfaces
          | :publish
          | :rollback

  @doc "Checks permission on the draft or proposed publication and identifies the administrator."
  @callback authorize(context :: term(), action(), Definition.t(), options :: term()) ::
              {:ok, String.t()} | {:error, term()}
end
