defmodule ServiceRadar.Plugins.AddonStatusIngestorTest do
  use ServiceRadar.DataCase, async: true

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Plugins.AddonStatus
  alias ServiceRadar.Plugins.AddonStatusIngestor

  require Ash.Query

  @moduletag :integration

  setup_all do
    ServiceRadar.TestSupport.start_core!()
    :ok
  end

  setup do
    {:ok, agent_uid: "addon-status-agent-#{:erlang.unique_integer([:positive])}"}
  end

  defp agent_status(agent_uid, sidecars) do
    payload = Jason.encode!(%{"capabilities" => [], "sidecars" => sidecars})

    %{
      service_name: "agent",
      service_type: "agent",
      source: "status",
      agent_id: agent_uid,
      message: payload
    }
  end

  defp statuses_for(agent_uid) do
    AddonStatus
    |> Ash.Query.for_read(:by_agent, %{agent_uid: agent_uid}, actor: SystemActor.system(:test))
    |> Ash.read!()
  end

  test "ingests addon sidecars into the read model, ignoring non-addon sidecars", %{
    agent_uid: agent_uid
  } do
    :ok =
      AddonStatusIngestor.ingest(
        agent_status(agent_uid, [
          %{
            "name" => "addon:sample",
            "state" => "running",
            "pid" => 1234,
            "restart_count" => 0,
            "version" => "0.2.0",
            "arch" => "arm64"
          },
          %{
            "name" => "addon:broken",
            "state" => "circuit_open",
            "restart_count" => 5,
            "last_error" => "boom"
          },
          %{
            "name" => "addon:partial",
            "state" => "degraded",
            "last_error" => "capture interface eth-test0 not present on this host"
          },
          %{"name" => "netprobe", "state" => "running"}
        ])
      )

    by_id = Map.new(statuses_for(agent_uid), &{&1.addon_id, &1})

    assert map_size(by_id) == 3
    refute Map.has_key?(by_id, "netprobe")

    assert by_id["sample"].state == "running"
    assert by_id["sample"].active == true
    assert by_id["sample"].pid == 1234
    assert by_id["sample"].version == "0.2.0"
    assert by_id["sample"].arch == "arm64"

    assert by_id["broken"].state == "circuit_open"
    assert by_id["broken"].active == false
    assert by_id["broken"].degradation_reason == "boom"
    assert by_id["broken"].restart_count == 5

    # Degraded is a running add-on that reported a host-side gap: it is active,
    # and its reason is kept for the operator.
    assert by_id["partial"].state == "degraded"
    assert by_id["partial"].active == true

    assert by_id["partial"].degradation_reason ==
             "capture interface eth-test0 not present on this host"
  end

  test "re-ingest upserts the existing row instead of duplicating", %{agent_uid: agent_uid} do
    :ok =
      AddonStatusIngestor.ingest(
        agent_status(agent_uid, [%{"name" => "addon:sample", "state" => "running"}])
      )

    assert [initial] = statuses_for(agent_uid)
    initial_reported_at = initial.reported_at
    initial_updated_at = initial.updated_at

    Process.sleep(5)

    :ok =
      AddonStatusIngestor.ingest(
        agent_status(agent_uid, [
          %{"name" => "addon:sample", "state" => "unhealthy", "last_error" => "degraded"}
        ])
      )

    assert [row] = statuses_for(agent_uid)
    assert row.state == "unhealthy"
    assert row.active == false
    assert row.degradation_reason == "degraded"
    assert DateTime.after?(row.reported_at, initial_reported_at)
    assert DateTime.after?(row.updated_at, initial_updated_at)
  end

  test "persists apply failure fields and marks overflowed values instead of slicing", %{
    agent_uid: agent_uid
  } do
    observed_nanos = DateTime.to_unix(~U[2026-11-08 18:00:00Z], :nanosecond)
    large_error = String.duplicate("y", 20_000)
    oversized_error = String.duplicate("x", 70_000)

    :ok =
      AddonStatusIngestor.ingest(
        agent_status(agent_uid, [
          %{
            "name" => "addon:netprobe",
            "state" => "running",
            "version" => "0.1.7",
            "desired_version" => "0.1.9",
            "apply_error" =>
              "locate agent updater for systemd install: release updater does not support required flag: --addon-version",
            "apply_disposition" => "permanent_failure",
            "apply_observed_at" => observed_nanos
          },
          %{
            "name" => "addon:large",
            "state" => "unhealthy",
            "last_error" => large_error
          },
          %{
            "name" => "addon:overflow",
            "state" => "unhealthy",
            "last_error" => oversized_error,
            "apply_disposition" => "bogus_disposition"
          }
        ])
      )

    by_id = Map.new(statuses_for(agent_uid), &{&1.addon_id, &1})

    assert by_id["netprobe"].version == "0.1.7"
    assert by_id["netprobe"].desired_version == "0.1.9"
    assert by_id["netprobe"].apply_disposition == "permanent_failure"

    assert by_id["netprobe"].apply_error =~
             "release updater does not support required flag: --addon-version"

    assert by_id["netprobe"].apply_observed_at == ~U[2026-11-08 18:00:00.000000Z]

    assert by_id["large"].degradation_reason == large_error
    assert by_id["overflow"].degradation_reason == "[overflow:70000_bytes]"
    assert by_id["overflow"].apply_disposition == "[unknown]"
  end

  test "sanitizes add-on health details and drops secret-bearing entries", %{
    agent_uid: agent_uid
  } do
    :ok =
      AddonStatusIngestor.ingest(
        agent_status(agent_uid, [
          %{
            "name" => "addon:nats-leaf",
            "state" => "running",
            "details" => %{
              "jetstream_ready" => true,
              "upstream_connected" => false,
              "store_dir" => "/var/lib/serviceradar/addons/nats-leaf/jetstream",
              "file_store_bytes" => 4_194_304,
              "memory_store_bytes" => 131_072,
              "creds_content" => "SYNTH-SECRET",
              "private_key_pem" => "-----BEGIN PRIVATE KEY-----synth",
              "random_note" => "-----BEGIN CERTIFICATE-----synth",
              "nested" => %{"ignored" => true}
            }
          }
        ])
      )

    assert [row] = statuses_for(agent_uid)
    assert row.addon_id == "nats-leaf"
    assert row.active == true

    assert row.details == %{
             "jetstream_ready" => true,
             "upstream_connected" => false,
             "store_dir" => "/var/lib/serviceradar/addons/nats-leaf/jetstream",
             "file_store_bytes" => 4_194_304,
             "memory_store_bytes" => 131_072
           }
  end
end
