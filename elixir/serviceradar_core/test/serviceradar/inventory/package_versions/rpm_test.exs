defmodule ServiceRadar.Inventory.PackageVersions.RpmTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Inventory.PackageVersions.Rpm

  # The expected results are those of rpm's own test suite (tests/rpmvercmp.at).
  @published [
    {"1.0", :eq, "1.0"},
    {"1.0", :lt, "2.0"},
    {"2.0.1", :gt, "2.0"},
    {"2.0.1a", :gt, "2.0.1"},
    {"5.5p1", :lt, "5.5p2"},
    {"5.5p1", :lt, "5.5p10"},
    {"10xyz", :lt, "10.1xyz"},
    {"xyz10", :lt, "xyz10.1"},
    {"xyz.4", :lt, "8"},
    {"xyz.4", :lt, "2"},
    {"5.5p2", :lt, "5.6p1"},
    {"5.6p1", :lt, "6.5p1"},
    {"6.0.rc1", :gt, "6.0"},
    {"10b2", :gt, "10a1"},
    {"7.4.0", :gt, "7.4"},
    {"1.0aa", :gt, "1.0a"},
    {"10.0001", :eq, "10.1"},
    {"10.0001", :lt, "10.0039"},
    {"4.999.9", :lt, "5.0"},
    {"20101121", :lt, "20101122"},
    {"2_0", :eq, "2.0"},
    {"a+", :eq, "a_"},
    {"1.0~rc1", :lt, "1.0"},
    {"1.0~rc1", :lt, "1.0~rc2"},
    {"1.0~rc1~git123", :lt, "1.0~rc1"},
    {"1.0^", :gt, "1.0"},
    {"1.0^git1", :lt, "1.0^git2"},
    {"1.0^git1", :lt, "1.01"},
    {"1.0^20160101", :lt, "1.0.1"},
    {"1.0^20160101^git1", :gt, "1.0^20160101"},
    {"1.0~rc1^git1", :gt, "1.0~rc1"},
    {"1.0^git1~pre", :lt, "1.0^git1"}
  ]

  test "versions sort as rpm sorts them" do
    for {left, expected, right} <- @published do
      assert {left, Rpm.compare(left, right), right} == {left, {:ok, expected}, right}
      assert {right, Rpm.compare(right, left), left} == {right, {:ok, reverse(expected)}, left}
    end
  end

  test "the epoch decides first and the release last" do
    assert {:ok, :gt} = Rpm.compare("1:1.0-1", "2.0-1")
    assert {:ok, :eq} = Rpm.compare("0:1.0-1", "1.0-1")
    assert {:ok, :lt} = Rpm.compare("1.0-1.el9_4", "1.0-2.el9")
    assert {:ok, :lt} = Rpm.compare("1.0-9", "1.1-1")
  end

  test "a version without a release matches every release" do
    assert {:ok, :eq} = Rpm.compare("1.0", "1.0-5.el9")
    assert {:ok, :lt} = Rpm.compare("1.0", "1.1-5.el9")
  end

  test "text that is not a version is an error" do
    assert {:error, :invalid_version} = Rpm.compare("", "1.0")
    assert {:error, :invalid_version} = Rpm.compare("1.0-1-1", "1.0")
    assert {:error, :invalid_version} = Rpm.compare(nil, "1.0")
  end

  test "there is no newest version among text that is not a version" do
    assert {:ok, "1:1.0-1"} = Rpm.newest(["2.0-1", "1:1.0-1", "1.5-1"])

    for versions <- [["not a version", "1.0-1"], ["1.0-1", "not a version"], ["1.0-1", nil]],
        do: assert({:error, :invalid_version} = Rpm.newest(versions))
  end

  defp reverse(:lt), do: :gt
  defp reverse(:gt), do: :lt
  defp reverse(:eq), do: :eq
end
