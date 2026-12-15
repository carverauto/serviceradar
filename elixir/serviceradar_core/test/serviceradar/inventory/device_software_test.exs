defmodule ServiceRadar.Inventory.DeviceSoftwareTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Inventory.DeviceSoftware

  # The expected orders are those of `dpkg --compare-versions`: the epoch, then
  # the upstream version, then the revision after the last hyphen.
  test "the highest fixed version compares the upstream version before the revision" do
    assert DeviceSoftware.highest_version(["1.2-10", "1.2.1-1"]) == "1.2.1-1"
    assert DeviceSoftware.highest_version(["1.2.3-2", "1.2.3+dfsg-1"]) == "1.2.3+dfsg-1"
  end

  test "the highest fixed version follows epochs, numbers by value and the tilde" do
    assert DeviceSoftware.highest_version(["2.0-9", "2.0-10"]) == "2.0-10"
    assert DeviceSoftware.highest_version(["1:1.0-1", "9.9-9"]) == "1:1.0-1"
    assert DeviceSoftware.highest_version(["1.0~rc1-1", "1.0-1"]) == "1.0-1"
    assert DeviceSoftware.highest_version(["1.0-1~bpo1", "1.0-1"]) == "1.0-1"
    assert DeviceSoftware.highest_version(["7.88.1-10+deb12u5", "7.88.1-10"]) == "7.88.1-10+deb12u5"
    assert DeviceSoftware.highest_version([]) == nil
  end
end
