defmodule ExGIP.Service.Discovery do
  @moduledoc """
  Imports a public Service Card, its manifest and pinned payload schemas.

  Pass a deployment-trusted HTTPS origin and optionally pin `:expected_identity`.
  Discovery resolves advertised interfaces without connecting to them. It fetches
  contracts only from the trusted origin, with redirects disabled. The resulting
  bundle can be supplied to a client after configuring local peer and route trust.

  A revision published in the `x-gip-service-revision` response header must
  match across the card, manifest and every schema. The imported bundle
  includes the revision when the service supplies it.
  """

  alias ExGIP.{Contract, Wire}
  alias ExGIP.Service.Card

  @typedoc "The verified card, pinned contracts and advertised interfaces with absolute URLs."
  @type bundle :: %{
          optional(:revision) => pos_integer(),
          card: ExGIP.document(),
          manifest: ExGIP.document(),
          schemas: [ExGIP.document()],
          interfaces: [ExGIP.document()]
        }

  @typedoc "Discovery trust, transport and document limits."
  @type option ::
          {:expected_identity, ExGIP.identity()}
          | {:get,
             (String.t() -> {:ok, binary()} | {:ok, binary(), pos_integer()} | {:error, term()})}
          | {:max_document_bytes, pos_integer()}
          | {:max_schema_documents, non_neg_integer()}
          | {:timeout, pos_integer()}
          | {:transport_opts, keyword()}

  @doc """
  Fetches and validates a card and its contracts from a trusted HTTPS origin.

  The origin consists of the scheme, host and optional port. Use
  `:expected_identity` to pin the canonical GIP domain independently of the
  network address. Set `:max_document_bytes` or `:max_schema_documents` to change
  the defaults of one MiB per document and 256 schema documents.

  `:get` may supply a host-owned HTTP binding that returns raw JSON bytes. It
  receives an absolute URL on the configured origin. If it follows redirects or
  supplies credentials, the host enforces the same trust boundaries.

  Return `{:ok, bytes, revision}` from a custom binding to include revision
  metadata. If the documents have different revisions or only some report a
  revision, discovery returns `{:error, :service_revision_changed}`. Fetch a
  fresh bundle to read the new publication. If a versioned manifest or schema
  returns 404, discovery checks the Card again to detect a withdrawal during
  the fetch. Services that omit all revision markers can still be imported.
  """
  @spec fetch(String.t(), [option()]) :: {:ok, bundle()} | {:error, term()}
  def fetch(origin, opts \\ []) do
    with {:ok, origin} <- origin(origin),
         {:ok, card, revision} <- document(origin, Card.path(), opts),
         :ok <- Card.validate(card),
         :ok <- match_identity(card["id"], Keyword.get(opts, :expected_identity, card["id"])),
         {:ok, manifest} <- document_at_revision(origin, card["manifest"], revision, opts),
         :ok <- Contract.validate(Contract.new([]), Contract.core("manifest"), manifest),
         :ok <- match_identity(card["id"], manifest["identity"]["id"]),
         :ok <- match_capabilities(card, manifest),
         {:ok, schemas} <- schemas(origin, manifest, revision, opts),
         :ok <- validate_bundle(manifest, schemas) do
      interfaces = Enum.map(card["interfaces"], &resolve_interface(origin, &1))
      bundle = %{card: card, manifest: manifest, schemas: schemas, interfaces: interfaces}
      {:ok, if(revision, do: Map.put(bundle, :revision, revision), else: bundle)}
    end
  end

  defp origin(url) when is_binary(url) do
    case URI.new(url) do
      {:ok,
       %URI{
         scheme: "https",
         host: host,
         port: port,
         path: path,
         userinfo: nil,
         query: nil,
         fragment: nil
       } =
           uri}
      when is_binary(host) and host != "" and path in [nil, "/"] and port in 1..65_535 ->
        {:ok, uri}

      _ ->
        {:error, :invalid_origin}
    end
  end

  defp origin(_), do: {:error, :invalid_origin}

  defp match_identity(identity, identity), do: :ok
  defp match_identity(_, _), do: {:error, :identity_mismatch}

  defp match_capabilities(card, manifest) do
    available = MapSet.new(manifest["capabilities"], &{&1["id"], &1["version"]})
    listed = MapSet.new(card["capabilities"], &{&1["id"], &1["version"]})
    if MapSet.subset?(listed, available), do: :ok, else: {:error, :capability_mismatch}
  end

  defp schemas(origin, manifest, revision, opts) do
    refs = manifest["capabilities"] |> Enum.flat_map(&[&1["input"], &1["output"]]) |> Enum.uniq()

    if length(refs) <= Keyword.get(opts, :max_schema_documents, 256) do
      Enum.reduce_while(refs, {:ok, []}, &load_schema(origin, &1, &2, revision, opts))
    else
      {:error, :too_many_schemas}
    end
  end

  defp load_schema(origin, ref, {:ok, schemas}, revision, opts) do
    case document_at_revision(origin, ref, revision, opts) do
      {:ok, %{"$id" => ^ref} = schema} -> {:cont, {:ok, [schema | schemas]}}
      {:ok, _} -> {:halt, {:error, :schema_id_mismatch}}
      error -> {:halt, error}
    end
  end

  defp document_at_revision(origin, reference, revision, opts) do
    case document(origin, reference, opts) do
      {:ok, document, ^revision} ->
        {:ok, document}

      {:ok, _, _} ->
        {:error, :service_revision_changed}

      {:error, {:http_status, 404}} = error when not is_nil(revision) ->
        check_withdrawal(origin, revision, opts, error)

      error ->
        error
    end
  end

  defp check_withdrawal(origin, revision, opts, error) do
    with {:ok, card, current} when is_integer(current) and current != revision <-
           document(origin, Card.path(), opts),
         :ok <- Card.validate(card) do
      {:error, :service_revision_changed}
    else
      _ -> error
    end
  end

  defp validate_bundle(manifest, schemas) do
    Contract.capabilities!(Contract.new(schemas), manifest)
    :ok
  rescue
    _ in [ArgumentError, KeyError, MatchError, JSV.BuildError] -> {:error, :invalid_contract}
  end

  defp document(origin, reference, opts) do
    limit = Keyword.get(opts, :max_document_bytes, 1_048_576)
    get = Keyword.get(opts, :get, &download(&1, opts, limit))

    with {:ok, url} <- same_origin(origin, reference), do: decode_document(get.(url), limit)
  end

  defp decode_document({:ok, bytes}, limit), do: decode_document(bytes, limit, nil)

  defp decode_document({:ok, bytes, revision}, limit) when is_integer(revision) and revision > 0,
    do: decode_document(bytes, limit, revision)

  defp decode_document({:ok, _, _}, _), do: {:error, :invalid_service_revision}
  defp decode_document(result, _limit), do: result

  defp decode_document(bytes, limit, revision)
       when is_binary(bytes) and byte_size(bytes) <= limit do
    with {:ok, document} <- Wire.decode(bytes), do: {:ok, document, revision}
  end

  defp decode_document(_, _, _), do: {:error, :invalid_document}

  defp same_origin(origin, reference) do
    with {:ok, %URI{query: nil, fragment: nil, userinfo: nil} = uri} <- URI.new(reference),
         %URI{scheme: "https", userinfo: nil, host: host, port: port} = merged
         when is_binary(host) <- URI.merge(origin, uri),
         true <- {String.downcase(host), port} == {String.downcase(origin.host), origin.port} do
      {:ok, URI.to_string(merged)}
    else
      _ -> {:error, :untrusted_contract_origin}
    end
  end

  defp resolve_interface(origin, interface) do
    interface = Map.update!(interface, "url", &resolve_url(origin, &1, interface["transport"]))

    case Map.fetch(interface, "schema") do
      {:ok, schema} -> Map.put(interface, "schema", URI.to_string(URI.merge(origin, schema)))
      :error -> interface
    end
  end

  defp resolve_url(origin, url, transport) do
    merged = URI.merge(origin, url)

    if transport == "websocket" and String.starts_with?(url, "/"),
      do: URI.to_string(%{merged | scheme: "wss"}),
      else: URI.to_string(merged)
  end

  defp download(url, opts, limit) do
    timeout = Keyword.get(opts, :timeout, 5_000)
    tls = opts |> Keyword.get(:transport_opts, []) |> Keyword.put_new(:timeout, timeout)

    result =
      Req.get(
        url: url,
        headers: [{"accept", "application/json"}],
        retry: false,
        redirect: false,
        raw: true,
        finch: [
          pool_timeout: timeout,
          receive_timeout: timeout,
          request_timeout: timeout,
          conn_opts: [transport_opts: tls]
        ],
        into: fn {:data, chunk}, {request, response} ->
          if byte_size(response.body) + byte_size(chunk) > limit do
            {:halt, {request, Req.Response.put_private(response, :gip_too_large, true)}}
          else
            {:cont, {request, %{response | body: response.body <> chunk}}}
          end
        end
      )

    case result do
      {:ok, %Req.Response{status: 200} = response} ->
        if Req.Response.get_private(response, :gip_too_large),
          do: {:error, :response_too_large},
          else: response_document(response)

      {:ok, %Req.Response{status: status}} ->
        {:error, {:http_status, status}}

      {:error, reason} ->
        {:error, {:connection, reason}}
    end
  end

  defp response_document(response) do
    case Req.Response.get_header(response, "x-gip-service-revision") do
      [] ->
        {:ok, response.body}

      [<<first, _::binary>> = value] when first in ?1..?9 ->
        revision_document(response.body, value)

      _ ->
        {:error, :invalid_service_revision}
    end
  end

  defp revision_document(bytes, value) do
    case Integer.parse(value) do
      {revision, ""} -> {:ok, bytes, revision}
      _ -> {:error, :invalid_service_revision}
    end
  end
end
