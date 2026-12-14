defmodule ServiceRadar.Inventory.EndpointInventoryHistory do
  @moduledoc false

  import Ecto.Query

  alias ServiceRadar.Events.SignalPublisher
  alias ServiceRadar.EventWriter.BulkInsert
  alias ServiceRadar.Inventory.EndpointInventoryPackageSet
  alias ServiceRadar.Inventory.EndpointInventoryPayload, as: Payload
  alias ServiceRadar.Repo

  require Logger

  @package_event_added "added"
  @package_event_removed "removed"
  @package_event_version_changed "version_changed"
  @package_change_signal_schema_version "serviceradar.endpoint_inventory.package_change.v1"

  def record_changed(scan_ref, current, previous_packages, context) do
    if record_changed?(context) do
      package_events =
        EndpointInventoryPackageSet.diff_events(previous_packages, context.packages)

      {package_event_count, package_event_rows} =
        insert_package_events(scan_ref, current, package_events, context)

      apply_current_count_changes(package_events, context)

      insert_scan_history(scan_ref, current, package_event_count, context)

      %{
        scan_history_recorded?: true,
        package_event_count: package_event_count,
        package_change_signals: Enum.map(package_event_rows, &package_change_signal/1)
      }
    else
      %{scan_history_recorded?: false, package_event_count: 0, package_change_signals: []}
    end
  end

  def publish_package_change_signals([], _opts), do: 0

  # Package change signals are stored telemetry (EventWriter's AnalyticsSignals
  # maps them), so each is published durably: a publish NATS does not
  # acknowledge is retried from an Oban job. They are published after the scan
  # commits, a first scan can carry one per package, so up to 16 wait for their
  # acknowledgement at once. Returns how many were published or queued.
  def publish_package_change_signals(signals, opts) do
    publish = Keyword.get(opts, :causal_signal_publisher, &SignalPublisher.publish/2)

    signals
    |> Task.async_stream(
      fn %{subject: subject, payload: payload} -> {subject, publish.(subject, payload)} end,
      max_concurrency: 16,
      timeout: :infinity
    )
    |> Enum.count(fn
      {:ok, {_subject, :ok}} ->
        true

      {:ok, {subject, {:error, reason}}} ->
        Logger.warning(
          "Endpoint inventory package change signal lost: subject=#{subject} reason=#{inspect(reason)}"
        )

        false

      {:exit, reason} ->
        Logger.warning(
          "Endpoint inventory package change signal publish exited: #{inspect(reason)}"
        )

        false
    end)
  end

  defp record_changed?(context) do
    context.successful_scan? and not context.package_replacement_noop?
  end

  defp insert_scan_history(scan_ref, current, package_event_count, context) do
    row = %{
      scan_time: changed_scan_time(context),
      scan_ref: scan_ref,
      device_uid: context.device_uid,
      agent_id: context.agent_id,
      scan_id: context.scan_id,
      collector_name: context.collector_name,
      collector_version: context.collector_version,
      state: context.state,
      coverage_state: context.coverage_state,
      package_count: context.package_count,
      enabled_sources: context.enabled_sources,
      manager_counts: context.manager_counts,
      source_summaries: context.source_summaries,
      artifact_count: if(is_nil(context.artifact_hash), do: 0, else: 1),
      package_set_hash: context.package_set_hash,
      previous_package_set_hash: Map.get(current || %{}, :package_set_hash),
      server_package_set_hash: context.server_package_set_hash,
      artifact_hash: context.artifact_hash,
      hash_algorithm: context.hash_algorithm,
      upload_reason: context.upload_reason,
      package_set_hash_mismatch: context.package_set_hash_mismatch?,
      package_event_count: package_event_count,
      metadata: scan_history_metadata(current, context),
      inserted_at: context.now
    }

    Repo.insert_all("endpoint_inventory_scan_history", [row], prefix: "platform")
  end

  defp insert_package_events(_scan_ref, _current, [], _context), do: {0, []}

  defp insert_package_events(scan_ref, current, package_events, context) do
    scan_time = changed_scan_time(context)

    rows =
      Enum.map(package_events, fn event ->
        package_event_row(scan_ref, current, event, scan_time, context)
      end)

    {count, _rows} =
      BulkInsert.insert_all("endpoint_inventory_package_events", rows,
        prefix: "platform",
        on_conflict: :nothing,
        conflict_target: [:scan_time, :event_id]
      )

    {count, rows}
  end

  defp package_change_signal(row) do
    event_type = Map.fetch!(row, :event_type)

    %{
      subject: "signals.analytics.inventory.#{event_type}",
      payload: %{
        "schema_version" => @package_change_signal_schema_version,
        "event_id" => row.event_id,
        "signal_type" => "inventory",
        "signal_domain" => "inventory",
        "event_type" => event_type,
        "timestamp" => DateTime.to_iso8601(row.scan_time),
        "observed_at" => DateTime.to_iso8601(row.scan_time),
        "severity" => "informational",
        "message" => package_change_message(event_type, row),
        "agent_id" => row.agent_id,
        "device_uid" => row.device_uid,
        "device_id" => row.device_uid,
        "scan_id" => row.scan_id,
        "package_set_hash" => row.package_set_hash,
        "previous_package_set_hash" => row.previous_package_set_hash,
        "artifact_hash" => row.artifact_hash,
        "package" => package_change_package(row),
        "previous_package" => previous_package(row)
      }
    }
  end

  defp package_change_message(@package_event_added, row),
    do: "endpoint package added: #{row.name}"

  defp package_change_message(@package_event_removed, row),
    do: "endpoint package removed: #{row.name}"

  defp package_change_message(@package_event_version_changed, row),
    do: "endpoint package version changed: #{row.name}"

  defp package_change_message(_event_type, row), do: "endpoint package changed: #{row.name}"

  defp package_change_package(row) do
    Payload.compact_map(%{
      "package_manager" => row.package_manager,
      "ecosystem" => row.ecosystem,
      "name" => row.name,
      "architecture" => row.architecture,
      "version" => row.version,
      "previous_version" => row.previous_version,
      "new_version" => row.new_version,
      "purl" => row.purl,
      "purl_canonical" => row.purl_canonical,
      "previous_purl" => row.previous_purl,
      "previous_purl_canonical" => row.previous_purl_canonical,
      "cpes" => row.cpes || [],
      "coordinate_hash" => row.coordinate_hash
    })
  end

  defp previous_package(%{
         previous_version: nil,
         previous_purl: nil,
         previous_purl_canonical: nil
       }), do: nil

  defp previous_package(row) do
    Payload.compact_map(%{
      "package_manager" => row.package_manager,
      "ecosystem" => row.ecosystem,
      "name" => row.name,
      "architecture" => row.architecture,
      "version" => row.previous_version,
      "purl" => row.previous_purl,
      "purl_canonical" => row.previous_purl_canonical
    })
  end

  defp package_event_row(scan_ref, current, event, scan_time, context) do
    package = Map.get(event, :package) || Map.fetch!(event, :previous_package)
    previous_package = Map.get(event, :previous_package)
    event_type = Map.fetch!(event, :event_type)
    event_hash = EndpointInventoryPackageSet.event_coordinate_hash(event)

    %{
      event_id: package_event_id(context, event_type, event_hash),
      scan_time: scan_time,
      scan_ref: scan_ref,
      device_uid: context.device_uid,
      agent_id: context.agent_id,
      scan_id: context.scan_id,
      event_type: event_type,
      package_manager: package.package_manager,
      ecosystem: package.ecosystem,
      name: package.name,
      architecture: package.architecture,
      version: package.version,
      previous_version: Map.get(previous_package || %{}, :version),
      new_version: Map.get(event[:package] || %{}, :version),
      purl: package.purl,
      purl_canonical: package.purl_canonical,
      previous_purl: Map.get(previous_package || %{}, :purl),
      previous_purl_canonical: Map.get(previous_package || %{}, :purl_canonical),
      cpes: package.cpes || [],
      coordinate_hash: EndpointInventoryPackageSet.coordinate_hash(package),
      package_set_hash: context.package_set_hash,
      previous_package_set_hash: Map.get(current || %{}, :package_set_hash),
      artifact_hash: context.artifact_hash,
      metadata: package_event_metadata(event, context),
      inserted_at: context.now
    }
  end

  defp changed_scan_time(context) do
    context.last_successful_scan_at || context.last_scan_at || context.now
  end

  defp scan_history_metadata(current, context) do
    context.metadata
    |> Map.merge(%{
      "previous_scan_ref" => encode_uuid(Map.get(current || %{}, :id)),
      "previous_scan_id" => Map.get(current || %{}, :scan_id),
      "source" => "endpoint_inventory_history"
    })
    |> Payload.compact_map()
  end

  defp package_event_metadata(event, context) do
    event
    |> Map.take([:event_type])
    |> Map.new(fn {key, value} -> {Atom.to_string(key), value} end)
    |> Map.merge(%{
      "source" => "endpoint_inventory_diff",
      "package_set_hash" => context.package_set_hash,
      "artifact_hash" => context.artifact_hash
    })
    |> Payload.compact_map()
  end

  # A first scan changes the count of every package of the host, so the counts
  # are updated by the set and not one by one.
  defp apply_current_count_changes([], _context), do: :ok

  defp apply_current_count_changes(package_events, context) do
    changes =
      package_events
      |> Enum.flat_map(&package_count_changes/1)
      |> Enum.map(fn {package, delta, event} ->
        %{
          package: package,
          delta: delta,
          event_id: package_count_event_id(context, event, package, delta),
          coordinate_hash: EndpointInventoryPackageSet.coordinate_hash(package)
        }
      end)

    package_counts = change_current_package_counts(changes, context)
    insert_package_count_history(changes, package_counts, context)

    cpe_changes =
      for change <- changes,
          cpe <- Enum.uniq(change.package.cpes || []),
          not Payload.blank?(cpe),
          do: %{cpe: cpe, delta: change.delta, event_id: change.event_id}

    cpe_counts = change_current_cpe_counts(cpe_changes, context)
    insert_cpe_count_history(cpe_changes, cpe_counts, context)

    :ok
  end

  defp package_count_changes(%{event_type: @package_event_added, package: package} = event) do
    [{package, 1, event}]
  end

  defp package_count_changes(
         %{event_type: @package_event_removed, previous_package: package} = event
       ) do
    [{package, -1, event}]
  end

  defp package_count_changes(
         %{
           event_type: @package_event_version_changed,
           previous_package: previous_package,
           package: package
         } = event
       ) do
    [{previous_package, -1, event}, {package, 1, event}]
  end

  defp change_current_package_counts(changes, context) do
    packages = Map.new(changes, &{&1.coordinate_hash, &1.package})

    changes
    |> Enum.map(&{&1.coordinate_hash, &1.delta})
    |> change_current_counts(
      "endpoint_inventory_current_package_counts",
      :coordinate_hash,
      fn coordinate_hash ->
        packages
        |> Map.fetch!(coordinate_hash)
        |> Map.take([
          :package_manager,
          :ecosystem,
          :name,
          :version,
          :architecture,
          :purl_canonical
        ])
        |> Map.put(:cpes, Map.fetch!(packages, coordinate_hash).cpes || [])
      end,
      &from(c in &1, update: [set: [cpes: fragment("EXCLUDED.cpes")]]),
      context.now
    )
  end

  defp change_current_cpe_counts(changes, context) do
    changes
    |> Enum.map(&{&1.cpe, &1.delta})
    |> change_current_counts(
      "endpoint_inventory_current_cpe_counts",
      :cpe,
      fn _cpe -> %{} end,
      & &1,
      context.now
    )
  end

  # Returns the new count of every changed key. Scans of other hosts change the
  # same rows, so missing rows are added with a count of 0 in key order, then all
  # rows are locked in key order, and only locked rows are changed.
  defp change_current_counts(changes, table, key, attributes, refresh, now) do
    totals =
      changes
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Enum.map(fn {value, deltas} -> {value, Enum.sum(deltas)} end)
      |> Enum.sort()

    {increases, decreases} = Enum.split_with(totals, fn {_value, delta} -> delta >= 0 end)

    rows =
      Enum.map(increases, fn {value, delta} ->
        value
        |> attributes.()
        |> Map.merge(%{
          key => value,
          host_count: delta,
          first_seen_at: now,
          last_seen_at: now,
          updated_at: now
        })
      end)

    BulkInsert.insert_all(table, Enum.map(rows, &%{&1 | host_count: 0}),
      prefix: "platform",
      on_conflict: :nothing,
      conflict_target: [key]
    )

    locked = lock_current_counts(table, key, Enum.map(totals, &elem(&1, 0)))
    decreases = Enum.filter(decreases, fn {value, _delta} -> MapSet.member?(locked, value) end)

    table
    |> increase_current_counts(key, rows, refresh, now)
    |> Map.merge(decrease_current_counts(table, key, decreases, now))
  end

  defp lock_current_counts(table, key, values) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT #{key}
        FROM platform.#{table}
        WHERE #{key} = ANY($1::text[])
        ORDER BY #{key} COLLATE "C"
        FOR UPDATE
        """,
        [values]
      )

    MapSet.new(rows, fn [value] -> value end)
  end

  defp increase_current_counts(table, key, rows, refresh, now) do
    {_count, counted} =
      BulkInsert.insert_all(table, rows,
        prefix: "platform",
        on_conflict:
          table
          |> from(
            as: :current,
            update: [
              set: [
                host_count: fragment("? + EXCLUDED.host_count", as(:current).host_count),
                last_seen_at: ^now,
                updated_at: ^now
              ]
            ]
          )
          |> refresh.(),
        conflict_target: [key],
        returning: [key, :host_count]
      )

    Map.new(counted, &{Map.fetch!(&1, key), &1.host_count})
  end

  defp decrease_current_counts(_table, _key, [], _now), do: %{}

  defp decrease_current_counts(table, key, decreases, now) do
    {values, deltas} = Enum.unzip(decreases)

    %{rows: rows} =
      Repo.query!(
        """
        UPDATE platform.#{table} AS current
        SET host_count = GREATEST(0, current.host_count + change.delta),
            last_seen_at = $3,
            updated_at = $3
        FROM unnest($1::text[], $2::integer[]) AS change (value, delta)
        WHERE current.#{key} = change.value
        RETURNING current.#{key}, current.host_count
        """,
        [values, deltas, now]
      )

    Map.new(rows, fn [value, host_count] -> {value, host_count} end)
  end

  defp insert_package_count_history(changes, counts, context) do
    rows =
      Enum.map(changes, fn %{package: package} = change ->
        context
        |> count_history_row(change, Map.get(counts, change.coordinate_hash, 0))
        |> Map.merge(%{
          coordinate_hash: change.coordinate_hash,
          package_manager: package.package_manager,
          ecosystem: package.ecosystem,
          name: package.name,
          version: package.version,
          architecture: package.architecture,
          purl_canonical: package.purl_canonical,
          cpes: package.cpes || []
        })
      end)

    BulkInsert.insert_all("endpoint_inventory_package_count_history", rows, prefix: "platform")
  end

  defp insert_cpe_count_history(changes, counts, context) do
    rows =
      Enum.map(changes, fn change ->
        context
        |> count_history_row(change, Map.get(counts, change.cpe, 0))
        |> Map.put(:cpe, change.cpe)
      end)

    BulkInsert.insert_all("endpoint_inventory_cpe_count_history", rows, prefix: "platform")
  end

  defp count_history_row(context, change, host_count) do
    %{
      scan_time: changed_scan_time(context),
      event_id: change.event_id,
      host_count: host_count,
      count_delta: change.delta,
      agent_id: context.agent_id,
      device_uid: context.device_uid,
      scan_id: context.scan_id,
      inserted_at: context.now
    }
  end

  defp package_event_id(context, event_type, coordinate_hash) do
    "inventory:#{context.agent_id}:#{context.scan_id}:#{event_type}:#{coordinate_hash}"
  end

  defp package_count_event_id(context, event, package, delta) do
    delta_key = if delta > 0, do: "inc", else: "dec"
    coordinate_hash = EndpointInventoryPackageSet.coordinate_hash(package)

    "inventory-count:#{context.agent_id}:#{context.scan_id}:#{event.event_type}:#{delta_key}:#{coordinate_hash}"
  end

  defp encode_uuid(uuid) when is_binary(uuid) and byte_size(uuid) == 16 do
    case Ecto.UUID.load(uuid) do
      {:ok, encoded} -> encoded
      :error -> Base.encode16(uuid, case: :lower)
    end
  end

  defp encode_uuid(uuid), do: uuid
end
