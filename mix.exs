defmodule ExGIP.MixProject do
  use Mix.Project

  def project do
    [
      app: :ex_gip,
      version: "0.1.1",
      elixir: "~> 1.18",
      deps: deps(),
      dialyzer: [plt_add_apps: [:mnesia, :mix]],
      test_coverage: [summary: [threshold: 96]],
      docs: docs()
    ]
  end

  def application,
    do: [extra_applications: [:crypto, :logger, :public_key], included_applications: [:mnesia]]

  defp docs do
    groups = [
      "Get started": [
        "README.md",
        "guides/overview.md",
        "guides/guida-pratica.md",
        "CHANGELOG.md"
      ],
      "Use ExGIP": [
        "guides/declarative-services.md",
        "guides/service-dsl.md",
        "guides/governed-service-interface.md",
        "guides/servizi-dinamici.md",
        "guides/interaction-lifecycle.md",
        "guides/transports.md",
        "guides/storage.md",
        "guides/storage-performance.md"
      ],
      "Implement a behaviour": [
        "guides/custom-transports.md",
        "guides/store-adapters.md",
        "guides/governance-adapters.md",
        "guides/schema-providers.md"
      ],
      Integrations: ["guides/integrations.md", "guides/mcp.md"]
    ]

    [
      main: "readme",
      source_url: "https://github.com/elchemista/ex_gip",
      extras: groups |> Keyword.values() |> List.flatten(),
      groups_for_extras: groups,
      groups_for_modules: [
        "Service and caller API": [
          ExGIP,
          ExGIP.Service,
          ExGIP.Node,
          ExGIP.Client,
          ExGIP.Request,
          ExGIP.Handle,
          ExGIP.Bundle,
          ExGIP.Worker,
          ExGIP.Service.Definition,
          ExGIP.Service.Capability,
          ExGIP.Service.Registry,
          ExGIP.Service.Revision
        ],
        "Extension behaviours": [
          ExGIP.Transport,
          ExGIP.Store,
          ExGIP.Governance,
          ExGIP.Service.Authorization,
          ExGIP.Service.Administration,
          ExGIP.Service.Binding,
          ExGIP.Service.Store,
          ExGIP.Schema
        ]
      ]
    ]
  end

  defp deps do
    [
      {:jsv, "~> 0.28.1"},
      {:exqlite, "~> 0.43.0", optional: true},
      {:bandit, "~> 1.15"},
      {:plug, "~> 1.19"},
      {:websock, "~> 0.5.3"},
      {:websock_adapter, "~> 0.7.2"},
      {:req, "~> 0.7.5"},
      {:websockex, "~> 0.5.2"},
      {:plug_cowboy, "~> 2.9", only: :test},
      {:stream_data, "~> 1.2", only: :test},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev], runtime: false},
      {:ex_doc, "~> 0.40.5", only: [:dev], runtime: false}
    ]
  end
end
