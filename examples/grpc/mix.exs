defmodule ExGIP.GRPCExample.MixProject do
  use Mix.Project

  def project do
    [
      app: :ex_gip_grpc_example,
      version: "0.1.0",
      elixir: "~> 1.18",
      dialyzer: [plt_add_apps: [:mnesia]],
      deps: [
        {:ex_gip, path: "../.."},
        {:grpc, "~> 1.1.0"},
        {:grpc_server, "~> 1.1.0"},
        {:mint, "~> 1.11"},
        {:protobuf, "~> 0.15"},
        {:credo, "~> 1.7", only: :dev, runtime: false},
        {:dialyxir, "~> 1.4", only: :dev, runtime: false}
      ]
    ]
  end
end
