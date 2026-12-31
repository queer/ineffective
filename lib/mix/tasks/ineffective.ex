defmodule Mix.Tasks.Ineffective do
  @shortdoc "Shows the inferred effects of functions"

  @moduledoc """
  Shows the inferred effects of functions.

      $ mix ineffective Enum.map/2
      $ mix ineffective MyApp.Core
      $ mix ineffective "MyApp.*"

  Without arguments, all modules of the project are shown. Functions of dependencies, Elixir and
  OTP work as well.

  ## Options

    * `--explain` - also show the calls leading to each effect
  """

  use Mix.Task

  alias Ineffective.{Beam, Policy, Report}
  alias Mix.Tasks.Compile

  @impl true
  def run(args) do
    {options, patterns} = OptionParser.parse!(args, strict: [explain: :boolean])
    # Effects can be shown even if they are denied.
    Mix.Task.run("compile", ["--return-errors"])

    config = Mix.Project.config()[:ineffective] || []
    patterns = if patterns == [], do: [:any], else: Enum.map(patterns, &Policy.parse_pattern!/1)
    functions = Enum.flat_map(patterns, &functions/1)
    config = Keyword.take(config, [:assume, :default_assumptions, :effects, :handles])
    applications = Compile.Ineffective.applications()
    effects = Ineffective.infer(functions, [applications: applications] ++ config)

    if effects == %{}, do: Mix.raise("No such functions")

    for {function, effects} <- Enum.sort(effects) do
      Mix.shell().info(Report.signature(function, effects))

      if options[:explain] do
        for {label, origin} <- Enum.sort(effects.labels) do
          Mix.shell().info("\n  #{inspect(label)} because\n#{Report.explain(function, origin)}")
        end
      end

      Mix.shell().info("")
    end
  end

  defp functions({:function, function}), do: [function]
  defp functions({:module, module}), do: public_functions([module])
  defp functions(:any), do: public_functions(Compile.Ineffective.project_modules())

  defp functions({:namespace, prefix}) do
    for(
      module <- Compile.Ineffective.project_modules(),
      name = Atom.to_string(module),
      name == prefix or String.starts_with?(name, prefix <> "."),
      do: module
    )
    |> public_functions()
  end

  defp public_functions(modules) do
    beam = Beam.new()

    try do
      Enum.flat_map(modules, &Ineffective.public_functions(beam, &1))
    after
      Beam.delete(beam)
    end
  end
end
