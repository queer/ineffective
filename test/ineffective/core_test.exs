defmodule Ineffective.CoreTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO
  import Ineffective.EffectCase, only: [erlang_forms: 1]

  alias Ineffective.Beam

  # The compiler reuses names of variables in these.
  @modules [Keyword, String, Module.Types.Descr, :elixir_tokenizer, :elixir_erl_pass, :cerl]

  test "every variable has a name of its own" do
    beam = Beam.new()

    for module <- @modules, id <- functions(beam, module) do
      %{params: params, body: body} = Beam.function(beam, id)
      assert check(body, MapSet.new(params)) == :ok, inspect(id)
    end
  end

  test "warnings about a module do not matter" do
    code = ["-module(noisy).", "-export([f/0]).", "f() -> erlang:display(1)."]
    options = "[verbose, report_warnings, warn_missing_spec, warnings_as_errors]"
    [module | rest] = erlang_forms(code)

    for {attributes, compiled_with} <- [
          {erlang_forms(["-compile(#{options})."]), []},
          {[], [:report_warnings, :warn_missing_spec, :warnings_as_errors]}
        ] do
      debug_info = {:erl_abstract_code, {[module | attributes ++ rest], compiled_with}}
      {:ok, :noisy, binary} = :compile.forms([module | rest], debug_info: debug_info)

      output =
        capture_io(fn ->
          id = {:noisy, :f, 0}
          assert %{^id => effects} = Ineffective.infer([id], modules: [noisy: binary])
          assert Map.keys(effects.labels) == [:io]
        end)

      assert output == ""
    end
  end

  defp functions(beam, module) do
    for {name, arity} <- Beam.exports(beam, module),
        id = {module, name, arity},
        Beam.function?(beam, id),
        do: id
  end

  # Fails if a variable is used but not bound, or hides another one.
  defp check({:value, _}, _bound), do: :ok
  defp check({:var, name}, bound), do: if(name in bound, do: :ok, else: throw({:unbound, name}))
  defp check({:fun, _id, names}, bound), do: check(for(name <- names, do: {:var, name}), bound)

  defp check({:let, names, expr, body}, bound) do
    check(expr, bound)
    check(body, bind(names, bound))
  end

  defp check({:case, expr, clauses}, bound) do
    check(expr, bound)

    for {patterns, guard, body} <- clauses,
        do: check([guard, body], patterns |> names() |> bind(bound))

    :ok
  end

  defp check({:try, expr, names, body, handler_names, handler}, bound) do
    check(expr, bound)
    check(body, bind(names, bound))
    check(handler, bind(handler_names, bound))
  end

  defp check(ir, bound) when is_tuple(ir), do: ir |> Tuple.to_list() |> check(bound)

  defp check(irs, bound) when is_list(irs) do
    Enum.each(irs, &check(&1, bound))
  end

  defp check(_other, _bound), do: :ok

  defp bind(names, bound) do
    for name <- names, name in bound, do: throw({:hidden, name})
    Enum.into(names, bound)
  end

  defp names(patterns) when is_list(patterns), do: Enum.flat_map(patterns, &names/1)
  defp names({:var, name}), do: [name]
  defp names({:alias, name, pattern}), do: [name | names(pattern)]
  defp names({:cons, head, tail}), do: names([head, tail])
  defp names({:tuple, patterns}), do: names(patterns)
  defp names({:map, pairs}), do: pairs |> Enum.map(&elem(&1, 1)) |> names()
  defp names({kind, names}) when kind in [:binary, :record], do: names
  defp names({:const, _}), do: []
end
