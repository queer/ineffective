defmodule Ineffective.CacheTest do
  use Ineffective.EffectCase, async: false

  @moduletag :tmp_dir

  @code """
  defmodule App do
    def run(x), do: Enum.map([x], &String.upcase/1)
    def show(x), do: to_string(x)
  end
  """

  defp check(code, path, options \\ []) do
    modules = compile(code)
    rules = [{"App", deny: :all}]
    options = options(modules, [cache: path] ++ options)

    for violation <- Ineffective.check(Keyword.keys(modules), rules, options),
        do: {violation.function, violation.effect}
  end

  defp summaries(path) do
    {_key, _missing, _exporters, summaries} = path |> File.read!() |> :erlang.binary_to_term()
    summaries
  end

  setup %{tmp_dir: dir} do
    %{path: Path.join(dir, "cache")}
  end

  test "keeps what does not depend on the checked modules", %{path: path} do
    assert check(@code, path) == []
    summaries = summaries(path)
    assert Enum.any?(Map.keys(summaries), &match?({:variant, {Enum, :map, 2}, _}, &1))
    refute Enum.any?(Map.keys(summaries), &match?({App, _, _}, &1))
  end

  test "is only written if there is something new", %{path: path} do
    check(@code, path)
    File.touch!(path, 0)
    check(@code <> "\ndefmodule Other do\nend", path)
    assert File.stat!(path, time: :posix).mtime == 0
  end

  test "changes to the checked modules are noticed", %{path: path} do
    check(@code, path)
    changed = String.replace(@code, "&String.upcase/1", "&:erlang.display/1")
    assert check(changed, path) == [{{App, :run, 1}, :io}]
  end

  test "new implementations of protocols are noticed", %{path: path} do
    assert check("defmodule App do\ndef run, do: to_charlist(hd(:erlang.nodes()))\nend", path) !=
             []

    code = "defmodule App do\ndef run(x), do: to_charlist(:maps.get(:a, x))\nend\n"
    assert check(code, path) == []

    implementation = """
    defmodule Loud do
      defstruct []
      defimpl List.Chars, do: def(to_charlist(_), do: :erlang.display(1) && ~c"")
    end
    """

    unknown = "defmodule App do\ndef run, do: to_charlist(Process.get(:a))\nend\n"
    refute {{App, :run, 0}, :io} in check(unknown, path)
    assert {{App, :run, 0}, :io} in check(unknown <> implementation, path)
    refute {{App, :run, 0}, :io} in check(unknown, path)
  end

  test "new modules with a generated function are noticed", %{path: path} do
    code = "defmodule App do\ndef run, do: Process.get(:a).__unusual__()\nend\n"
    other = "defmodule Other do\ndef __unusual__, do: :erlang.display(1)\nend"
    assert {{App, :run, 0}, :dynamic} in check(code, path)
    assert {{App, :run, 0}, :io} in check(code <> other, path)
    assert {{App, :run, 0}, :dynamic} in check(code, path)
  end

  test "changed assumptions are noticed", %{path: path} do
    check(@code, path)
    assert check(@code, path, assume: [{"String.upcase/1", [:io]}]) == [{{App, :run, 1}, :io}]
    assert check(@code, path, assume: [{"String.upcase/1", []}]) == []
  end

  test "changed declarations are noticed", %{path: path} do
    modules = compile(@code)
    options = options(modules, cache: path)
    rules = [{"App", deny: [:custom]}]

    check = fn functions ->
      options = options ++ [effects: [custom: functions]]
      for violation <- Ineffective.check([App], rules, options), do: violation.function
    end

    assert check.([]) == []
    assert check.(["String.upcase/1"]) == [{App, :run, 1}]
    assert check.(["String.upcase/2"]) == [{App, :run, 1}]
    assert check.([]) == []
  end

  test "a changed dependency gives the same result as without a cache", %{path: path} do
    app = """
    defmodule App do
      def run, do: Lib.each(fn -> Lib.pay() end)
    end
    """

    rules = [{"App", deny: [:pay, :io]}]

    run = fn lib, cache ->
      modules = compile("#{app}\ndefmodule Lib do\nuse Ineffective\n#{lib}\nend")
      options = options(modules, [effects: [pay: []]] ++ cache)
      for violation <- Ineffective.check([App], rules, options), do: violation.effect
    end

    for {lib, expected} <- [
          {"def each(f), do: f.()\ndef pay, do: 1", []},
          # The library calls what it is given in another way.
          {"def each(f), do: spawn(f)\ndef pay, do: :erlang.display(1)", [:io]},
          {"def each(_), do: 1\ndef pay, do: :erlang.display(1)", []},
          {"def each(f), do: f.()\n@effect :pay\ndef pay, do: 1", [:pay]},
          {"@handles :pay\ndef each(f), do: f.()\n@effect :pay\ndef pay, do: 1", []}
        ] do
      assert run.(lib, []) == expected
      assert run.(lib, cache: path) == expected
      assert run.(lib, cache: path) == expected
    end
  end

  test "a damaged file is ignored", %{path: path} do
    File.write!(path, "damaged")
    assert check(@code, path) == []
  end
end
