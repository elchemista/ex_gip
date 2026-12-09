# Submit, observe and recover an interaction

Each interaction has one caller, one recipient and a request ID. The
recipient owns the event sequence. The caller validates that sequence and
retains the last verified observation in its local journal.

## Follow one request

Start with two configured nodes and a `:search` route. The [declarative example](../examples/declarative.exs)
provides the service declarations, keys, listener, relation and route for
this flow.

```elixir
{:ok, handle} =
  ExGIP.submit(Alpha.Service, :search, %{"pool_ref" => "public"}, id: "work-41")

{:ok, observation} = ExGIP.sync(Alpha.Service, handle)
```

1. The caller gateway resolves the route, validates the proposal, checks disclosure and journals the exact outbound body before the carrier exchange.
2. The recipient verifies the signed packet and records a receipt for a new request. Acceptance at the carrier reports that the inbox received the proposal.
3. The recipient's application calls `ExGIP.advance/3` or runs `ExGIP.Worker`. An advance can wait, decline, admit or take the next locally authorized execution step. An admitted request gets another policy check before execution.
4. The caller uses a signed retrieval request for the next sequence. `ExGIP.sync/2` fetches available events in order. It verifies the signature, peer, request digest, sequence, transition and completed output before moving the local projection.

`ExGIP.status/2` reads the last verified event without contacting the peer.
It returns `{:ok, nil}` when the request is journaled and no event has been
verified yet. `ExGIP.sync/3` can set `limit:` to bound the number of events
pulled in a pass. The default is 32. For lazy consumption, use
`ExGIP.Client.observations/2` with an explicit client.

An application can match completed results and schedule follow-up for
the states it handles asynchronously.

```elixir
case ExGIP.sync(Alpha.Service, handle) do
  {:ok, %{"status" => "completed", "output" => output}} -> reconcile(output)
  {:ok, observation} -> handle_observation(handle, observation)
  {:error, reason} -> handle_sync_error(handle, reason)
end
```

## Read the state

| Status | Meaning |
| --- | --- |
| `received` | The recipient journaled the proposal. |
| `needs_information` | The recipient still needs a required evidence kind. |
| `awaiting_approval` | The proposal is waiting for a local approval or waiver permitted by the capability. |
| `admitted` | The recipient admitted the proposal. Execution can follow after the next local gate. |
| `alternative` | The recipient proposed an alternative and closed this proposal. |
| `declined` or `expired` | Local policy rejected the proposal or its deadline elapsed before execution. |
| `completed` | The recipient reported a successful result. The verified event carries `"output"`. |
| `failed` | The recipient reported a known unsuccessful result. |
| `uncertain` | A peer reported an ambiguous effect. Keep the handle for a later reconciled observation. |

`alternative`, `declined`, `expired`, `completed` and `failed` are terminal.
The caller can verify a later `completed` or `failed` after `uncertain`.
The supplied Elixir handlers stage local transactional effects. Applications
with external effects own their intent log, downstream idempotency and
reconciliation. [Governance adapter contract](governance-adapters.md)

## Recover the original request

Save the handle before continuing. An application that already has a stable
work ID can look up the handle after a caller restart when its storage
retains the journal.

```elixir
{:ok, handle} = ExGIP.resume(Alpha.Service, :search, "work-41")
{:ok, latest} = ExGIP.sync(Alpha.Service, handle)
```

| Situation | What the application can do |
| --- | --- |
| `{:error, {:delivery_failed, handle, reason}}` | Delivery might already have reached the recipient. Save the handle and use `ExGIP.retry/2` or `ExGIP.sync/2`. |
| `{:error, {:submission_unconfirmed, id}}` | The gateway call timed out during preparation. Try `resume/3`. If needed, submit the same route and input with that ID. |
| `{:ok, nil}` or a waiting observation | Synchronize again when your application expects an update. An unavailable next event leaves the last projection in place. |
| `:id_conflict` | The request key already belongs to different content. Use a fresh ID for a changed proposal. |
| `:unknown_route`, `:route_peer_mismatch` or `:route_binding_changed` | Restore a route that matches the original peer, capability, purpose and relation generation. A different carrier can serve that same binding. |
| `:retired_request` | Retention pruned the transcript and reserved the key. Use your own receipt or audit records to reconcile the old work. |

Request IDs are scoped to the caller and recipient. Named-route submission
with a stable peer and ID reuses the saved deadline when the caller supplied
no replacement deadline. Keep the same input and evidence references. A
retry rechecks disclosure before sending the same bytes. Duplicate delivery
returns intake acceptance without repeating the effect. Use persistent
[storage](storage.md) when recovery must survive the relevant restart.

## Use an explicit client

Pass a carrier module and its options directly when your application
chooses routes or exchanges raw GIP requests itself. A `Request` can be
constructed directly or read from a JSON fixture. The client follows the
same gateway path as the declarative API.

```elixir
client = ExGIP.Client.new(caller_gateway, {ExGIP.Transport.Local, receiver_gateway})
{:ok, handle} = ExGIP.Client.submit(client, request)
{:ok, observation} = ExGIP.Client.sync(client, handle)
```

Applications implementing a listener use `ExGIP.dispatch/2` for received
requests and event retrievals. `ExGIP.ingest/2` accepts a packet into a local
gateway and returns a local observation. Use the [custom transport guide](custom-transports.md)
for the carrier's response contract.
