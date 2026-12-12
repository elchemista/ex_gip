defmodule ExGIP.Store do
  @moduledoc """
  Transactional storage for one gateway domain.

  A callback receives a reference returned by `open/2`. ExGIP calls read, write,
  prune and statistics callbacks inside `transaction/2`. The transaction must
  expose its own writes, serialize competing writers for the same domain and
  roll back on `{:error, reason}` or exceptions. Resource changes, outcomes and
  replay protection commit together.

  Keys are the ordered triple `[sender, recipient, request_id]`. A retired
  request keeps a tombstone for that key. Adapters must return `:pruned` for
  that key so a caller cannot reactivate it with a new body or deadline.
  """

  @typedoc "The immutable request key in sender, recipient and request ID order."
  @type key :: [String.t()]
  @typedoc "A built-in or application adapter with optional adapter-specific settings."
  @type configuration :: module() | {module(), keyword()}
  @typedoc "The active adapter and its opaque reference."
  @opaque t :: {module(), term()}
  @typedoc "Retained counts and estimated bytes available from the adapter."
  @type stats :: %{
          optional(:archived_requests) => non_neg_integer(),
          optional(:archive_bytes) => non_neg_integer(),
          requests: non_neg_integer(),
          tombstones: non_neg_integer(),
          events: non_neg_integer(),
          reviews: non_neg_integer(),
          memory_bytes: non_neg_integer() | nil,
          disk_bytes: non_neg_integer() | nil
        }

  @doc "Opens a journal in the namespace of one domain. Options include the gateway clock."
  @callback open(keyword(), ExGIP.identity()) :: {:ok, term()} | {:error, term()}
  @doc "Releases this gateway's store reference."
  @callback close(term()) :: :ok | {:error, term()}
  @doc "Runs an atomic operation with read-your-writes semantics."
  @callback transaction(term(), (-> result)) :: result when result: var
  @doc "Reads the original bytes, a retained tombstone, or nil for an unused key."
  @callback request(term(), key()) :: binary() | :pruned | nil
  @doc "Binds a previously unused request key to exact bytes."
  @callback remember(term(), key(), binary()) :: :ok
  @doc "Reads one event's signed body bytes by sequence."
  @callback event(term(), key(), pos_integer()) :: binary() | nil
  @doc "Checks whether the event ID is already bound to a position for this request."
  @callback event_id?(term(), key(), String.t()) :: boolean()
  @doc "Reads the latest event body."
  @callback latest(term(), key()) :: binary() | nil
  @doc "Appends an event and updates the projection at the local observation time in Unix seconds."
  @callback append(term(), key(), ExGIP.document(), binary(), integer()) :: :ok
  @doc "Lists open inbound keys in ascending sender and request ID order, after the cursor."
  @callback pending(term(), ExGIP.identity(), ExGIP.Handle.t() | nil, pos_integer()) ::
              [ExGIP.Handle.t()]
  @doc "Reads the current local relationship document."
  @callback relation(term(), String.t()) :: binary() | nil
  @doc "Replaces the current local relationship document."
  @callback put_relation(term(), String.t(), binary()) :: :ok
  @doc "Reads local review facts bound to a request body digest."
  @callback review(term(), String.t()) :: binary() | nil
  @doc "Stores local review facts and the request's expiry in Unix seconds."
  @callback put_review(term(), String.t(), binary(), integer()) :: :ok
  @doc "Reads the current resource document, initially an empty JSON object."
  @callback resources(term()) :: binary()
  @doc "Replaces the staged resource document inside the same transaction as the outcome."
  @callback put_resources(term(), binary()) :: :ok
  @doc """
  Removes up to the supplied limit of terminal transcripts observed at or
  before the cutoff and returns their count. Keep their tombstones and remove
  any associated reviews. Also remove up to that limit of expired reviews
  with request deadlines at or before the cutoff. Keep open and uncertain
  transcripts and preserve all current resources and relationships.
  """
  @callback prune(term(), integer(), pos_integer()) :: non_neg_integer()
  @doc "Reports retained counts and storage estimates."
  @callback stats(term()) :: stats()
  @doc "Counts all bound request keys, including tombstones. Prefer a transactional counter."
  @callback request_count(term()) :: non_neg_integer()
  @doc "Counts requests with a retained body, including terminal requests awaiting pruning."
  @callback live_request_count(term()) :: non_neg_integer()
  @doc "Counts retained local reviews. Prefer a transactional counter."
  @callback review_count(term()) :: non_neg_integer()
  @doc "Lists released inbound attempts still awaiting provider confirmation."
  @callback uncertain(term(), ExGIP.identity(), ExGIP.Handle.t() | nil, pos_integer()) :: [
              ExGIP.Handle.t()
            ]
  @optional_callbacks request_count: 1, live_request_count: 1, review_count: 1, uncertain: 4

  @doc false
  @spec open(keyword(), ExGIP.identity(), (-> DateTime.t())) :: {:ok, t()} | {:error, term()}
  def open(options, owner, clock) do
    default =
      if Keyword.has_key?(options, :database),
        do: :sqlite,
        else: Application.get_env(:ex_gip, :store, :ets)

    config = Keyword.get(options, :store, default)
    {adapter, specific} = if is_tuple(config), do: config, else: {config, []}
    module = builtin(adapter)

    opts =
      Keyword.merge(Keyword.take(options, [:database]), specific) |> Keyword.put(:clock, clock)

    with {:ok, ref} <- module.open(opts, owner), do: {:ok, {module, ref}}
  end

  defp builtin(:ets), do: ExGIP.Store.ETS
  defp builtin(:mnesia), do: ExGIP.Store.Mnesia
  defp builtin(:sqlite), do: ExGIP.Store.SQLite
  defp builtin(module), do: module

  @doc false
  @spec close(t()) :: :ok | {:error, term()}
  def close({module, ref}), do: module.close(ref)

  @doc false
  @spec transaction(t(), (-> result)) :: result when result: var
  def transaction({module, ref}, fun), do: module.transaction(ref, fun)

  @doc false
  @spec request(t(), key()) :: binary() | :pruned | nil
  def request({module, ref}, key), do: module.request(ref, key)

  @doc false
  @spec remember(t(), key(), binary()) :: :ok
  def remember({module, ref}, key, raw), do: module.remember(ref, key, raw)

  @doc false
  @spec event(t(), key(), pos_integer()) :: binary() | nil
  def event({module, ref}, key, seq), do: module.event(ref, key, seq)

  @doc false
  @spec event_id?(t(), key(), String.t()) :: boolean()
  def event_id?({module, ref}, key, id), do: module.event_id?(ref, key, id)

  @doc false
  @spec latest(t(), key()) :: binary() | nil
  def latest({module, ref}, key), do: module.latest(ref, key)

  @doc false
  @spec append(t(), key(), ExGIP.document(), binary(), integer()) :: :ok
  def append({module, ref}, key, event, raw, observed_at),
    do: module.append(ref, key, event, raw, observed_at)

  @doc false
  @spec uncertain(t(), ExGIP.identity(), ExGIP.Handle.t() | nil, pos_integer()) ::
          [ExGIP.Handle.t()] | {:error, :unsupported_store}
  def uncertain({module, ref}, owner, cursor, limit) do
    if function_exported?(module, :uncertain, 4),
      do: module.uncertain(ref, owner, cursor, limit),
      else: {:error, :unsupported_store}
  end

  @doc false
  @spec pending(t(), ExGIP.identity(), ExGIP.Handle.t() | nil, pos_integer()) :: [
          ExGIP.Handle.t()
        ]
  def pending({module, ref}, owner, cursor, limit), do: module.pending(ref, owner, cursor, limit)

  @doc false
  @spec relation(t(), String.t()) :: binary() | nil
  def relation({module, ref}, id), do: module.relation(ref, id)

  @doc false
  @spec put_relation(t(), String.t(), binary()) :: :ok
  def put_relation({module, ref}, id, raw), do: module.put_relation(ref, id, raw)

  @doc false
  @spec review(t(), String.t()) :: binary() | nil
  def review({module, ref}, digest), do: module.review(ref, digest)

  @doc false
  @spec put_review(t(), String.t(), binary(), integer()) :: :ok
  def put_review({module, ref}, digest, raw, expires_at),
    do: module.put_review(ref, digest, raw, expires_at)

  @doc false
  @spec resources(t()) :: binary()
  def resources({module, ref}), do: module.resources(ref)

  @doc false
  @spec put_resources(t(), binary()) :: :ok
  def put_resources({module, ref}, raw), do: module.put_resources(ref, raw)

  @doc false
  @spec prune(t(), integer(), pos_integer()) :: non_neg_integer()
  def prune({module, ref}, before, limit), do: module.prune(ref, before, limit)

  @doc false
  @spec stats(t()) :: stats()
  def stats({module, ref}), do: module.stats(ref)

  @doc false
  @spec request_count(t()) :: non_neg_integer()
  def request_count({module, ref} = store) do
    if function_exported?(module, :request_count, 1),
      do: module.request_count(ref),
      else: stats(store).requests
  end

  @doc false
  @spec live_request_count(t()) :: non_neg_integer()
  def live_request_count({module, ref} = store) do
    if function_exported?(module, :live_request_count, 1) do
      module.live_request_count(ref)
    else
      counts = stats(store)
      counts.requests - counts.tombstones
    end
  end

  @doc false
  @spec review_count(t()) :: non_neg_integer()
  def review_count({module, ref} = store) do
    if function_exported?(module, :review_count, 1),
      do: module.review_count(ref),
      else: stats(store).reviews
  end
end
