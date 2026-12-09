defmodule ExGIP.Spectre.Demo.Session do
  @moduledoc "Starts the sample Stack and drives its application-owned approval UI."
  alias ExGIP.Spectre.Demo
  alias Spectre.Server
  alias Spectre.Stack.Runtime

  @doc "Returns the Stack configuration for the installed tools."
  @spec config() :: map() | keyword()
  def config do
    {:ok, install} = Spectre.Stack.installation(Demo.Agent, :gip)
    install.config
  end

  @doc "Returns startup options for one authenticated subject."
  @spec options(pid(), String.t(), pid()) :: keyword()
  def options(runtime, subject, consumer \\ self()) do
    [
      agent: Demo.Agent,
      consumer: consumer,
      identity: %{subject: subject},
      stack_runtime: runtime,
      gam: [
        operations: %{
          gip_submit: [
            confirm: true,
            message: "Submit this proposal to the configured recipient?"
          ]
        }
      ]
    ]
  end

  @doc "Starts a Stack runtime with clients provisioned for specific subjects."
  @spec start_runtime(%{required(String.t()) => ExGIP.Client.t()}) :: Supervisor.on_start()
  def start_runtime(clients) do
    Runtime.start_link(Demo.Stack, packages: [gip: [clients: clients]])
  end

  @doc "Receives a presentation, acknowledges rendering and submits the user's chosen decision."
  @spec decide(pid(), String.t(), :confirm | :reject, (map() -> any())) :: :ok
  def decide(server, interaction, decision, display \\ fn _ -> :ok end) do
    receive do
      {Server.GAM.Managed, _owner, {:presentation, material}} ->
        display.(material)
        ref = material["presentation_ref"]
        :ok = Server.presented(server, ref)

        receive do
          {Server, ^server, {:pending, ^interaction, _pending}} ->
            {:ok, _} = Server.decide(server, nil, ref, decision)
            :ok
        after
          5_000 -> raise "Spectre did not enter its consent wait"
        end
    after
      5_000 -> raise "Spectre did not render a presentation"
    end
  end

  @doc "Returns the text for the next observed reply from this Server."
  @spec reply(pid()) :: String.t()
  def reply(server) do
    receive do
      {Server, ^server, {:response, _interaction, text, _metadata}} -> text
    after
      5_000 -> raise "Spectre did not publish a reply"
    end
  end
end
