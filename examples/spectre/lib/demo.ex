defmodule ExGIP.Spectre.Demo.Stack do
  @moduledoc "Pins the sample capability and narrows the observer's tool scope."
  use Spectre.Stack

  install(ExGIP.Spectre.Package,
    from: "https://alpha.example",
    to: "https://beta.example",
    capability: "allocation.request@1.0",
    purpose: "capacity_planning",
    relation: %{"id" => "alpha-beta-partners", "generation" => 3},
    evidence_refs: ["attestation-482"]
  )

  activity(:gip_observer, ExGIP.Spectre.Observer,
    tools: [{:gip, :observe}],
    requires: [{:gip, :observe}]
  )
end

defmodule ExGIP.Spectre.Demo.Server do
  @moduledoc "Routes deterministic sample commands through the installed tools."
  use Spectre.Server

  alias Spectre.Server.Context

  @doc "Parses a sample command and queues a proposal or a supervised observation."
  @impl Spectre.Server
  @spec handle_flow(term(), map(), Context.t()) :: Context.t()
  def handle_flow({:capacity, :submit}, %{text: "submit " <> rest}, ctx) do
    [ref, unit] = String.split(rest, " ")

    call_tool(
      ctx,
      {:gip, :submit},
      %{request_ref: ref, input: %{"unit_ref" => unit}, expires_at: "2030-06-01T12:00:00Z"},
      on_result: :submitted
    )
  end

  def handle_flow({:capacity, :observe}, %{text: "observe " <> ref}, ctx),
    do: call_tool(ctx, {:gip, :observe}, %{request_ref: ref}, on_result: :observed)

  def handle_flow({:capacity, :activity}, %{text: "activity " <> ref}, ctx),
    do: start_activity(ctx, :gip_observer, %{request_ref: ref})

  def handle_flow(key, input, ctx), do: super(key, input, ctx)

  @doc "Reports consent and transport milestones separately from verified remote outcomes."
  @impl Spectre.Server
  @spec handle_result(term(), term(), Context.t()) :: Context.t()
  def handle_result(:submitted, {:governed, %{outcome: %{status: :succeeded}}}, ctx),
    do: respond(ctx, "Submitted")

  def handle_result(:submitted, {:consent, :rejected}, ctx), do: respond(ctx, "Consent refused")

  def handle_result(:submitted, {:governed, %{outcome: %{status: :ambiguous}}}, ctx),
    do: respond(ctx, "Check delivery")

  def handle_result(:submitted, {:governed_unknown, _}, ctx), do: respond(ctx, "Check delivery")
  def handle_result(:submitted, _, ctx), do: respond(ctx, "Submission refused")

  def handle_result(:observed, {:ok, observation}, ctx),
    do: respond(ctx, JSON.encode!(observation))

  def handle_result(:observed, {:error, _}, ctx), do: respond(ctx, "Observation unavailable")
  def handle_result(tag, result, ctx), do: super(tag, result, ctx)
end

defmodule ExGIP.Spectre.Demo.Agent do
  @moduledoc "A provider-free Spectre Agent for the runnable example."
  use Spectre.Agent,
    server: ExGIP.Spectre.Demo.Server,
    stack: ExGIP.Spectre.Demo.Stack

  router(strategies: [:regex])

  flow :capacity do
    on(:submit, regex: ~r/\Asubmit [a-zA-Z0-9._-]+ [a-zA-Z0-9._-]+\z/)
    on(:observe, regex: ~r/\Aobserve [a-zA-Z0-9._-]+\z/)
    on(:activity, regex: ~r/\Aactivity [a-zA-Z0-9._-]+\z/)
  end
end
