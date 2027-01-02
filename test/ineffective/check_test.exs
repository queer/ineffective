defmodule Ineffective.CheckTest do
  use Ineffective.EffectCase, async: false

  @code """
  defmodule Shop.Cart do
    def total(items), do: items |> Enum.map(&price/1) |> Enum.sum()
    def sum(items), do: total(items)
    def map(items, f), do: Enum.map(items, f)
    defp price(item), do: Shop.Prices.fetch(item)
  end
  defmodule Shop.Prices do
    def fetch(item) do
      :erlang.display(item)
      1
    end
  end
  """

  defp check(rules, options \\ []) do
    modules = compile(@code)
    Ineffective.check(Keyword.keys(modules), rules, options(modules, options))
  end

  test "reports the same cause once, where it occurs" do
    assert [violation] = check([{"Shop.Cart", deny: [:io]}])
    assert violation.effect == :io
    assert violation.function == {Shop.Cart, :total, 1}
    assert violation.rule.source == "Shop.Cart"
    # Not in `Shop.Prices`, where the effect is allowed.
    assert violation.site == {"sample.ex", 5}
  end

  test "points to the call in the innermost function where the effect is denied" do
    assert [violation] = check([{"Shop.*", deny: [:io]}])
    assert violation.site == {"sample.ex", 9}
  end

  test "effects of callbacks count where the callback is given" do
    refute Enum.any?(
             check([{"Shop.Cart", deny: :all, allow: [:raise]}]),
             &(&1.function == {Shop.Cart, :map, 2})
           )
  end

  test "has no complaints if everything is allowed" do
    assert check([]) == []
    rules = [{"Shop.Cart", deny: :all, allow: [:raise]}]
    assert check(rules, assume: [{"Shop.Prices", []}]) == []
  end

  test "explains effects of what is passed on by a function with unknown effects" do
    code = """
    defmodule Shop do
      def run(f) do
        apply(:ets.first(:a), :ets.first(:a), [1])
        f.(fn -> :erlang.halt() end)
      end
      def through(f), do: run(f)
    end
    """

    rules = [{"Shop", deny: [:os], allow: [:dynamic]}]
    [violation] = Ineffective.check([Shop], rules, options(compile(code)))
    assert %{function: {Shop, :run, 1}, effect: :os, site: {"sample.ex", 4}} = violation

    assert Ineffective.Report.explain(violation.function, violation.origin) =~
             "calls :erlang.halt/0 (sample.ex:4)"
  end

  test "an effect with two origins is reported until both are gone" do
    check = fn body ->
      code = """
      defmodule Shop do
        def run do
          #{body}
        end
        def audit, do: :erlang.display(1)
      end
      """

      rules = [{"Shop", deny: [:io]}, {"Shop.audit/0", allow: [:io]}]
      for v <- Ineffective.check([Shop], rules, options(compile(code))), do: v.function
    end

    run = {Shop, :run, 0}
    assert check.("audit(); :erlang.display(2)") == [run]
    assert check.("audit()") == [run]
    assert check.(":erlang.display(2)") == [run]
    assert check.(":ok") == []
  end

  test "explains violations" do
    [violation] = check([{"Shop.Cart", deny: [:io]}])
    text = Ineffective.Report.explain(violation.function, violation.origin)
    assert text =~ "Shop.Cart.price/1 calls Shop.Prices.fetch/1 (sample.ex:5)"
    assert text =~ "Shop.Prices.fetch/1 calls :erlang.display/1 (sample.ex:9)"
  end

  test "explains calls to one of many functions" do
    explain = fn code, effect ->
      [{module, _} | _] = modules = compile("defmodule Shop.Any do\n#{code}\nend")
      run = {module, :run, 1}
      effects = Ineffective.infer([run], modules: modules)
      Ineffective.Report.explain(run, effects[run].labels[effect])
    end

    other = "\nend\ndefmodule Shop.Other do\ndef go(x), do: :erlang.display(x)"

    for arguments <- ["x", "[x]"] do
      text =
        explain.("def run(x), do: apply(Shop.Other, Process.get(:a), #{arguments})" <> other, :io)

      assert text =~ "Shop.Any.run/1 calls any function of Shop.Other (sample.ex:2)"
      assert text =~ "any function of Shop.Other calls Shop.Other.go/1"
    end

    text = explain.("def run(x), do: Process.get(:a).go(x)" <> other, :io)
    assert text =~ "Shop.Any.run/1 calls go/1 of any module (sample.ex:2)"
    assert text =~ "go/1 of any module calls Shop.Other.go/1"
  end
end
