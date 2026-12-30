defmodule Mix.Tasks.Compile.IneffectiveTest do
  use ExUnit.Case, async: true

  # Runs Mix as a separate process on a new project, just as a user would.
  @moduletag :tmp_dir

  @mixfile """
  defmodule Fixture.MixProject do
    use Mix.Project

    def project do
      [
        app: :fixture,
        version: "0.1.0",
        compilers: Mix.compilers() ++ [:ineffective],
        deps: [{:ineffective, path: PATH, runtime: false}],
        ineffective: [rules: [{"Fixture.Core.*", deny: :all}]]
      ]
    end
  end
  """

  setup %{tmp_dir: dir} do
    write(dir, "mix.exs", String.replace(@mixfile, "PATH", inspect(File.cwd!())))
    write(dir, "lib/core.ex", "defmodule Fixture.Core do\n  def double(x), do: x * 2\nend\n")

    write(dir, "lib/fixture.ex", """
    defmodule Fixture do
      def run, do: IO.puts(Fixture.Core.double(1))
    end
    """)

    :ok
  end

  defp write(dir, name, content) do
    path = Path.join(dir, name)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
  end

  defp mix(dir, args) do
    System.cmd("mix", args, cd: dir, stderr_to_stdout: true, env: [{"MIX_ENV", "dev"}])
  end

  test "checks a project whenever it is compiled", %{tmp_dir: dir} do
    assert {_, 0} = mix(dir, ["compile"])

    write(dir, "lib/core.ex", """
    defmodule Fixture.Core do
      def double(x) do
        log(x)
        x * 2
      end

      defp log(x), do: IO.puts(x)
    end
    """)

    assert {output, 1} = mix(dir, ["compile"])
    assert output =~ ~s(Fixture.Core.double/1 has the effect :io)
    assert output =~ ~s(denied by the rule for "Fixture.Core.*")
    assert output =~ "lib/core.ex:7"

    # Nothing has changed, but the error is still there.
    assert {again, 1} = mix(dir, ["compile"])
    assert output == "Compiling 1 file (.ex)\n" <> again

    allowed = String.replace(@mixfile, "deny: :all", "deny: :all, allow: [:io]")
    write(dir, "mix.exs", String.replace(allowed, "PATH", inspect(File.cwd!())))
    assert {_, 0} = mix(dir, ["compile"])

    assert {output, 0} = mix(dir, ["ineffective", "--explain", "Fixture.*"])
    assert output =~ "Fixture.run/0\n  effects: :io"
    assert output =~ "Fixture.Core.log/1 calls IO.puts/1 (lib/core.ex:7)"
  end

  test "reports an invalid configuration", %{tmp_dir: dir} do
    invalid = String.replace(@mixfile, "deny: :all", "deny: [:oi]")
    write(dir, "mix.exs", String.replace(invalid, "PATH", inspect(File.cwd!())))
    assert {output, 1} = mix(dir, ["compile"])
    assert output =~ "unknown effect :oi"
  end
end
