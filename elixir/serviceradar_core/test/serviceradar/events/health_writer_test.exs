defmodule ServiceRadar.Events.HealthWriterTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Events.HealthWriter
  alias ServiceRadar.Infrastructure.HealthEvent

  defp health_event(overrides) do
    struct(
      HealthEvent,
      Map.merge(
        %{
          entity_type: :core,
          entity_id: "seasonal-baseline-freshness",
          old_state: :healthy,
          new_state: :unhealthy,
          reason: :health_check_failed,
          node: "serviceradar_core@node-a",
          metadata: %{"freshness_hours" => 26},
          recorded_at: ~U[2026-09-12 10:00:00Z]
        },
        overrides
      )
    )
  end

  # The stored internal log used to carry only ingest metadata as attributes,
  # so no event rule could match a core check going unhealthy and no incident
  # could be grouped per check. The `health` block is what the seeded
  # promotion and stateful rules key on.
  test "payload carries a structured health block for rule matching and grouping" do
    payload = HealthWriter.payload(health_event(%{}))

    assert payload.log_name == "health.state_change"
    assert payload.severity_id == 4

    assert payload.attributes == %{
             "health" => %{
               "entity_type" => "core",
               "entity_id" => "seasonal-baseline-freshness",
               "old_state" => "healthy",
               "new_state" => "unhealthy",
               "reason" => "health_check_failed"
             }
           }

    assert payload.message =~ "seasonal-baseline-freshness"
  end

  test "a recovery is informational and says so in the health block" do
    payload = HealthWriter.payload(health_event(%{old_state: :unhealthy, new_state: :healthy}))

    assert payload.severity_id == 1
    assert payload.attributes["health"]["new_state"] == "healthy"
    assert payload.attributes["health"]["old_state"] == "unhealthy"
  end

  test "missing reason and node do not break the health block" do
    payload = HealthWriter.payload(health_event(%{reason: nil, node: nil}))

    assert payload.attributes["health"]["reason"] == nil
    assert payload.attributes["health"]["entity_id"] == "seasonal-baseline-freshness"
  end

  test "agent transitions include agent_id and optional device_uid in attributes" do
    payload =
      HealthWriter.payload(
        health_event(%{
          entity_type: :agent,
          entity_id: "agent-edge-01",
          old_state: :connected,
          new_state: :disconnected,
          metadata: %{gateway_id: "gw-1", device_uid: "sr:agent-host-01"}
        })
      )

    assert payload.attributes["agent_id"] == "agent-edge-01"
    assert payload.attributes["device_uid"] == "sr:agent-host-01"
    assert payload.attributes["health"]["entity_type"] == "agent"
    assert payload.attributes["health"]["entity_id"] == "agent-edge-01"
  end

  test "agent transitions accept string-keyed device_uid and omit blank device_uid" do
    with_string_key =
      HealthWriter.payload(
        health_event(%{
          entity_type: :agent,
          entity_id: "agent-edge-02",
          old_state: :connected,
          new_state: :disconnected,
          metadata: %{"gateway_id" => "gw-1", "device_uid" => "sr:agent-host-02"}
        })
      )

    assert with_string_key.attributes["agent_id"] == "agent-edge-02"
    assert with_string_key.attributes["device_uid"] == "sr:agent-host-02"

    for metadata <- [%{gateway_id: "gw-1"}, %{device_uid: nil}, %{device_uid: ""}] do
      without_device =
        HealthWriter.payload(
          health_event(%{
            entity_type: :agent,
            entity_id: "agent-edge-03",
            old_state: :connected,
            new_state: :disconnected,
            metadata: metadata
          })
        )

      assert without_device.attributes["agent_id"] == "agent-edge-03"
      refute Map.has_key?(without_device.attributes, "device_uid")
    end
  end
end
