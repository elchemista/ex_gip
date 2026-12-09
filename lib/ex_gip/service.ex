defmodule ExGIP.Service do
  @moduledoc """
  Declares a domain's public contracts in Elixir. Each capability supplies its
  input and output JSON Schemas and its advertised governance requirements.

      defmodule Beta.Service do
        use ExGIP.Service

        identity "https://beta.example", name: "Beta"

        capability "capacity.search" do
          version "1.0"
          interaction :query
          input Beta.Schemas.Search
          output %{type: "object"}

          governance do
            purpose :capacity_planning
            relation :resource_partner
          end

          handler :search
        end

        defp search(_request, resources, _context) do
          {:ok, %{"units" => []}, resources}
        end
      end

  The endpoint defaults to the identity's `/gip` URL. A custom binding can
  publish an absolute URI for its own carrier. Capabilities default to
  version `1.0`, interaction `:request` and approval `:none`. Use `:purposes`
  for several allowed purposes. A service-level `governance` block supplies
  defaults that each capability can override. Handler functions receive
  the verified request, staged resources and the configured local context.
  An identity without capabilities acts as a caller.
  """

  alias ExGIP.{Contract, Wire}

  @draft "https://json-schema.org/draft/2020-12/schema"
  @service_options [
    :id,
    :name,
    type: :service,
    endpoint: nil,
    binding: "gip.detached.v1",
    profile: "local"
  ]
  @identity_options [:name, :type]
  @governance_fields [:purpose, :purposes, :relation, :approval, :effect, :effects, :evidence]
  @capability_fields [:input, :output, :version, :description, :interaction, :handler]
  @capability_options [
    :purpose,
    :purposes,
    :relation,
    :input,
    version: "1.0",
    description: nil,
    output: %{type: "object"},
    interaction: :request,
    handler: nil,
    approval: :none,
    effects: [],
    evidence: []
  ]

  @doc "Returns the canonical domain ID declared by the service."
  @callback identity() :: String.t()
  @doc "Returns the manifest to publish when this domain offers capabilities."
  @callback manifest() :: ExGIP.document() | nil
  @doc "Returns the declared payload schemas with absolute, versioned IDs."
  @callback schemas() :: [ExGIP.document()]

  @doc false
  defmacro __using__(options) do
    quote do
      @behaviour ExGIP.Service
      import ExGIP.Service,
        only: [capability: 2, identity: 1, identity: 2, endpoint: 1, governance: 1]

      @before_compile ExGIP.Service
      Module.register_attribute(__MODULE__, :ex_gip_capabilities, accumulate: true)
      Module.register_attribute(__MODULE__, :ex_gip_declarations, accumulate: true)
      @ex_gip_service_options unquote(options)
    end
  end

  @doc "Declares the public domain ID and optional name and type."
  defmacro identity(id, options \\ []) do
    quote do
      @ex_gip_declarations {:identity, unquote(id), unquote(options)}
    end
  end

  @doc "Declares the published endpoint URL."
  defmacro endpoint(url) do
    quote do
      @ex_gip_declarations {:endpoint, unquote(url)}
    end
  end

  @doc "Sets the default governance fields for capabilities in this service."
  defmacro governance(do: block) do
    fields = governance_fields(block, __CALLER__)

    quote do
      @ex_gip_declarations {:governance, unquote(fields)}
    end
  end

  @doc """
  Declares a capability and its JSON Schemas. Accepts literal schemas, schema
  provider modules and ordinary Elixir expressions evaluated at compilation.
  A `handler` names a public or private function of arity three.
  """
  defmacro capability(id, options) do
    line = __CALLER__.line

    options =
      case options do
        [do: block] -> capability_fields(block, __CALLER__)
        options -> options
      end

    quote do
      @ex_gip_capabilities {unquote(id), unquote(options), unquote(line)}
    end
  end

  defp capability_fields(block, environment) do
    block
    |> expressions()
    |> Enum.flat_map(fn
      {:governance, _, [[do: body]]} -> governance_fields(body, environment)
      field -> [declaration_field(field, @capability_fields, environment)]
    end)
  end

  defp governance_fields(block, environment) do
    block
    |> expressions()
    |> Enum.map(&declaration_field(&1, @governance_fields, environment))
    |> collect_fields(:effect, :effects)
    |> collect_fields(:purpose, :purposes)
  end

  defp expressions({:__block__, _, lines}), do: lines
  defp expressions(nil), do: []
  defp expressions(one), do: [one]

  defp declaration_field({field, _, [value]} = expression, allowed, environment) do
    if field in allowed,
      do: {field, value},
      else: invalid_declaration(environment, expression)
  end

  defp declaration_field(expression, _allowed, environment),
    do: invalid_declaration(environment, expression)

  defp invalid_declaration(environment, expression) do
    raise CompileError,
      file: environment.file,
      line: environment.line,
      description: "unknown GIP declaration #{Macro.to_string(expression)}"
  end

  defp collect_fields(fields, singular, plural) do
    case Keyword.pop_values(fields, singular) do
      {[], rest} -> rest
      {values, rest} -> [{plural, values} | rest]
    end
  end

  @doc false
  defmacro __before_compile__(environment) do
    owner = environment.module
    options = Module.get_attribute(owner, :ex_gip_service_options)
    definitions = Module.get_attribute(owner, :ex_gip_capabilities) |> Enum.reverse()
    declarations = Module.get_attribute(owner, :ex_gip_declarations)

    {identity, manifest, schemas, handlers} =
      compile_service(environment, options, definitions, declarations)

    quote do
      @doc "Returns this service's declared domain ID."
      @impl ExGIP.Service
      @spec identity() :: String.t()
      def identity, do: unquote(identity)

      @doc "Returns the declared capability manifest, or nil for a caller-only service."
      @impl ExGIP.Service
      @spec manifest() :: ExGIP.document() | nil
      def manifest, do: unquote(Macro.escape(manifest))

      @doc "Returns the payload schemas declared by this service."
      @impl ExGIP.Service
      @spec schemas() :: [ExGIP.document()]
      def schemas, do: unquote(Macro.escape(schemas))

      unquote_splicing(handlers)
    end
  end

  @doc false
  @spec schema_path(String.t(), String.t(), :input | :output) :: String.t()
  def schema_path(id, version, direction) do
    Path.join(["schemas", segment(id), segment(version), "#{direction}.schema.json"])
  end

  defp segment(value) do
    safe = Regex.match?(~r/\A[a-z0-9._-]{1,120}\z/, value)
    reserved = Regex.match?(~r/\A(?:aux|con|nul|prn|com[0-9]|lpt[0-9])(?:\.|\z)/, value)

    if safe and not reserved and not String.ends_with?(value, "."),
      do: value,
      else: "~" <> Wire.digest(value)
  end

  defp compile_service(environment, options, definitions, declarations) do
    {options, defaults} = service_settings(options, declarations)
    id = Keyword.fetch!(options, :id)

    name =
      Keyword.get_lazy(options, :name, fn -> Module.split(environment.module) |> List.last() end)

    identity = %{"id" => id, "type" => enum_value(options[:type]), "name" => name}
    core = Contract.new([])
    validate!(core, "identity", identity, "domain identity")

    compiled = Enum.map(definitions, &compile_capability(environment, core, id, defaults, &1))
    capabilities = Enum.map(compiled, fn {capability, _, _} -> capability end)
    schemas = Enum.flat_map(compiled, fn {_, schemas, _} -> schemas end)
    manifest = build_manifest(identity, capabilities, options)
    validate_manifest!(manifest, schemas)

    handlers = for {capability, _, handler} <- compiled, handler != nil, do: {capability, handler}
    {id, manifest, schemas, handler_clauses(environment.module, manifest, handlers)}
  rescue
    error in [ArgumentError, KeyError, JSV.BuildError] ->
      declaration_error(environment, environment.line, error)
  end

  defp service_settings(options, declarations) do
    settings =
      Enum.map(declarations, fn
        {:identity, id, fields} ->
          {:identity, [id: id] ++ Keyword.validate!(fields, @identity_options)}

        {field, value} ->
          {field, value}
      end)
      |> Keyword.validate!([:identity, :endpoint, governance: []])

    identity = Keyword.get(settings, :identity, [])
    endpoint = Keyword.take(settings, [:endpoint])
    options = Keyword.validate!(options ++ identity ++ endpoint, @service_options)
    defaults = Keyword.validate!(settings[:governance], @governance_fields -- [:effect])
    {options, defaults}
  end

  defp compile_capability(environment, core, owner, defaults, {id, options, line}) do
    override = Keyword.take(options, [:purpose, :purposes])

    defaults =
      if override == [], do: defaults, else: Keyword.drop(defaults, [:purpose, :purposes])

    options = Keyword.merge(defaults, Keyword.validate!(options, option_names()))
    options = Keyword.validate!(options, @capability_options)
    version = Keyword.fetch!(options, :version)

    unless is_binary(id) and is_binary(version),
      do: raise(ArgumentError, "capability ID and version must be strings")

    input_id = owner <> "/" <> schema_path(id, version, :input)
    output_id = owner <> "/" <> schema_path(id, version, :output)

    capability = %{
      "id" => id,
      "version" => version,
      "description" => options[:description] || id,
      "interaction" => enum_value(options[:interaction]),
      "input" => input_id,
      "output" => output_id,
      "governance" => capability_governance(options)
    }

    validate!(core, "capability", capability, "capability #{inspect(id)}")

    schemas = [
      payload_schema!(Keyword.fetch!(options, :input), input_id),
      payload_schema!(Keyword.fetch!(options, :output), output_id)
    ]

    handler = validate_handler!(environment.module, options[:handler])
    {capability, schemas, handler}
  rescue
    error in [ArgumentError, KeyError, Protocol.UndefinedError] ->
      declaration_error(environment, line, error)
  end

  defp option_names do
    Enum.map(@capability_options, fn
      {key, _} -> key
      key -> key
    end)
  end

  defp declaration_error(environment, line, error) do
    raise CompileError,
      file: environment.file,
      line: line,
      description: Exception.message(error)
  end

  defp capability_governance(options) do
    %{
      "purposes" => options |> declared_purposes!() |> tokens(),
      "effects" => tokens(options[:effects]),
      "relation" => options |> Keyword.fetch!(:relation) |> enum_value(),
      "evidence" => options[:evidence] |> List.wrap() |> tokens(),
      "approval" => enum_value(options[:approval]),
      "idempotency" => "required"
    }
  end

  defp validate_handler!(_owner, nil), do: nil

  defp validate_handler!(owner, handler) when is_atom(handler) do
    if Module.defines?(owner, {handler, 3}, :def) or Module.defines?(owner, {handler, 3}, :defp),
      do: handler,
      else: raise(ArgumentError, "declare #{handler}/3 for this capability's handler")
  end

  defp validate_handler!(_owner, _handler),
    do: raise(ArgumentError, "handler must be a function name")

  defp handler_clauses(owner, nil, []) do
    if Module.defines?(owner, {:execute, 3}),
      do: [],
      else: [handler_header(owner), fallback_handler()]
  end

  defp handler_clauses(_owner, _manifest, []), do: []

  defp handler_clauses(owner, _manifest, handlers) do
    if Module.defines?(owner, {:execute, 3}),
      do: raise(ArgumentError, "declare capability handlers or define execute/3 in the service")

    clauses =
      for {capability, handler} <- handlers do
        id = capability["id"] <> "@" <> capability["version"]

        quote do
          def execute(%{"capability" => unquote(id)} = request, resources, context) do
            unquote(handler)(request, resources, context)
          end
        end
      end

    [handler_header(owner) | clauses] ++ [fallback_handler()]
  end

  defp handler_header(owner) do
    impl =
      if ExGIP.Governance in Module.get_attribute(owner, :behaviour) do
        quote do: @impl(ExGIP.Governance)
      end

    quote do
      unquote(impl)

      @doc "Dispatches an admitted request to its declared local handler."
      @spec execute(ExGIP.document(), map(), term()) ::
              {:ok, ExGIP.document(), map()} | {:error, atom()}
    end
  end

  defp fallback_handler do
    quote do
      def execute(_request, _resources, _context), do: {:error, :unknown_capability}
    end
  end

  defp build_manifest(_identity, [], _options), do: nil

  defp build_manifest(identity, capabilities, options) do
    binding = enum_value(options[:binding])

    %{
      "gip" => "0.1",
      "identity" => identity,
      "endpoint" => %{
        "url" => endpoint!(options[:endpoint] || identity["id"] <> "/gip", binding),
        "binding" => binding
      },
      "governance" => %{"profile" => enum_value(options[:profile]), "authority" => "local"},
      "capabilities" => capabilities
    }
  end

  defp endpoint!(url, binding) when is_binary(url) do
    with {:ok, %URI{scheme: scheme, userinfo: nil, query: nil, fragment: nil} = uri}
         when is_binary(scheme) <- URI.new(url),
         true <- allowed_endpoint?(uri, binding) do
      url
    else
      _ -> invalid_endpoint!(binding)
    end
  end

  defp endpoint!(_, binding), do: invalid_endpoint!(binding)

  defp invalid_endpoint!("gip.detached.v1") do
    raise ArgumentError,
          "endpoint must be a public HTTPS URL without credentials, query or fragment"
  end

  defp invalid_endpoint!(_binding) do
    raise ArgumentError, "endpoint must be an absolute URI without credentials, query or fragment"
  end

  defp allowed_endpoint?(%URI{scheme: "https", host: host}, "gip.detached.v1"),
    do: is_binary(host) and host != ""

  defp allowed_endpoint?(_, "gip.detached.v1"), do: false
  defp allowed_endpoint?(_, _), do: true

  defp declared_purposes!(options) do
    case {Keyword.fetch(options, :purpose), Keyword.fetch(options, :purposes)} do
      {{:ok, purpose}, :error} -> [purpose]
      {:error, {:ok, purposes}} -> purposes
      _ -> raise ArgumentError, "declare either :purpose or :purposes"
    end
  end

  defp payload_schema!(provider, id) when is_atom(provider) do
    with {:module, ^provider} <- Code.ensure_compiled(provider),
         true <- function_exported?(provider, :json_schema, 0) do
      provider.json_schema() |> payload_document!(id)
    else
      _ ->
        raise ArgumentError, "schema provider #{inspect(provider)} must implement json_schema/0"
    end
  end

  defp payload_schema!(schema, id), do: payload_document!(schema, id)

  defp payload_document!(schema, id) do
    case Wire.decode(JSON.encode!(schema)) do
      {:ok, document} ->
        document
        |> adopt("$schema", @draft)
        |> adopt("$id", id)

      {:error, _} ->
        raise ArgumentError, "payload schemas must be JSON objects with unique keys"
    end
  end

  defp adopt(document, field, expected) do
    case Map.fetch(document, field) do
      :error -> Map.put(document, field, expected)
      {:ok, ^expected} -> document
      {:ok, _} -> raise ArgumentError, "expected #{field} to be #{inspect(expected)}"
    end
  end

  defp tokens(values) when is_list(values), do: Enum.map(values, &enum_value/1)
  defp tokens(other), do: other

  defp enum_value(atom) when is_atom(atom) and atom not in [nil, false, true],
    do: Atom.to_string(atom)

  defp enum_value(value), do: value

  defp validate_manifest!(nil, []), do: :ok

  defp validate_manifest!(manifest, schemas) do
    caps = manifest["capabilities"]

    if Enum.uniq_by(caps, &{&1["id"], &1["version"]}) != caps,
      do: raise(ArgumentError, "duplicate capability version")

    catalog = Contract.new(schemas)
    validate!(catalog, "manifest", manifest, "capability manifest")
  end

  defp validate!(catalog, schema, document, description) do
    case Contract.validate(catalog, Contract.core(schema), document) do
      :ok -> :ok
      {:error, reason} -> raise ArgumentError, "invalid #{description}: #{reason}"
    end
  end
end
