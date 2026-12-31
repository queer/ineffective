defmodule Ineffective.MixProject do
  use Mix.Project

  def project do
    [
      app: :ineffective,
      version: "0.1.0",
      elixir: "~> 1.20",
      description: "Compile-time effect inference and checking for unmodified Elixir code",
      elixirc_paths: elixirc_paths(Mix.env()),
      deps: []
    ]
  end

  # `:compiler` provides `:cerl` and turns debug info into Core Erlang.
  def application, do: [extra_applications: [:compiler]]

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_env), do: ["lib"]
end
