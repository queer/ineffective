defmodule Mix.Tasks.Compile.Ineffective do
  @shortdoc "Checks the effects of a project"

  @moduledoc """
  A compiler which checks the effects of a project against its policy.

  Add it to the end of the compilers in `mix.exs`, together with the policy:

      def project do
        [
          compilers: Mix.compilers() ++ [:ineffective],
          ineffective: [
            rules: [
              {"MyApp.Core.*", deny: :all, allow: [:raise]}
            ]
          ]
        ]
      end

  Denied effects are reported as errors by `mix compile`, editors, and everything else that
  compiles the project. No other change is required.

  ## Configuration

    * `:rules` - see `Ineffective.Policy`
    * `:assume` - effects of functions which cannot be inferred, such as native code:
      `[{"MyApp.Native.hash/1", []}]`. See `Ineffective.infer/2`.
    * `:effects` - effects of the project's own, and functions which have them:
      `[billing: ["Stripe.*"], personal_data: []]`. See `Ineffective.Declaration`.
    * `:handles` - functions which handle an effect: `[billing: ["MyApp.Billing.try/1"]]`
  """

  use Mix.Task.Compiler

  alias Ineffective.{Beam, Report}
  alias Mix.Task.Compiler.Diagnostic

  @recursive true
  @manifest "compile.ineffective"
  @manifest_version 1
  @cache "compile.ineffective.libraries"

  @impl true
  def run(_args) do
    config =
      Keyword.validate!(Mix.Project.config()[:ineffective] || [],
        rules: [],
        assume: [],
        effects: [],
        handles: []
      )

    fingerprint = fingerprint(config)

    diagnostics =
      case read_manifest() do
        {@manifest_version, ^fingerprint, diagnostics} ->
          diagnostics

        _ ->
          diagnostics = check(config)
          write_manifest({@manifest_version, fingerprint, diagnostics})
          diagnostics
      end

    Enum.each(diagnostics, &print/1)
    {if(diagnostics == [], do: :ok, else: :error), diagnostics}
  end

  @impl true
  def manifests, do: [manifest_path(@manifest), manifest_path(@cache)]

  @impl true
  def clean, do: Enum.each(manifests(), &File.rm/1)

  @doc false
  def project_modules do
    for file <- Path.wildcard(Path.join(Mix.Project.compile_path(), "*.beam")),
        do: file |> Path.basename(".beam") |> String.to_atom()
  end

  defp check(config) do
    {rules, options} = Keyword.pop!(config, :rules)

    project_modules()
    |> Ineffective.check(rules, [cache: manifest_path(@cache)] ++ options)
    |> Enum.map(&diagnostic/1)
  end

  # Everything the result depends on: the code of the project, its dependencies, Elixir and OTP,
  # this checker, and the configuration.
  defp fingerprint(config) do
    beams =
      for path <- Beam.paths(),
          file <- Path.wildcard(Path.join(path, "*.beam")),
          {:ok, %{size: size, mtime: mtime}} <- [File.stat(file)],
          do: {file, size, mtime}

    :erlang.md5(:erlang.term_to_binary({Enum.sort(beams), config, System.version()}))
  end

  defp diagnostic(
         %{function: function, effect: effect, rule: rule, site: {file, line}} = violation
       ) do
    message = """
    #{Report.function(function)} has the effect #{inspect(effect)}, \
    which is denied by the rule for #{inspect(rule.source)}

    #{Report.explain(function, violation.origin)}
    """

    %Diagnostic{
      compiler_name: "ineffective",
      file: file && Path.expand(file),
      source: file && Path.expand(file),
      message: message,
      position: line,
      severity: :error
    }
  end

  defp print(%{message: message, file: file, position: line}) do
    location = if file, do: "\n  #{Path.relative_to_cwd(file)}:#{line}\n", else: ""
    Mix.shell().error([:red, "error: ", :reset, message, location])
  end

  defp manifest_path(name), do: Path.join(Mix.Project.manifest_path(), name)

  defp read_manifest do
    with {:ok, binary} <- File.read(manifest_path(@manifest)) do
      try do
        :erlang.binary_to_term(binary)
      rescue
        ArgumentError -> :error
      end
    end
  end

  defp write_manifest(content) do
    File.mkdir_p!(Mix.Project.manifest_path())
    File.write!(manifest_path(@manifest), :erlang.term_to_binary(content))
  end
end
