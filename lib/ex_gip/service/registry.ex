defmodule ExGIP.Service.Registry do
  @moduledoc """
  Manages drafts and immutable publications of a runtime GIP service.

  Start this supervisor child with a seed `definition` and an application
  `authorization` policy. A saved history takes precedence over the seed.
  `open_draft/2` returns the draft ID and the current service revision. Use
  the ID to edit the draft and the revision as the precondition for
  `publish/4`. Discovery and execution continue using the active publication
  until the new definition commits.

  `ExGIP.Node` connects the registry to its gateway. The gateway serializes
  publication with request processing. Use a standalone registry when
  editing and publishing metadata without a gateway.
  """

  use GenServer

  alias ExGIP.Service.{Administration, Capability, Definition, Revision, Store}

  @type server :: GenServer.server()
  @type draft_id :: String.t()
  @type draft :: %{
          definition: Definition.t(),
          base_revision: pos_integer(),
          audit: [ExGIP.document()]
        }
  @typep definition_result :: {:ok, Definition.t()} | {:error, term()}

  @doc """
  Starts a registry from a definition and its store.

  Options include `:name`, `:store` (defaults to ETS), `:authorization` and
  `:clock`. For an embedded host policy, `:authorization` also accepts a
  trusted function with arguments `(context, action, definition)`. The
  optional `:validate` function checks each fully compiled revision before
  publication or restoration.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(options) do
    GenServer.start_link(__MODULE__, options, Keyword.take(options, [:name]))
  end

  @doc "Returns the active service definition."
  @spec get(server()) :: Definition.t()
  def get(registry), do: snapshot(registry).definition

  @doc "Returns one active publication with all of its discovery projections."
  @spec snapshot(server()) :: Revision.t()
  def snapshot(registry), do: call(registry, :snapshot)

  @doc "Returns the published revisions in ascending order."
  @spec history(server()) :: [Revision.t()]
  def history(registry), do: call(registry, :history)

  @doc "Returns a particular publication, including its audit and retained definition."
  @spec revision(server(), pos_integer()) :: {:ok, Revision.t()} | {:error, :unknown_revision}
  def revision(registry, number), do: call(registry, {:revision, number})

  @doc "Returns the host's runtime gateway reference, or nil for a standalone registry."
  @spec gateway(server()) :: GenServer.server() | nil
  def gateway(registry), do: call(registry, :gateway)

  @doc false
  @spec gateway_ready(server(), pid()) :: :ok
  def gateway_ready(registry, gateway), do: GenServer.cast(registry, {:gateway_ready, gateway})

  @doc "Returns all capabilities from the active definition in reference order."
  @spec list_capabilities(server()) :: [Capability.t()]
  def list_capabilities(registry) do
    registry
    |> get()
    |> Map.fetch!(:capabilities)
    |> Map.values()
    |> Enum.sort_by(&Capability.reference/1)
  end

  @doc "Opens a draft based on the active publication and returns its ID and base revision."
  @spec open_draft(server(), term()) :: {:ok, draft_id(), pos_integer()} | {:error, term()}
  def open_draft(registry, context), do: call(registry, {:open_draft, context})

  @doc "Returns an authorized draft and its edit audit in chronological order."
  @spec get_draft(server(), draft_id(), term()) :: {:ok, draft()} | {:error, term()}
  def get_draft(registry, id, context), do: call(registry, {:get_draft, id, context})

  @doc "Adds a capability to the draft."
  @spec add_capability(server(), draft_id(), Capability.t(), term()) ::
          :ok | {:error, term()}
  def add_capability(registry, id, %Capability{} = capability, context) do
    details = %{"capability" => Capability.reference(capability)}

    change(
      registry,
      id,
      context,
      :add_capability,
      details,
      &Definition.put_capability(&1, capability)
    )
  end

  @doc "Merges a package of capabilities into a draft if every capability can be added."
  @spec include_capabilities(server(), draft_id(), [Capability.t() | map()], term()) ::
          :ok | {:error, term()}
  def include_capabilities(registry, id, capabilities, context) when is_list(capabilities) do
    change(
      registry,
      id,
      context,
      :include_capabilities,
      %{"count" => length(capabilities)},
      &include(&1, capabilities)
    )
  end

  @doc "Edits one capability in the draft. Publication validates contract-version changes."
  @spec update_capability(server(), draft_id(), String.t(), map() | keyword(), term()) ::
          :ok | {:error, term()}
  def update_capability(registry, id, reference, changes, context) do
    update(registry, id, reference, changes, context, :update_capability)
  end

  @doc "Makes a capability available to new or pending requests from the next publication."
  @spec enable_capability(server(), draft_id(), String.t(), term()) :: :ok | {:error, term()}
  def enable_capability(registry, id, reference, context) do
    update(registry, id, reference, %{status: :active}, context, :enable_capability)
  end

  @doc "Revokes a capability in the next publication, including for effects still pending."
  @spec disable_capability(server(), draft_id(), String.t(), term()) :: :ok | {:error, term()}
  def disable_capability(registry, id, reference, context) do
    update(registry, id, reference, %{status: :disabled}, context, :disable_capability)
  end

  @doc "Removes a capability from new discovery and submissions while retaining its contract."
  @spec retire_capability(server(), draft_id(), String.t(), term()) :: :ok | {:error, term()}
  def retire_capability(registry, id, reference, context) do
    update(registry, id, reference, %{status: :retired}, context, :retire_capability)
  end

  @doc "Replaces the data of a draft, keeping its identity, base revision, and audit."
  @spec replace_definition(server(), draft_id(), Definition.t(), term()) :: :ok | {:error, term()}
  def replace_definition(registry, id, %Definition{} = replacement, context) do
    change(registry, id, context, :replace_definition, %{}, fn _ ->
      Definition.from_map(Map.from_struct(replacement))
    end)
  end

  @doc "Replaces the list of interface declarations in a draft."
  @spec set_interfaces(server(), draft_id(), [ExGIP.document()], term()) :: :ok | {:error, term()}
  def set_interfaces(registry, id, interfaces, context) do
    change(registry, id, context, :set_interfaces, %{}, fn definition ->
      definition
      |> Definition.to_map()
      |> Map.put("interfaces", interfaces)
      |> Definition.from_map()
    end)
  end

  @doc "Atomically publishes a validated draft if its base and expected revisions are current."
  @spec publish(server(), draft_id(), term(), keyword()) :: {:ok, Revision.t()} | {:error, term()}
  def publish(registry, id, context, options) do
    call(registry, {:publish, id, context, Keyword.get(options, :expected_revision)})
  end

  @doc """
  Publishes a previous definition as a new revision. Current revocations are
  carried forward. Use a separate authorized edit to re-enable a revoked
  version.
  """
  @spec rollback(server(), pos_integer(), term(), keyword()) ::
          {:ok, Revision.t()} | {:error, term()}
  def rollback(registry, number, context, options) do
    call(registry, {:rollback, number, context, Keyword.get(options, :expected_revision)})
  end

  @impl GenServer
  def init(options) do
    with %Definition{} = seed <- Keyword.fetch!(options, :definition),
         {:ok, seed} <- Definition.from_map(Map.from_struct(seed)),
         {:ok, state} <- load(initial_state(options, seed), seed) do
      {:ok, state}
    else
      {:error, reason} -> {:stop, reason}
      _ -> {:stop, :invalid_definition}
    end
  end

  defp initial_state(options, seed) do
    %{
      gateway: Keyword.get(options, :gateway),
      ready_gateway: nil,
      store: Store.configure(Keyword.get(options, :store, Store.ETS)),
      clock: Keyword.get(options, :clock, &DateTime.utc_now/0),
      authorization: Keyword.get(options, :authorization),
      validate: Keyword.get(options, :validate, fn _ -> :ok end),
      identity: seed.identity,
      contracts: %{},
      drafts: %{},
      history: []
    }
  end

  @impl GenServer
  def handle_call(:snapshot, _from, state), do: {:reply, active(state), state}
  def handle_call(:history, _from, state), do: {:reply, Enum.reverse(state.history), state}
  def handle_call(:gateway, _from, state), do: {:reply, state.gateway, state}

  def handle_call({:revision, number}, _from, state),
    do: {:reply, find_revision(state, number), state}

  def handle_call({:open_draft, context}, _from, state) do
    %Revision{definition: definition, number: base} = active(state)

    case authorize(state, context, :open_draft, definition) do
      {:ok, actor} ->
        id = Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)
        audit = [event(state, :open_draft, actor, %{})]
        draft = %{definition: definition, base_revision: base, audit: audit}
        {:reply, {:ok, id, base}, put_in(state.drafts[id], draft)}

      {:error, _} = error ->
        {:reply, error, state}
    end
  end

  def handle_call({:get_draft, id, context}, _from, state) do
    result =
      with {:ok, draft, _actor} <- checked_draft(state, id, context, :read_draft) do
        {:ok, %{draft | audit: Enum.reverse(draft.audit)}}
      end

    {:reply, result, state}
  end

  def handle_call({:change, id, context, action, details, mutate}, _from, state) do
    with {:ok, draft, actor} <- checked_draft(state, id, context, action),
         {:ok, changed} <- mutate.(draft.definition),
         :ok <- check_identity(state, changed) do
      changed = %{changed | revision: draft.base_revision}

      draft = %{
        draft
        | definition: changed,
          audit: [event(state, action, actor, details) | draft.audit]
      }

      {:reply, :ok, put_in(state.drafts[id], draft)}
    else
      error -> {:reply, error, state}
    end
  end

  def handle_call({:publish, id, context, expected}, _from, state) do
    with {:ok, draft} <- fetch_draft(state, id),
         :ok <- check_expected(state, expected),
         :ok <- check_base(draft, expected),
         details = %{"draft" => id, "events" => Enum.reverse(draft.audit)},
         {:ok, revision, state} <- publish(state, draft.definition, context, :publish, details) do
      {:reply, {:ok, revision}, update_in(state.drafts, &Map.delete(&1, id))}
    else
      error -> {:reply, error, state}
    end
  end

  def handle_call({:rollback, number, context, expected}, _from, state) do
    with {:ok, revision} <- find_revision(state, number),
         :ok <- check_expected(state, expected),
         definition = restore(revision.definition, active(state).definition),
         {:ok, revision, state} <-
           publish(state, definition, context, :rollback, %{"source_revision" => number}) do
      {:reply, {:ok, revision}, state}
    else
      error -> {:reply, error, state}
    end
  end

  @impl GenServer
  def handle_cast({:gateway_ready, gateway}, state) do
    {:noreply, %{state | ready_gateway: gateway}}
  end

  @spec change(
          server(),
          draft_id(),
          term(),
          Administration.action(),
          ExGIP.document(),
          (Definition.t() -> definition_result())
        ) :: :ok | {:error, term()}
  defp change(registry, id, context, action, details, mutate) do
    call(registry, {:change, id, context, action, details, mutate})
  end

  defp update(registry, id, reference, changes, context, action) do
    change(registry, id, context, action, %{"capability" => reference}, fn definition ->
      Definition.update_capability(definition, reference, changes)
    end)
  end

  defp include(definition, capabilities) do
    Enum.reduce_while(capabilities, {:ok, definition}, fn capability, {:ok, current} ->
      case Definition.put_capability(current, capability) do
        {:ok, updated} -> {:cont, {:ok, updated}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  # Registry and gateway own the write from validation until activation.
  defp call(registry, request), do: GenServer.call(registry, request, :infinity)

  defp load(state, seed) do
    case Store.load(state.store, state.identity) do
      {:ok, []} -> bootstrap(state, seed)
      {:ok, documents} -> replay(state, documents)
      {:error, _} = error -> error
    end
  end

  defp bootstrap(state, seed) do
    audit = event(state, :bootstrap, "system", %{})

    with {:ok, revision} <- Revision.build(%{seed | revision: 1}, audit),
         {:ok, next} <- check_publication(state, revision),
         :ok <- save(state, 0, revision) do
      {:ok, next}
    else
      {:error, {:revision_conflict, _}} -> load(state, seed)
      {:error, _} = error -> error
    end
  end

  defp replay(state, documents) do
    Enum.reduce_while(documents, {:ok, state}, fn document, {:ok, state} ->
      with {:ok, revision} <- Revision.from_document(document),
           {:ok, next} <- check_publication(state, revision) do
        {:cont, {:ok, next}}
      else
        error -> {:halt, error}
      end
    end)
  end

  defp publish(state, definition, context, action, details) do
    active = active(state)
    definition = carry_revocations(definition, active.definition, details["events"] || [])
    definition = %{definition | revision: active.number + 1}

    with {:ok, actor} <- authorize(state, context, action, definition),
         {:ok, revision} <- Revision.build(definition, event(state, action, actor, details)),
         {:ok, next} <- check_publication(state, revision),
         :ok <- activate(state, active.number, revision) do
      {:ok, revision, next}
    end
  end

  defp activate(%{gateway: nil} = state, expected, revision), do: save(state, expected, revision)

  defp activate(state, expected, revision) do
    gateway = GenServer.whereis(state.gateway)

    if is_pid(gateway) and gateway == state.ready_gateway do
      %{store: store, identity: identity} = state
      document = Revision.to_document(revision)

      ExGIP.publish_service(gateway, revision, fn ->
        Store.commit(store, identity, expected, document)
      end)
    else
      {:error, :gateway_unavailable}
    end
  end

  defp save(state, expected, revision) do
    Store.commit(state.store, state.identity, expected, Revision.to_document(revision))
  end

  defp check_publication(state, revision) do
    with :ok <- check_identity(state, revision.definition),
         :ok <- check_number(state, revision.number),
         {:ok, contracts} <- check_contracts(state.contracts, revision.definition.capabilities),
         :ok <- validate_revision(state.validate, revision) do
      {:ok, %{state | history: [revision | state.history], contracts: contracts}}
    end
  end

  defp check_contracts(history, capabilities) do
    Enum.reduce_while(capabilities, {:ok, history}, fn
      {_ref, %Capability{status: :draft}}, {:ok, contracts} ->
        {:cont, {:ok, contracts}}

      {ref, capability}, {:ok, contracts} ->
        contract = Capability.contract(capability)

        case Map.fetch(contracts, ref) do
          :error -> {:cont, {:ok, Map.put(contracts, ref, contract)}}
          {:ok, ^contract} -> {:cont, {:ok, contracts}}
          {:ok, _} -> {:halt, {:error, {:contract_version_required, ref}}}
        end
    end)
  end

  # A separate authorization decision must clear a revocation.
  defp carry_revocations(definition, current, events) do
    enabled =
      for %{"action" => "enable_capability", "capability" => ref} <- events,
          into: MapSet.new(),
          do: ref

    capabilities =
      Enum.reduce(disabled(current), definition.capabilities, fn {ref, revoked}, capabilities ->
        if MapSet.member?(enabled, ref) and match?(%{status: :active}, capabilities[ref]),
          do: capabilities,
          else: Map.update(capabilities, ref, revoked, &%{&1 | status: :disabled})
      end)

    %{definition | capabilities: capabilities}
  end

  defp restore(definition, current) do
    %{definition | capabilities: Map.merge(definition.capabilities, Map.new(disabled(current)))}
  end

  defp disabled(definition) do
    Enum.filter(definition.capabilities, fn {_ref, capability} ->
      capability.status == :disabled
    end)
  end

  defp checked_draft(state, id, context, action) do
    with {:ok, draft} <- fetch_draft(state, id),
         {:ok, actor} <- authorize(state, context, action, draft.definition) do
      {:ok, draft, actor}
    end
  end

  defp fetch_draft(state, id) do
    case Map.fetch(state.drafts, id) do
      {:ok, _} = found -> found
      :error -> {:error, :unknown_draft}
    end
  end

  defp authorize(state, context, action, definition) do
    decision =
      case state.authorization do
        nil -> {:error, :administration_denied}
        fun when is_function(fun, 3) -> fun.(context, action, definition)
        {module, options} -> module.authorize(context, action, definition, options)
      end

    case decision do
      {:ok, actor} when is_binary(actor) and byte_size(actor) > 0 ->
        if String.valid?(actor), do: decision, else: {:error, :invalid_actor_id}

      {:error, _} = error ->
        error

      _ ->
        {:error, :invalid_administration_decision}
    end
  rescue
    _ -> {:error, :invalid_administration_decision}
  end

  defp validate_revision(validate, revision) do
    case validate.(revision) do
      :ok -> :ok
      {:error, _} = error -> error
      _ -> {:error, :invalid_revision_validation}
    end
  rescue
    _ -> {:error, :invalid_revision_validation}
  end

  defp event(state, action, actor, details) do
    Map.merge(details, %{
      "action" => Atom.to_string(action),
      "actor" => actor,
      "at" => state.clock.() |> DateTime.to_iso8601()
    })
  end

  defp active(state), do: hd(state.history)

  defp find_revision(state, number) do
    case Enum.find(state.history, &(&1.number == number)) do
      nil -> {:error, :unknown_revision}
      revision -> {:ok, revision}
    end
  end

  defp check_identity(%{identity: identity}, %Definition{identity: identity}), do: :ok
  defp check_identity(_state, _definition), do: {:error, :service_identity_changed}

  defp check_number(%{history: []}, 1), do: :ok
  defp check_number(%{history: [%Revision{number: n} | _]}, next) when next == n + 1, do: :ok
  defp check_number(_state, _number), do: {:error, :invalid_revision_number}

  defp check_expected(_state, nil), do: {:error, :expected_revision_required}

  defp check_expected(state, expected) when is_integer(expected) and expected > 0 do
    actual = active(state).number
    if expected == actual, do: :ok, else: {:error, {:revision_conflict, actual}}
  end

  defp check_expected(_state, _expected), do: {:error, :invalid_expected_revision}

  defp check_base(%{base_revision: expected}, expected), do: :ok
  defp check_base(_draft, _expected), do: {:error, :draft_base_changed}
end
