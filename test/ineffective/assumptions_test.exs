defmodule Ineffective.AssumptionsTest do
  use Ineffective.EffectCase

  alias Ineffective.{Assumptions, Beam, Policy}

  @warn "def run, do: IO.warn(\"\")"

  # Otherwise, a typo or a new version of Elixir could make one useless.
  test "are about functions which exist" do
    beam = Beam.new()

    missing =
      for {source, _effects} <- Assumptions.default(),
          source not in [":HashDict", ":HashSet"],
          not known?(beam, Policy.parse_pattern!(source)),
          do: source

    assert missing == []
    refute Beam.exists?(beam, :HashDict)
    refute Beam.exists?(beam, :HashSet)
  end

  defp known?(beam, {:function, id}), do: Beam.function?(beam, id)
  defp known?(beam, {:module, module}), do: Beam.readable?(beam, module)

  test "are described in the documentation" do
    {:docs_v1, _, _, _, %{"en" => documentation}, _, _} = Code.fetch_docs(Assumptions)

    for {source, effects} <- Assumptions.default(),
        do: assert(documentation =~ "`#{source}` - `#{inspect(effects)}`")
  end

  test "are used by default" do
    assert infer(@warn) == []
    assert infer("def run, do: File.write!(\"a\", \"b\")") -- [:raise] == [:fs]
    assert infer("def run, do: raise(inspect(self()))") -- [:raise] == [:process]
  end

  test "can be replaced one by one" do
    assert infer(@warn, assume: [{"IO.warn/1", [:io]}]) == [:io]
    assert infer(@warn, assume: [{"IO.warn/2", [:io]}]) == []
    # This is about all functions of the module, including those with a default.
    assert infer(@warn, assume: [{"IO", [:net]}]) == [:net]
  end

  test "can be turned off" do
    code = "def run, do: :file.delete(~c\"a\")"
    assert infer(code) == [:fs]
    refute :fs in infer(code, default_assumptions: false)

    options = [default_assumptions: false, assume: [{":file.delete/1", [:os]}]]
    assert infer(code, options) == [:os]
  end

  test "do not hide functions which are called later" do
    halt = "fn _ -> :erlang.halt() end"
    assert :os in infer("def run, do: :sys.replace_state(self(), #{halt})")

    lazy = "require Logger\ndef run, do: Logger.error(fn -> :erlang.halt() end)"
    assert [:io, :os] -- infer(lazy) == []
  end

  defp infer(code, options \\ []) do
    modules = compile("defmodule Sample do\n#{code}\nend")
    id = {Sample, :run, 0}
    %{^id => effects} = Ineffective.infer([id], options(modules, options))
    effects.labels |> Map.keys() |> Enum.sort()
  end
end
