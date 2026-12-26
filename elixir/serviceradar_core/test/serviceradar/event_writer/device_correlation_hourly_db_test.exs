defmodule ServiceRadar.EventWriter.DeviceCorrelationHourlyDbTest do
  @moduledoc """
  Unboxed integration coverage for `DeviceCorrelation.resolve_snmp_interface_metric/1`
  against materialized `platform.timeseries_metrics_interface_hourly` buckets.

  `refresh_continuous_aggregate` cannot run inside a sandbox transaction, so this
  module runs serially with `sandbox: :unboxed` and removes committed fixture rows
  (and refreshes the touched hourly window) in `on_exit`.
  """

  use ServiceRadar.DataCase, async: false

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.EventWriter.DeviceCorrelation
  alias ServiceRadar.EventWriter.DeviceCorrelationCache
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.IdentityReconciler
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport

  @moduletag :integration
  @moduletag sandbox: :unboxed

  @rollup "platform.timeseries_metrics_interface_hourly"

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup do
    unique = System.unique_integer([:positive])
    actor = SystemActor.system(:event_writer_device_correlation_hourly_db_test)
    partition = "device-correlation-hourly-#{unique}"
    now = DateTime.truncate(DateTime.utc_now(), :second)
    base_hour = DateTime.new!(DateTime.to_date(now), Time.new!(now.hour, 0, 0), "Etc/UTC")
    window_start = DateTime.shift(base_hour, hour: -5)
    window_stop = DateTime.shift(base_hour, hour: -1)

    {:ok,
     actor: actor,
     partition: partition,
     unique: unique,
     base_hour: base_hour,
     window_start: window_start,
     window_stop: window_stop}
  end

  test "explicit operator-deleted sr: UID stops instead of falling through to materialized hourly row",
       ctx do
    target_ip = "198.51.100.#{rem(ctx.unique + 23, 200) + 1}"
    if_index = 40 + rem(ctx.unique, 100)
    metric_name = "ifHCInOctets"
    deleted_uid = "sr:snmp-explicit-deleted-#{ctx.unique}"
    other_live_uid = "sr:snmp-other-live-#{ctx.unique}"
    series_key = "#{other_live_uid}:#{metric_name}:#{if_index}"
    sample_ts = DateTime.shift(ctx.base_hour, hour: -2, minute: 15)

    on_exit(fn ->
      cleanup_fixtures!(
        [series_key],
        [deleted_uid, other_live_uid],
        ctx.window_start,
        ctx.window_stop
      )
    end)

    deleted =
      create_device!(ctx.actor, deleted_uid,
        partition: ctx.partition,
        ip: target_ip,
        hostname: "explicit-deleted-#{ctx.unique}.example.com"
      )

    other_live =
      create_device!(ctx.actor, other_live_uid,
        partition: ctx.partition,
        hostname: "other-live-#{ctx.unique}.example.com"
      )

    insert_hourly_metric!(other_live.uid,
      timestamp: sample_ts,
      partition: ctx.partition,
      target_device_ip: target_ip,
      metric_name: metric_name,
      if_index: if_index,
      series_key: series_key,
      agent_id: "agent-other-live-#{ctx.unique}"
    )

    refresh_interface_hourly!(ctx.window_start, ctx.window_stop)

    assert [{^other_live_uid, _bucket}] =
             hourly_rows(target_ip, metric_name, if_index, ctx.partition)

    {:ok, _} = Device.soft_delete(deleted, "ui_delete", "test-operator", actor: ctx.actor)
    DeviceCorrelationCache.clear()

    assert DeviceCorrelation.resolve_snmp_interface_metric(%{
             device_uid: deleted.uid,
             target_device_ip: target_ip,
             partition: ctx.partition,
             metric_name: metric_name,
             if_index: if_index
           }) == nil

    # Target-only lookup with no explicit UID or canonical identity still resolves
    # to the live device owning the materialized hourly row.
    assert DeviceCorrelation.resolve_snmp_interface_metric(%{
             target_device_ip: target_ip,
             partition: ctx.partition,
             metric_name: metric_name,
             if_index: if_index
           }) == other_live.uid
  end

  test "established canonical hint ignores a newer materialized hourly row owned by an unrelated live device",
       ctx do
    target_ip = "192.0.2.#{rem(ctx.unique + 31, 200) + 1}"
    if_index = 50 + rem(ctx.unique, 100)
    metric_name = "ifHCOutOctets"
    source_uid = "sr:snmp-hint-a-#{ctx.unique}"
    survivor_uid = "sr:snmp-hint-b-#{ctx.unique}"
    unrelated_uid = "sr:snmp-hint-c-#{ctx.unique}"
    empty_live_uid = "sr:snmp-hint-empty-#{ctx.unique}"
    source_series_key = "#{source_uid}:#{metric_name}:#{if_index}"
    unrelated_series_key = "#{unrelated_uid}:#{metric_name}:#{if_index}"
    older_ts = DateTime.shift(ctx.base_hour, hour: -4, minute: 15)
    newer_ts = DateTime.shift(ctx.base_hour, hour: -2, minute: 15)

    on_exit(fn ->
      cleanup_fixtures!(
        [source_series_key, unrelated_series_key],
        [source_uid, survivor_uid, unrelated_uid, empty_live_uid],
        ctx.window_start,
        ctx.window_stop
      )
    end)

    source =
      create_device!(ctx.actor, source_uid,
        partition: ctx.partition,
        ip: target_ip,
        hostname: "hint-source-#{ctx.unique}.example.com"
      )

    survivor =
      create_device!(ctx.actor, survivor_uid,
        partition: ctx.partition,
        hostname: "hint-survivor-#{ctx.unique}.example.com"
      )

    unrelated =
      create_device!(ctx.actor, unrelated_uid,
        partition: ctx.partition,
        hostname: "hint-unrelated-#{ctx.unique}.example.com"
      )

    insert_hourly_metric!(source.uid,
      timestamp: older_ts,
      partition: ctx.partition,
      target_device_ip: target_ip,
      metric_name: metric_name,
      if_index: if_index,
      series_key: source_series_key,
      agent_id: "agent-hint-source-#{ctx.unique}"
    )

    insert_hourly_metric!(unrelated.uid,
      timestamp: newer_ts,
      partition: ctx.partition,
      target_device_ip: target_ip,
      metric_name: metric_name,
      if_index: if_index,
      series_key: unrelated_series_key,
      agent_id: "agent-hint-unrelated-#{ctx.unique}"
    )

    refresh_interface_hourly!(ctx.window_start, ctx.window_stop)

    assert [{^unrelated_uid, _newer_bucket}, {^source_uid, _older_bucket}] =
             hourly_rows(target_ip, metric_name, if_index, ctx.partition)

    assert :ok =
             IdentityReconciler.merge_devices(source.uid, survivor.uid,
               actor: ctx.actor,
               reason: "manual_test_merge"
             )

    DeviceCorrelationCache.clear()

    assert DeviceCorrelation.resolve_snmp_interface_metric(%{
             device_uid: "agent-hint-#{ctx.unique}",
             target_device_ip: target_ip,
             partition: ctx.partition,
             metric_name: metric_name,
             if_index: if_index
           }) == survivor.uid

    # Even when an unrelated live device holds the target IP in the hourly view,
    # an established canonical hint with no matching series does not adopt it.
    empty_live =
      create_device!(ctx.actor, empty_live_uid,
        partition: ctx.partition,
        hostname: "hint-empty-#{ctx.unique}.example.com"
      )

    assert DeviceCorrelation.resolve_snmp_interface_metric(%{
             device_uid: empty_live.uid,
             target_device_ip: target_ip,
             partition: ctx.partition,
             metric_name: metric_name,
             if_index: if_index
           }) == nil
  end

  defp create_device!(actor, uid, overrides) do
    now = DateTime.utc_now()

    attrs =
      Map.merge(
        %{
          uid: uid,
          hostname: "#{uid}.example.com",
          type_id: 0,
          is_available: true,
          first_seen_time: now,
          last_seen_time: now
        },
        Map.new(overrides)
      )

    Device
    |> Ash.Changeset.for_create(:create, attrs, actor: actor)
    |> Ash.create!(actor: actor)
  end

  defp insert_hourly_metric!(device_id, opts) do
    metadata = %{
      "kind" => "counter",
      "temporality" => "cumulative",
      "is_monotonic" => "true",
      "raw_value" => "42"
    }

    Repo.query!(
      """
      INSERT INTO platform.timeseries_metrics
        ("timestamp", gateway_id, metric_name, metric_type, device_id, value,
         partition, target_device_ip, if_index, series_key, agent_id, metadata)
      VALUES ($1, 'test-gateway', $2, 'snmp', $3, 42.0, $4, $5, $6, $7, $8, $9)
      """,
      [
        Keyword.fetch!(opts, :timestamp),
        Keyword.fetch!(opts, :metric_name),
        device_id,
        Keyword.fetch!(opts, :partition),
        Keyword.fetch!(opts, :target_device_ip),
        Keyword.fetch!(opts, :if_index),
        Keyword.fetch!(opts, :series_key),
        Keyword.fetch!(opts, :agent_id),
        metadata
      ]
    )
  end

  defp refresh_interface_hourly!(start, stop) do
    Repo.query!(
      "CALL refresh_continuous_aggregate('#{@rollup}', $1::timestamptz, $2::timestamptz)",
      [start, stop]
    )
  end

  defp hourly_rows(target_device_ip, metric_name, if_index, partition) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT device_id, bucket
        FROM #{@rollup}
        WHERE target_device_ip = $1
          AND metric_name = $2
          AND if_index = $3
          AND partition = $4
        ORDER BY bucket DESC
        """,
        [target_device_ip, metric_name, if_index, partition]
      )

    Enum.map(rows, fn [device_id, bucket] -> {device_id, bucket} end)
  end

  defp cleanup_fixtures!(series_keys, device_uids, window_start, window_stop) do
    Repo.query!("DELETE FROM platform.timeseries_metrics WHERE series_key = ANY($1::text[])", [
      series_keys
    ])

    refresh_interface_hourly!(window_start, window_stop)

    Repo.query!(
      "DELETE FROM platform.merge_audit WHERE from_device_id = ANY($1::text[]) OR to_device_id = ANY($1::text[])",
      [device_uids]
    )

    Repo.query!("DELETE FROM platform.device_identifiers WHERE device_id = ANY($1::text[])", [
      device_uids
    ])

    Repo.query!("DELETE FROM platform.device_alias_states WHERE device_id = ANY($1::text[])", [
      device_uids
    ])

    Repo.query!("DELETE FROM platform.device_fleet_ordinals WHERE uid = ANY($1::text[])", [
      device_uids
    ])

    Repo.query!("DELETE FROM platform.ocsf_devices WHERE uid = ANY($1::text[])", [device_uids])
    DeviceCorrelationCache.clear()
  end
end
