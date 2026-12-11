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
  alias ExGIP.Service.{Capability, Data, Definition}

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
  @language_fields [:canonical, :aliases, :example]
  @capability_fields [
    :input,
    :output,
    :version,
    :description,
    :interaction,
    :handler,
    :visibility
  ]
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
    visibility: :public,
    language: nil,
    approval: :none,
    effects: [],
    evidence: []
  ]

  @doc "Returns the canonical domain ID declared by the service."
  @callback identity() :: String.t()
  @doc "Returns the gateway's complete manifest, including private capability contracts."
  @callback manifest() :: ExGIP.document() | nil
  @doc "Returns the declared payload schemas with absolute, versioned IDs."
  @callback schemas() :: [ExGIP.document()]
  @doc "Returns the service's data definition when the module supports runtime publication."
  @callback definition() :: Definition.t()

  @optional_callbacks definition: 0

  @typedoc "The semantic command and examples associated with a capability."
  @type language :: %{canonical: String.t(), aliases: [String.t()], examples: [String.t()]}

  @typedoc "One declared version of an operation and its application contracts."
  @type capability :: %{
          optional(:binding) => ExGIP.document() | nil,
          id: String.t(),
          version: String.t(),
          description: String.t(),
          interaction: String.t(),
          input_schema: ExGIP.document(),
          output_schema: ExGIP.document(),
          governance: ExGIP.document(),
          visibility: :public | :private,
          language: language() | nil
        }

  @typedoc "A local interface and its declared options."
  @type interface :: {:gip | :rest | :websocket | :mcp, keyword()}

  @typedoc "The service metadata used to generate discovery documents."
  @type discovery :: %{
          identity: ExGIP.document() | nil,
          description: String.t() | nil,
          domains: [String.t()],
          interfaces: [interface()],
          catalog: [capability()]
        }

  @doc false
  defmacro __using__(options) do
    quote do
      @behaviour ExGIP.Service
      import ExGIP.Service,
        only: [
          capability: 2,
          identity: 1,
          identity: 2,
          endpoint: 1,
          governance: 1,
          description: 1,
          domains: 1,
          expose: 1,
          expose: 2
        ]

      @before_compile ExGIP.Service
      Module.register_attribute(__MODULE__, :ex_gip_capabilities, accumulate: true)
      Module.register_attribute(__MODULE__, :ex_gip_declarations, accumulate: true)
      @ex_gip_service_options unquote(options)
    end
  end

  @doc "Declares the public domain ID and optional name and type."
  @spec identity(Macro.t(), Macro.t()) :: Macro.t()
  defmacro identity(id, options \\ []) do
    quote do
      @ex_gip_declarations {:identity, unquote(id), unquote(options)}
    end
  end

  @doc "Declares the published endpoint URL."
  @spec endpoint(Macro.t()) :: Macro.t()
  defmacro endpoint(url) do
    quote do
      @ex_gip_declarations {:endpoint, unquote(url)}
    end
  end

  @doc "Describes the service in its discovery card."
  @spec description(Macro.t()) :: Macro.t()
  defmacro description(value) do
    quote do: @ex_gip_declarations({:description, unquote(value)})
  end

  @doc "Lists the service's discovery domains as unique names, supplied as strings or atoms."
  @spec domains(Macro.t()) :: Macro.t()
  defmacro domains(values) do
    quote do: @ex_gip_declarations({:domains, unquote(values)})
  end

  @doc """
  Declares a mountable interface in client preference order.

  Choose `:gip`, `:websocket`, `:rest` or `:mcp`. `:openapi` also selects REST.
  Use `mode: :standard` for capability-based MCP tools, or `mode: :kinetic`
  with an application-supplied adapter for semantic tools.
  """
  @spec expose(Macro.t(), Macro.t()) :: Macro.t()
  defmacro expose(interface, options \\ []) do
    quote do: @ex_gip_declarations({:expose, {unquote(interface), unquote(options)}})
  end

  @doc "Sets the default governance fields for capabilities in this service."
  @spec governance(Macro.t()) :: Macro.t()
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
  Set `visibility :private` to omit the capability from public discovery.
  Use a `language` block to associate a canonical command, aliases and examples.
  """
  @spec capability(Macro.t(), Macro.t()) :: Macro.t()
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
      {:language, _, [[do: body]]} -> [language: language_fields(body, environment)]
      field -> [declaration_field(field, @capability_fields, environment)]
    end)
  end

  defp language_fields(block, environment) do
    block
    |> expressions()
    |> Enum.map(&declaration_field(&1, @language_fields, environment))
    |> collect_fields(:example, :examples)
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

    {identity, manifest, schemas, handlers, discovery, definition} =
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

      @doc "Returns this service's portable definition for use with a runtime registry."
      @impl ExGIP.Service
      @spec definition() :: ExGIP.Service.Definition.t()
      def definition, do: unquote(Macro.escape(definition))

      @doc false
      @spec __ex_gip_discovery__() :: ExGIP.Service.discovery()
      def __ex_gip_discovery__, do: unquote(Macro.escape(discovery))

      unquote_splicing(handlers)
    end
  end

  @doc "Returns the local capability catalog and its resolved JSON Schemas."
  @spec catalog(module()) :: [capability()]
  def catalog(service), do: discovery(service).catalog

  @doc "Returns the service's declared interfaces in preference order."
  @spec interfaces(module()) :: [interface()]
  def interfaces(service), do: discovery(service).interfaces

  @doc "Returns the manifest filtered to capabilities that may be advertised publicly."
  @spec public_manifest(module()) :: ExGIP.document() | nil
  def public_manifest(service) do
    manifest = service.manifest()

    if function_exported?(service, :__ex_gip_discovery__, 0) do
      public = Enum.filter(catalog(service), &(&1.visibility == :public))
      filter_manifest(manifest, public)
    else
      manifest
    end
  end

  defp filter_manifest(_, []), do: nil

  defp filter_manifest(manifest, public) do
    refs = MapSet.new(public, &{&1.id, &1.version})

    Map.update!(manifest, "capabilities", fn capabilities ->
      Enum.filter(capabilities, &MapSet.member?(refs, {&1["id"], &1["version"]}))
    end)
  end

  @doc "Returns the service's local catalog and metadata for adapters and discovery tooling."
  @spec discovery(module()) :: discovery()
  def discovery(service) do
    if Code.ensure_loaded?(service) and function_exported?(service, :__ex_gip_discovery__, 0) do
      service.__ex_gip_discovery__()
    else
      legacy_discovery(service.manifest(), service.schemas())
    end
  end

  defp legacy_discovery(manifest, schemas) do
    index = Map.new(schemas, &{&1["$id"], &1})

    catalog =
      for cap <- (manifest && manifest["capabilities"]) || [] do
        catalog_entry(cap, [index[cap["input"]], index[cap["output"]]], :public, nil)
      end

    %{
      identity: manifest && manifest["identity"],
      description: nil,
      domains: [],
      interfaces: [],
      catalog: catalog
    }
  end

  @doc false
  @spec schema_path(String.t(), String.t(), :input | :output) :: String.t()
  def schema_path(id, version, direction) do
    Path.join(["schemas", segment(id), segment(version), "#{direction}.schema.json"])
  end

  @doc false
  @spec compile_definition!(Definition.t(), [interface()]) :: Definition.bundle()
  def compile_definition!(definition, interfaces) do
    identity = %{
      "id" => definition.identity,
      "type" => Atom.to_string(definition.type),
      "name" => definition.name
    }

    validate!(Contract.new([]), "identity", identity, "domain identity")
    endpoint = endpoint!(definition.endpoint || definition.identity <> "/gip", definition.binding)
    options = [endpoint: endpoint, binding: definition.binding, profile: definition.profile]

    published =
      definition.capabilities
      |> Enum.sort()
      |> Enum.flat_map(fn
        {_ref, %{status: :draft}} -> []
        {_ref, capability} -> [definition_entry!(definition.identity, capability)]
      end)

    active =
      Enum.filter(published, fn {_contract, _schemas, _entry, status} -> status == :active end)

    {manifest, schemas} = definition_contracts!(identity, active, options)

    all_schemas =
      if published == active,
        do: schemas,
        else: elem(definition_contracts!(identity, published, options), 1)

    catalog = Enum.map(active, fn {_contract, _schemas, entry, _status} -> entry end)
    validate_public_dependencies!(catalog)
    public = Enum.filter(catalog, &(&1.visibility == :public))

    %{
      revision: definition.revision,
      manifest: manifest,
      public_manifest: filter_manifest(manifest, public),
      schemas: schemas,
      all_schemas: all_schemas,
      interfaces: interfaces,
      catalog: catalog,
      discovery: %{
        identity: identity,
        description: definition.description,
        domains: definition.domains,
        interfaces: interfaces,
        catalog: catalog
      }
    }
  end

  defp definition_contracts!(identity, compiled, options) do
    capabilities = Enum.map(compiled, fn {capability, _, _, _} -> capability end)
    schemas = Enum.flat_map(compiled, fn {_, schema, _, _} -> schema end)
    manifest = build_manifest(identity, capabilities, options)
    validate_manifest!(manifest, schemas)
    {manifest, schemas}
  end

  defp definition_entry!(owner, capability) do
    input_id = owner <> "/" <> schema_path(capability.id, capability.version, :input)
    output_id = owner <> "/" <> schema_path(capability.id, capability.version, :output)

    contract = %{
      "id" => capability.id,
      "version" => capability.version,
      "description" => capability.description,
      "interaction" => Atom.to_string(capability.interaction),
      "input" => input_id,
      "output" => output_id,
      "governance" => capability.governance
    }

    schemas = [
      payload_document!(capability.input_schema, input_id),
      payload_document!(capability.output_schema, output_id)
    ]

    entry =
      contract
      |> catalog_entry(schemas, capability.visibility, capability.language)
      |> Map.put(:binding, capability.binding)

    {contract, schemas, entry, capability.status}
  end

  defp segment(value) do
    safe = Regex.match?(~r/\A[a-z0-9._-]{1,120}\z/, value)
    reserved = Regex.match?(~r/\A(?:aux|con|nul|prn|com[0-9]|lpt[0-9])(?:\.|\z)/, value)

    if safe and not reserved and not String.ends_with?(value, "."),
      do: value,
      else: "~" <> Wire.digest(value)
  end

  defp compile_service(environment, options, definitions, declarations) do
    {options, defaults, discovery} = service_settings(options, declarations)
    id = Keyword.fetch!(options, :id)

    name =
      Keyword.get_lazy(options, :name, fn -> Module.split(environment.module) |> List.last() end)

    identity = %{"id" => id, "type" => enum_value(options[:type]), "name" => name}
    core = Contract.new([])
    validate!(core, "identity", identity, "domain identity")

    compiled = Enum.map(definitions, &compile_capability(environment, core, id, defaults, &1))
    capabilities = Enum.map(compiled, fn {capability, _, _, _} -> capability end)
    schemas = Enum.flat_map(compiled, fn {_, schemas, _, _} -> schemas end)
    manifest = build_manifest(identity, capabilities, options)
    validate_manifest!(manifest, schemas)

    handlers =
      for {capability, _, handler, _} <- compiled, handler != nil, do: {capability, handler}

    catalog = Enum.map(compiled, fn {_, _, _, entry} -> entry end)
    validate_public_dependencies!(catalog)
    discovery = Map.merge(discovery, %{identity: identity, catalog: catalog})
    owner = environment.module
    definition = dsl_definition(discovery, options, handlers, manual_dispatch?(owner))
    clauses = handler_clauses(owner, manifest, handlers) ++ binding_clauses(handlers, definition)
    {id, manifest, schemas, clauses, discovery, definition}
  rescue
    error in [ArgumentError, KeyError, JSV.BuildError] ->
      declaration_error(environment, environment.line, error)
  end

  defp service_settings(options, declarations) do
    {exposures, declarations} = Keyword.pop_values(declarations_in_order(declarations), :expose)

    settings =
      Enum.map(declarations, fn
        {:identity, {id, fields}} ->
          {:identity, [id: id] ++ Keyword.validate!(fields, @identity_options)}

        {field, value} ->
          {field, value}
      end)
      |> Keyword.validate!([:identity, :endpoint, :description, domains: [], governance: []])

    identity = Keyword.get(settings, :identity, [])
    endpoint = Keyword.take(settings, [:endpoint])
    options = Keyword.validate!(options ++ identity ++ endpoint, @service_options)
    defaults = Keyword.validate!(settings[:governance], @governance_fields -- [:effect])
    domains = tokens(settings[:domains])
    validate_strings!(domains, "domains")
    description = settings[:description]
    if not is_nil(description), do: validate_strings!([description], "description")

    discovery = %{
      description: description,
      domains: domains,
      interfaces: normalize_interfaces!(exposures)
    }

    {options, defaults, discovery}
  end

  defp dsl_definition(discovery, options, handlers, manual?) do
    handler_refs =
      MapSet.new(handlers, fn {cap, _handler} -> cap["id"] <> "@" <> cap["version"] end)

    capabilities =
      Map.new(discovery.catalog, fn entry ->
        ref = entry.id <> "@" <> entry.version

        binding =
          if manual? or MapSet.member?(handler_refs, ref),
            do: %{"type" => "local", "handler" => ref}

        capability =
          entry
          |> Map.update!(:interaction, &Data.enum!(&1, [:request, :query], "interaction"))
          |> Map.merge(%{binding: binding, status: :active})
          |> then(&struct!(Capability, &1))

        {ref, capability}
      end)

    identity = discovery.identity

    %Definition{
      identity: identity["id"],
      name: identity["name"],
      type:
        Data.enum!(identity["type"], [:service, :organization, :person, :agent, :device], "type"),
      endpoint: options[:endpoint],
      binding: enum_value(options[:binding]),
      profile: enum_value(options[:profile]),
      description: discovery.description,
      domains: discovery.domains,
      interfaces: dsl_interfaces(discovery.interfaces),
      capabilities: capabilities
    }
  end

  defp dsl_interfaces(interfaces) do
    mcp_count = Enum.count(interfaces, &(elem(&1, 0) == :mcp))

    Enum.map(interfaces, fn
      {:mcp, opts} ->
        default = if opts[:mode] == :kinetic and mcp_count > 1, do: "/mcp/kinetic", else: "/mcp"
        path = opts |> Keyword.get(:path, default) |> Data.string!("MCP path")
        %{"protocol" => "mcp", "mode" => Atom.to_string(opts[:mode]), "path" => path}

      {interface, _opts} ->
        %{"protocol" => Atom.to_string(interface)}
    end)
  end

  defp declarations_in_order(declarations) do
    Enum.map(Enum.reverse(declarations), fn
      {:identity, id, fields} -> {:identity, {id, fields}}
      declaration -> declaration
    end)
  end

  @doc false
  @spec normalize_interfaces!([atom() | {atom(), keyword() | module()}]) :: [interface()]
  def normalize_interfaces!(interfaces) do
    normalized = Enum.map(interfaces, &normalize_interface!/1)

    if Enum.uniq_by(normalized, fn {interface, opts} -> {interface, opts[:mode]} end) !=
         normalized do
      raise ArgumentError, "declare each interface or MCP mode once per service mount"
    end

    normalized
  end

  defp normalize_interface!(interface) when is_atom(interface),
    do: normalize_interface!({interface, []})

  defp normalize_interface!({:openapi, options}), do: normalize_interface!({:rest, options})

  defp normalize_interface!({:mcp, adapter}) when is_atom(adapter),
    do: normalize_interface!({:mcp, adapter: adapter})

  defp normalize_interface!({:mcp, options}) do
    options = Keyword.validate!(options, [:mode, :adapter, :path, adapter_options: []])
    mode = Keyword.get(options, :mode, if(options[:adapter], do: :kinetic, else: :standard))

    case {mode, options[:adapter], Keyword.keyword?(options[:adapter_options])} do
      {:standard, nil, true} ->
        {:mcp, Keyword.put(options, :mode, mode)}

      {:kinetic, adapter, true} when is_atom(adapter) and not is_nil(adapter) ->
        {:mcp, Keyword.put(options, :mode, mode)}

      _ ->
        raise ArgumentError, "MCP requires :standard mode or :kinetic mode with an adapter"
    end
  end

  defp normalize_interface!({interface, []}) when interface in [:gip, :rest, :websocket],
    do: {interface, []}

  defp normalize_interface!(interface),
    do: raise(ArgumentError, "invalid service interface #{inspect(interface)}")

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
    visibility = options[:visibility]

    unless visibility in [:public, :private],
      do: raise(ArgumentError, "visibility must be :public or :private")

    entry = catalog_entry(capability, schemas, visibility, language!(options[:language]))
    {capability, schemas, handler, entry}
  rescue
    error in [ArgumentError, KeyError, Protocol.UndefinedError] ->
      declaration_error(environment, line, error)
  end

  defp catalog_entry(cap, [input, output], visibility, language) do
    %{
      id: cap["id"],
      version: cap["version"],
      description: cap["description"],
      interaction: cap["interaction"],
      governance: cap["governance"],
      input_schema: input,
      output_schema: output,
      visibility: visibility,
      language: language
    }
  end

  defp language!(nil), do: nil

  defp language!(fields) do
    options = Keyword.validate!(fields, [:canonical, aliases: [], examples: []])
    canonical = Keyword.fetch!(options, :canonical)
    validate_strings!([canonical], "canonical action")
    validate_strings!(options[:aliases], "action aliases")
    validate_strings!(options[:examples], "action examples")
    %{canonical: canonical, aliases: options[:aliases], examples: options[:examples]}
  end

  defp validate_strings!(values, field) do
    unless is_list(values) and Enum.all?(values, &(is_binary(&1) and String.trim(&1) != "")) and
             Enum.uniq(values) == values do
      raise ArgumentError, "#{field} must contain distinct non-empty strings"
    end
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

  defp manual_dispatch?(owner), do: Module.defines?(owner, {:execute, 3}, :def)

  defp binding_clauses(handlers, definition) do
    registered =
      Map.new(handlers, fn {cap, handler} -> {cap["id"] <> "@" <> cap["version"], handler} end)

    clauses =
      for {ref, %{binding: %{"type" => "local"}}} <- Enum.sort(definition.capabilities) do
        handler = Map.get(registered, ref, :execute)

        quote do
          def __ex_gip_execute_binding__(unquote(ref), request, resources, context) do
            unquote(handler)(request, resources, context)
          end
        end
      end

    case clauses do
      [] ->
        []

      clauses ->
        header =
          quote do
            @doc false
            @spec __ex_gip_execute_binding__(String.t(), ExGIP.document(), map(), term()) ::
                    {:ok, ExGIP.document(), map()} | {:error, atom()}
          end

        fallback =
          quote do
            def __ex_gip_execute_binding__(_reference, _request, _resources, _context),
              do: {:error, :unknown_capability}
          end

        [header | clauses] ++ [fallback]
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
    case Wire.encode_object(schema) do
      {:ok, _bytes, document} ->
        document
        |> adopt("$schema", @draft)
        |> adopt("$id", id)

      {:error, _} ->
        raise ArgumentError, "payload schemas must be JSON objects with unique keys"
    end
  end

  defp validate_public_dependencies!(catalog) do
    case Enum.split_with(catalog, &(&1.visibility == :public)) do
      {[_ | _] = public, [_ | _]} ->
        schemas = Enum.flat_map(public, &[&1.input_schema, &1.output_schema])
        Contract.new(schemas)
        :ok

      _ ->
        :ok
    end
  rescue
    error in JSV.BuildError ->
      reraise ArgumentError,
              [
                message:
                  "public payload schemas must resolve within the public catalog: #{Exception.message(error)}"
              ],
              __STACKTRACE__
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
