defmodule ExGIP do
  @moduledoc """
  One local domain gateway per GenServer. Each domain owns its journal, keys,
  capability catalog, and policy adapter. Carriers use `dispatch/2` at the remote boundary.
  """
  use GenServer

  alias ExGIP.{
    Client,
    Contract,
    EventRequest,
    Governance,
    Handle,
    Interaction,
    Journal,
    Request,
    Retention,
    Route,
    Store,
    Wire
  }

  @version Mix.Project.config()[:version]

  @type identity :: String.t()
  @type document :: %{String.t() => term()}
  @type gateway :: GenServer.server()
  @type result(value) :: {:ok, value} | {:error, atom()}

  alias ExGIP.Service.{Activation, Registry, Revision}

  @doc "Returns the ExGIP package version. The GIP wire protocol is versioned independently."
  @spec version() :: String.t()
  def version, do: @version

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

  @doc false
  @spec dispatch(gateway(), binary(), :gip | :websocket) :: ExGIP.Transport.response()
  def dispatch(server, bytes, carrier), do: GenServer.call(server, {:dispatch, bytes, carrier})

  @doc false
  @spec publish_service(gateway(), Revision.t(), (-> :ok | {:error, term()})) ::
          :ok | {:error, term()}
  def publish_service(server, revision, commit) do
    GenServer.call(server, {:publish_service, revision, commit}, :infinity)
  end

  @doc "Verifies a packet and records its observation. The returned document is local to this domain."
  @spec ingest(gateway(), Wire.packet() | binary()) :: result(document())
  def ingest(server, packet), do: GenServer.call(server, {:ingest, packet})

  @doc false
  @spec ingest_event(gateway(), binary(), identity(), String.t(), pos_integer()) ::
          result(document())
  def ingest_event(server, packed, peer, id, sequence),
    do: GenServer.call(server, {:ingest_event, packed, peer, id, sequence})

  @doc false
  @spec receipt_status(gateway(), identity(), String.t(), binary()) :: result(document() | nil)
  def receipt_status(server, peer, id, digest),
    do: GenServer.call(server, {:receipt_status, peer, id, digest})

  @doc """
  Submits input through a named route. Save the returned handle to sync or retry.
  Options set an application ID, evidence references or an explicit deadline.
  With the same ID and input, a repeated submission reuses the saved deadline
  and exact bytes. Changed content under that ID yields `:id_conflict`.
  """
  @spec submit(gateway(), atom(), map(), keyword()) :: Client.result()
  def submit(server, route, input, options \\ []) do
    if Keyword.keyword?(options) do
      options = Keyword.put_new_lazy(options, :id, &Request.new_id/0)

      with {:ok, transport, handle, packet} <- prepare_submit(server, route, input, options) do
        server |> Client.new(transport) |> Client.deliver(handle, packet)
      end
    else
      {:error, :invalid_submission}
    end
  end

  defp prepare_submit(server, route, input, options) do
    GenServer.call(server, {:submit, route, input, options})
  catch
    :exit, {:timeout, _} -> {:error, {:submission_unconfirmed, options[:id]}}
  end

  @doc "Retrieves the handle for a saved request using its configured route and ID."
  @spec resume(gateway(), atom(), String.t()) :: result(Handle.t())
  def resume(server, route, id), do: GenServer.call(server, {:resume, route, id})

  @doc "Retries an interaction through its configured route using the saved proposal."
  @spec retry(gateway(), Handle.t()) :: Client.result()
  def retry(server, %Handle{} = handle) do
    with {:ok, transport, packet} <- GenServer.call(server, {:retry_route, handle}) do
      server |> Client.new(transport) |> Client.deliver(handle, packet)
    end
  end

  @doc "Fetches and verifies newly available observations using the handle's configured route."
  @spec sync(gateway(), Handle.t(), keyword()) :: Client.progress()
  def sync(server, %Handle{} = handle, options \\ []) do
    with {:ok, gateway, transport} <- GenServer.call(server, {:route_transport, handle}) do
      gateway |> Client.new(transport) |> Client.sync(handle, options)
    end
  end

  @doc "Persists an outbound request and obtains its locally authorized signed bytes."
  @spec send_request(gateway(), binary()) :: result(Wire.packet())
  def send_request(server, raw), do: GenServer.call(server, {:send_request, raw})

  @doc "Recovers the original outbound bytes and checks disclosure again."
  @spec retry(gateway(), identity(), String.t()) :: result(Wire.packet())
  def retry(server, peer, id), do: GenServer.call(server, {:retry, peer, id})

  @doc "Reviews or executes a received proposal under current local policy."
  @spec advance(gateway(), identity(), String.t()) :: result(document())
  def advance(server, peer, id), do: GenServer.call(server, {:advance, peer, id})

  @doc """
  Begins one external attempt for an admitted remote request. Only the configured
  local `:external_worker` PID may call this function. The gateway rechecks the
  grant and commits uncertainty before handing out the immutable request.
  Use the returned digest as the provider idempotency key. A lost reply requires
  a provider lookup by digest, never another dispatch.
  """
  @spec release_external(gateway(), identity(), String.t()) :: result(map())
  def release_external(server, peer, id),
    do: GenServer.call(server, {:external, {:release, peer, id}})

  @doc """
  Records confirmed provider truth for a released attempt. An unknown result must
  remain uncertain. Only the configured worker may report completion or failure.
  Repeating the same digest and confirmed result returns the retained terminal
  event without appending another event. A different result is rejected.
  """
  @spec reconcile_external(
          gateway(),
          identity(),
          String.t(),
          binary(),
          {:ok, document()} | :failed
        ) :: result(document())
  def reconcile_external(server, peer, id, digest, result),
    do: GenServer.call(server, {:external, {:resolve, peer, id, digest, result}})

  @doc "Lifetime keys, unpruned requests, reviews and remaining admission capacity."
  @spec capacity(gateway()) :: map()
  def capacity(server), do: GenServer.call(server, :capacity)

  @doc "Signs a specific observation after checking the recipient's current disclosure policy."
  @spec send_event(gateway(), identity(), String.t(), pos_integer()) :: result(Wire.packet())
  def send_event(server, peer, id, seq), do: GenServer.call(server, {:send_event, peer, id, seq})

  @doc "Signs a short-lived request to retrieve a single event for a journaled outbound proposal."
  @spec event_request(gateway(), identity(), String.t(), pos_integer()) :: result(Wire.packet())
  def event_request(server, peer, id, seq),
    do: GenServer.call(server, {:event_request, peer, id, seq})

  @doc "Reads the last verified observation for an outbound handle from the local journal."
  @spec status(gateway(), Handle.t()) :: result(document() | nil)
  def status(server, %Handle{} = handle), do: status(server, :outbound, handle.peer, handle.id)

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
  def pending(server, opts \\ []), do: page(server, :pending, opts)

  @doc """
  Pages inbound attempts requiring provider lookup, separately from pending work.
  Use `status/4` to read each request digest. Never dispatch these handles again.
  """
  @spec uncertain(gateway(), keyword()) :: [Handle.t()] | {:error, :unsupported_store}
  def uncertain(server, opts \\ []), do: page(server, :uncertain, opts)

  defp page(server, operation, opts) do
    limit = Keyword.get(opts, :limit, 32)
    cursor = Keyword.get(opts, :after)

    unless is_integer(limit) and limit in 1..1000,
      do: raise(ArgumentError, "#{operation} limit must be in 1..1000")

    unless is_nil(cursor) or valid_cursor?(cursor),
      do: raise(ArgumentError, "#{operation} cursor must be a handle with a peer and request ID")

    GenServer.call(server, {operation, cursor, limit})
  end

  defp valid_cursor?(%{peer: peer, id: id}),
    do: is_binary(peer) and peer != "" and is_binary(id) and id != ""

  defp valid_cursor?(_), do: false

  @doc "Returns the configured local capability manifest, or an error for a caller-only gateway."
  @spec manifest(gateway()) :: result(document())
  def manifest(server), do: GenServer.call(server, :manifest)

  @doc "Returns the manifest with the capabilities configured for public discovery."
  @spec published_manifest(gateway()) :: result(document())
  def published_manifest(server), do: GenServer.call(server, :published_manifest)

  @doc """
  Returns the interaction kind for a pinned capability reference.

  For the gateway's own domain, lookup includes retired and revoked versions
  retained to handle signed retries. The gateway still evaluates each request
  against its active governance. For another domain, lookup uses locally
  imported contracts. A Pulse host can use this function to implement its
  `:interaction` callback with the destination domain fixed by the connection.
  """
  @spec interaction_kind(gateway(), identity(), String.t()) :: :query | :request | nil
  def interaction_kind(server, domain, reference),
    do: GenServer.call(server, {:interaction_kind, domain, reference})

  @doc false
  @spec carrier_discovery(gateway()) :: %{
          manifest: document() | nil,
          interfaces: [ExGIP.Service.interface()] | nil,
          revision: pos_integer() | nil
        }
  def carrier_discovery(server), do: GenServer.call(server, :carrier_discovery)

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
    documents = Keyword.fetch!(opts, :payload_schemas)
    schemas = Contract.new(documents)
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
    peers = Keyword.fetch!(opts, :peers)
    routes = Route.build!(Keyword.get(opts, :routes, []), directory, peers, owner)

    manifest = Enum.find(manifests, &(&1["identity"]["id"] == owner))

    state = %{
      schemas: schemas,
      owner: owner,
      directory: directory,
      caps: Map.get(directory, owner, %{}),
      manifest: manifest,
      published_manifest: Keyword.get(opts, :published_manifest, manifest),
      external_worker: opts[:external_worker],
      adapter: adapter,
      context: opts[:context],
      peers: peers,
      routes: routes,
      secret: Keyword.fetch!(opts, :secret),
      clock: clock,
      limits: limits,
      retention: retention,
      activation: nil,
      registry: opts[:registry_server]
    }

    with {:ok, state} <- activate(state, documents, opts[:handler_registry]),
         {:ok, store} <- open_store(opts, owner, clock) do
      Retention.schedule(retention)
      if state.registry, do: Registry.gateway_ready(state.registry, self())
      {:ok, Map.put(state, :store, store)}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  defp activate(%{registry: nil} = state, _, _), do: {:ok, state}

  defp activate(state, documents, handlers) do
    with {:ok, activation} <-
           Activation.load(state.registry, handlers, documents, state.schemas) do
      {:ok, Activation.install(state, activation)}
    end
  end

  defp open_store(opts, owner, clock) do
    case Store.open(opts, owner, clock) do
      {:error, reason} ->
        {:error, {:store_unavailable, reason}}

      success ->
        success
    end
  end

  @impl true
  def handle_call(:manifest, _from, state) do
    result = if state.manifest, do: {:ok, state.manifest}, else: {:error, :unknown_manifest}
    {:reply, result, state}
  end

  def handle_call(:published_manifest, _from, state) do
    manifest = state.published_manifest
    {:reply, if(manifest, do: {:ok, manifest}, else: {:error, :unknown_manifest}), state}
  end

  def handle_call({:interaction_kind, domain, reference}, _from, state) do
    contracts = if domain == state.owner, do: state.caps, else: state.directory[domain]

    kind =
      case get_in(contracts, [reference, "interaction"]) do
        "query" -> :query
        "request" -> :request
        nil -> nil
      end

    {:reply, kind, state}
  end

  def handle_call(:carrier_discovery, _from, state) do
    revision = state.activation && state.activation.snapshot

    discovery = %{
      manifest: state.published_manifest,
      revision: revision && revision.number,
      interfaces: revision && revision.bundle.interfaces
    }

    {:reply, discovery, state}
  end

  def handle_call({:publish_service, revision, commit}, {caller, _}, state) do
    with :ok <- authorize_publication(state, caller, revision),
         {:ok, activation} <- Activation.prepare(state.activation, revision),
         :ok <- commit.() do
      {:reply, :ok, Activation.install(state, activation)}
    else
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def handle_call({:external, command}, {caller, _}, state) do
    result =
      if caller == state.external_worker do
        Store.transaction(state.store, fn -> Interaction.external(state, command) end)
      else
        {:error, :forbidden}
      end

    {:reply, result, state}
  end

  def handle_call(message, _from, state) do
    result = Store.transaction(state.store, fn -> operation(message, state) end)
    {:reply, result, state}
  end

  defp authorize_publication(%{activation: %Activation{} = activation} = state, caller, revision) do
    cond do
      GenServer.whereis(state.registry) != caller -> {:error, :forbidden}
      revision.definition.identity != state.owner -> {:error, :identity_mismatch}
      revision.number != activation.snapshot.number + 1 -> {:error, :revision_conflict}
      true -> :ok
    end
  end

  defp authorize_publication(_, _, _), do: {:error, :forbidden}

  defp operation({:dispatch, packet}, state), do: Interaction.dispatch(state, packet)

  defp operation({:dispatch, packet, carrier}, state) do
    if Activation.carrier_enabled?(state, carrier),
      do: Interaction.dispatch(state, packet),
      else: {:error, :carrier_disabled}
  end

  defp operation({:event_request, peer, id, seq}, state),
    do: EventRequest.sign(state, peer, id, seq)

  defp operation({:ingest_event, packed, peer, id, sequence}, state),
    do: Interaction.ingest_event(state, packed, peer, id, sequence)

  defp operation({:receipt_status, peer, id, digest}, state),
    do: Interaction.receipt_status(state, [state.owner, peer, id], digest)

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

  defp operation({:local_service, owner, operation}, %{owner: owner, activation: nil} = state),
    do: ExGIP.Service.Journal.operation(state, operation)

  defp operation({:local_service, _owner, _operation}, _state), do: {:error, :unavailable}

  defp operation({:local_service, owner, registry, operation}, %{owner: owner} = state) do
    with %Activation{} <- state.activation,
         pid when is_pid(pid) <- GenServer.whereis(state.registry),
         ^pid <- GenServer.whereis(registry) do
      ExGIP.Service.Journal.operation(state, operation)
    else
      _ -> {:error, :unavailable}
    end
  end

  defp operation({:local_service, _owner, _registry, _operation}, _state),
    do: {:error, :unavailable}

  defp operation({:relation, relation}, state), do: Governance.install_relation(state, relation)
  defp operation({:review, raw, facts}, state), do: Governance.put_review(state, raw, facts)

  defp operation({:uncertain, cursor, limit}, state),
    do: Store.uncertain(state.store, state.owner, cursor, limit)

  defp operation({:pending, cursor, limit}, state),
    do: Store.pending(state.store, state.owner, cursor, limit)

  defp operation({:submit, name, input, options}, state) do
    with {:ok, route} <- fetch_route(state, name),
         {:ok, request, mode} <- Route.request(route, state.owner, input, state.clock.(), options),
         {:ok, packet} <- Interaction.submit(state, request, mode) do
      {:ok, route.transport, %Handle{route: name, peer: route.peer, id: request.id}, packet}
    end
  end

  defp operation({:route_transport, handle}, state) do
    with {:ok, route} <- saved_route(state, handle), do: {:ok, self(), route.transport}
  end

  defp operation({:retry_route, handle}, state) do
    with {:ok, route} <- saved_route(state, handle),
         {:ok, packet} <- Interaction.retry(state, handle.peer, handle.id) do
      {:ok, route.transport, packet}
    end
  end

  defp operation({:resume, name, id}, state) do
    with {:ok, route} <- fetch_route(state, name),
         handle = %Handle{route: name, peer: route.peer, id: id},
         {:ok, _} <- saved_route(state, handle) do
      {:ok, handle}
    end
  end

  defp operation(:capacity, state), do: Journal.capacity(state.store, state.limits)

  defp operation(:store_stats, state), do: Store.stats(state.store)

  defp operation({:prune, options}, state),
    do: Retention.prune(state.store, state.retention, state.clock.(), options)

  defp fetch_route(state, name) do
    case Map.fetch(state.routes, name) do
      {:ok, route} -> {:ok, route}
      :error -> {:error, :unknown_route}
    end
  end

  defp saved_route(_, %Handle{id: id}) when not is_binary(id), do: {:error, :invalid_handle}

  defp saved_route(state, %Handle{peer: peer, id: id} = handle) do
    with {:ok, route} <- fetch_route(state, Map.get(handle, :route)),
         true <- route.peer == peer do
      check_route_binding(state, route, id)
    else
      false -> {:error, :route_peer_mismatch}
      error -> error
    end
  end

  defp check_route_binding(state, route, id) do
    case Store.request(state.store, [state.owner, route.peer, id]) do
      nil -> {:error, :unknown_request}
      :pruned -> {:error, :retired_request}
      original -> match_binding(route, JSON.decode!(original))
    end
  end

  defp match_binding(route, %{"capability" => ref, "purpose" => purpose, "relation" => relation}) do
    if {route.capability, route.purpose, route.relation} == {ref, purpose, relation},
      do: {:ok, route},
      else: {:error, :route_binding_changed}
  end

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
