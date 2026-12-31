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
      def run, do: :erlang.display(Fixture.Core.double(1))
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

      defp log(x), do: :erlang.display(x)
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
    assert output =~ "Fixture.Core.log/1 calls :erlang.display/1 (lib/core.ex:7)"
  end

  test "denies effects declared by the project", %{tmp_dir: dir} do
    configuration = """
    effects: [billing: ["Fixture.Legacy.pay/1"]],
            rules: [{"*", deny: [:billing]}, {"Fixture.Billing", allow: [:billing]}]
    """

    mixfile = String.replace(@mixfile, ~s(rules: [{"Fixture.Core.*", deny: :all}]), configuration)
    write(dir, "mix.exs", String.replace(mixfile, "PATH", inspect(File.cwd!())))

    write(dir, "lib/billing.ex", """
    defmodule Fixture.Billing do
      use Ineffective

      @effect :billing
      def charge(x), do: x
    end

    defmodule Fixture.Legacy do
      def pay(x), do: x
    end
    """)

    assert {output, 1} = mix(dir, ["compile"])
    assert output =~ "Fixture.Legacy.pay/1 has the effect :billing"
    refute output =~ "Fixture.Billing.charge/1 has"
    refute output =~ "warning"

    allowed =
      String.replace(
        mixfile,
        ~s({"Fixture.Billing"),
        ~s({"Fixture.Legacy", allow: [:billing]}, {"Fixture.Billing")
      )

    write(dir, "mix.exs", String.replace(allowed, "PATH", inspect(File.cwd!())))
    assert {_, 0} = mix(dir, ["compile"])

    write(dir, "lib/core.ex", """
    defmodule Fixture.Core do
      def double(x), do: Enum.map([x], &Fixture.Billing.charge/1)
    end
    """)

    assert {output, 1} = mix(dir, ["compile"])
    assert output =~ ~s(Fixture.Core.double/1 has the effect :billing, which is denied)
    assert output =~ "Fixture.Billing.charge/1 is declared to have the effect (lib/billing.ex:5)"

    assert {output, 0} = mix(dir, ["ineffective", "Fixture.Core.double/1"])
    assert output =~ "effects: :billing"

    # A typo.
    write(dir, "lib/other.ex", """
    defmodule Fixture.Other do
      use Ineffective
      @effect :biling
      def charge(x), do: x
    end
    """)

    assert {output, 1} = mix(dir, ["compile"])
    assert output =~ ~s(unknown effect :biling for "Fixture.Other.charge/1")
  end

  test "can turn off default assumptions", %{tmp_dir: dir} do
    write(dir, "lib/core.ex", """
    defmodule Fixture.Core do
      def double(x), do: :file.delete(x)
    end
    """)

    mixfile = String.replace(@mixfile, "deny: :all", "deny: [:fs]")
    write(dir, "mix.exs", String.replace(mixfile, "PATH", inspect(File.cwd!())))
    assert {output, 1} = mix(dir, ["compile"])
    assert output =~ "Fixture.Core.double/1 has the effect :fs"

    # This is inferred to send a message, so other rules are needed.
    mixfile = String.replace(mixfile, "rules:", "default_assumptions: false, rules:")
    mixfile = String.replace(mixfile, "deny: [:fs]", "deny: [:message]")
    write(dir, "mix.exs", String.replace(mixfile, "PATH", inspect(File.cwd!())))
    assert {output, 1} = mix(dir, ["compile"])
    assert output =~ "Fixture.Core.double/1 has the effect :message"

    assert {output, 0} = mix(dir, ["ineffective", "Fixture.Core.double/1"])
    assert output =~ ":message"
    refute output =~ ":fs"
  end

  test "reports an invalid configuration", %{tmp_dir: dir} do
    invalid = String.replace(@mixfile, "deny: :all", "deny: [:oi]")
    write(dir, "mix.exs", String.replace(invalid, "PATH", inspect(File.cwd!())))
    assert {output, 1} = mix(dir, ["compile"])
    assert output =~ "unknown effect :oi"
  end
end
