defmodule ServiceRadar.TelemetryWriter.TrivyReportDbTest do
  use ServiceRadar.DataCase, async: false

  import ServiceRadar.TestSupport.TrivyReportFixtures

  alias ServiceRadar.Ingestion.TelemetryFields
  alias ServiceRadar.Repo
  alias ServiceRadar.TelemetryWriter.StateOwners.TrivyOwner
  alias ServiceRadar.TelemetryWriter.StateOwners.TrivyOwner.ReportRows
  alias ServiceRadar.TestSupport

  @moduletag :integration
  @subject "events.trivy.transition"

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup do
    %{key: Ecto.UUID.generate()}
  end

  test "preserves every child field, replays once, and updates the fixed version", %{key: key} do
    first = scan(key, 1, 3)
    assert {:ok, %{transition: :none}} = TrivyOwner.apply(first, options())
    assert {:ok, %{transition: :none}} = TrivyOwner.apply(first, options())
    next = scan(key, 2, 3, fix: "3")
    assert {:ok, %{transition: :none}} = TrivyOwner.apply(next, options())
    refute_received {:published, _, _}

    assert {:ok, report} = TelemetryFields.decode(next.report_fields)
    [vulnerability] = get_in(report, ["report", "report", "vulnerabilities"])

    expected_log =
      ReportRows.log_uuid(
        next.observation_id,
        DateTime.from_unix!(next.observed_at_ns, :nanosecond)
      )

    assert %{rows: [[^report, ^expected_log, nil]]} =
             query!(
               "SELECT raw_payload, log_uuid::text, last_promoted_digest FROM platform.trivy_reports WHERE event_uuid = $1",
               key
             )

    assert %{rows: [row]} =
             query!(
               """
               SELECT finding_id, log_uuid::text, title, severity_text, severity_id, agent_id,
                      device_uid, resource_kind, namespace, resource_name, container_name, pod_name,
                      pod_namespace, pod_uid, node_name, pod_ip, host_ip, image_repository, image_tag,
                      image_digest, package_name, package_purl, installed_version, fixed_version,
                      target, "references", raw_finding
               FROM platform.trivy_findings WHERE event_uuid = $1
               """,
               key
             )

    name = next.resource_name

    assert row == [
             "EXAMPLE-101",
             expected_log,
             "Example library needs an update",
             "MEDIUM",
             3,
             nil,
             nil,
             "Pod",
             "example",
             name,
             "worker",
             name,
             "example",
             "pod-#{key}",
             "worker-#{key}.example.org",
             "192.0.2.33",
             "198.51.100.27",
             "example/worker",
             "v1",
             "sha256:example",
             "libexample",
             "pkg:generic/libexample@1",
             "1",
             "3",
             "example/worker:v1",
             ["https://example.org/example-101"],
             vulnerability
           ]
  end

  test "a text or malformed state input cannot replace a promoted report", %{key: key} do
    good = scan(key, 1, 4)
    assert {:ok, %{transition: :new}} = TrivyOwner.apply(good, options())
    assert_received {:published, @subject, %{severity_id: 4}}

    for bytes <- [~s({"summary": {}}), <<10, 8, 0>>, <<>>] do
      bad = %{scan(key, 2, 3) | report_fields: bytes}

      assert {:error, {:trivy_report_upsert_failed, :invalid_field_list}} =
               TrivyOwner.apply(bad, options())
    end

    refute_received {:published, _, _}
    assert {:ok, report} = TelemetryFields.decode(good.report_fields)

    assert %{rows: [[^report, "s4:n1"]]} =
             query!(
               "SELECT raw_payload, last_promoted_digest FROM platform.trivy_reports WHERE event_uuid = $1",
               key
             )

    assert %{rows: [[4]]} =
             query!("SELECT severity_id FROM platform.trivy_findings WHERE event_uuid = $1", key)
  end

  test "the same explicit agent and device link reach the finding and the transition", %{key: key} do
    uid = "sr:#{Ecto.UUID.generate()}"
    agent = "agent-#{key}"
    input = scan(key, 1, 4, correlation: %{"device_uid" => uid, "agent_id" => agent})
    assert {:ok, %{transition: :new}} = TrivyOwner.apply(input, options())
    assert_received {:published, @subject, event}
    assert %{"agent_id" => ^agent, "device_uid" => ^uid} = event.metadata["service_radar"]

    assert %{rows: [[^agent, ^uid]]} =
             query!(
               "SELECT agent_id, device_uid FROM platform.trivy_findings WHERE event_uuid = $1",
               key
             )
  end

  test "a High transition is published only once across identical scans", %{key: key} do
    first = scan(key, 1, 4, count: 2)
    assert {:ok, %{transition: :new, alert_created?: false}} = TrivyOwner.apply(first, options())
    assert_received {:published, @subject, event}
    assert {event.activity_id, event.severity_id} == {1, 4}
    assert event.metadata["service_radar"]["transition"] == "new"

    for minute <- 2..3 do
      assert {:ok, %{transition: :none}} =
               TrivyOwner.apply(scan(key, minute, 4, count: 2), options())
    end

    refute_received {:published, _, _}
    assert digest(key) == "s4:n2"
  end

  test "changing severity creates one critical alert, then one resolution clears the digest", %{
    key: key
  } do
    assert {:ok, %{transition: :new}} = TrivyOwner.apply(scan(key, 1, 4), options())
    assert_received {:published, @subject, %{activity_id: 1}}
    critical = scan(key, 2, 5, count: 2)

    assert {:ok, %{transition: :changed, alert_created?: true}} =
             TrivyOwner.apply(critical, options())

    assert_received {:published, @subject, %{activity_id: 2, id: id}}
    assert alerts(id) == 1
    assert digest(key) == "s5:n2"
    assert {:ok, %{transition: :none}} = TrivyOwner.apply(critical, options())
    assert {:ok, %{transition: :resolved}} = TrivyOwner.apply(scan(key, 3, 3), options())

    assert_received {:published, @subject,
                     %{activity_id: 3, message: "Resolved below High: " <> _}}

    assert {:ok, %{transition: :none}} = TrivyOwner.apply(scan(key, 4, 3), options())
    refute_received {:published, _, _}
    assert is_nil(digest(key))
    assert alerts(id) == 1
  end

  test "a failed publish leaves the previous digest until the same transition succeeds", %{
    key: key
  } do
    state = scan(key, 1, 4)
    caller = self()

    down =
      Keyword.put(options(), :publish_transition_fn, fn _, event ->
        send(caller, {:tried, event.id})
        {:error, :unavailable}
      end)

    assert {:error, {:transition_publish_failed, :unavailable}} = TrivyOwner.apply(state, down)
    assert_received {:tried, id}
    assert is_nil(digest(key))

    assert {:ok, %{transition: :new, transition_event_id: ^id}} =
             TrivyOwner.apply(state, options())

    assert_received {:published, @subject, %{id: ^id}}
    assert digest(key) == "s4:n1"
    assert {:ok, %{transition: :none}} = TrivyOwner.apply(state, options())
    refute_received {:published, _, _}
  end

  test "a failed Critical alert leaves the digest pending and redelivery creates exactly one alert",
       %{key: key} do
    state = scan(key, 1, 5)
    down = Keyword.put(options(), :create_alert_fn, fn _, _ -> {:error, :unavailable} end)
    assert {:error, {:critical_alert_failed, :unavailable}} = TrivyOwner.apply(state, down)
    assert_received {:published, @subject, %{id: id}}
    assert is_nil(digest(key))
    assert alerts(id) == 0
    assert {:ok, %{transition: :new, alert_created?: true}} = TrivyOwner.apply(state, options())
    assert_received {:published, @subject, %{id: ^id}}
    assert alerts(id) == 1
    assert digest(key) == "s5:n1"
    assert {:ok, %{transition: :none}} = TrivyOwner.apply(scan(key, 2, 5), options())
    refute_received {:published, _, _}
    assert alerts(id) == 1
  end

  test "a digest update failure retries the same transition without duplicating the alert", %{
    key: key
  } do
    state = scan(key, 1, 5)
    opts = Keyword.put(options(), :advance_digest_fn, fn _, _ -> {:error, :interrupted} end)
    assert {:error, :interrupted} = TrivyOwner.apply(state, opts)
    assert_received {:published, @subject, %{id: id}}
    assert is_nil(digest(key))
    assert alerts(id) == 1
    assert {:ok, %{transition: :new, alert_created?: false}} = TrivyOwner.apply(state, options())
    assert_received {:published, @subject, %{id: ^id}}
    assert digest(key) == "s5:n1"
    assert alerts(id) == 1
  end

  defp query!(sql, key), do: Repo.query!(sql, [Ecto.UUID.dump!(key)])

  defp digest(key) do
    %{rows: [[digest]]} =
      query!("SELECT last_promoted_digest FROM platform.trivy_reports WHERE event_uuid = $1", key)

    digest
  end

  defp alerts(id) do
    %{rows: [[count]]} =
      Repo.query!("SELECT count(*) FROM platform.alerts WHERE fire_key = $1", [
        Ecto.UUID.dump!(id)
      ])

    count
  end
end
