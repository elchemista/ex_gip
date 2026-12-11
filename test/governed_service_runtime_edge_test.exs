defmodule ExGIP.GovernedServiceRuntimeEdgeTest do
  use ExUnit.Case, async: true

  alias ExGIP.{Node, Service}
  alias ExGIP.Service.Runtime

  @now ~U[2031-02-01 10:00:00Z]
  @subject "tenant-a/alice"
  @input %{"title" => "Bridge"}
  @facts %{"permit" => true, "approval" => "approved"}

  defmodule Reports do
    use Service
    @behaviour ExGIP.Governance

    identity("https://runtime-edge.example")

    capability "report.submit" do
      input(%{type: "object", properties: %{title: %{type: "string"}}, required: ["title"]})

      governance do
        purpose(:report)
        relation(:reporter)
        approval(:required)
        effect(:report_recorded)
      end

      handler(:submit)
    end

    @impl true
    def disclose?(_event, :hide), do: false
    def disclose?(_event, _context), do: true

    @impl true
    def review(_proposal, _context), do: %{"permit" => true}

    defp submit(%{"input" => %{"title" => "invalid-output"}}, resources, _context),
      do: {:ok, %{"result" => self()}, Map.put(resources, "committed", true)}

    defp submit(%{"input" => %{"title" => "duplicate-output"}}, resources, _context),
      do: {:ok, %{"result" => 1, result: 2}, Map.put(resources, "committed", true)}

    defp submit(%{"input" => %{"title" => "invalid-resources"}}, resources, _context),
      do: {:ok, %{}, Map.put(resources, "committed", <<255>>)}

    defp submit(_request, resources, _context),
      do: {:ok, %{"committed" => Map.get(resources, "committed", false)}, resources}
  end

  defmodule Authorization do
    @behaviour Service.Authorization

    @impl true
    def authenticate(conn, _context), do: Map.fetch(conn.assigns, :subject)

    @impl true
    def principal(subject, _context), do: {:ok, subject}

    @impl true
    def authorize(_subject, _operation, _capability, _context), do: :ok

    @impl true
    def proposal(_subject, _capability, :missing_binding), do: {:error, :unknown_reporter}

    def proposal(_subject, _capability, context) do
      from =
        if context == :invalid_binding, do: "invalid-identity", else: "https://reporter.example"

      proposal = %{
        from: from,
        purpose: "report",
        relation: %{"id" => "reporters", "generation" => 1}
      }

      {:ok,
       if(context == :invalid_evidence,
         do: Map.put(proposal, :evidence_refs, self()),
         else: proposal
       )}
    end
  end

  test "rejects malformed or unknown submissions before transport access" do
    runtime = [service: Reports, authorization: Authorization, gateway: :missing_service_gateway]

    invalid_inputs = [
      [],
      %{"title" => self()},
      %{"title" => <<255>>},
      %{"title" => "Bridge", title: "Duplicate"}
    ]

    for input <- invalid_inputs do
      assert {:error, :invalid_request} =
               Runtime.submit(runtime, @subject, "report.submit", "1.0", input, "invalid")
    end

    assert {:error, :unknown_capability} =
             Runtime.submit(runtime, @subject, "report.submit", "2.0", @input, "unknown")

    assert {:error, :unavailable} =
             Runtime.submit(runtime, @subject, "report.submit", "1.0", @input, "unavailable")

    assert {:error, :unavailable} = Runtime.status(runtime, @subject, "unavailable")
  end

  test "a running gateway rejects another service's identity" do
    gateway =
      start_supervised!(
        {ExGIP,
         [
           owner: "https://different-gateway.example",
           secret: :crypto.strong_rand_bytes(32),
           manifests: [],
           payload_schemas: [],
           peers: %{},
           adapter: Reports
         ]}
      )

    runtime = [service: Reports, authorization: Authorization, gateway: gateway]

    assert {:error, :unavailable} =
             Runtime.submit(runtime, @subject, "report.submit", "1.0", @input, "mismatched")

    assert {:error, :unavailable} = Runtime.status(runtime, @subject, "mismatched")
  end

  test "preserves tombstone status and reports journal capacity after retirement" do
    runtime = start_reports(journal: [max_requests: 1])

    assert {:error, :unknown_request} = Runtime.put_review(runtime, @subject, "missing", @facts)

    assert {:ok, %{"status" => "awaiting_approval"}} =
             Runtime.submit(runtime, @subject, "report.submit", "1.0", @input, "one")

    assert :ok = Runtime.put_review(runtime, @subject, "one", @facts)

    assert {:ok, %{"status" => "completed"}} =
             Runtime.submit(runtime, @subject, "report.submit", "1.0", @input, "one")

    assert {:ok, 1} = ExGIP.prune(Reports, before: @now)
    assert {:error, :retired_request} = Runtime.status(runtime, @subject, "one")
    assert {:error, :retired_request} = Runtime.put_review(runtime, @subject, "one", @facts)

    assert {:error, :retired_request} =
             Runtime.submit(runtime, @subject, "report.submit", "1.0", @input, "one")

    assert {:error, :journal_full} =
             Runtime.submit(runtime, @subject, "report.submit", "1.0", @input, "two")
  end

  test "binds trusted authority and applies the gateway disclosure policy" do
    runtime = start_reports(context: :hide)

    for context <- [:missing_binding, :invalid_binding, :invalid_evidence] do
      assert {:error, :forbidden} =
               Runtime.submit(
                 Keyword.put(runtime, :context, context),
                 @subject,
                 "report.submit",
                 "1.0",
                 @input,
                 "invalid-binding"
               )
    end

    assert %{requests: 0} = ExGIP.store_stats(Reports)

    assert {:error, :forbidden} =
             Runtime.submit(runtime, @subject, "report.submit", "1.0", @input, "hidden")

    assert %{requests: 1} = ExGIP.store_stats(Reports)
    assert {:error, :forbidden} = Runtime.status(runtime, @subject, "hidden")
  end

  test "unserializable handler data is a terminal failure without changes to the resources" do
    runtime = start_reports([])
    gateway = Process.whereis(Reports)

    for {title, reason} <- [
          {"invalid-output", "invalid_output"},
          {"duplicate-output", "invalid_output"},
          {"invalid-resources", "invalid_handler_result"}
        ] do
      input = %{"title" => title}

      assert {:ok, %{"status" => "awaiting_approval"}} =
               Runtime.submit(runtime, @subject, "report.submit", "1.0", input, title)

      assert {:error, :invalid_review} =
               Runtime.put_review(runtime, @subject, title, Map.put(@facts, "note", self()))

      assert :ok = Runtime.put_review(runtime, @subject, title, @facts)

      assert {:ok, %{"status" => "failed", "reason" => ^reason}} =
               Runtime.submit(runtime, @subject, "report.submit", "1.0", input, title)
    end

    assert Process.whereis(Reports) == gateway

    assert {:ok, %{"status" => "awaiting_approval"}} =
             Runtime.submit(runtime, @subject, "report.submit", "1.0", @input, "fresh")

    assert :ok = Runtime.put_review(runtime, @subject, "fresh", @facts)

    assert {:ok, %{"status" => "completed", "output" => %{"committed" => false}}} =
             Runtime.submit(runtime, @subject, "report.submit", "1.0", @input, "fresh")
  end

  test "retains the original deadline across retries even if the configured TTL changes" do
    clock = start_supervised!({Agent, fn -> @now end})
    runtime = start_reports(clock: fn -> Agent.get(clock, & &1) end)
    extended = Keyword.put(runtime, :request_ttl, 900)

    assert {:ok, %{"status" => "awaiting_approval"}} =
             Runtime.submit(runtime, @subject, "report.submit", "1.0", @input, "short")

    assert {:ok, %{"status" => "awaiting_approval"}} =
             Runtime.submit(extended, @subject, "report.submit", "1.0", @input, "long")

    Agent.update(clock, &DateTime.add(&1, 301))

    assert {:ok, %{"status" => "expired"}} =
             Runtime.submit(extended, @subject, "report.submit", "1.0", @input, "short")

    assert :ok = Runtime.put_review(runtime, @subject, "long", @facts)

    assert {:ok, %{"status" => "completed"}} =
             Runtime.submit(runtime, @subject, "report.submit", "1.0", @input, "long")
  end

  defp start_reports(overrides) do
    opts = [secret: :crypto.strong_rand_bytes(32), clock: fn -> @now end]
    start_supervised!({Node, {Reports, Keyword.merge(opts, overrides)}})

    :ok =
      ExGIP.put_relation(Reports, %{
        "id" => "reporters",
        "kind" => "reporter",
        "state" => "active",
        "generation" => 1,
        "parties" => [Reports.identity(), "https://reporter.example"]
      })

    [service: Reports, authorization: Authorization]
  end
end
