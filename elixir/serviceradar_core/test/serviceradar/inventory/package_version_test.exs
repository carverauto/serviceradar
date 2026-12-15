defmodule ServiceRadar.Inventory.PackageVersionTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Inventory.PackageVersion

  # Debian Policy 5.6.12 "Version": epoch, then upstream version, then the
  # revision after the last hyphen; in the non-digit parts `~` sorts before
  # everything, even the end of a part, and letters sort before non-letters.
  # Its example order of parts is "~~, ~~a, ~, the empty part, a". The other
  # orders are those `dpkg --compare-versions` gives.
  @dpkg_ascending [
    ["1.0~~", "1.0~~a", "1.0~", "1.0", "1.0a"],
    ["1.2-10", "1.2.1-1"],
    ["1.2.3-2", "1.2.3+dfsg-1"],
    ["1.0+20240101-1", "1.0.1-1"],
    ["1.0-1~20240101", "1.0-1~rc1"],
    ["1.2-10-1", "1.2.1-1"],
    ["1.0~rc1-1", "1.0-1"],
    ["2.0-9", "2.0-10"],
    ["9.9-9", "1:1.0-1"]
  ]

  # Cases of tests/rpmvercmp.at of rpm, as {left, right, rpmvercmp result}.
  @rpmvercmp [
    {"1.0", "1.0", 0},
    {"1.0", "2.0", -1},
    {"2.0.1", "2.0", 1},
    {"2.0.1a", "2.0.1", 1},
    {"5.5p1", "5.5p2", -1},
    {"5.5p10", "5.5p1", 1},
    {"10xyz", "10.1xyz", -1},
    {"xyz10", "xyz10.1", -1},
    {"1.0aa", "1.0a", 1},
    {"2a", "2.0", -1},
    {"1.0~rc1", "1.0", -1},
    {"1.0~rc1", "1.0~rc2", -1},
    {"1.0~rc1~git123", "1.0~rc1", -1},
    {"1.0^", "1.0", 1},
    {"1.0^git1", "1.0", 1},
    {"1.0^git1", "1.01", -1},
    {"1.0^20160101", "1.0.1", -1},
    {"1.0^20160101^git1", "1.0^20160101", 1},
    {"1.0~rc1^git1", "1.0~rc1", 1},
    {"1.0^git1~pre", "1.0^git1", -1}
  ]

  test "dpkg versions follow the order of Debian Policy" do
    for versions <- @dpkg_ascending,
        {lower, higher} <- Enum.zip(versions, tl(versions)) do
      assert PackageVersion.compare("dpkg", lower, higher) == -1, "#{lower} < #{higher}"
      assert PackageVersion.compare("dpkg", higher, lower) == 1, "#{higher} > #{lower}"
    end

    assert PackageVersion.compare("dpkg", "0:1.1-1", "1.1-1") == 0
    assert PackageVersion.fixed_versions("dpkg", ["1.2.1-1", "1.2-10"]) == ["1.2.1-1"]
  end

  test "rpm versions follow rpmvercmp" do
    for {left, right, expected} <- @rpmvercmp do
      assert PackageVersion.compare("rpm", left, right) == expected,
             "rpmvercmp(#{left}, #{right})"
    end

    assert PackageVersion.fixed_versions("rpm", ["1.0^20240101-1", "1.0.1-1"]) == ["1.0.1-1"]
  end

  # rpmverCmp of lib/rpmver.c compares the releases only when both versions
  # have one, so a version without a release equals every release of it.
  test "an rpm version without a release is not named over its releases" do
    assert PackageVersion.compare("rpm", "1.0", "1.0-2") == 0
    assert PackageVersion.compare("rpm", "1.0-1", "1.0-2") == -1

    assert PackageVersion.fixed_versions("rpm", ["1.0-1", "1.0-2", "1.0"]) ==
             ["1.0", "1.0-1", "1.0-2"]

    assert PackageVersion.fixed_versions("rpm", ["1.0-1", "1.1"]) == ["1.1"]
  end

  test "names every fixed version when they cannot be compared" do
    assert PackageVersion.fixed_versions("apk", ["1.2-r1", "1.10-r0"]) == ["1.10-r0", "1.2-r1"]
    assert PackageVersion.fixed_versions("dpkg", ["1.0-1", "1.0 beta"]) == ["1.0 beta", "1.0-1"]
    assert PackageVersion.fixed_versions("dpkg", []) == []
    assert PackageVersion.fixed_versions("dpkg", ["1.0-", "1.1-1"]) == ["1.0-", "1.1-1"]
    assert PackageVersion.fixed_versions("dpkg", ["0:1.1-1", "1.1-1"]) == ["0:1.1-1", "1.1-1"]
  end
end
