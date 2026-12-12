defmodule ExGIP.SpectreExample.MixProject do
  use Mix.Project

  def project do
    [
      app: :ex_gip_spectre_example,
      version: "0.1.0",
      elixir: "~> 1.19",
      deps: [
        {:ex_gip, path: "../..", override: true},
        bridge(),
        {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
        {:dialyxir, "~> 1.4", only: :dev, runtime: false}
      ]
    ]
  end

  defp bridge do
    case System.get_env("SPECTRE_GIP_PATH") do
      nil ->
        {:spectre_gip,
         git: "https://github.com/elchemista/spectre_gip.git",
         ref: "db4f5aa69191efddae6e296779fa85307052c248"}

      path ->
        {:spectre_gip, path: Path.expand(path, __DIR__)}
    end
  end
end
