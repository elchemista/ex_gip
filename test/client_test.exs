defmodule ExGIP.ClientTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias ExGIP.{Client, Example, Handle, Request, Transport, Wire}

  @edge "alpha-beta"
  @alpha "https://alpha.example"
  @beta "https://beta.example"
  @gamma "https://gamma.example"
  @moduletag tmp_dir: System.pid()

  defmodule Scripted do
    @behaviour Transport

    @impl true
    def exchange(bytes, handler), do: handler.(bytes)
  end

  defmodule AutomaticReview do
    @behaviour ExGIP.Governance

    @impl true
    def disclose?(doc, context), do: Example.disclose?(doc, context)

    @impl true
    def review(_doc, %{decision: decision}), do: Agent.get(decision, & &1)

    @impl true
    def execute(request, resources, context), do: Example.execute(request, resources, context)
  end

  setup %{tmp_dir: directory} do
    keys = Example.keys()

    alpha = start_supervised!({ExGIP, Example.options(@alpha, keys, directory)}, id: @alpha)
    beta_options = Example.options(@beta, keys, directory)
    beta = start_supervised!({ExGIP, beta_options}, id: @beta)

    :ok = ExGIP.put_relation(beta, Example.doc(@edge, "relation"))

    %{
      beta: beta,
      alpha: alpha,
      beta_options: beta_options,
      keys: keys,
      client: local(alpha, beta)
    }
  end

  defp local(sender, recipient), do: Client.new(sender, {Transport.Local, recipient})

  defp proposal(id) do
    Request.new(
      id: id,
      from: @alpha,
      to: @beta,
      capability: "allocation.request@1.0",
      relation: %{"id" => "alpha-beta-partners", "generation" => 3},
      purpose: "capacity_planning",
      expires_at: ~U[2030-01-01 00:00:00Z],
      input: %{"unit_ref" => id},
      evidence_refs: ["attestation-482"]
    )
  end

  defp review(beta, proposal) do
    facts = Example.facts(@edge)
    [evidence] = facts["evidence"]
    evidence = Map.put(evidence, "subject_ref", proposal.input["unit_ref"])
    ExGIP.put_review(beta, Request.encode(proposal), %{facts | "evidence" => [evidence]})
  end

  defmodule External do
    @behaviour ExGIP.Governance
    @impl true
    defdelegate disclose?(doc, context), to: ExGIP.Example
    @impl true
    def execute(_, _, _), do: :external
  end

  test "verified receipt survives a lost ack and rejects a different body", c do
    request = proposal("receipt")
    assert {:error, :unknown_request} = Client.delivery_receipt(c.client, request)
    assert {:ok, _} = Client.submit(c.client, request)

    assert {:ok, %{"status" => "received", "sequence" => 1} = receipt} =
             Client.delivery_receipt(c.client, request)

    offline = Client.new(c.alpha, {Scripted, fn _ -> flunk("already verified") end})
    assert {:ok, ^receipt} = Client.delivery_receipt(offline, request)

    assert {:error, :receipt_mismatch} =
             Client.delivery_receipt(offline, %{request | purpose: "changed"})

    assert %{requests: %{used: 1, remaining: 99_999}, tombstones: 0} = ExGIP.capacity(c.beta)
  end

  test "a mismatched receipt lookup never discloses or syncs the saved proposal", c do
    request = proposal("different-body")
    assert {:ok, handle} = Client.submit(c.client, request)

    client =
      Client.new(
        c.alpha,
        {Scripted,
         fn bytes ->
           send(self(), :contacted)
           ExGIP.dispatch(c.beta, bytes)
         end}
      )

    assert {:error, :receipt_mismatch} =
             Client.delivery_receipt(client, %{request | purpose: "changed"})

    refute_received :contacted
    assert {:ok, nil} = Client.status(client, handle)
  end

  test "unserializable proposals return an error before delivery or receipt lookup", c do
    request = proposal("invalid-input")
    invalid = %{request | input: %{"unit_ref" => self()}}
    assert {:error, :invalid_submission} = Client.submit(c.client, invalid)
    assert {:error, :invalid_submission} = Client.delivery_receipt(c.client, invalid)
    assert {:error, :invalid_submission} = Client.delivery_receipt(c.client, %{request | id: nil})
    assert %{requests: %{used: 0}} = ExGIP.capacity(c.alpha)
  end

  test "transport acknowledgement without a signed event cannot prove delivery", c do
    request = proposal("ack-only")
    accepting = Client.new(c.alpha, {Scripted, fn _ -> {:ok, :accepted} end})
    assert {:ok, handle} = Client.submit(accepting, request)
    assert {:error, :unexpected_transport_response} = Client.delivery_receipt(accepting, request)
    assert {:error, :delivery_unconfirmed} = Client.delivery_receipt(c.client, request)
    assert {:ok, nil} = Client.status(c.client, handle)
  end

  test "receipt lookup rejects an invalid signature and a signed event for other bytes", c do
    request = proposal("signed-receipt")
    assert {:ok, handle} = Client.submit(c.client, request)
    assert {:ok, packet} = ExGIP.send_event(c.beta, @alpha, handle.id, 1)

    mismatched =
      packet.body
      |> JSON.decode!()
      |> Map.put("request_digest", Wire.digest("different"))
      |> JSON.encode!()
      |> Wire.sign(elem(c.keys[@beta], 1))

    for {response, reason} <- [
          {%{packet | signature: <<0::512>>}, :unauthenticated_or_misaddressed},
          {mismatched, :wrong_digest}
        ] do
      client = Client.new(c.alpha, {Scripted, fn _ -> {:ok, Wire.pack(response)} end})
      assert {:error, ^reason} = Client.delivery_receipt(client, request)
      assert {:ok, nil} = Client.status(client, handle)
    end
  end

  test "a concurrently verified receipt survives an interrupted first event fetch", c do
    request = proposal("concurrent-receipt")
    assert {:ok, handle} = Client.submit(c.client, request)

    client =
      Client.new(
        c.alpha,
        {Scripted,
         fn bytes ->
           {:ok, query} = Wire.unpack(bytes)
           send(self(), {:fetched, JSON.decode!(query.body)["sequence"]})
           {:ok, _} = Client.sync(c.client, handle, limit: 1)
           {:error, :interrupted}
         end}
      )

    assert {:ok, %{"sequence" => 1, "status" => "received"}} =
             Client.delivery_receipt(client, request)

    assert_received {:fetched, 1}
    refute_received {:fetched, _}
  end

  test "sync never reports an older replay over a verified terminal observation", c do
    request = proposal("concurrent-sync")
    assert :ok = review(c.beta, request)
    assert {:ok, handle} = Client.submit(c.client, request)
    assert {:ok, _} = ExGIP.advance(c.beta, @alpha, handle.id)
    assert {:ok, terminal} = ExGIP.advance(c.beta, @alpha, handle.id)

    client =
      Client.new(
        c.alpha,
        {Scripted,
         fn bytes ->
           {:ok, ^terminal} = Client.sync(c.client, handle)
           ExGIP.dispatch(c.beta, bytes)
         end}
      )

    assert {:ok, ^terminal} = Client.sync(client, handle, limit: 1)
    assert {:ok, ^terminal} = Client.status(client, handle)
  end

  test "the caller checks the packed response limit before accepting an event", c do
    stop_supervised!(@alpha)

    options =
      Example.options(@alpha, c.keys, c.tmp_dir)
      |> Keyword.put(:journal, max_document_bytes: 1024)

    alpha = start_supervised!({ExGIP, options}, id: @alpha)
    request = proposal("oversized-framing")
    assert {:ok, handle} = Client.submit(local(alpha, c.beta), request)

    client =
      Client.new(
        alpha,
        {Scripted,
         fn bytes ->
           {:ok, signed} = ExGIP.dispatch(c.beta, bytes)
           {:ok, signed <> String.duplicate(" ", 2048)}
         end}
      )

    assert {:error, :document_too_large} = Client.delivery_receipt(client, request)
    assert {:ok, nil} = Client.status(client, handle)
  end

  test "last history slot closes an external request without handing it off", c do
    stop_supervised!(@beta)

    opts =
      Keyword.merge(c.beta_options,
        adapter: External,
        external_worker: self(),
        journal: [max_events: 3]
      )

    beta = start_supervised!({ExGIP, opts}, id: @beta)
    client = local(c.alpha, beta)
    request = proposal("external-limit")
    assert :ok = review(beta, request)
    assert {:ok, handle} = Client.submit(client, request)
    assert {:ok, %{"status" => "admitted"}} = ExGIP.advance(beta, @alpha, handle.id)
    assert {:error, :history_limit} = ExGIP.release_external(beta, @alpha, handle.id)

    assert {:ok, %{"status" => "declined", "reason" => "history_limit", "sequence" => 3} = event} =
             ExGIP.advance(beta, @alpha, handle.id)

    assert {:ok, ^event} = Client.sync(client, handle)
    assert [] == ExGIP.pending(beta)
    assert [] == ExGIP.uncertain(beta)
    assert {:error, :invalid_transition} = ExGIP.release_external(beta, @alpha, handle.id)
  end

  test "one external release, restart, invalid evidence and confirmed settlement", c do
    stop_supervised!(@beta)

    opts =
      Keyword.merge(c.beta_options,
        adapter: External,
        external_worker: self(),
        journal: [max_requests: 1, max_live_requests: 1, max_reviews: :infinity]
      )

    beta = start_supervised!({ExGIP, opts}, id: @beta)
    request = proposal("external")
    assert :ok = review(beta, request)
    assert {:ok, h} = Client.submit(local(c.alpha, beta), request)
    assert %{requests: %{status: :full}, reviews: %{remaining: :infinity}} = ExGIP.capacity(beta)
    assert {:error, :invalid_transition} = ExGIP.release_external(beta, @alpha, h.id)
    assert {:ok, %{"status" => "admitted"}} = ExGIP.advance(beta, @alpha, h.id)
    assert {:ok, %{"status" => "admitted"}} = ExGIP.advance(beta, @alpha, h.id)

    assert {:error, :forbidden} =
             Task.async(fn -> ExGIP.release_external(beta, @alpha, h.id) end) |> Task.await()

    assert {:ok, %{effect_id: digest}} = ExGIP.release_external(beta, @alpha, h.id)
    assert digest == Wire.digest(Request.encode(request))
    stop_supervised!(@beta)
    beta = start_supervised!({ExGIP, opts}, id: @beta)
    assert [%Handle{peer: @alpha, id: "external"} = released] = ExGIP.uncertain(beta)
    assert {:ok, 0} = ExGIP.prune(beta, before: DateTime.utc_now())
    assert %{live_requests: %{used: 1, status: :full}, tombstones: 0} = ExGIP.capacity(beta)
    assert [] = ExGIP.uncertain(beta, after: released)
    assert {:error, :invalid_transition} = ExGIP.release_external(beta, @alpha, h.id)
    assert {:ok, %{"status" => "uncertain", "sequence" => 3}} = ExGIP.advance(beta, @alpha, h.id)

    client = local(c.alpha, beta)
    assert {:ok, %{"status" => "uncertain", "sequence" => 3} = pending} = Client.sync(client, h)
    assert {:ok, ^pending} = Client.sync(client, h)
    assert {:ok, %{"status" => "uncertain"}} = Client.delivery_receipt(client, request)

    assert {:error, :receipt_mismatch} =
             ExGIP.reconcile_external(beta, @alpha, h.id, "different", :failed)

    assert {:error, :invalid_output} =
             ExGIP.reconcile_external(beta, @alpha, h.id, digest, {:ok, %{}})

    assert {:error, :unconfirmed_result} =
             ExGIP.reconcile_external(beta, @alpha, h.id, digest, :timeout)

    result = {:ok, %{"allocation_ref" => "ref-external"}}

    assert {:ok, %{"status" => "completed", "sequence" => 4}} =
             ExGIP.reconcile_external(beta, @alpha, h.id, digest, result)

    assert [] == ExGIP.uncertain(beta)

    assert {:error, :invalid_transition} =
             ExGIP.reconcile_external(beta, @alpha, h.id, digest, :failed)

    assert {:ok, %{"status" => "completed", "sequence" => 4}} = Client.sync(client, h)
    assert {:ok, receipt} = Client.delivery_receipt(client, request)
    refute Map.has_key?(receipt, "output")
  end

  test "lazily synchronizes signed events and stops at terminal state", c do
    request = proposal("ordered")
    assert :ok = review(c.beta, request)
    assert {:ok, handle} = Client.submit(c.client, request)
    assert {:ok, nil} = Client.status(c.client, handle)
    assert {:ok, %{"status" => "received"}} = Client.sync(c.client, handle)
    assert {:ok, %{"status" => "admitted"}} = ExGIP.advance(c.beta, @alpha, handle.id)
    assert {:ok, %{"status" => "completed"}} = ExGIP.advance(c.beta, @alpha, handle.id)
    stream = Client.observations(c.client, handle)
    assert [%{"sequence" => 2}] = Enum.map(Enum.take(stream, 1), fn {:ok, event} -> event end)

    assert {:ok, %{"status" => "completed", "sequence" => 3}} =
             Client.sync(c.client, handle, limit: 1)

    assert Enum.to_list(Client.observations(c.client, handle)) == []
  end

  test "missing transport acknowledgment preserves a retry handle and reuses the saved bytes",
       c do
    request = proposal("lost-ack")

    flaky =
      Client.new(
        c.alpha,
        {Scripted,
         fn bytes ->
           assert {:ok, :accepted} = ExGIP.dispatch(c.beta, bytes)
           {:error, :interrupted}
         end}
      )

    assert {:error, {:delivery_failed, %Handle{id: "lost-ack"} = handle, :interrupted}} =
             Client.submit(flaky, request)

    assert {:ok, ^handle} = Client.retry(c.client, handle)
    assert {:ok, %{"sequence" => 1}} = Client.sync(c.client, handle)
  end

  test "a custom carrier's connection exit is recoverable after remote acceptance", c do
    request = proposal("carrier-exited")

    unstable =
      Client.new(
        c.alpha,
        {Scripted,
         fn bytes ->
           assert {:ok, :accepted} = ExGIP.dispatch(c.beta, bytes)
           send(self(), {:before_disconnect, bytes})
           exit(:connection_closed)
         end}
      )

    assert {:error,
            {:delivery_failed, %Handle{id: "carrier-exited"} = handle,
             {:transport_exit, :connection_closed}}} =
             Client.submit(unstable, request)

    assert_received {:before_disconnect, original_bytes}

    recovered =
      Client.new(
        c.alpha,
        {Scripted,
         fn bytes ->
           assert bytes == original_bytes
           ExGIP.dispatch(c.beta, bytes)
         end}
      )

    assert {:ok, ^handle} = Client.retry(recovered, handle)
    assert {:ok, %{"sequence" => 1}} = Client.sync(c.client, handle)
  end

  test "raised and thrown carrier errors preserve a recoverable handle after acceptance", c do
    for mode <- [:raise, :throw] do
      request = proposal("carrier-#{mode}")

      client =
        Client.new(
          c.alpha,
          {Scripted,
           fn bytes ->
             {:ok, _} = ExGIP.dispatch(c.beta, bytes)

             if mode == :raise,
               do: raise("private carrier details"),
               else: throw(:private_details)
           end}
        )

      assert {:error, {:delivery_failed, handle, :transport_failure}} =
               Client.submit(client, request)

      assert {:error, :transport_failure} = Client.sync(client, handle)
      assert {:ok, nil} = Client.status(client, handle)
      assert {:ok, %{"sequence" => 1}} = Client.delivery_receipt(c.client, request)
      assert {:ok, %{"status" => "received"}} = Client.status(client, handle)
    end
  end

  test "malformed carrier replies are delivery errors with a recoverable handle", c do
    broken = Client.new(c.alpha, {Scripted, fn _bytes -> {:ok, %{accepted: true}} end})

    assert {:error,
            {:delivery_failed, %Handle{id: "bad-reply"} = handle, :unexpected_transport_response}} =
             Client.submit(broken, proposal("bad-reply"))

    assert {:ok, nil} = Client.status(c.client, handle)
    assert {:ok, ^handle} = Client.retry(c.client, handle)
  end

  test "valid signed outcomes for another request cannot enter the projection through sync", c do
    {:ok, requested} = Client.submit(c.client, proposal("intended"))
    {:ok, other} = Client.submit(c.client, proposal("different"))
    {:ok, packet} = ExGIP.send_event(c.beta, @alpha, other.id, 1)
    wrong = Client.new(c.alpha, {Scripted, fn _ -> {:ok, Wire.pack(packet)} end})

    assert {:error, :unexpected_transport_response} = Client.sync(wrong, requested)
    assert {:ok, nil} = Client.status(wrong, requested)
    assert {:ok, nil} = Client.status(wrong, other)
  end

  test "event retrieval binds subject, expiry and digest and hides unavailable outcomes", c do
    request = proposal("scope")
    {:ok, handle} = Client.submit(c.client, request)
    {:ok, query} = ExGIP.event_request(c.alpha, @beta, handle.id, 1)
    document = JSON.decode!(query.body)
    assert {:ok, signed_outcome} = ExGIP.dispatch(c.beta, Wire.pack(query))
    assert {:ok, _} = Wire.unpack(signed_outcome)

    for changes <- [
          %{"from" => @gamma},
          %{"request_digest" => String.duplicate("0", 64)},
          %{"expires_at" => "2029-01-01T00:00:00Z"},
          %{"expires_at" => "2030-01-01T00:00:00Z"},
          %{"sequence" => 2}
        ] do
      body = Map.merge(document, changes)
      secret = elem(c.keys[body["from"]], 1)
      packed = body |> JSON.encode!() |> Wire.sign(secret) |> Wire.pack()
      assert {:error, :unknown_event} == ExGIP.dispatch(c.beta, packed)
    end
  end

  test "a repeated submit never leaks a previously recorded outcome", c do
    request = proposal("secret")
    assert :ok = review(c.beta, request)
    {:ok, handle} = Client.submit(c.client, request)
    {:ok, _} = ExGIP.advance(c.beta, @alpha, handle.id)
    {:ok, _} = ExGIP.advance(c.beta, @alpha, handle.id)

    :ok = stop_supervised(@beta)

    beta =
      start_supervised!({ExGIP, Keyword.put(c.beta_options, :context, %{peers: []})}, id: @beta)

    {:ok, retry} = ExGIP.retry(c.alpha, @beta, handle.id)

    assert {:ok, :accepted} = ExGIP.dispatch(beta, Wire.pack(retry))
    assert {:error, :disclosure_denied} = Client.sync(local(c.alpha, beta), handle)
  end

  test "durable inbox pagination and local worker apply live policy with a stored override", c do
    :ok = stop_supervised(@beta)
    decision = start_supervised!({Agent, fn -> Example.facts(@edge) end})

    options =
      Keyword.merge(c.beta_options,
        adapter: AutomaticReview,
        context: %{peers: [@alpha], decision: decision}
      )

    beta = start_supervised!({ExGIP, options}, id: @beta)
    :ok = ExGIP.put_relation(beta, Example.doc(@edge, "relation"))
    worker = start_supervised!({ExGIP.Worker, gateway: beta, interval: 60_000, batch_size: 1})
    client = local(c.alpha, beta)
    a = proposal("a")
    b = proposal("b")

    {:ok, first} = Client.submit(client, a)
    {:ok, second} = Client.submit(client, b)
    assert [%Handle{peer: @alpha, id: "a"} = cursor] = ExGIP.pending(beta, limit: 1)
    assert [%Handle{peer: @alpha, id: "b"}] = ExGIP.pending(beta, after: cursor, limit: 1)

    tick(worker, 2)
    assert {:ok, %{"status" => "admitted"}} = Client.sync(client, first)
    assert {:ok, %{"status" => "admitted"}} = Client.sync(client, second)

    :ok = ExGIP.put_review(beta, Request.encode(a), %{"permit" => false})
    tick(worker, 3)
    assert {:ok, %{"status" => "declined"}} = Client.sync(client, first)
    assert {:ok, %{"status" => "completed"}} = Client.sync(client, second)
    assert [] == ExGIP.pending(beta)
  end

  defp tick(worker, count) do
    for _ <- 1..count, do: send(worker, :tick)
    :sys.get_state(worker)
  end

  test "request generates unique IDs and renders nonzero offsets in UTC" do
    opts = proposal("fixed") |> Map.from_struct() |> Map.delete(:id) |> Enum.to_list()
    first = Request.new(opts)
    second = Request.new(opts)
    refute first.id == second.id

    offset_time = %{~U[2030-01-01 03:00:00Z] | utc_offset: 10_800}
    doc = %{first | expires_at: offset_time} |> Request.encode() |> JSON.decode!()
    assert doc["expires_at"] == "2030-01-01T00:00:00Z"
  end

  test "local transport reports a stopped recipient and retains the caller handle", c do
    :ok = stop_supervised(@beta)

    assert {:error, {:delivery_failed, %Handle{id: "offline"}, {:gateway_unavailable, _}}} =
             Client.submit(c.client, proposal("offline"))
  end

  test "invalid optional review fails closed and cannot be persisted", c do
    :ok = stop_supervised(@beta)

    decision =
      start_supervised!({Agent, fn -> %{"permit" => true, "evidence" => "unverified"} end})

    options =
      Keyword.merge(c.beta_options,
        adapter: AutomaticReview,
        context: %{peers: [@alpha], decision: decision}
      )

    beta = start_supervised!({ExGIP, options}, id: @beta)

    request = proposal("invalid-policy")
    raw = Request.encode(request)
    assert {:error, :invalid_review} = ExGIP.put_review(beta, raw, %{"permit" => "true"})
    assert {:error, :invalid_review} = ExGIP.put_review(beta, raw, %{"approval" => "foreign"})
    assert {:ok, handle} = Client.submit(local(c.alpha, beta), request)

    assert {:ok, %{"status" => "declined", "reason" => "local_denial"}} =
             ExGIP.advance(beta, @alpha, handle.id)
  end

  property "arbitrary mixtures of network replays, sync, and repeated advances preserve one effect",
           c do
    check all(
            schedule <- list_of(member_of([:retry, :sync, :advance]), max_length: 25),
            max_runs: 50
          ) do
      id = "trace-" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
      request = proposal(id)
      :ok = review(c.beta, request)
      {:ok, handle} = Client.submit(c.client, request)

      Enum.each(schedule, fn
        :retry -> assert {:ok, ^handle} = Client.retry(c.client, handle)
        :sync -> assert {:ok, _} = Client.sync(c.client, handle)
        :advance -> assert {:ok, _} = ExGIP.advance(c.beta, @alpha, id)
      end)

      for _ <- 1..2, do: assert({:ok, _} = ExGIP.advance(c.beta, @alpha, id))

      assert {:ok, %{"status" => "completed", "sequence" => 3} = outcome} =
               Client.sync(c.client, handle)

      assert {:ok, ^outcome} = ExGIP.advance(c.beta, @alpha, id)
    end
  end
end
