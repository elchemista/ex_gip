defmodule ExGIP.ConformanceTest do
  use ExUnit.Case, async: true
  alias ExGIP.{Contract, Example, Wire}
  @edge "alpha-beta"
  @alpha "https://alpha.example"
  @beta "https://beta.example"

  defp set_value(_doc, [], value), do: value

  defp set_value(doc, [key | tail], value) when is_list(doc) do
    List.update_at(doc, String.to_integer(key), &set_value(&1, tail, value))
  end

  defp set_value(doc, [key | tail], value),
    do: Map.put(doc, key, set_value(doc[key], tail, value))

  @structures File.read!(Path.join(__DIR__, "vectors/structure.json")) |> JSON.decode!()
  test "schema implementation agrees with every structural vector" do
    catalog = Contract.new([])

    for v <- @structures do
      path = String.replace_prefix(v["document"], "examples/", "")
      doc = File.read!(Path.join([__DIR__, "../examples/data", path])) |> JSON.decode!()

      doc =
        Enum.reduce(v["set"], doc, fn {pointer, value}, d ->
          set_value(d, String.split(pointer, "/", trim: true), value)
        end)

      assert Contract.validate(catalog, Contract.core(v["schema"]), doc) == :ok == v["valid"],
             v["name"]
    end
  end

  @vectors File.read!(Path.join(__DIR__, "vectors/interactions.json")) |> JSON.decode!()
  for v <- @vectors do
    @tag tmp_dir: System.pid()
    test v["name"], %{tmp_dir: dir} do
      run_vector(unquote(Macro.escape(v)), dir)
    end
  end

  defp run_vector(v, dir) do
    keys = Example.keys()
    {:ok, clock} = Agent.start_link(fn -> ~U[2029-01-01 00:00:00Z] end)
    opts = Example.options(@beta, keys, dir, clock: fn -> Agent.get(clock, & &1) end)
    server = start_supervised!({ExGIP, opts})
    req = Map.merge(Example.doc(@edge, "request"), Map.get(v, "patch", %{}))
    raw = JSON.encode!(req)
    ctx = %{server: server, r: req, raw: raw, secret: elem(keys[@alpha], 1), clock: clock}
    :ok = ExGIP.put_relation(server, Example.doc(@edge, "relation"))

    if ExGIP.Contract.validate(ExGIP.Contract.new([]), Contract.core("request"), req) == :ok and
         req["to"] == @beta do
      :ok = review(ctx, %{})
    end

    assert Enum.map(v["steps"], &render(step(&1, ctx))) == v["expect"]
    Agent.stop(clock)
  end

  defp step("receive", c), do: ExGIP.ingest(c.server, Wire.sign(c.raw, c.secret))

  defp step("tamper", c),
    do: ExGIP.ingest(c.server, %{Wire.sign(c.raw, c.secret) | body: c.raw <> " "})

  defp step("conflict", c), do: ExGIP.ingest(c.server, Wire.sign(c.raw <> " ", c.secret))
  defp step("advance", c), do: ExGIP.advance(c.server, @alpha, c.r["id"])
  defp step("deadline", c), do: Agent.update(c.clock, fn _ -> ~U[2030-06-01 12:00:00Z] end)

  defp step("close", c),
    do: ExGIP.put_relation(c.server, Map.put(Example.doc(@edge, "relation"), "state", "closed"))

  defp step("reopen", c),
    do: ExGIP.put_relation(c.server, Map.put(Example.doc(@edge, "relation"), "generation", 4))

  defp step("stale_confirm", c), do: ExGIP.put_relation(c.server, Example.doc(@edge, "relation"))
  defp step("deny", c), do: review(c, %{"permit" => false})
  defp step("approve", c), do: review(c, %{})
  defp step("wait", c), do: review(c, %{"approval" => "pending"})
  defp step("alternative", c), do: review(c, %{"alternative" => true})
  defp step("deny_approval", c), do: review(c, %{"approval" => "denied"})
  defp step("unverify", c), do: review(c, %{"evidence" => []})

  defp review(c, change),
    do: ExGIP.put_review(c.server, c.raw, Map.merge(Example.facts(@edge), change))

  defp render(:ok), do: "ok"
  defp render({:error, reason}), do: "error:" <> Atom.to_string(reason)
  defp render({:ok, %{"status" => status, "reason" => reason}}), do: status <> ":" <> reason
  defp render({:ok, %{"status" => status}}), do: status
end
