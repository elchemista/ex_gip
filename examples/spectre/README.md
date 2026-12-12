# Spectre and GIP

This optional Mix project integrates ExGIP with a Spectre 0.5.1 AgentServer, Stack and managed GAM using ExGAM 0.1.2. The agent proposes an allocation through a scoped GIP tool. Spectre requests consent before handing the approved submission to ExGIP. The Alpha gateway checks its own disclosure policy. Beta journals the authenticated proposal and reaches its own execution decision.

```sh
cd examples/spectre
mix deps.get
mix test --warnings-as-errors
mix run demo.exs
```

The example requires Elixir 1.19 or later. It loads the real
[SpectreGIP](https://github.com/elchemista/spectre_gip/tree/db4f5aa69191efddae6e296779fa85307052c248)
adapter at a fixed commit. The ExGIP dependency is always this checkout.
The example pins Spectre and ExGAM as well. To test a local checkout, set
`SPECTRE_GIP_PATH`, `SPECTRE_PATH` or `SPECTRE_EX_GAM_PATH` to its absolute
path. The main ExGIP project has no dependency on Spectre.

The router uses deterministic commands and needs no model provider. The demo provisions two synthetic domains, seeds a verified review at Beta for its fixture, then displays the Spectre consent presentation and simulates a confirming operator. Tests exercise consent rejection, policy refusal, revocation after admission, lost acknowledgements, repeated requests, subject isolation, supervised Activities and delivery across real loopback HTTP and WebSocket connections.

Run `mix format --check-formatted`, `mix credo --strict` and `mix dialyzer` from this project for the same quality checks as ExGIP.

## Install the tools

The reusable package is defined in [SpectreGIP.Package](https://github.com/elchemista/spectre_gip/blob/db4f5aa69191efddae6e296779fa85307052c248/lib/spectre_gip/package.ex). The Stack fixes a capability contract and relationship. To adapt it, supply your own values and supervise the corresponding client.

```elixir
defmodule MyApp.Stack do
  use Spectre.Stack

  install(SpectreGIP.Package,
    from: "https://alpha.example",
    to: "https://beta.example",
    capability: "allocation.request@1.0",
    purpose: "capacity_planning",
    relation: %{"id" => "alpha-beta-partners", "generation" => 3},
    evidence_refs: ["attestation-482"]
  )
end
```

Here, `alpha_gateway` is the application's local ExGIP gateway and `MyApp.Agent` is a Spectre Agent bound to `MyApp.Stack`.

```elixir
client =
  ExGIP.Client.new(alpha_gateway,
    {ExGIP.Transport.HTTP, url: "https://beta.example/gip"}
  )

{:ok, runtime} =
  Spectre.Stack.Runtime.start_link(MyApp.Stack,
    packages: [gip: [clients: %{authenticated_subject => client}]]
  )

{:ok, server} =
  Spectre.Server.start_link(
    agent: MyApp.Agent,
    identity: %{subject: authenticated_subject, conversation: conversation_id},
    consumer: self(),
    stack_runtime: runtime,
    gam: [operations: %{gip_submit: [confirm: true]}]
  )
```

In a supervisor, use the child specs of both Spectre processes and pass a stable runtime name to the AgentServer. Supply the subject and conversation from the authenticated application session. The runtime keeps live clients and credentials outside the Stack's immutable definition and the agent's checkpoint.

## Submit and observe

From a Server callback, queue the operation with the durable reference used by the application.

```elixir
call_tool(
  ctx,
  {:gip, :submit},
  %{
    request_ref: "allocation-57",
    input: %{"unit_ref" => "available-12"},
    expires_at: "2030-06-01T12:00:00Z"
  },
  on_result: :submitted
)
```

Handle the presentation with the authenticated consumer. Acknowledging that it was shown and deciding to confirm are separate steps. See [the demo session](lib/session.ex) for the actual Spectre calls. Use a fresh request reference when the proposal changes. Keep the same input and deadline when resuming an existing proposal. The adapter scopes the wire identifier to the caller, destination, capability, authenticated identity and local request reference. If the identity includes a tenant and organization, register the client under `{tenant, organization, subject}`. For a tenant alone, use `{tenant, subject}`. For an organization alone, use `{:organization, organization, subject}`. [Scope selection](https://github.com/elchemista/spectre_gip/blob/db4f5aa69191efddae6e296779fa85307052c248/lib/spectre_gip/scope.ex)

A Spectre `:succeeded` outcome from this effect means ExGIP obtained transport acceptance for the proposal. Query the actual receiver state with `:observe`, which uses the caller's durable ledger and verifies the signed events.

```elixir
call_tool(ctx, {:gip, :observe}, %{request_ref: "allocation-57"}, on_result: :observed)
```

On an ambiguous transport result, reconcile using the original reference. The adapter reports uncertainty to Spectre and an observation call can find a receipt if the recipient already accepted the proposal. The sample Activity receives only the observation tool, so it can continue a request without requesting an allocation. The host can schedule observations according to its own retry policy. See [the Activity](https://github.com/elchemista/spectre_gip/blob/db4f5aa69191efddae6e296779fa85307052c248/lib/spectre_gip/observer.ex) and [the Agent and Stack](lib/demo.ex).

The sample pins one capability and trusts the host application to construct the input, choose its expiry and verify evidence. Receiver approval, retention and effect handling follow the ExGIP gateway contract. For the upstream runtime APIs, see the [Spectre Stack tool guide](https://github.com/elchemista/spectre/blob/e406947f8315375c10afbe637108bf2c8eee0300/docs/STACK_TOOLS.md).
