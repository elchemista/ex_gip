# Implement a governance adapter

`ExGIP.Governance` connects a gateway to its local disclosure, review and
execution policy. The gateway authenticates and records a correctly addressed
request as received. The receiver applies its own policy before admitting the
request and checks that policy again before execution.

| Callback | Job |
| --- | --- |
| `c:ExGIP.Governance.disclose?/2` | Returns `true` for the specific document the local gateway may send. ExGIP calls it for signed requests, signed event requests and outgoing outcomes, including retries. |
| `c:ExGIP.Governance.review/2` | Optionally returns current local permission and verified evidence. A stored review for the exact request body takes precedence. |
| `c:ExGIP.Governance.execute/3` | Stages a result and a resource map, returns a local failure or selects an external handoff with `:external`. |

Use the service's own callbacks and generated handlers for a policy that belongs
to that service. Configure `adapter: Beta.Policy` to call a separate
implementation. An external adapter can implement execution itself or delegate
it to the service's generated `execute/3`. [Declarative setup](declarative-services.md)

## Implement the callbacks

This policy serves one allocation capability on Beta. The request contract
binds it to the capacity-planning purpose and the relationship kind
`resource.partner`. The capability advertises `resource.verified` evidence,
a `capacity.allocated` effect and conditional approval. [Example manifest](../examples/data/alpha-beta/manifest.json)

```elixir
defmodule Beta.Policy do
  @behaviour ExGIP.Governance

  @impl true
  def disclose?(%{"to" => peer, "type" => "outcome"}, %{trusted_peer: peer}), do: true
  def disclose?(_document, _context), do: false

  @impl true
  def review(request, %{trusted_peer: peer}) do
    %{
      "permit" =>
        request["from"] == peer and request["capability"] == "allocation.request@1.0"
    }
  end

  @impl true
  def execute(
        %{"capability" => "allocation.request@1.0", "id" => id, "input" => %{"unit_ref" => unit}},
        resources,
        _context
      ) do
    if Map.has_key?(resources, unit) do
      {:error, :already_allocated}
    else
      output = %{"allocation_ref" => id}
      {:ok, output, Map.put(resources, unit, output)}
    end
  end

  def execute(_request, _resources, _context), do: {:error, :unknown_capability}
end
```

Select the module in the receiver's runtime configuration. The gateway passes
the context as the last argument to each callback. Configure the signing seed
and peer key separately and install the active relationship in the receiver's
journal before processing its requests. [Node and routes](declarative-services.md)

```elixir
config :ex_gip, Beta.Service,
  adapter: Beta.Policy,
  context: %{trusted_peer: "https://alpha.example"}
```

For a caller, the disclosure callback handles outgoing `"request"` documents
and `"event_request"` retrievals. Check the recipient and the fields
applicable to the document type. An event request references a saved request
and carries its recipient, digest and sequence.
[Example caller and receiver](../examples/declarative.exs)

## Review and approval

Before looking up local review facts, the gateway checks the deadline, pinned
capability, payload, purpose and active relation for the parties and generation.
A stored review supplies the complete set of review facts for its exact request
body. Replace it with refreshed facts when an operator changes the decision. Missing
or invalid callback facts leave permission unset and the request is declined.

| Review field | Effect |
| --- | --- |
| `"permit"` | Local permission requires the Boolean value `true`. |
| `"evidence"` | List of locally verified evidence documents with distinct IDs. Required kinds need an unexpired matching reference from the request's `evidence_refs`. Missing evidence produces `needs_information`. |
| `"approval"` | `"denied"` declines. A required approval needs `"approved"`. A conditional approval accepts `"approved"` or `"waived"`. Unsatisfied approval produces `awaiting_approval` after the evidence check. Approval mode `"none"` passes the approval gate. |
| `"alternative"` | When `true` and the request has permission without an approval refusal, closes this request as `alternative`. A changed proposal gets a fresh ID. |

Verify each claim and its applicability to the proposal in your local review
workflow before persisting it. ExGIP checks the evidence document shape,
reference, kind and expiry against the capability requirements. For the sample
allocation, `verified_evidence` is the evidence record selected by that local
workflow. `request_bytes` are the original request body captured after
authenticated receipt, including its initial encoding. [Evidence shape](../priv/schemas/evidence.schema.json)

```elixir
:ok =
  ExGIP.put_review(Beta.Service, request_bytes, %{
    "permit" => true,
    "evidence" => [verified_evidence],
    "approval" => "approved"
  })
```

For manual approval, store the same facts with `"approval" => "pending"`, then
replace the review when the decision arrives. With the optional inbox worker
enabled, the adapter can return `"permit" => true` for requests eligible for
review while their evidence or approval is still pending. A missing permit
causes a decline on advance. [Request and review example](../examples/federation.exs)

## Keep the execution transaction local

When a request is already admitted, the next advance rechecks the current
rules before calling `execute/3`. Keep callbacks free of external side effects
so a store can retry an aborted transaction. Return
`{:ok, output, new_resources}` to stage the change. ExGIP validates the output
against the pinned schema and commits the new resource map and outcome in the
same store transaction. For a capability with an empty effect list, return
the original resource map.

Both maps must encode as JSON objects with unique keys. An output that cannot
encode becomes `failed` with `invalid_output`. An unencodable staged resource
map becomes `failed` with `invalid_handler_result`. Both paths retain the
previous resource state.

A known local failure returns `{:error, reason}`. The gateway records a failed
outcome with `local_failure` and retains the original resource state. The public
event carries a protocol reason code. [Store adapter contract](store-adapters.md)

## External effects

A remote GIP request can require work in another system. The application
chooses the provider, enforces its business rules and verifies the provider's
evidence. ExGIP records the handoff and its eventual outcome.

For a capability with a nonempty `governance.effects` list, a static handler
can select this path by returning `:external`. A runtime
`ExGIP.Service.Binding` can return the same value. For example, the following
clause replaces the local allocation handler above when a provider owns the
allocation.

```elixir
def execute(%{"capability" => "allocation.request@1.0"}, _resources, _context),
  do: :external
```

Keep this decision free of I/O. Both an advance and a release can evaluate
the handler. Local service requests and capabilities without declared effects
cannot use this handoff. They must stage local work in the transaction.

### Release once

Start the gateway with a persistent [store](storage.md) and
`external_worker: worker_pid`. The PID identifies a trusted application
process. Calls to release or reconcile from another process, including a task
spawned by the worker, return `{:error, :forbidden}`. When replacing the worker,
restart the gateway with the new PID and the same journal.

After the request reaches `admitted`, ordinary advances leave an eligible
external request there. The application worker can now release it.

```elixir
case ExGIP.release_external(gateway, peer, id) do
  {:ok, %{effect_id: digest, request: request}} ->
    submit_to_provider(request, idempotency_key: digest)

  {:error, reason} ->
    handle_release_error(peer, id, reason)
end
```

The gateway checks the current deadline, relationship, permission, evidence,
approval, capability and handler. It needs two remaining event slots for
`uncertain` and the final outcome. A successful release commits `uncertain`
with reason `awaiting_observation` before returning the original request and
its digest. A second release returns `:invalid_transition`.

Only the success branch above contacts the provider. Use the digest as a
stable provider key and retain enough information to verify a later lookup.
A timeout or crash can leave the journal uncertain even if the provider has
already completed the operation. [Recover outstanding lookups](interaction-lifecycle.md#recover-a-released-effect-on-the-receiver)

### Confirm a result

After authenticating a provider response and checking its binding to this
operation, the configured worker can record success.

```elixir
result = {:ok, %{"allocation_ref" => provider_reference}}
ExGIP.reconcile_external(gateway, peer, id, digest, result)
```

Use `:failed` only for a confirmed provider failure. ExGIP records
`failed` with reason `provider_failure`. A timeout, missing response or
inconclusive lookup must leave the interaction uncertain. ExGIP trusts the
worker's verification and validates a successful output against the original
capability's schema.

| Situation | Gateway behavior |
| --- | --- |
| The capability is disabled or the relationship closes before release. | A previously admitted proposal no longer passes the release check. The next advance applies the current policy. |
| A runtime capability version is retired. | New requests for that version are declined. Existing requests keep their historical contract. |
| Policy changes after a successful release. | The worker can still report what happened. Even a disabled capability retains its historical output contract in the runtime registry. Outgoing events remain subject to disclosure policy. |
| The digest differs from the released request. | `:receipt_mismatch` leaves the recorded state unchanged. |
| A success has invalid output, or the result is unconfirmed. | `:invalid_output` or `:unconfirmed_result` leaves the attempt uncertain. Preserve historical schemas across restarts. A missing contract returns `:unknown_capability` for success. |
| The acknowledgement of reconciliation is lost. | Repeat `reconcile_external/5` with the same digest and result. The gateway returns the retained terminal event without appending another observation. |
| A different terminal result is reported or the completion was local. | `:invalid_transition` prevents a replacement. |
| Retention already removed the terminal transcript. | `:retired_request` preserves replay protection. Use the application's own audit records for older evidence. |
