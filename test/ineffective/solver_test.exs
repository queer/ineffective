defmodule Ineffective.SolverTest do
  use ExUnit.Case, async: true

  alias Ineffective.{Beam, Solver}

  # Its functions call each other with many forms of the same syntax trees. Without a limit, their
  # summaries change forever, as what they return is merged and then told apart again.
  @module :asn1ct_check
  # Mix removes what is not used from the code path, and it may be left out when OTP is built.
  @files Path.wildcard("#{:code.root_dir()}/lib/asn1-*/ebin/#{@module}.beam")

  @tag skip: @files == []
  test "summaries which go back and forth between different forms are completed" do
    beam = %{Beam.new() | index: %{@module => @files |> hd() |> String.to_charlist()}}
    id = {@module, :get_fieldname_element, 3}

    assert %{summaries: %{^id => %{effects: %{labels: %{unavailable: _}}}}} =
             Solver.run(beam, [id])
  end

  test "the order of functions does not change anything" do
    beam = Beam.new()
    functions = for {name, arity} <- Beam.exports(beam, :gb_trees), do: {:gb_trees, name, arity}
    assert functions != []

    [summaries, others] =
      for functions <- [Enum.sort(functions), functions |> Enum.sort() |> Enum.reverse()],
          do: Solver.run(beam, functions).summaries

    assert summaries == others
  end
end
