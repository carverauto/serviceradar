defmodule ServiceRadar.Inventory.PackageVersions.ApkTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Inventory.PackageVersions.Apk

  # The expected results are those of apk-tools' own tests (test/version.data).
  @published [
    {"2.34", :gt, "0.1.0_alpha"},
    {"0.1.0_alpha", :eq, "0.1.0_alpha"},
    {"0.1.0_alpha", :lt, "0.1.3_alpha"},
    {"0.1.0_alpha2", :gt, "0.1.0_alpha"},
    {"0.1.0_alpha", :lt, "2.2.39-r1"},
    {"1.0.4-r3", :lt, "1.0.4-r4"},
    {"1.0.4-r4", :lt, "1.6"},
    {"1.1", :gt, "1.1_alpha1"},
    {"1.2.1", :gt, "1.2"},
    {"1.2", :lt, "1.3_alpha"},
    {"0.8_beta1", :lt, "0.8_beta2"},
    {"2.3.0b-r1", :lt, "2.3.0b-r2"},
    {"0.12", :lt, "0.13_beta1"},
    {"3.1_p16", :lt, "3.1_p17"},
    {"1.06-r6", :lt, "006"},
    {"006", :gt, "1.0.0"},
    {"1.2.2-r1", :gt, "1.2.2"},
    {"2.01.01_alpha10", :gt, "0.94"},
    {"0.94", :lt, "1.0"},
    {"1.39", :gt, "1.00_beta2"},
    {"1.02.07", :lt, "1.02.10-r1"},
    {"1.07-r1", :lt, "1.07.5"},
    {"4.2.52_p2-r1", :lt, "4.2.52_p4-r2"},
    {"2.12r-r4", :lt, "2.12r-r5"},
    {"1.1a", :lt, "1.3a"},
    {"0.9.8c-r1", :lt, "0.9.8d"},
    {"0.15.1b-r2", :gt, "0.15.1b"},
    {"2.9.11_pre20051101-r2", :lt, "2.9.11_pre20061021-r1"},
    {"0.10.1_rc1", :gt, "0.10.0"},
    {"8.1.2.20050715-r1", :lt, "20030215"},
    {"1.3-r0", :lt, "1.3.1-r0"},
    {"1.3_pre1-r1", :lt, "1.3.2"},
    {"1.0_p10-r0", :gt, "1.0_p9-r0"},
    {"0.1.0_alpha_pre2", :lt, "0.1.0_alpha"},
    {"1.0.0_pre20191002222144-r0", :lt, "1.0.0_pre20210530193627-r0"}
  ]

  test "versions sort as apk sorts them" do
    for {left, expected, right} <- @published, do: assert_ordering(left, expected, right)
  end

  test "each suffix has its place before or after the release" do
    versions =
      ~w(1.2_alpha 1.2_beta 1.2_pre 1.2_rc 1.2 1.2_cvs 1.2_svn 1.2_git 1.2_hg 1.2_p 1.2a 1.2.0)

    for [left, right] <- Enum.chunk_every(versions, 2, 1, :discard),
        do: assert_ordering(left <> "-r1", :lt, right <> "-r0")
  end

  test "only the numbers after the first one are compared like a fraction" do
    assert_ordering("1.02-r0", :lt, "1.1-r0")
    assert_ordering("1.09-r0", :lt, "1.10-r0")
    assert_ordering("010-r0", :gt, "9-r0")
    assert_ordering("1.0-r01", :eq, "1.0-r1")
  end

  test "a commit does not change which build is newer" do
    assert_ordering("1.2~0a1b2c-r0", :lt, "1.2~0a1b2c-r1")
    assert_ordering("1.2~0a1b2c-r0", :lt, "1.2.1-r0")
  end

  # https://gitlab.alpinelinux.org/alpine/abuild/-/issues/10088
  test "a number after the letter is part of the version" do
    assert_ordering("6.6.2p1-r0", :lt, "6.6.2p2-r0")
    assert_ordering("6.6.2p1-r0", :lt, "6.6.2p1-r1")
    assert_ordering("6.6.2p1", :gt, "6.6.2_p2")
    assert_ordering("1.9.5p2-r0", :lt, "1.9.15_p5-r0")
  end

  test "text that is not a version is an error" do
    for text <- ["", "a", "1.0bc", "23_foo", "0.8.21.r2", "1.0-1", "1.0-r1-r2", "1:1.0", nil],
        do: assert({text, {:error, :invalid_version}} == {text, Apk.compare(text, "1.0-r0")})
  end

  defp assert_ordering(left, expected, right) do
    assert {left, Apk.compare(left, right), right} == {left, {:ok, expected}, right}
    assert {right, Apk.compare(right, left), left} == {right, {:ok, reverse(expected)}, left}
  end

  defp reverse(:lt), do: :gt
  defp reverse(:gt), do: :lt
  defp reverse(:eq), do: :eq
end
