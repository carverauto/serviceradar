defmodule ServiceRadar.Inventory.DistroSecurity.Rules.KernelTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Inventory.DistroSecurity.Rules

  # Fixed in three maintained lines of releases, not yet in a fourth.
  @ranges [
    %{"introduced" => "4.2.0", "fixed" => "5.10.213"},
    %{"introduced" => "5.11.0", "fixed" => "6.1.82"},
    %{"introduced" => "6.2.0"},
    %{"introduced" => "6.7.0", "fixed" => "6.10"}
  ]

  for {installed, expected} <- [
        {"4.1.9", :not_affected},
        {"4.2", {:affected, "5.10.213"}},
        {"5.10.212-handmade", {:affected, "5.10.213"}},
        {"5.10.213-handmade", {:fixed, "5.10.213"}},
        {"5.11.0", {:affected, "6.1.82"}}
      ] do
    test "#{installed} is compared with the fix of its own line" do
      assert Rules.decide(
               Rules.Kernel,
               %{"status" => "affected", "ranges" => Enum.take(@ranges, 2)},
               unquote(installed),
               %{}
             ) == unquote(Macro.escape(expected))
    end
  end

  test "a line without a fix stays affected" do
    entry = %{"status" => "affected", "ranges" => [Enum.at(@ranges, 2)]}
    assert Rules.decide(Rules.Kernel, entry, "6.2.1", %{}) == {:affected, nil}
  end

  # kernel.org: a release candidate comes before the release it is for.
  test "a release candidate does not have the fix of the release" do
    entry = %{"status" => "affected", "ranges" => [Enum.at(@ranges, 3)]}

    assert Rules.decide(Rules.Kernel, entry, "6.10.0-rc7-handmade", %{}) == {:affected, "6.10"}
    assert Rules.decide(Rules.Kernel, entry, "6.10.0-handmade", %{}) == {:fixed, "6.10"}
  end

  test "text that is not a release is not decided" do
    entry = %{"status" => "affected", "ranges" => @ranges}
    assert Rules.decide(Rules.Kernel, entry, "handmade", %{}) == :invalid_version
  end
end
