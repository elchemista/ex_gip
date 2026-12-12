Code.require_file("../examples/domains.exs", __DIR__)

defmodule ExGIP.StorageBenchmark do
  @moduledoc false
  # Optional OTP Tools dependency, checked at runtime when profiling is requested.
  @compile {:no_warn_undefined, :cprof}

  alias ExGIP.{Client, Example}
  alias ExGIP.Transport.Local

  @alpha "https://alpha.example"
  @beta "https://beta.example"
  @edge "alpha-beta"
  @now ~U[2029-01-01 00:00:00Z]
  @backends %{"ets" => :ets, "mnesia" => :mnesia, "sqlite" => :sqlite}

  @spec run([String.t()]) :: :ok
  def run(args) do
    {opts, [], []} =
      OptionParser.parse(args,
        strict: [
          backends: :string,
          count: :integer,
          warmup: :integer,
          profile_count: :integer,
          compact: :boolean,
          hot_requests: :integer
        ]
      )

    Logger.configure(level: :warning)
    count = positive(opts, :count, 2000)
    warmup = positive(opts, :warmup, 200)
    profile_count = Keyword.get(opts, :profile_count, 0)

    selected =
      opts |> Keyword.get(:backends, "ets,mnesia,sqlite") |> String.split(",") |> Enum.uniq()

    directory = Path.join(System.tmp_dir!(), "ex-gip-bench-" <> random_suffix())
    File.mkdir!(directory)

    try do
      mnesia_dir = Path.join(directory, "mnesia")
      if "mnesia" in selected, do: setup_mnesia(mnesia_dir)

      results =
        Enum.map(selected, fn backend ->
          measure(
            Map.fetch!(@backends, backend),
            directory,
            warmup,
            count,
            profile_count,
            Keyword.take(opts, [:compact, :hot_requests])
          )
        end)

      report = %{
        elixir: System.version(),
        otp_release: System.otp_release(),
        schedulers: System.schedulers_online(),
        loaded_requests_per_backend: count,
        warmup_requests_per_backend: warmup,
        rows: results
      }

      IO.puts(JSON.encode!(report))
    after
      if "mnesia" in selected, do: Application.stop(:mnesia)
      File.rm_rf!(directory)
    end
  end

  defp setup_mnesia(path) do
    if :mnesia.system_info(:is_running) != :no do
      raise ArgumentError, "run the benchmark in a fresh BEAM with Mnesia stopped"
    end

    Application.put_env(:mnesia, :dir, String.to_charlist(path))
    :ok = :mnesia.create_schema([node()])
  end

  defp measure(backend, directory, warmup, count, profile_count, layout) do
    keys = Example.keys()
    base = Example.doc(@edge, "request")
    relation = Example.doc(@edge, "relation")
    {:ok, clock} = Agent.start_link(fn -> @now end)

    start = fn owner ->
      opts = options(backend, clock, layout)
      {:ok, gateway} = ExGIP.start_link(Example.options(owner, keys, directory, opts))
      gateway
    end

    alpha = start.(@alpha)
    beta = start.(@beta)
    client = Client.new(alpha, {Local, beta})
    :ok = ExGIP.put_relation(beta, relation)

    try do
      cold = measure_workload(client, beta, base, "warmup", warmup)
      initial = snapshot(backend, directory, alpha, beta)
      loaded = measure_workload(client, beta, base, "load", count)
      before = snapshot(backend, directory, alpha, beta)
      cleanup = prune(alpha, beta, clock, warmup + count)
      after_cleanup = snapshot(backend, directory, alpha, beta)
      checkpoint = checkpoint(backend, directory)
      profile = profile(client, beta, base, profile_count)

      %{
        backend: backend,
        compact: compact_mode(backend, beta),
        warmup: cold,
        load: loaded,
        after_warmup: initial,
        before_prune: before,
        cleanup: cleanup,
        after_prune: after_cleanup,
        checkpoint: checkpoint,
        call_profile: profile
      }
    after
      GenServer.stop(beta)
      GenServer.stop(alpha)
      Agent.stop(clock)
    end
  end

  defp options(backend, clock, layout) do
    common = [clock: fn -> Agent.get(clock, &Function.identity/1) end, retention: false]

    overrides =
      if layout[:hot_requests] == 0,
        do: Keyword.put(layout, :hot_requests, :infinity),
        else: layout

    case backend do
      :ets -> Keyword.put(common, :store, {:ets, overrides})
      :mnesia -> Keyword.put(common, :store, {:mnesia, [storage: :disc_copies] ++ overrides})
      :sqlite -> Keyword.put(common, :store, {:sqlite, Keyword.take(overrides, [:hot_requests])})
    end
  end

  defp measure_workload(client, beta, base, prefix, count) do
    rows = Enum.map(1..count, &run_request(client, beta, base, "#{prefix}-#{&1}"))
    elapsed = rows |> Enum.map(&Enum.sum/1) |> Enum.sum()

    stages =
      rows
      |> Enum.zip()
      |> Enum.map(&Tuple.to_list/1)
      |> Enum.zip(~w(review submit advance sync)a)
      |> Map.new(fn {times, stage} -> {stage, summary(times)} end)

    %{
      requests: count,
      requests_per_second: Float.round(count / elapsed * 1_000_000, 1),
      latency_us: rows |> Enum.map(&Enum.sum/1) |> summary(),
      stages_us: stages
    }
  end

  defp run_request(client, beta, base, id) do
    raw =
      base
      |> Map.merge(%{
        "id" => id,
        "capability" => "capacity.search@1.0",
        "evidence_refs" => [],
        "input" => %{"pool_ref" => "public"}
      })
      |> JSON.encode!()

    {review, :ok} = :timer.tc(fn -> ExGIP.put_review(beta, raw, %{"permit" => true}) end)
    {submit, {:ok, handle}} = :timer.tc(fn -> Client.submit(client, raw) end)

    {advance, :ok} =
      :timer.tc(fn ->
        {:ok, %{"status" => "admitted"}} = ExGIP.advance(beta, @alpha, handle.id)
        {:ok, %{"status" => "completed"}} = ExGIP.advance(beta, @alpha, handle.id)
        :ok
      end)

    {sync, {:ok, %{"status" => "completed", "sequence" => 3}}} =
      :timer.tc(fn -> Client.sync(client, handle) end)

    [review, submit, advance, sync]
  end

  defp summary(times) do
    sorted = Enum.sort(times)
    %{p50: quantile(sorted, 0.50), p95: quantile(sorted, 0.95)}
  end

  defp quantile(sorted, at), do: Enum.at(sorted, ceil(length(sorted) * at) - 1)

  defp snapshot(backend, directory, alpha, beta) do
    Enum.each([alpha, beta], &:erlang.garbage_collect/1)

    %{
      gateway_process_bytes:
        Enum.sum(for gateway <- [alpha, beta], do: elem(Process.info(gateway, :memory), 1)),
      vm_binary_bytes: :erlang.memory(:binary),
      vm_total_bytes: :erlang.memory(:total),
      store_directory_bytes: storage_size(backend, directory),
      alpha: journal_stats(backend, alpha),
      beta: journal_stats(backend, beta)
    }
  end

  defp compact_mode(:sqlite, _gateway), do: nil
  defp compact_mode(_, gateway), do: journal(gateway).compact

  defp journal_stats(:sqlite, gateway), do: ExGIP.store_stats(gateway)

  defp journal_stats(backend, gateway) do
    table = journal(gateway).location
    rows = if backend == :ets, do: :ets.info(table, :size), else: :mnesia.table_info(table, :size)
    Map.put(ExGIP.store_stats(gateway), :table_rows, rows)
  end

  # Inspect the test gateways outside the timed workload. Keep adapter
  # implementation details out of the public, logical Store counters.
  defp journal(gateway), do: elem(:sys.get_state(gateway).store, 1)

  defp storage_size(:ets, _directory), do: 0

  defp storage_size(backend, directory) do
    paths =
      case backend do
        :mnesia -> Path.wildcard(Path.join([directory, "mnesia", "**", "*"]))
        _ -> Path.wildcard(Path.join(directory, "*.sqlite3*"))
      end

    paths
    |> Stream.filter(&File.regular?/1)
    |> Enum.reduce(0, fn path, total -> total + File.stat!(path).size end)
  end

  defp prune(alpha, beta, clock, count) do
    cutoff = DateTime.add(@now, 2, :second)
    Agent.update(clock, fn _ -> cutoff end)

    batches = div(count + 999, 1000)

    {elapsed, outcomes} =
      :timer.tc(fn -> Enum.map([alpha, beta], &prune_batches(&1, cutoff, batches)) end)

    [^count, ^count] = outcomes
    %{elapsed_us: elapsed, requests_per_gateway: count}
  end

  defp prune_batches(gateway, cutoff, batches) do
    Enum.reduce(1..batches, 0, fn _, total ->
      {:ok, removed} = ExGIP.prune(gateway, before: cutoff, limit: 1000)
      total + removed
    end)
  end

  defp checkpoint(:mnesia, directory) do
    {elapsed, :dumped} = :timer.tc(&:mnesia.dump_log/0)
    %{elapsed_us: elapsed, store_directory_bytes: storage_size(:mnesia, directory)}
  end

  defp checkpoint(_, _), do: nil

  defp profile(_, _, _, count) when count <= 0, do: nil

  defp profile(client, beta, base, count) do
    profile_modules = [
      ExGIP.Wire,
      ExGIP.Contract,
      ExGIP.Governance,
      ExGIP.Interaction,
      ExGIP.EventRequest,
      Exqlite.Sqlite3,
      :mnesia,
      ExGIP.Store,
      ExGIP.Store.ETS,
      ExGIP.Store.KeyValue,
      ExGIP.Store.Mnesia,
      ExGIP.Store.SQLite
    ]

    load_profiler!()
    Enum.each(profile_modules, &:cprof.start/1)
    Enum.each(1..count, &run_request(client, beta, base, "profile-#{&1}"))
    :cprof.pause()

    try do
      {total, rows} = :cprof.analyse()

      %{
        requests: count,
        selected_calls: total,
        hot_functions:
          rows
          |> Enum.flat_map(fn {_module, _calls, entries} -> entries end)
          |> Enum.sort_by(fn {_, calls} -> calls end, :desc)
          |> Enum.take(12)
          |> Enum.map(fn {{module, name, arity}, calls} ->
            %{function: "#{inspect(module)}.#{name}/#{arity}", calls: calls}
          end)
      }
    after
      :cprof.stop()
    end
  end

  # Mix can restrict the code path to started applications. Load optional OTP Tools here.
  defp load_profiler! do
    unless Code.ensure_loaded?(:cprof) do
      tools_path = :code.root_dir() |> to_string() |> Path.join("lib/tools-*/ebin")
      [path | _] = Path.wildcard(tools_path)
      true = Code.prepend_path(path)
    end
  end

  defp random_suffix, do: Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)

  defp positive(opts, key, default) do
    case Keyword.get(opts, key, default) do
      value when is_integer(value) and value > 0 -> value
      _ -> raise ArgumentError, "#{key} must be a positive integer"
    end
  end
end

ExGIP.StorageBenchmark.run(System.argv())
