defmodule ServiceRadar.EventWriter.Processors.LogsEventsSingleStoreDBTest do
  @moduledoc """
  Logs and events are written to exactly one store: the one they are read from.

  With the warehouse enabled a batch is Stream Loaded there, carrying every field
  CNPG would have stored, and nothing is written to CNPG. Without it the batch is
  written to CNPG and nothing is loaded into the warehouse: there is no shadow
  copy.
  """
  use ServiceRadar.DataCase, async: false

  alias Ecto.Adapters.SQL
  alias ServiceRadar.Analytics.StarRocks
  alias ServiceRadar.EventWriter.Processors.Events
  alias ServiceRadar.EventWriter.Processors.Logs
  alias ServiceRadar.ProcessRegistry
  alias ServiceRadar.Repo
  alias ServiceRadar.TelemetryWriter.Settings
  alias ServiceRadar.TelemetryWriter.StateOwners.AnalyticsOwner.InventoryDefaults
  alias ServiceRadar.TestSupport
  alias ServiceRadar.TestSupport.ScriptedStatefulAlertEngine
  alias ServiceRadar.TestSupport.StreamLoadFE

  @moduletag :integration

  # The CNPG ocsf_events fields the warehouse row did not carry before
  # priv/starrocks/0036. Documents load as JSON text.
  @event_fields %{
    "actor" => %{"user" => %{"name" => "operator-example"}},
    "src_endpoint" => %{"ip" => "192.0.2.10", "port" => 51_000},
    "dst_endpoint" => %{"ip" => "198.51.100.20", "port" => 443},
    "status_code" => "E-EXAMPLE-01",
    "status_detail" => "synthetic status detail",
    "log_version" => "1.7.0",
    "raw_data" => "synthetic raw payload"
  }

  # The CNPG logs fields the warehouse row did not carry before
  # priv/starrocks/0048. Attributes load as the text CNPG stores.
  @log_fields %{
    "trace_flags" => 1,
    "service_instance" => "synthetic-service-1",
    "scope_name" => "synthetic.scope",
    "scope_version" => "1.2.3"
  }
  @log_documents %{
    "attributes" => %{"route" => "/items"},
    "resource_attributes" => %{"deployment.name" => "synthetic"}
  }

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup do
    previous = Application.get_env(:serviceradar_core, StarRocks)
    on_exit(fn -> Application.put_env(:serviceradar_core, StarRocks, previous || []) end)

    reset_engine()
    on_exit(&reset_engine/0)
    # These tests are about where rows are stored, so evaluation succeeds
    # without loading or firing real rules.
    ScriptedStatefulAlertEngine.use_in_test()

    {:ok, fe_http: StreamLoadFE.start!()}
  end

  test "partial writer updates retain the other bound and increment the stored version" do
    assert {:ok, initial} =
             Settings.update_settings(%{load_concurrency_min: 2, load_concurrency_max: 8})

    assert {:ok, raised} = Settings.update_settings(%{load_concurrency_min: 6})
    assert {raised.load_concurrency_min, raised.load_concurrency_max} == {6, 8}
    assert {:ok, lowered} = Settings.update_settings(%{load_concurrency_max: 7})
    assert {:ok, ^lowered} = Settings.get_settings()
    assert {lowered.load_concurrency_min, lowered.load_concurrency_max} == {6, 7}
    assert lowered.version == initial.version + 2
  end

  test "conflicting concurrent writer bounds cannot both commit" do
    assert {:ok, initial} =
             Settings.update_settings(%{load_concurrency_min: 2, load_concurrency_max: 8})

    results =
      [%{load_concurrency_min: 4}, %{load_concurrency_max: 3}]
      |> Enum.map(fn attrs -> Task.async(fn -> Settings.update_settings(attrs) end) end)
      |> Task.await_many()

    assert [{:ok, saved}] = Enum.filter(results, &match?({:ok, _}, &1))

    assert [{:error, %Ecto.Changeset{errors: errors}}] =
             Enum.filter(results, &match?({:error, _}, &1))

    assert Keyword.has_key?(errors, :load_concurrency_max)
    assert {:ok, ^saved} = Settings.get_settings()
    assert {saved.load_concurrency_min, saved.load_concurrency_max} in [{4, 8}, {2, 3}]
    assert saved.version == initial.version + 1
  end

  test "inventory versions retain their source subject and maximum fence in CNPG" do
    key = marker()
    source = "signals.analytics.inventory.vulnerability_assessment"
    now = DateTime.to_unix(DateTime.utc_now(), :nanosecond)

    ids =
      for {version, status, subject} <- [
            {1, "open", nil},
            {2, "resolved", source},
            {3, "open", source},
            {1, "open", source}
          ] do
        payload = %{
          entity_key: "sr:dev-1",
          finding_id: key,
          version_fence: version,
          observed_at_ns: now,
          source_subject: subject,
          payload_json: Jason.encode!(%{status: status})
        }

        assert {:ok, %{id: id, log_name: ^subject}} = InventoryDefaults.upsert_finding(payload)
        id
      end

    assert [first, _, _, replay] = ids
    assert first == replay
    assert length(Enum.uniq(ids)) == 3
    assert {:ok, 3} = InventoryDefaults.current_fence(key)

    result =
      SQL.query!(
        Repo,
        """
        SELECT version_fence, last_status, last_log_name
        FROM platform.analytics_inventory_fences
        WHERE finding_id = $1
        """,
        [key]
      )

    assert result.rows == [[3, "open", source]]

    ocsf_shadow =
      SQL.query!(
        Repo,
        "SELECT count(*) FROM platform.ocsf_events WHERE unmapped ->> 'finding_id' = $1",
        [key]
      )

    assert ocsf_shadow.rows == [[0]]
  end

  for dataset <- [:logs, :events] do
    @dataset dataset

    test "#{dataset} are loaded into an enabled warehouse and not written to CNPG",
         %{fe_http: fe_http} do
      put_starrocks(enabled: true, fe_http: fe_http)
      marker = marker()

      assert {:ok, 1} = process(@dataset, marker)

      assert_receive {:wire_request, [row]}, 5_000
      assert loaded_marker(@dataset, row) == marker
      assert_carries_cnpg_fields(@dataset, row)
      assert cnpg_count(@dataset, marker) == 0
    end

    test "#{dataset} are written to CNPG only without the warehouse", %{fe_http: fe_http} do
      put_starrocks(enabled: false, fe_http: fe_http)
      marker = marker()

      assert {:ok, 1} = process(@dataset, marker)

      assert cnpg_count(@dataset, marker) == 1
      # The load is synchronous, so a shadow copy would already be here.
      refute_received {:wire_request, _rows}
    end
  end

  defp put_starrocks(overrides) do
    previous = Application.get_env(:serviceradar_core, StarRocks) || []
    Application.put_env(:serviceradar_core, StarRocks, Keyword.merge(previous, overrides))
  end

  defp marker, do: "single-store-#{System.unique_integer([:positive])}"

  defp process(:logs, marker) do
    payload = %{
      "timestamp" => DateTime.to_iso8601(DateTime.utc_now()),
      "severity_text" => "INFO",
      "service_name" => "synthetic-service",
      "trace_id" => "4bf92f3577b34da6a3ce929d0e0e4736",
      "body" => marker
    }

    payload = payload |> Map.merge(@log_fields) |> Map.merge(@log_documents)

    Logs.process_batch([%{data: Jason.encode!(payload), metadata: %{subject: "logs.app"}}])
  end

  defp process(:events, marker) do
    payload = %{
      "id" => Ecto.UUID.generate(),
      "time" => DateTime.to_iso8601(DateTime.utc_now()),
      "class_uid" => 1008,
      "category_uid" => 1,
      "type_uid" => 100_801,
      "activity_id" => 1,
      "severity_id" => 1,
      "message" => marker
    }

    Events.process_batch([
      %{
        data: Jason.encode!(Map.merge(payload, @event_fields)),
        metadata: %{subject: "events.ocsf.processed"}
      }
    ])
  end

  defp assert_carries_cnpg_fields(:logs, row) do
    assert Map.take(row, Map.keys(@log_fields)) == @log_fields

    for {field, expected} <- @log_documents do
      loaded = Jason.decode!(row[field] || "null")
      assert Map.take(loaded, Map.keys(expected)) == expected, "#{field} was not carried"
    end

    assert is_binary(row["created_at"])
  end

  defp assert_carries_cnpg_fields(:events, row) do
    for {field, expected} <- @event_fields do
      loaded = if is_map(expected), do: Jason.decode!(row[field] || "null"), else: row[field]
      assert loaded == expected, "#{field} was not carried: #{inspect(row[field])}"
    end

    assert is_binary(row["created_at"])
  end

  defp loaded_marker(:logs, row), do: row["body"]
  defp loaded_marker(:events, row), do: row["message"]

  defp cnpg_count(:logs, marker),
    do: count("SELECT count(*) FROM platform.logs WHERE body = $1", marker)

  defp cnpg_count(:events, marker),
    do: count("SELECT count(*) FROM platform.ocsf_events WHERE message = $1", marker)

  defp count(sql, marker) do
    %{rows: [[count]]} = SQL.query!(Repo, sql, [marker])
    count
  end

  defp reset_engine do
    case ProcessRegistry.lookup(:stateful_alert_engine) do
      [{pid, _}] ->
        _ = ProcessRegistry.terminate_child(pid)
        Process.sleep(25)
        :ok

      _ ->
        :ok
    end
  end
end
