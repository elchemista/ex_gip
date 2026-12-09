Code.require_file("domains.exs", __DIR__)

defmodule Federation do
  alias ExGIP.{Example, Wire}

  @doc "Runs a three-domain federation with separate persistent journals."
  @spec run() :: :ok
  def run do
    dir = Path.join(System.tmp_dir!(), "ex-gip-" <> Base.encode16(:crypto.strong_rand_bytes(12)))
    File.mkdir!(dir)

    try do
      keys = Example.keys()

      domains =
        Map.new(keys, fn {id, _} ->
          {:ok, pid} = ExGIP.start_link(Example.options(id, keys, dir))
          {id, pid}
        end)

      try do
        first = open(domains, "alpha-beta")
        tick(first, "needs_information")
        second = open(domains, "beta-gamma")
        :ok = ExGIP.put_review(second.receiver, second.raw, Example.facts("beta-gamma"))
        tick(second, "admitted")
        {observed, packet} = tick(second, "completed")
        # Beta's reviewer maps the verified observation to a local evidence kind.
        # The child request has its own identity, relationship and decision.
        # Synthetic pairwise identifiers established by Beta's resource registry.
        crosswalk = %{"alpha-beta-821" => "beta-gamma-821"}

        true =
          crosswalk[first.request["input"]["unit_ref"]] == second.request["input"]["unit_ref"]

        true = observed["relates_to"] == second.request["id"]

        evidence =
          Example.doc("alpha-beta", "evidence")
          |> Map.merge(%{
            "issuer" => first.request["to"],
            "content_digest" => Wire.digest(packet.body)
          })

        :ok =
          ExGIP.put_review(first.receiver, first.raw, %{
            "permit" => true,
            "approval" => "approved",
            "evidence" => [evidence]
          })

        tick(first, "admitted")
        {completed, _} = tick(first, "completed")
        {:ok, retry} = ExGIP.retry(first.caller, first.request["to"], first.request["id"])
        {:ok, :accepted} = ExGIP.dispatch(first.receiver, Wire.pack(retry))
        {^completed, _} = relay(first, completed["sequence"])
        IO.puts("Retry preserved the existing allocation at sequence #{completed["sequence"]}.")
      after
        Enum.each(domains, fn {_, pid} -> GenServer.stop(pid) end)
      end
    after
      File.rm_rf!(dir)
    end
  end

  defp open(domains, edge) do
    raw = Example.raw(edge, "request")
    r = JSON.decode!(raw)
    caller = domains[r["from"]]
    receiver = domains[r["to"]]
    :ok = ExGIP.put_relation(receiver, Example.doc(edge, "relation"))
    # Beta waits for its own evidence review of the downstream reservation.
    :ok = ExGIP.put_review(receiver, raw, Map.put(Example.facts(edge), "evidence", []))
    {:ok, packet} = ExGIP.send_request(caller, raw)
    {:ok, :accepted} = ExGIP.dispatch(receiver, Wire.pack(packet))
    ctx = %{caller: caller, receiver: receiver, request: r, raw: raw}
    relay(ctx, 1)
    ctx
  end

  defp tick(ctx, status) do
    {:ok, %{"status" => ^status, "sequence" => seq}} =
      ExGIP.advance(ctx.receiver, ctx.request["from"], ctx.request["id"])

    relay(ctx, seq)
  end

  defp relay(ctx, seq) do
    r = ctx.request
    # Beta can disclose a stored outcome only after verifying the caller's fetch.
    {:ok, fetch} = ExGIP.event_request(ctx.caller, r["to"], r["id"], seq)
    {:ok, packed} = ExGIP.dispatch(ctx.receiver, Wire.pack(fetch))
    {:ok, packet} = Wire.unpack(packed)
    {:ok, event} = ExGIP.ingest(ctx.caller, packet)
    IO.puts("#{r["id"]}  #{seq}  #{event["status"]}")
    {event, packet}
  end
end

Federation.run()
