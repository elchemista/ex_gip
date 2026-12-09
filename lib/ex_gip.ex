defmodule ExGIP do
  @moduledoc """
  One local domain gateway per GenServer. Each domain owns its journal, keys,
  capability catalog, and policy adapter. Carriers use `dispatch/2` at the remote boundary.
  """
  use GenServer
  alias ExGIP.{Contract, EventRequest, Governance, Interaction, Journal, Retention, Store, Wire}

  @type identity :: String.t()
  @type document :: %{String.t() => term()}
  @type gateway :: GenServer.server()
  @type result(value) :: {:ok, value} | {:error, atom()}

  @doc "Starts a gateway with its own identity, database, trusted keys and local governance adapter."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    {registration, gateway_options} = Keyword.split(opts, [:name])
    GenServer.start_link(__MODULE__, gateway_options, registration)
  end

  @doc """
  Handles an externally received packed request or event retrieval message.
  Carrier code can return its result directly. Outcomes are separately signed
  after applying the receiver's current disclosure policy.
  """
  @spec dispatch(gateway(), binary()) :: ExGIP.Transport.response()
  def dispatch(server, bytes), do: GenServer.call(server, {:dispatch, bytes})

  @doc "Verifies a packet and records its observation. The returned document is local to this domain."
  @spec ingest(gateway(), Wire.packet() | binary()) :: result(document())
  def ingest(server, packet), do: GenServer.call(server, {:ingest, packet})

  @doc "Persists an outbound request and obtains its locally authorized signed bytes."
  @spec send_request(gateway(), binary()) :: result(Wire.packet())
  def send_request(server, raw), do: GenServer.call(server, {:send_request, raw})

  @doc "Recovers the original outbound bytes and checks disclosure again."
  @spec retry(gateway(), identity(), String.t()) :: result(Wire.packet())
  def retry(server, peer, id), do: GenServer.call(server, {:retry, peer, id})

  @doc "Reviews or executes a received proposal under current local policy."
  @spec advance(gateway(), identity(), String.t()) :: result(document())
  def advance(server, peer, id), do: GenServer.call(server, {:advance, peer, id})

  @doc "Signs a specific observation after checking the recipient's current disclosure policy."
  @spec send_event(gateway(), identity(), String.t(), pos_integer()) :: result(Wire.packet())
  def send_event(server, peer, id, seq), do: GenServer.call(server, {:send_event, peer, id, seq})

  @doc "Signs a short-lived request to retrieve a single event for a journaled outbound proposal."
  @spec event_request(gateway(), identity(), String.t(), pos_integer()) :: result(Wire.packet())
  def event_request(server, peer, id, seq),
    do: GenServer.call(server, {:event_request, peer, id, seq})

  @doc "Reads the local projection. A known outbound request has nil status until its first event."
  @spec status(gateway(), :inbound | :outbound, identity(), String.t()) ::
          result(document() | nil)
  def status(server, direction, peer, id) when direction in [:inbound, :outbound],
    do: GenServer.call(server, {:status, direction, peer, id})

  @doc """
  Returns open inbound interactions for a local worker.
  Pass the last handle under `:after` to scan the next page. Defaults to 32 entries.
  """
  @spec pending(gateway(), keyword()) :: [ExGIP.Handle.t()]
  def pending(server, opts \\ []) do
    limit = Keyword.get(opts, :limit, 32)
    cursor = Keyword.get(opts, :after)

    if not (is_integer(limit) and limit in 1..1000),
      do: raise(ArgumentError, "pending limit must be in 1..1000")

    GenServer.call(server, {:pending, cursor, limit})
  end

  @doc "Returns the configured local capability manifest, or an error for a caller-only gateway."
  @spec manifest(gateway()) :: result(document())
  def manifest(server), do: GenServer.call(server, :manifest)

  @doc "Installs a locally verified bilateral relationship or closes its generation."
  @spec put_relation(gateway(), document()) :: :ok | {:error, atom()}
  def put_relation(server, relation), do: GenServer.call(server, {:relation, relation})

  @doc "Installs a trusted decision and verified evidence scoped to exact request bytes."
  @spec put_review(gateway(), binary(), document()) :: :ok | {:error, atom()}
  def put_review(server, raw, facts), do: GenServer.call(server, {:review, raw, facts})

  @doc "Returns retained request, tombstone, event and review counts with storage estimates."
  @spec store_stats(gateway()) :: Store.stats()
  def store_stats(server), do: GenServer.call(server, :store_stats)

  @doc """
  Prunes one batch of old terminal transcripts and expired review records.
  Pass a UTC cutoff under `:before` or use the configured retention age.
  The returned count includes retired interactions. Keys remain reserved.
  """
  @spec prune(gateway(), keyword()) :: result(non_neg_integer())
  def prune(server, options \\ []), do: GenServer.call(server, {:prune, options})

  @impl true
  def init(opts) do
    schemas = Contract.new(Keyword.fetch!(opts, :payload_schemas))
    owner = Keyword.fetch!(opts, :owner)
    manifests = Keyword.fetch!(opts, :manifests)

    directory =
      Map.new(manifests, fn m -> {m["identity"]["id"], Contract.capabilities!(schemas, m)} end)

    if map_size(directory) != length(manifests),
      do: raise(ArgumentError, "duplicate manifest owner")

    adapter = Keyword.fetch!(opts, :adapter)
    Code.ensure_loaded!(adapter)

    clock = Keyword.get(opts, :clock, &DateTime.utc_now/0)
    limits = Journal.configure(Keyword.get(opts, :journal, []))
    retention = Retention.configure(Keyword.get(opts, :retention, []))

    state = %{
      schemas: schemas,
      owner: owner,
      directory: directory,
      caps: Map.get(directory, owner, %{}),
      manifest: Enum.find(manifests, &(&1["identity"]["id"] == owner)),
      adapter: adapter,
      context: opts[:context],
      peers: Keyword.fetch!(opts, :peers),
      secret: Keyword.fetch!(opts, :secret),
      clock: clock,
      limits: limits,
      retention: retention
    }

    case Store.open(opts, owner, clock) do
      {:ok, store} ->
        Retention.schedule(retention)
        {:ok, Map.put(state, :store, store)}

      {:error, reason} ->
        {:stop, {:store_unavailable, reason}}
    end
  end

  @impl true
  def handle_call(:manifest, _from, state) do
    result = if state.manifest, do: {:ok, state.manifest}, else: {:error, :unknown_manifest}
    {:reply, result, state}
  end

  @impl true
  def handle_call(message, _from, state) do
    result = Store.transaction(state.store, fn -> operation(message, state) end)
    {:reply, result, state}
  end

  defp operation({:dispatch, packet}, state), do: Interaction.dispatch(state, packet)

  defp operation({:event_request, peer, id, seq}, state),
    do: EventRequest.sign(state, peer, id, seq)

  defp operation({:ingest, packet}, state), do: Interaction.ingest(state, packet)
  defp operation({:send_request, raw}, state), do: Interaction.send_request(state, raw)
  defp operation({:retry, peer, id}, state), do: Interaction.retry(state, peer, id)
  defp operation({:advance, peer, id}, state), do: Interaction.advance(state, peer, id)

  defp operation({:send_event, peer, id, seq}, state),
    do: Interaction.send_event(state, peer, id, seq)

  defp operation({:status, :inbound, peer, id}, state),
    do: Interaction.status(state, [peer, state.owner, id])

  defp operation({:status, :outbound, peer, id}, state),
    do: Interaction.status(state, [state.owner, peer, id])

  defp operation({:relation, relation}, state), do: Governance.install_relation(state, relation)
  defp operation({:review, raw, facts}, state), do: Governance.put_review(state, raw, facts)

  defp operation({:pending, cursor, limit}, state),
    do: Store.pending(state.store, state.owner, cursor, limit)

  defp operation(:store_stats, state), do: Store.stats(state.store)

  defp operation({:prune, options}, state),
    do: Retention.prune(state.store, state.retention, state.clock.(), options)

  @impl true
  def handle_info(:prune, state) do
    {:ok, count} = Store.transaction(state.store, fn -> operation({:prune, []}, state) end)
    Retention.schedule(state.retention, count)
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # OTP may display status in a crash report. The journal and keys remain private.
  @doc false
  @impl GenServer
  def format_status(status) do
    Map.new(status, fn
      {:state, state} when is_map(state) -> {:state, Map.take(state, [:owner, :adapter])}
      {:message, _} -> {:message, :redacted}
      {:log, _} -> {:log, []}
      item -> item
    end)
  end

  @impl true
  def terminate(_, s), do: Store.close(s.store)
end
