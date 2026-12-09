defmodule ExGIP.GatewayTest do
  use ExUnit.Case, async: true
  alias ExGIP.{Contract, Example, Wire}
  @alpha "https://alpha.example"
  @beta "https://beta.example"
  @edge "alpha-beta"
  @moduletag tmp_dir: System.pid()

  setup %{tmp_dir: dir} do
    keys = Example.keys()
    raw = Example.raw(@edge, "request")
    r = JSON.decode!(raw)
    beta_opts = Example.options(@beta, keys, dir)
    beta = gateway(beta_opts)
    alpha = gateway(Example.options(@alpha, keys, dir))
    :ok = ExGIP.put_relation(beta, Example.doc(@edge, "relation"))
    :ok = ExGIP.put_review(beta, raw, Example.facts(@edge))
    {:ok, packet} = ExGIP.send_request(alpha, raw)

    %{
      raw: raw,
      r: r,
      id: r["id"],
      beta: beta,
      alpha: alpha,
      beta_opts: beta_opts,
      packet: packet,
      keys: keys
    }
  end

  defp gateway(opts) do
    spec = Supervisor.child_spec({ExGIP, opts}, id: opts[:owner])
    start_supervised!(spec)
  end

  defp complete(c) do
    {:ok, %{"status" => "received"}} = ExGIP.ingest(c.beta, c.packet)
    {:ok, %{"status" => "admitted"}} = ExGIP.advance(c.beta, @alpha, c.id)
    {:ok, %{"status" => "completed"} = result} = ExGIP.advance(c.beta, @alpha, c.id)
    result
  end

  test "concurrent duplicate deliveries and advances survive a gateway restart", c do
    results =
      Task.async_stream(1..10, fn _ -> ExGIP.ingest(c.beta, c.packet) end) |> Enum.to_list()

    assert Enum.all?(results, &match?({:ok, {:ok, %{"sequence" => 1}}}, &1))

    results =
      Task.async_stream(1..10, fn _ -> ExGIP.advance(c.beta, @alpha, c.id) end) |> Enum.to_list()

    assert Enum.count(results, &match?({:ok, {:ok, %{"status" => "admitted"}}}, &1)) == 1

    assert Enum.count(
             results,
             &match?({:ok, {:ok, %{"status" => "completed", "sequence" => 3}}}, &1)
           ) == 9

    :ok = stop_supervised(@beta)
    beta = gateway(c.beta_opts)
    {:ok, retry} = ExGIP.retry(c.alpha, @beta, c.id)
    assert retry == c.packet
    assert {:ok, %{"status" => "completed", "sequence" => 3}} = ExGIP.ingest(beta, retry)
    assert {:ok, %{"status" => "completed", "sequence" => 3}} = ExGIP.advance(beta, @alpha, c.id)
    # The resource change and the completion survived the same commit.
    next = JSON.encode!(Map.put(c.r, "id", "next-request"))
    :ok = ExGIP.put_review(beta, next, Example.facts(@edge))
    {:ok, packet} = ExGIP.send_request(c.alpha, next)
    {:ok, _} = ExGIP.ingest(beta, packet)
    {:ok, _} = ExGIP.advance(beta, @alpha, "next-request")

    assert {:ok, %{"status" => "failed", "reason" => "local_failure"}} =
             ExGIP.advance(beta, @alpha, "next-request")
  end

  test "verify correlation, output, sequence, event identity and terminal stability", c do
    complete(c)

    [first, second, third] =
      for i <- 1..3 do
        {:ok, e} = ExGIP.send_event(c.beta, @alpha, c.id, i)
        e
      end

    sign = fn packet, changes ->
      packet.body
      |> JSON.decode!()
      |> Map.merge(changes)
      |> JSON.encode!()
      |> Wire.sign(elem(c.keys[@beta], 1))
    end

    assert {:error, :sequence_gap} = ExGIP.ingest(c.alpha, second)

    assert {:error, :wrong_digest} =
             ExGIP.ingest(c.alpha, sign.(first, %{"request_digest" => String.duplicate("0", 64)}))

    assert {:error, :unknown_request} =
             ExGIP.ingest(c.alpha, sign.(first, %{"relates_to" => "another"}))

    assert {:ok, _} = ExGIP.ingest(c.alpha, first)

    assert {:error, :event_conflict} =
             ExGIP.ingest(c.alpha, sign.(second, %{"id" => JSON.decode!(first.body)["id"]}))

    assert {:error, :invalid_transition} = ExGIP.ingest(c.alpha, sign.(third, %{"sequence" => 2}))
    assert {:ok, _} = ExGIP.ingest(c.alpha, second)
    assert {:error, :invalid_contract} = ExGIP.ingest(c.alpha, sign.(third, %{"output" => %{}}))
    assert {:ok, _} = ExGIP.ingest(c.alpha, third)

    assert {:error, :invalid_transition} =
             ExGIP.ingest(c.alpha, sign.(second, %{"sequence" => 4, "id" => "late"}))

    assert {:ok, _} = ExGIP.ingest(c.alpha, first)
    assert {:error, :event_conflict} = ExGIP.ingest(c.alpha, sign.(first, %{"id" => "changed"}))
  end

  test "caller reconciles an authenticated uncertain observation", c do
    complete(c)

    for i <- 1..2 do
      {:ok, event} = ExGIP.send_event(c.beta, @alpha, c.id, i)
      assert {:ok, _} = ExGIP.ingest(c.alpha, event)
    end

    {:ok, done} = ExGIP.send_event(c.beta, @alpha, c.id, 3)
    completed = JSON.decode!(done.body)

    uncertain =
      completed
      |> Map.delete("output")
      |> Map.merge(%{"status" => "uncertain", "reason" => "awaiting_observation"})

    for event <- [uncertain, Map.merge(completed, %{"id" => "reconciled", "sequence" => 4})] do
      assert {:ok, ^event} =
               ExGIP.ingest(c.alpha, Wire.sign(JSON.encode!(event), elem(c.keys[@beta], 1)))
    end
  end

  test "every retry and outcome disclosure requires fresh local permission", c do
    complete(c)
    :ok = stop_supervised(@alpha)

    alpha =
      gateway(
        Example.options(@alpha, c.keys, Path.dirname(c.beta_opts[:database]),
          context: %{peers: []}
        )
      )

    assert {:error, :disclosure_denied} = ExGIP.retry(alpha, @beta, c.id)
    :ok = stop_supervised(@beta)
    beta = gateway(Keyword.put(c.beta_opts, :context, %{peers: []}))
    assert {:error, :disclosure_denied} = ExGIP.send_event(beta, @alpha, c.id, 3)
  end

  defmodule CrashingHandler do
    @behaviour ExGIP.Governance

    @impl true
    def disclose?(_doc, _ctx), do: true

    @impl true
    def execute(_request, _resources, _context), do: raise("injected local handler failure")
  end

  @tag capture_log: true
  test "a handler crash rolls back and the admitted request resumes from disk", c do
    :ok = stop_supervised(@beta)
    options = Keyword.put(c.beta_opts, :adapter, CrashingHandler)
    spec = Supervisor.child_spec({ExGIP, options}, id: @beta, restart: :temporary)
    beta = start_supervised!(spec)

    secret = c.beta_opts[:secret]
    status = inspect(:sys.get_status(beta), limit: :infinity, printable_limit: :infinity)
    refute status =~ inspect(secret)
    assert {:ok, _} = ExGIP.ingest(beta, c.packet)
    assert {:ok, %{"status" => "admitted"}} = ExGIP.advance(beta, @alpha, c.id)
    monitor = Process.monitor(beta)
    assert catch_exit(ExGIP.advance(beta, @alpha, c.id))
    assert_receive {:DOWN, ^monitor, :process, ^beta, _}, 2000

    recovered = start_supervised!({ExGIP, c.beta_opts}, id: :recovered_gateway)

    assert {:ok, %{"status" => "admitted", "sequence" => 2}} =
             ExGIP.status(recovered, :inbound, @alpha, c.id)

    assert {:ok, %{"status" => "completed", "sequence" => 3}} =
             ExGIP.advance(recovered, @alpha, c.id)
  end

  defmodule InvalidHandler do
    @behaviour ExGIP.Governance
    @impl true
    def disclose?(_doc, _ctx), do: true
    @impl true
    def execute(r, resources, _ctx) do
      proposed = Map.put(resources, "alpha-beta-821", "claimed")

      case r["capability"] do
        "capacity.search@1.0" -> {:ok, %{"unit_refs" => []}, proposed}
        "allocation.request@1.0" -> {:ok, nil, proposed}
      end
    end
  end

  test "discard staged effects for invalid output or a read-only capability", c do
    :ok = stop_supervised(@beta)
    beta = gateway(Keyword.put(c.beta_opts, :adapter, InvalidHandler))

    query =
      Map.merge(c.r, %{
        "id" => "query",
        "capability" => "capacity.search@1.0",
        "input" => %{"pool_ref" => "generic-pool"}
      })

    for {raw, id, reason} <- [
          {JSON.encode!(query), "query", "undeclared_effect"},
          {c.raw, c.id, "invalid_output"}
        ] do
      :ok = ExGIP.put_review(beta, raw, Example.facts(@edge))
      {:ok, packet} = ExGIP.send_request(c.alpha, raw)
      {:ok, _} = ExGIP.ingest(beta, packet)
      assert {:ok, %{"status" => "admitted"}} = ExGIP.advance(beta, @alpha, id)
      assert {:ok, %{"status" => "failed", "reason" => ^reason}} = ExGIP.advance(beta, @alpha, id)
    end

    :ok = stop_supervised(@beta)
    beta = gateway(c.beta_opts)
    raw = JSON.encode!(Map.put(c.r, "id", "fresh"))
    :ok = ExGIP.put_review(beta, raw, Example.facts(@edge))
    {:ok, packet} = ExGIP.send_request(c.alpha, raw)
    {:ok, _} = ExGIP.ingest(beta, packet)
    {:ok, _} = ExGIP.advance(beta, @alpha, "fresh")
    assert {:ok, %{"status" => "completed"}} = ExGIP.advance(beta, @alpha, "fresh")
  end

  test "serialized packet verifies against an independently signed fixture" do
    vector = File.read!(Path.join(__DIR__, "vectors/detached.json")) |> JSON.decode!()
    bytes = JSON.encode!(vector["packet"])
    assert {:ok, packet} = Wire.unpack(bytes)
    assert packet.body == Example.raw(@edge, "request")
    assert Wire.digest(packet.body) == vector["request_digest"]
    assert JSON.decode!(Wire.pack(packet)) == vector["packet"]

    assert {:ok, request} =
             Wire.verify(packet, @beta, %{@alpha => Base.decode64!(vector["public_key"])})

    assert request == Example.doc(@edge, "request")
    assert {:error, :invalid_packet} = Wire.unpack(~s({"body":1,"signature":null}))
  end

  test "the caller can resume from its last contiguous observation after restart", c do
    assert {:ok, nil} = ExGIP.status(c.alpha, :outbound, @beta, c.id)
    complete(c)
    {:ok, first} = ExGIP.send_event(c.beta, @alpha, c.id, 1)
    {:ok, receipt} = ExGIP.ingest(c.alpha, Wire.pack(first))
    :ok = stop_supervised(@alpha)
    alpha = gateway(Example.options(@alpha, c.keys, Path.dirname(c.beta_opts[:database])))
    assert {:ok, ^receipt} = ExGIP.status(alpha, :outbound, @beta, c.id)

    for i <- 2..3 do
      {:ok, packet} = ExGIP.send_event(c.beta, @alpha, c.id, i)
      assert {:ok, _} = ExGIP.ingest(alpha, Wire.pack(packet))
    end

    assert {:ok, %{"status" => "completed"}} = ExGIP.status(alpha, :outbound, @beta, c.id)
  end

  test "ambiguous JSON is rejected including nested duplicate keys" do
    assert {:error, :duplicate_key} = Wire.decode(~s({"input":{"x":1,"x":2}}))
    assert {:error, :invalid_json} = Wire.decode("{}{}")
    assert {:error, :invalid_json} = Wire.decode("[]")
  end

  test "manifest rejects repeated capability identities even when descriptions differ", c do
    catalog = Contract.new(c.beta_opts[:payload_schemas])
    m = Example.doc(@edge, "manifest")
    duplicate = Map.put(hd(m["capabilities"]), "description", "A different description")

    assert_raise ArgumentError, fn ->
      Contract.capabilities!(catalog, Map.update!(m, "capabilities", &[duplicate | &1]))
    end
  end
end
