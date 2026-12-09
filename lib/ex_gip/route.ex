defmodule ExGIP.Route do
  @moduledoc false

  alias ExGIP.{Request, Transport}

  @enforce_keys [:peer, :capability, :purpose, :relation, :transport, :ttl]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          peer: ExGIP.identity(),
          capability: String.t(),
          purpose: String.t(),
          relation: %{required(String.t()) => String.t() | pos_integer()},
          transport: Transport.t(),
          ttl: pos_integer()
        }

  @spec build!(keyword(), map(), map(), ExGIP.identity()) :: %{atom() => t()}
  def build!(routes, directory, peers, owner) do
    routes = Keyword.validate!(routes, Keyword.keys(routes) |> Enum.uniq())
    Map.new(routes, fn {name, opts} -> {name, route!(opts, name, directory, peers, owner)} end)
  end

  defp route!(opts, name, directory, peers, owner) do
    opts =
      Keyword.validate!(opts, [:peer, :capability, :purpose, :relation, :transport, ttl: 300])

    peer = peer_identity!(Keyword.fetch!(opts, :peer))

    if peer == owner or not Map.has_key?(peers, peer),
      do: raise(ArgumentError, "route #{inspect(name)} requires a trusted remote peer")

    {capability, contract} =
      capability!(Map.get(directory, peer, %{}), Keyword.fetch!(opts, :capability), name)

    ttl = Keyword.fetch!(opts, :ttl)
    unless is_integer(ttl) and ttl > 0, do: raise(ArgumentError, "route TTL must be positive")

    %__MODULE__{
      peer: peer,
      capability: capability,
      purpose: purpose!(contract["governance"]["purposes"], opts, name),
      relation: relation!(Keyword.fetch!(opts, :relation)),
      transport: transport!(Keyword.fetch!(opts, :transport)),
      ttl: ttl
    }
  end

  defp peer_identity!(peer) when is_binary(peer), do: peer

  defp peer_identity!(module) when is_atom(module) do
    with {:module, ^module} <- Code.ensure_loaded(module),
         true <- function_exported?(module, :identity, 0) do
      module.identity()
    else
      _ -> raise ArgumentError, "route peer must be a domain ID or an ExGIP.Service module"
    end
  end

  defp peer_identity!(_),
    do: raise(ArgumentError, "route peer must be a domain ID or an ExGIP.Service module")

  defp capability!(caps, ref, name) when is_binary(ref) do
    case Map.fetch(caps, ref) do
      {:ok, contract} -> {ref, contract}
      :error -> only_version!(Enum.filter(caps, fn {_ref, cap} -> cap["id"] == ref end), name)
    end
  end

  defp only_version!([match], _name), do: match

  defp only_version!([], name),
    do: raise(ArgumentError, "route #{inspect(name)} references an unpinned capability")

  defp only_version!(_, name),
    do: raise(ArgumentError, "route #{inspect(name)} must select one capability version")

  defp purpose!(purposes, opts, name) do
    case {Keyword.fetch(opts, :purpose), purposes} do
      {:error, [only]} -> only
      {{:ok, purpose}, allowed} -> explicit_purpose!(purpose, allowed, name)
      _ -> raise ArgumentError, "route #{inspect(name)} must select one capability purpose"
    end
  end

  defp explicit_purpose!(purpose, allowed, name) do
    purpose = if is_atom(purpose), do: Atom.to_string(purpose), else: purpose

    if purpose in allowed,
      do: purpose,
      else: raise(ArgumentError, "route #{inspect(name)} purpose is unadvertised")
  end

  defp relation!({id, generation}), do: relation!(%{"id" => id, "generation" => generation})

  defp relation!(%{"id" => id, "generation" => generation} = value)
       when map_size(value) == 2 and is_binary(id) and is_integer(generation) and generation > 0,
       do: value

  defp relation!(_),
    do: raise(ArgumentError, "route relation must specify an ID and positive generation")

  defp transport!({:http, options}), do: transport!({Transport.HTTP, options})
  defp transport!({:websocket, options}), do: transport!({Transport.WebSocket, options})
  defp transport!({:local, gateway}), do: transport!({Transport.Local, gateway})

  defp transport!({module, _} = transport) when is_atom(module) do
    with {:module, ^module} <- Code.ensure_loaded(module),
         true <- function_exported?(module, :exchange, 2) do
      transport
    else
      _ -> raise ArgumentError, "route carrier must implement ExGIP.Transport.exchange/2"
    end
  end

  defp transport!(_), do: raise(ArgumentError, "expected a {carrier, options} tuple")

  @spec request(t(), ExGIP.identity(), map(), DateTime.t(), keyword()) ::
          {:ok, Request.t(), :default_deadline | :explicit_deadline}
          | {:error, :invalid_submission}
  def request(route, owner, input, now, options) when is_map(input) and not is_struct(input) do
    with true <- json_value?(input),
         true <- Keyword.keyword?(options),
         {:ok, opts} <- Keyword.validate(options, [:id, :expires_at, evidence_refs: []]),
         true <- is_binary(Keyword.get(opts, :id, "")) and is_list(opts[:evidence_refs]),
         {:ok, deadline, mode} <- deadline(opts, now, route.ttl) do
      params =
        opts
        |> Keyword.take([:id, :evidence_refs])
        |> Keyword.merge(
          from: owner,
          to: route.peer,
          capability: route.capability,
          purpose: route.purpose,
          relation: route.relation,
          expires_at: deadline,
          input: input
        )

      {:ok, Request.new(params), mode}
    else
      _ -> {:error, :invalid_submission}
    end
  end

  def request(_, _, _, _, _), do: {:error, :invalid_submission}

  defp json_value?(value) when is_map(value) and not is_struct(value),
    do:
      Enum.all?(value, fn {key, member} ->
        is_binary(key) and String.valid?(key) and json_value?(member)
      end)

  defp json_value?(value) when is_list(value), do: Enum.all?(value, &json_value?/1)
  defp json_value?(value) when is_binary(value), do: String.valid?(value)
  defp json_value?(value), do: is_number(value) or is_boolean(value) or is_nil(value)

  defp deadline(opts, now, ttl) do
    case Keyword.fetch(opts, :expires_at) do
      :error -> {:ok, DateTime.add(now, ttl), :default_deadline}
      {:ok, %DateTime{} = time} -> {:ok, time, :explicit_deadline}
      {:ok, _} -> :error
    end
  end
end
