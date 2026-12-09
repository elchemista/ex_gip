defmodule ExGIP.MixProject do
  use Mix.Project

  def project do
    [
      app: :ex_gip,
      version: "0.1.0",
      elixir: "~> 1.18",
      deps: deps(),
      dialyzer: [plt_add_apps: [:mnesia]],
      test_coverage: [summary: [threshold: 96]],
      docs: [
        main: "readme",
        extras: [
          "README.md",
          "guides/mcp.md",
          "guides/transports.md",
          "guides/storage.md",
          "guides/storage-performance.md"
        ]
      ]
    ]
  end

  def application,
    do: [extra_applications: [:crypto, :logger, :public_key], included_applications: [:mnesia]]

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
      {:stream_data, "~> 1.2", only: :test},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev], runtime: false},
      {:ex_doc, "~> 0.40.5", only: [:dev], runtime: false}
    ]
  end
end
