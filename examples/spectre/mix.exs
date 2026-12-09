defmodule ExGIP.SpectreExample.MixProject do
  use Mix.Project

  def project do
    [
      app: :ex_gip_spectre_example,
      version: "0.1.0",
      elixir: "~> 1.19",
      deps: [
        {:ex_gip, path: "../.."},
        {:spectre, "== 0.5.0"},
        {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
        {:dialyxir, "~> 1.4", only: :dev, runtime: false}
      ]
    ]
  end
end
