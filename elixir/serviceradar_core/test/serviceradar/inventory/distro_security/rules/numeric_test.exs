defmodule ServiceRadar.Inventory.DistroSecurity.Rules.NumericTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Inventory.DistroSecurity.Rules

  defp decide(rules, fixed, installed),
    do: Rules.decide(rules, %{"status" => "affected", "fixed" => fixed}, installed, %{})

  test "a macOS version is compared by its numbers" do
    assert {:affected, "98.10"} = decide(Rules.MacOS, "98.10", "98.9.2")
    assert {:fixed, "98.10"} = decide(Rules.MacOS, "98.10", "98.10")
    assert {:fixed, "98.10"} = decide(Rules.MacOS, "98.10", "98.10.0")
    assert {:fixed, "98.10"} = decide(Rules.MacOS, "98.10", "98.10.1")
    assert :invalid_version = decide(Rules.MacOS, "98.10", nil)
  end

  test "a Windows build is compared only with builds of the same release" do
    fixed = "10.0.26100.1000"

    assert {:affected, ^fixed} = decide(Rules.Windows, fixed, "10.0.26100.999")
    assert {:fixed, ^fixed} = decide(Rules.Windows, fixed, "10.0.26100.1000")
    assert :no_statement = decide(Rules.Windows, fixed, "10.0.26200.1")
    assert :no_statement = decide(Rules.Windows, fixed, "10.0.26100")
    assert :invalid_version = decide(Rules.Windows, fixed, "unknown")
  end
end
