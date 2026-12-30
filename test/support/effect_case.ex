defmodule Ineffective.EffectCase do
  @moduledoc """
  Compiles modules from a string and infers their effects, without loading anything but macros.
  """

  use ExUnit.CaseTemplate

  using do
    quote do
      import Ineffective.EffectCase
    end
  end

  @doc """
  Returns the sorted effect labels of `Sample.run`, or of the given function.

  `code` is the body of the module `Sample`, and `others` are definitions placed before it.
  """
  def effects(code, others \\ "", {name, arity} \\ {:run, 0}) do
    modules = compile("#{others}\ndefmodule Sample do\n#{code}\nend")
    id = {Sample, name, arity}
    %{^id => effects} = Ineffective.infer([id], modules: modules)
    effects.labels |> Map.keys() |> Enum.sort()
  end

  @doc "Compiles code into a list of `{module, binary}`. The modules are not kept in memory."
  def compile(code) do
    options = Code.compiler_options()
    Code.compiler_options(debug_info: true, ignore_module_conflict: true)

    try do
      {modules, diagnostics} =
        Code.with_diagnostics(fn ->
          try do
            Code.compile_string(code, "sample.ex")
          rescue
            error in CompileError -> error
          end
        end)

      if is_exception(modules),
        do: raise("#{Enum.map_join(diagnostics, "\n", & &1.message)}\nin:\n#{code}")

      for {module, _} <- modules do
        :code.purge(module)
        :code.delete(module)
      end

      modules
    after
      Code.compiler_options(Map.take(options, [:debug_info, :ignore_module_conflict]))
    end
  end
end
