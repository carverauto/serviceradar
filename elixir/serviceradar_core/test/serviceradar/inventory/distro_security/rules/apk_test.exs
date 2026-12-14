defmodule ServiceRadar.Inventory.DistroSecurity.Rules.ApkTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Inventory.DistroSecurity.Rules

  defp decide(ranges, installed),
    do: Rules.decide(Rules.Apk, %{"status" => "affected", "ranges" => ranges}, installed, %{})

  test "a version below the fix is affected and the fix itself is not" do
    ranges = [%{"fixed" => "3.1.4_p2-r1"}]

    assert {:affected, "3.1.4_p2-r1"} = decide(ranges, "3.1.4_p2-r0")
    assert {:affected, "3.1.4_p2-r1"} = decide(ranges, "3.1.4_rc1-r5")
    assert {:fixed, "3.1.4_p2-r1"} = decide(ranges, "3.1.4_p2-r1")
    assert {:fixed, "3.1.4_p2-r1"} = decide(ranges, "3.1.10-r0")
  end

  test "a version older than the problem is not affected" do
    ranges = [%{"introduced" => "2.4.0", "fixed" => "2.6.1-r0"}]

    assert :not_affected = decide(ranges, "2.3.9-r4")
    assert {:affected, "2.6.1-r0"} = decide(ranges, "2.4.0-r0")
  end

  test "a problem that was listed again needs the newest fix" do
    # In the order of the text, as Alpine's data has them.
    ranges = [%{"fixed" => "103.0.60.134-r0"}, %{"fixed" => "103.0.60.53-r0"}]

    assert {:affected, "103.0.60.134-r0"} = decide(ranges, "103.0.60.53-r0")
    assert {:fixed, "103.0.60.134-r0"} = decide(ranges, "103.0.60.134-r0")
  end

  test "a fix in version zero means that the package never had the problem" do
    for fix <- ["0", "0-r0"], installed <- ["2099.01.01-r0", "0_alpha1-r0"] do
      assert :not_affected = decide([%{"fixed" => fix}], installed)
    end
  end

  test "text that is not a version is not decided" do
    assert :invalid_version = decide([%{"fixed" => "0.8.21.r2"}], "0.8.22-r0")
    assert :invalid_version = decide([%{"fixed" => "0.8.21-r2"}], "not a version")
    assert :invalid_version = decide([%{"fixed" => "0.8.21-r2"}], nil)
  end
end
