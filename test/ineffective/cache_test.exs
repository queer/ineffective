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
    {_key, _missing, _exporters, _answers, known} =
      path |> File.read!() |> :erlang.binary_to_term()

    known.summaries
  end

  setup %{tmp_dir: dir} do
    %{path: Path.join(dir, "cache")}
  end

  test "keeps summaries, but only those in use", %{path: path} do
    assert check(@code, path) == []
    assert Enum.any?(Map.keys(summaries(path)), &match?({:variant, {Enum, :map, 2}, _}, &1))
    assert is_map_key(summaries(path), {App, :run, 1})

    code = "defmodule App do\ndef run(x), do: help(x)\ndefp help(x), do: x\nend"
    check(code, path)
    assert is_map_key(summaries(path), {App, :help, 1})
    check(String.replace(code, "do: help(x)", "do: x"), path)
    refute is_map_key(summaries(path), {App, :help, 1})
  end

  test "is only written if there is something new", %{path: path} do
    code = @code <> "\ndefmodule Other do\nend"
    check(code, path)
    File.touch!(path, 0)
    check(code, path)
    assert File.stat!(path, time: :posix).mtime == 0
  end

  test "results are the same as without a cache after any change", %{path: path} do
    code = """
    defmodule App do
      # comment
      def run(x), do: each(x, fn y -> log(y) end)
      def other(x), do: each(x, fn y -> y end)
      defp each(x, f), do: Enum.map(x, f)
      def loop(x) do
        # comment
        if step(x), do: loop(x - 1), else: log(x)
      end
      defp step(x), do: (Process.put(:a, x); x > 1)
      defp log(x), do: :erlang.display(x)
      def typed(x), do: pass(x)
      defp pass(x), do: test(x)
      defp test(x) when is_atom(x), do: x
      defp test(x), do: x.go()
      # type
      def pick(x), do: :erlang.binary_to_term(x)
      def named(x), do: to_string(pick(x))
      def any(f), do: apply(__MODULE__, f, [1])
      def typed_call, do: only(:a)
      @spec only(atom) :: atom
      def only(x), do: log(x)
    end
    """

    versions = [
      code,
      # Lines move, and come back.
      String.replace(code, "# comment", "# comment\n\n"),
      String.replace(code, "defp each(x, f), do: ", "\n\ndefp each(x, f), do: \n\n"),
      String.replace(code, "if step(x), do: loop(x - 1), else: log(x)", """
      if step(x),
        do: loop(x - 1),
        else: log(x)
      """),
      code,
      # An effect disappears from functions calling each other, and comes back.
      String.replace(code, "(Process.put(:a, x); x > 1)", "x > 1"),
      code,
      String.replace(code, "do: :erlang.display(x)", "do: {x}"),
      String.replace(code, "fn y -> y end", "fn y -> [y, log(y)] end"),
      String.replace(code, "defp test(x) when is_atom(x), do: x\n", ""),
      String.replace(code, "def other(x), do: each(x, fn y -> y end)", ""),
      String.replace(code, "defp log(x)", "def log(x)"),
      # Dynamic calls may reach new functions, but not private ones.
      String.replace(code, "# type", "def new(_), do: node()"),
      String.replace(code, "def other(x)", "def other(_, x)"),
      String.replace(code, "def loop(x)", "defp loop(x)"),
      # With this, the call fails.
      String.replace(code, "only(atom) :: atom", "only(integer) :: atom"),
      # This decides which implementation of a protocol is called.
      String.replace(code, "# type", "@spec pick(binary) :: integer"),
      code <> "\ndefmodule New do\ndef go, do: self()\nend",
      code
    ]

    for version <- versions do
      modules = compile(version)
      options = options(modules)
      rules = [{"*", deny: :all}]
      check = &Ineffective.check(Keyword.keys(modules), rules, options ++ &1)
      assert check.(cache: path) == check.([])
    end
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

  test "the closest origin is found, whatever was known before", %{path: path} do
    code = """
    defmodule App do
      def run(x), do: [Enum.map(x, fn y -> far(y) end), near(x)]
      defp far(x), do: :erlang.display(x)
      defp near(x), do: x
    end
    """

    changed = String.replace(code, "near(x), do: x", "near(x), do: :erlang.display(x)")

    for {version, line} <- [{code, 3}, {changed, 4}] do
      modules = compile(version)
      check = &Ineffective.check([App], [{"App", deny: [:io]}], options(modules, &1))
      assert [%{site: {"sample.ex", ^line}}] = violations = check.(cache: path)
      assert violations == check.([])
    end
  end

  test "changes around functions with assumptions are noticed", %{path: path} do
    app = """
    defmodule App do
      def run(x), do: to_string(Lib.get(x))
      def other, do: apply(Lib, :other, [])
    end
    """

    libraries = [
      "def get(x), do: x",
      "@spec get(term) :: integer\ndef get(x), do: x",
      "@type t :: integer\n@spec get(term) :: t\ndef get(x), do: x",
      "@type t :: list\n@spec get(term) :: t\ndef get(x), do: x",
      "def get(x), do: x\ndef other, do: 1",
      "def get(x), do: x\ndefp other, do: 1\ndef third, do: other()",
      "def third, do: 1",
      "def get(x), do: x"
    ]

    for assume <- [[{"Lib.get/1", [:pay]}], [{"Lib", [:pay]}]], library <- libraries do
      modules = compile("#{app}\ndefmodule Lib do\n#{library}\nend")
      options = options(modules, effects: [pay: []], assume: assume)
      check = &Ineffective.check([App, Lib], [{"App", deny: :all}], options ++ &1)
      expected = check.([])
      File.touch!(path, 0)
      assert check.(cache: path) == expected
      assert File.stat!(path, time: :posix).mtime != 0
      # What was stored is used without any change.
      File.touch!(path, 0)
      assert check.(cache: path) == expected
      assert File.stat!(path, time: :posix).mtime == 0
    end
  end

  test "functions becoming private are noticed", %{path: path} do
    code = """
    defmodule App do
      def run, do: Lib.go()
    end

    defmodule Lib do
      def go, do: :erlang.display(1)
      def other, do: go()
    end
    """

    assert {{App, :run, 0}, :io} in check(code, path)
    refute {{App, :run, 0}, :io} in check(String.replace(code, "def go", "defp go"), path)
    assert {{App, :run, 0}, :io} in check(code, path)
  end

  test "modules losing their debug info are noticed", %{path: path} do
    modules =
      compile(
        "defmodule App do\ndef run, do: Lib.go()\nend\ndefmodule Lib do\ndef go, do: 1\nend"
      )

    {:ok, {Lib, stripped}} = :beam_lib.strip(modules[Lib])
    stripped = Keyword.put(modules, Lib, stripped)

    for modules <- [modules, stripped, modules] do
      check = &Ineffective.check([App, Lib], [{"App", deny: :all}], options(modules, &1))
      assert check.(cache: path) == check.([])
    end

    assert Ineffective.check([App], [{"App", deny: :all}], options(stripped)) != []
  end

  test "a damaged file is ignored", %{path: path} do
    File.write!(path, "damaged")
    assert check(@code, path) == []
  end
end
