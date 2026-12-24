defmodule ServiceRadar.Camera.SensorKindIngestTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Camera.InventoryIngestor

  test "writes a known sensor kind and leaves the stored one alone for any other report" do
    for {fields, expected} <- [
          {%{"sensor_kind" => "radar"}, {:ok, :radar}},
          {%{"sensor_kind" => "camera"}, {:ok, :camera}},
          {%{}, :error},
          {%{"sensor_kind" => ""}, :error},
          {%{"sensor_kind" => "lidar"}, :error},
          {%{"sensor_kind" => %{"kind" => "radar"}}, :error}
        ] do
      assert Map.fetch(ingested_source(fields), :sensor_kind) == expected, inspect(fields)
    end
  end

  defp ingested_source(fields) do
    parent = self()

    descriptor =
      Map.merge(
        %{"device_uid" => "device-yard", "vendor" => "axis", "camera_id" => "yard-1"},
        fields
      )

    assert :ok =
             InventoryIngestor.ingest(
               %{"camera_descriptors" => [descriptor]},
               %{agent_id: "agent-invented"},
               source_upsert: fn attrs, _actor ->
                 send(parent, {:source_upsert, attrs})
                 {:ok, %{id: Ecto.UUID.generate()}}
               end,
               profile_upsert: fn attrs, _actor -> {:ok, attrs} end,
               resolve_device_uid: fn _descriptor, _status, _actor -> nil end,
               device_sync: fn _, _, _, _ -> :ok end
             )

    assert_received {:source_upsert, attrs}
    attrs
  end
end
