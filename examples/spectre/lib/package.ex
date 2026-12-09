defmodule ExGIP.Spectre.Package do
  @moduledoc """
  Installs scoped GIP tools in a Spectre Stack.

  The Stack pins the destination, capability, relationship and purpose. A supervised
  resource resolves clients by authenticated subject. The `:submit` tool uses a
  managed GAM effect, while `:observe` retrieves verified GIP observations.
  """

  use Spectre.Stack.Installable,
    id: :gip,
    version: "0.1.0",
    spectre: "~> 0.5.0",
    resources: [:gip_clients]

  alias ExGIP.Spectre.Tool

  @doc "Declares the governed submission and read-only observation tools."
  @impl Spectre.Stack.Installable
  @spec integration(map() | keyword()) :: Spectre.Integration.t()
  def integration(_config) do
    Spectre.Integration.new()
    |> Spectre.Integration.tool(:submit, Tool,
      args: [request_ref: :string, input: :object, expires_at: :string],
      description: "Submit a proposal to the configured remote capability",
      governed: :gip_submit,
      max_bytes: 8192
    )
    |> Spectre.Integration.tool(:observe, Tool,
      args: [request_ref: :string],
      description: "Read the last verified observation for your request",
      access: :subject_scoped,
      retry: :safe,
      max_bytes: 8192
    )
  end

  @doc "Registers the scoped operation for the Spectre managed effect executor."
  @impl Spectre.Stack.Installable
  @spec effects(map() | keyword()) :: map()
  def effects(config) do
    %{
      gip_submit: %{
        contract: 1,
        adapter: Tool,
        operation: :submit,
        side_effect: :idempotent,
        material: :arguments,
        partition: [:subject],
        schema_hash: nil,
        config: Map.new(config)
      }
    }
  end

  @doc "Keeps runtime clients outside compiled Stack definitions and agent checkpoints."
  @impl Spectre.Stack.Installable
  @spec child_specs(Spectre.Stack.Installation.t(), keyword()) ::
          [{atom(), Supervisor.child_spec()}]
  def child_specs(_installation, opts) do
    clients = Keyword.fetch!(opts, :clients)
    [{:gip_clients, %{id: Agent, start: {Agent, :start_link, [fn -> clients end]}}}]
  end
end
