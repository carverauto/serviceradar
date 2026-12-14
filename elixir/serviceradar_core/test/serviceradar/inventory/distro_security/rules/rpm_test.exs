defmodule ServiceRadar.Inventory.DistroSecurity.Rules.RpmTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Inventory.DistroSecurity.Rules

  defp decide(ranges, installed, package \\ %{}) do
    entry = %{"status" => "affected", "ranges" => ranges}
    Rules.decide(Rules.Rpm, entry, installed, Map.merge(%{release: "9.6"}, package))
  end

  test "a version below the fix is affected and the fix itself is not" do
    ranges = [%{"fixed" => "1:2.4-3.el9"}]

    assert {:affected, "1:2.4-3.el9"} = decide(ranges, "1:2.4-2.el9")
    assert {:affected, "1:2.4-3.el9"} = decide(ranges, "2.9-9.el9")
    assert {:fixed, "1:2.4-3.el9"} = decide(ranges, "1:2.4-3.el9")
    assert :invalid_version = decide(ranges, "not a version")
    assert :invalid_version = decide(ranges, nil)
  end

  test "a problem without a fix affects every version up to the last listed one" do
    assert {:affected, nil} = decide([%{}], "1.0-1.el9")

    last_affected = [%{"last_affected" => "2.4-3"}]
    assert {:affected, nil} = decide(last_affected, "2.4-3.azl3")
    assert {:affected, nil} = decide(last_affected, "2.4-2.azl3")
    assert :not_affected = decide(last_affected, "2.4-4.azl3")
  end

  test "a build for a minor release is compared with the fix for that minor release" do
    ranges = [
      %{"fixed" => "2.4-3.el9_4.2"},
      %{"fixed" => "2.4-9.el9_6"},
      %{"fixed" => "2.4-20.el9"}
    ]

    assert {:fixed, "2.4-3.el9_4.2"} = decide(ranges, "2.4-3.el9_4.2")
    assert {:affected, "2.4-3.el9_4.2"} = decide(ranges, "2.4-3.el9_4.1")
    assert {:affected, "2.4-9.el9_6"} = decide(ranges, "2.4-8.el9_6")
    # No fix was published for 9.5, so the newest one counts.
    assert {:affected, "2.4-20.el9"} = decide(ranges, "2.4-10.el9_5")
  end

  test "a build that does not name its minor release uses the one of the host" do
    ranges = [%{"fixed" => "2.4-3.el9", "minors" => [2, 4]}, %{"fixed" => "2.4-9.el9"}]

    assert {:fixed, "2.4-3.el9"} = decide(ranges, "2.4-3.el9", %{release: "9.4"})
    assert {:affected, "2.4-9.el9"} = decide(ranges, "2.4-3.el9", %{release: "9.6"})
  end

  test "a fix built for one minor release also counts for the others it was published for" do
    ranges = [%{"fixed" => "2.4-3.el9_2", "minors" => [2, 4]}, %{"fixed" => "2.4-9.el9"}]

    assert {:fixed, "2.4-3.el9_2"} = decide(ranges, "2.4-4.el9", %{release: "9.4"})
    assert {:fixed, "2.4-3.el9_2"} = decide(ranges, "2.4-3.el9_2", %{release: "9.6"})
    assert {:affected, "2.4-9.el9"} = decide(ranges, "2.4-4.el9", %{release: "9.6"})
  end

  test "a module package is compared with the fix of its own stream" do
    ranges = [
      %{"fixed" => "1:18.20.4-1.module+el9.4.0+1+a"},
      %{"fixed" => "1:20.16.0-1.module+el9.4.0+2+b"}
    ]

    assert {:affected, "1:20.16.0" <> _} = decide(ranges, "1:20.11.0-1.module+el9.4.0+3+c")
    assert {:fixed, "1:18.20.4" <> _} = decide(ranges, "1:18.20.5-1.module+el9.4.0+4+d")
    assert :no_statement = decide(ranges, "1:22.2.0-1.module+el9.4.0+5+e")
    # The same package outside a module is another build.
    assert :no_statement = decide(ranges, "1:16.1.0-1.el9")
  end

  test "a problem without a fix belongs to the stream of the version it names" do
    last_affected = [%{"last_affected" => "1:20.11.0-1.module+el9.4.0+3+c"}]

    assert {:affected, nil} = decide(last_affected, "1:20.11.0-1.module+el9.4.0+3+c")
    assert :not_affected = decide(last_affected, "1:20.11.0-2.module+el9.4.0+4+d")
    assert :no_statement = decide(last_affected, "1:18.20.5-1.module+el9.4.0+4+d")
    assert :no_statement = decide(last_affected, "1:16.1.0-1.el9")

    # Without any version it is about every build.
    assert {:affected, nil} = decide([%{}], "1:20.11.0-1.module+el9.4.0+3+c")
  end

  test "parallel version lines are compared with the fix of their own line" do
    ranges = [%{"fixed" => "1.21.5-1"}, %{"introduced" => "1.22.0", "fixed" => "1.22.3-1"}]

    assert {:fixed, "1.21.5-1"} = decide(ranges, "1.21.6-1.azl3")
    assert {:affected, "1.22.3-1"} = decide(ranges, "1.22.1-1.azl3")
    assert {:fixed, "1.22.3-1"} = decide(ranges, "1.22.3-1.azl3")

    only_later = [%{"introduced" => "1.22.0", "fixed" => "1.22.3-1"}]
    assert :not_affected = decide(only_later, "1.21.6-1.azl3")
  end

  test "every range the installed version lies in counts" do
    ranges = [%{"fixed" => "2.0-1"}, %{"introduced" => "1.5-1", "fixed" => "1.5-2"}]

    assert {:affected, "2.0-1"} = decide(ranges, "1.9-1.azl3")
    assert {:affected, "2.0-1"} = decide(ranges, "1.5-1.azl3")
    assert {:fixed, "2.0-1"} = decide(ranges, "2.0-1.azl3")

    no_fix = [%{"last_affected" => "2.0-1"}, %{"introduced" => "1.5-1", "fixed" => "1.5-2"}]
    assert {:affected, nil} = decide(no_fix, "1.9-1.azl3")

    minor = [%{"fixed" => "2.4-3.el9_4"}, %{"introduced" => "2.0-1", "fixed" => "2.4-9.el9"}]
    assert {:fixed, "2.4-3.el9_4"} = decide(minor, "2.4-3.el9_4")
  end

  test "a range with text that is not a version is not decided" do
    for key <- ~w(introduced last_affected fixed) do
      assert {key, :invalid_version} ==
               {key, decide([%{key => "not a version"}, %{"fixed" => "2.0-1"}], "2.1-1.el9")}
    end
  end

  test "a problem that was listed again needs the newest fix" do
    ranges = [%{"fixed" => "2.4-3.el9"}, %{"fixed" => "2.4-5.el9"}]
    assert {:affected, "2.4-5.el9"} = decide(ranges, "2.4-4.el9")
  end

  test "decided statements do not look at the version" do
    assert :not_affected =
             Rules.decide(Rules.Rpm, %{"status" => "not_affected"}, "1.0-1", %{})

    assert :under_investigation =
             Rules.decide(Rules.Rpm, %{"status" => "under_investigation"}, "1.0-1", %{})
  end
end
