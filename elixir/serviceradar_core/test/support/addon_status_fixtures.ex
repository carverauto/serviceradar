defmodule ServiceRadar.TestSupport.AddonStatusFixtures do
  @moduledoc false

  import ExUnit.Callbacks, only: [on_exit: 1]

  alias Serviceradar.Agent.Addon.V1.TelemetryBatch
  alias Serviceradar.Agent.Addon.V1.TelemetrySource

  def addon_status_with(records) do
    %{
      source: "addon:powerdns",
      service_type: "native-addon",
      service_name: "addon-telemetry",
      agent_id: "ns03",
      gateway_id: "gateway-a",
      partition: "prod-east",
      source_ip: "192.0.2.55",
      message:
        TelemetryBatch.encode(%TelemetryBatch{
          source: %TelemetrySource{source_type: "powerdns", source_instance: "ns03"},
          records: records
        })
    }
  end

  def attach_unpublished_counter(name) do
    parent = self()

    :telemetry.attach(
      name,
      [:serviceradar, :status_handler, :addon_telemetry, :unpublished],
      fn _event, measurements, metadata, _config ->
        send(parent, {:unpublished, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(name) end)
  end
end
