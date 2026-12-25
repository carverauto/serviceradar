defmodule ServiceRadar.EventWriter.PluginCameraReferenceDbTest do
  @moduledoc """
  A plugin's reference to a camera resolves through the camera's inventory source
  for a device that carries no `integration_id`.
  """

  use ServiceRadar.DataCase, async: true

  import ServiceRadar.Test.CameraLifecycleFixtures

  alias ServiceRadar.EventWriter.PluginDeviceAttribution
  alias ServiceRadar.TestSupport

  @moduletag :integration

  @partition "default"

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup do
    vendor = "invented#{unique()}"
    device = create_device!("sr:camera-reference-#{unique()}")
    source = create_source!(device.uid, %{vendor: vendor, vendor_camera_id: "INVENTED:0001"})

    %{device: device, source: source, vendor: vendor, ref: "#{vendor}:camera:INVENTED:0001"}
  end

  test "names the camera's device, and no other reference resolves", ctx do
    others = [
      "#{ctx.vendor}:camera:INVENTED:0002",
      "#{ctx.vendor}:serial:INVENTED:0001",
      "other#{ctx.vendor}:camera:INVENTED:0001"
    ]

    assert lookup(@partition, [ctx.ref | others]) == %{{@partition, ctx.ref} => ctx.device.uid}
  end

  test "a device of another partition does not match", ctx do
    assert lookup("elsewhere", [ctx.ref]) == %{}
  end

  test "a deleted device does not match", ctx do
    soft_delete!(ctx.device.uid, "ui_delete")
    assert lookup(@partition, [ctx.ref]) == %{}
  end

  defp lookup(partition, refs),
    do: PluginDeviceAttribution.lookup_partition(partition, refs, system_actor())
end
