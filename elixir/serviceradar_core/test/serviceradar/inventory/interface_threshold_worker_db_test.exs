defmodule ServiceRadar.Inventory.InterfaceThresholdWorkerDBTest do
  use ServiceRadar.DataCase, async: false

  import Ecto.Query, only: [from: 2]

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Analytics.StarRocks
  alias ServiceRadar.Inventory.Interface
  alias ServiceRadar.Inventory.InterfaceSettings
  alias ServiceRadar.Inventory.InterfaceThresholdWorker
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport
  alias ServiceRadar.TestSupport.StreamLoadFE

  @moduletag :integration

  @if_index 7
  @metric "ifInOctets"

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  # The worker's events are stored in the warehouse when it is enabled, so every
  # test has a Frontend to load them into.
  setup do
    previous = Application.get_env(:serviceradar_core, StarRocks, [])
    on_exit(fn -> Application.put_env(:serviceradar_core, StarRocks, previous) end)

    Application.put_env(
      :serviceradar_core,
      StarRocks,
      Keyword.merge(previous, enabled: false, fe_http: StreamLoadFE.start!())
    )

    device_id = "test-threshold-device-#{System.unique_integer([:positive])}"
    {:ok, device_id: device_id}
  end

  test "a violated threshold emits an event on the first evaluation", %{device_id: device_id} do
    insert_setting!(device_id, %{"comparison" => "gt", "value" => 500})
    insert_rate!(device_id, 900.0)

    assert :ok = InterfaceThresholdWorker.perform(%Oban.Job{args: %{}})

    assert event_count(device_id) == 1
  end

  test "an event takes the numeric severity override, then its name, then a warning", %{
    device_id: device_id
  } do
    for {event, severity} <- [
          {%{"severity" => "info", "severity_id" => 5}, 5},
          {%{"severity" => "info"}, 1},
          {%{}, 3},
          {"critical", 3}
        ] do
      id = "#{device_id}-#{inspect(event)}"
      insert_setting!(id, %{"comparison" => "gt", "value" => 500, "event" => event})
      insert_rate!(id, 900.0)

      assert :ok = InterfaceThresholdWorker.run(now: DateTime.utc_now())

      assert %{rows: [[^severity]]} =
               Repo.query!(
                 "SELECT severity_id FROM platform.ocsf_events WHERE device->>'uid' = $1",
                 [id]
               )
    end
  end

  test "a threshold emits nothing while its own counter is deselected", %{device_id: device_id} do
    setting_id = insert_setting!(device_id, %{"comparison" => "gt", "value" => 500})
    insert_rate!(device_id, 900.0)

    for {selected, events} <- [{[], 0}, {["ifHCInOctets"], 0}, {[@metric], 1}] do
      Repo.query!("UPDATE platform.interface_settings SET metrics_selected = $2 WHERE id = $1", [
        Ecto.UUID.dump!(setting_id),
        selected
      ])

      assert :ok = InterfaceThresholdWorker.run(now: DateTime.utc_now())
      assert {selected, event_count(device_id)} == {selected, events}
    end
  end

  test "a threshold with an unsupported comparison does not stop the others", %{
    device_id: device_id
  } do
    healthy = %{"comparison" => "gt", "value" => 500}
    setting_id = insert_setting!(device_id, healthy)

    thresholds = %{
      @metric => healthy,
      "ifInErrors" => %{healthy | "comparison" => %{"op" => "gt"}}
    }

    Repo.query!(
      "UPDATE platform.interface_settings SET metrics_selected = $2, metric_thresholds = $3 WHERE id = $1",
      [Ecto.UUID.dump!(setting_id), Map.keys(thresholds), thresholds]
    )

    insert_rate!(device_id, 900.0)
    insert_rate!(device_id, 900.0, metric: "ifInErrors")

    assert :ok = InterfaceThresholdWorker.run(now: DateTime.utc_now())
    assert event_count(device_id) == 1
  end

  test "only a threshold the evaluator checks has enabled rules", %{device_id: device_id} do
    actor = SystemActor.system(:interface_threshold_test)
    healthy = %{"comparison" => "gt", "value" => 500, "alert" => %{"enabled" => true}}

    thresholds = %{
      @metric => healthy,
      "ifInErrors" => Map.put(healthy, "threshold_type", "percentage"),
      "ifOutErrors" => %{healthy | "comparison" => %{"op" => "gt"}},
      "ifInDiscards" => %{healthy | "value" => "500oops"},
      "ifInUcastPkts" => Map.put(healthy, "enabled", 0),
      "ifOutDiscards" => "gt 500"
    }

    setting_id = insert_setting!(device_id, healthy)

    Repo.query!(
      "UPDATE platform.interface_settings SET metrics_enabled = false, metrics_selected = $2, metric_thresholds = $3 WHERE id = $1",
      [Ecto.UUID.dump!(setting_id), [], thresholds]
    )

    port = "#{device_id}:#{@if_index}"
    insert_device!(device_id)

    Interface
    |> Ash.Changeset.for_create(
      :create,
      %{
        timestamp: DateTime.utc_now(),
        device_id: device_id,
        interface_uid: port,
        if_index: @if_index,
        if_name: "port7",
        metadata: %{"source" => "sysmon"}
      },
      actor: actor
    )
    |> Ash.create!()

    selection = %{metrics_enabled: true, metrics_selected: Map.keys(thresholds)}
    saved = InterfaceSettings.upsert!(device_id, port, selection, actor: actor)
    assert saved.metric_thresholds == thresholds

    for {table, kind} <- [{"event_rules", "event"}, {"stateful_alert_rules", "alert"}] do
      prefix = "metric:#{kind}:#{device_id}:#{port}:"

      %{rows: rows} =
        Repo.query!(
          "SELECT name FROM platform.#{table} WHERE enabled AND starts_with(name, $1)",
          [prefix]
        )

      assert rows == [[prefix <> @metric]]
    end
  end

  test "every settings writer schedules the evaluator for stored boolean and string flags", %{
    device_id: device_id
  } do
    actor = SystemActor.system(:interface_threshold_test)
    worker = Oban.Worker.to_string(InterfaceThresholdWorker)
    jobs = from(job in Oban.Job, where: job.worker == ^worker)
    chart = %{sysmon_metrics_selected: ["network.packets_recv"]}

    for {flag, scheduled} <- [{true, 1}, {"true", 1}, {false, 0}, {"false", 0}],
        action <- [:create, :update, :upsert, :set_metrics_enabled] do
      key = %{device_id: "#{device_id}-#{action}-#{inspect(flag)}", interface_uid: "ifindex:40"}

      snmp = %{
        metrics_enabled: true,
        metrics_selected: [@metric, "ifInErrors"],
        metric_thresholds: %{
          @metric => %{"enabled" => flag, "comparison" => "gt", "value" => 500},
          "ifInErrors" => %{"comparison" => %{"op" => "gt"}, "value" => 500}
        }
      }

      insert_device!(key.device_id)

      Interface
      |> Ash.Changeset.for_create(
        :create,
        Map.merge(key, %{
          timestamp: DateTime.utc_now(),
          if_index: 40,
          if_name: "port40",
          metadata: %{"source" => "sysmon"}
        }),
        actor: actor
      )
      |> Ash.create!()

      create = fn ->
        InterfaceSettings
        |> Ash.Changeset.for_create(:create, Map.merge(key, snmp), actor: actor)
        |> Ash.create!()
      end

      write =
        if action == :create do
          create
        else
          stored = create.()
          fn -> write_setting!(action, stored, chart, actor) end
        end

      Repo.delete_all(jobs)
      saved = write.()

      assert {action, flag, Repo.aggregate(jobs, :count)} == {action, flag, scheduled}
      assert saved.metrics_selected == snmp.metrics_selected
      assert saved.metric_thresholds == snmp.metric_thresholds
    end
  end

  test "a save schedules the evaluator only for a threshold it evaluates", %{
    device_id: device_id
  } do
    actor = SystemActor.system(:interface_threshold_test)
    worker = Oban.Worker.to_string(InterfaceThresholdWorker)
    jobs = from(job in Oban.Job, where: job.worker == ^worker)
    chart = %{sysmon_metrics_selected: ["network.packets_recv"]}
    limit = %{"comparison" => "gt", "value" => 500}

    for {{thresholds, scheduled}, index} <-
          Enum.with_index([
            {%{@metric => limit}, 1},
            {%{@metric => %{limit | "comparison" => %{"op" => "gt"}}}, 0},
            {%{@metric => "gt 500"}, 0},
            {%{"ifOutOctets" => limit}, 0},
            {%{}, 0}
          ]) do
      stored =
        InterfaceSettings
        |> Ash.Changeset.for_create(
          :create,
          %{
            device_id: "#{device_id}-#{index}",
            interface_uid: "ifindex:40",
            metric_thresholds: thresholds
          },
          actor: actor
        )
        |> Ash.create!()

      Repo.query!(
        "UPDATE platform.interface_settings SET metrics_selected = $2 WHERE device_id = $1",
        [stored.device_id, [@metric]]
      )

      Repo.delete_all(jobs)
      saved = write_setting!(:upsert, stored, chart, actor)

      assert {thresholds, Repo.aggregate(jobs, :count)} == {thresholds, scheduled}
      assert saved.metrics_selected == [@metric]
      assert saved.metric_thresholds == thresholds
    end
  end

  defp write_setting!(:update, stored, chart, actor),
    do: stored |> Ash.Changeset.for_update(:update, chart, actor: actor) |> Ash.update!()

  defp write_setting!(:upsert, stored, chart, actor),
    do: InterfaceSettings.upsert!(stored.device_id, stored.interface_uid, chart, actor: actor)

  defp write_setting!(:set_metrics_enabled, stored, _chart, actor) do
    stored
    |> Ash.Changeset.for_update(:set_metrics_enabled, %{enabled: true}, actor: actor)
    |> Ash.update!()
  end

  test "a disabled threshold emits nothing", %{device_id: device_id} do
    insert_setting!(device_id, %{"enabled" => false, "comparison" => "gt", "value" => 500})
    insert_rate!(device_id, 900.0)

    assert :ok = InterfaceThresholdWorker.run(now: DateTime.utc_now())

    assert event_count(device_id) == 0
  end

  test "a counter's 32-bit and 64-bit names share one threshold and prefer the 64-bit rate", %{
    device_id: device_id
  } do
    threshold = %{"comparison" => "gt", "value" => 500}

    for {configured, stored, suffix} <- [
          {"ifInOctets", "ifHCInOctets", "a"},
          {"ifHCOutOctets", "ifOutOctets", "b"},
          {"ifOutUcastPkts", "ifHCOutUcastPkts", "c"}
        ] do
      id = "#{device_id}-#{suffix}"
      setting_id = insert_setting!(id, threshold, configured)
      insert_rate!(id, 900.0, metric: stored)

      assert :ok = InterfaceThresholdWorker.run(now: DateTime.utc_now())
      assert event_count(id) == 1
      assert state_metrics(setting_id) == [configured]
    end

    both = "#{device_id}-both"
    insert_setting!(both, threshold)
    insert_rate!(both, 900.0, metric: "ifInOctets")
    insert_rate!(both, 100.0, metric: "ifHCInOctets")

    assert :ok = InterfaceThresholdWorker.run(now: DateTime.utc_now())
    assert event_count(both) == 0
  end

  test "a rate never spans two producers or another metric type in either store", %{
    device_id: device_id
  } do
    for store <- [:cnpg, :warehouse] do
      if store == :warehouse, do: enable_warehouse!()

      for {value, events} <- [{500, 0}, {40, 1}] do
        id = "#{device_id}-#{store}-#{value}"
        insert_setting!(id, %{"comparison" => "gt", "value" => value})
        insert_sample!(id, 1_000.0, -4)
        insert_sample!(id, 900_000.0, -3, producer: "second")
        insert_sample!(id, 1_100.0, -2)
        insert_sample!(id, 900_100.0, -1, producer: "second")
        insert_rate!(id, 900.0, metric: "ifHCInOctets", type: "gauge")

        opts = [now: DateTime.utc_now(), metric_query: &warehouse_query/1]
        assert :ok = InterfaceThresholdWorker.run(opts)
        assert {store, value, event_count(id)} == {store, value, events}
      end
    end
  end

  test "a repeat inside the cooldown is suppressed and fires again once it elapses", %{
    device_id: device_id
  } do
    insert_setting!(device_id, %{"comparison" => "gt", "value" => 500})
    insert_rate!(device_id, 900.0)
    t0 = DateTime.utc_now()

    assert :ok = InterfaceThresholdWorker.run(now: t0)
    assert event_count(device_id) == 1

    assert :ok = InterfaceThresholdWorker.run(now: DateTime.shift(t0, minute: 1))
    assert :ok = InterfaceThresholdWorker.run(now: DateTime.shift(t0, second: 299))
    assert event_count(device_id) == 1

    assert :ok = InterfaceThresholdWorker.run(now: DateTime.shift(t0, second: 301))
    assert event_count(device_id) == 2
  end

  test "a threshold with a duration fires only after the violation has lasted that long", %{
    device_id: device_id
  } do
    insert_setting!(device_id, %{"comparison" => "gt", "value" => 500, "duration_seconds" => 120})
    insert_rate!(device_id, 900.0)
    t0 = DateTime.utc_now()

    assert :ok = InterfaceThresholdWorker.run(now: t0)
    assert :ok = InterfaceThresholdWorker.run(now: DateTime.shift(t0, minute: 1))
    assert event_count(device_id) == 0

    assert :ok = InterfaceThresholdWorker.run(now: DateTime.shift(t0, second: 121))
    assert event_count(device_id) == 1
  end

  test "a violation that clears before its duration restarts the duration", %{
    device_id: device_id
  } do
    insert_setting!(device_id, %{"comparison" => "gt", "value" => 500, "duration_seconds" => 120})
    insert_sample!(device_id, 0.0, -3)
    insert_sample!(device_id, 900.0, -2)
    t0 = DateTime.utc_now()

    assert :ok = InterfaceThresholdWorker.run(now: t0)

    insert_sample!(device_id, 1_000.0, -1)
    assert :ok = InterfaceThresholdWorker.run(now: DateTime.shift(t0, minute: 1))

    insert_sample!(device_id, 1_900.0, 0)
    assert :ok = InterfaceThresholdWorker.run(now: DateTime.shift(t0, second: 121))
    assert event_count(device_id) == 0

    assert :ok = InterfaceThresholdWorker.run(now: DateTime.shift(t0, second: 241))
    assert event_count(device_id) == 1
  end

  test "run/1 returns {:error, _} when the state persist fails", %{device_id: device_id} do
    insert_setting!(device_id, %{"comparison" => "gt", "value" => 500})
    insert_rate!(device_id, 900.0)

    Repo.query!(
      "ALTER TABLE platform.interface_threshold_states ADD CONSTRAINT force_fail_test CHECK (false)"
    )

    assert {:error, _} = InterfaceThresholdWorker.run(now: DateTime.utc_now())
  end

  test "a warehouse sample emits a threshold event when CNPG has none", %{device_id: device_id} do
    insert_setting!(device_id, %{"comparison" => "gt", "value" => 500})
    enable_warehouse!()

    query = fn sql ->
      assert rate_sql?(sql)
      {:ok, %{rows: [[device_id, @if_index, @metric, 900.0]]}}
    end

    assert :ok = InterfaceThresholdWorker.run(now: DateTime.utc_now(), metric_query: query)
    assert event_count(device_id) == 1
  end

  test "a CNPG sample does not emit when the warehouse is the metrics store", %{
    device_id: device_id
  } do
    insert_setting!(device_id, %{"comparison" => "gt", "value" => 500})
    insert_rate!(device_id, 900.0)
    enable_warehouse!()

    query = fn _sql -> {:ok, %{rows: []}} end

    assert :ok = InterfaceThresholdWorker.run(now: DateTime.utc_now(), metric_query: query)
    assert event_count(device_id) == 0
  end

  test "evaluation state is kept only while a metric is violating or cooling down", %{
    device_id: device_id
  } do
    setting_id = insert_setting!(device_id, %{"comparison" => "gt", "value" => 500})
    insert_sample!(device_id, 0.0, -2)
    insert_sample!(device_id, 900.0, -1)
    t0 = DateTime.utc_now()

    assert :ok = InterfaceThresholdWorker.run(now: t0)
    assert state_count(setting_id) == 1

    insert_sample!(device_id, 1_000.0, 0)
    assert :ok = InterfaceThresholdWorker.run(now: DateTime.shift(t0, second: 400))
    assert state_count(setting_id) == 0
    assert event_count(device_id) == 1
  end

  test "a 32-bit counter wrap fires from the wrapped rate", %{device_id: device_id} do
    insert_setting!(device_id, %{"comparison" => "gt", "value" => 100})
    insert_sample!(device_id, 4_294_967_200.0, -1, width: 32)
    insert_sample!(device_id, 50.0, 0, width: 32)

    assert :ok = InterfaceThresholdWorker.perform(%Oban.Job{args: %{}})

    assert event_count(device_id) == 1
  end

  test "a 64-bit counter reset skips the sample and keeps an open violation", %{
    device_id: device_id
  } do
    setting_id =
      insert_setting!(device_id, %{
        "comparison" => "gt",
        "value" => 500,
        "duration_seconds" => 120
      })

    insert_rate!(device_id, 900.0)
    t0 = DateTime.utc_now()

    assert :ok = InterfaceThresholdWorker.run(now: t0)
    assert event_count(device_id) == 0
    assert state_count(setting_id) == 1

    insert_sample!(device_id, 10.0, 1, width: 64)

    assert :ok = InterfaceThresholdWorker.run(now: DateTime.shift(t0, second: 30))
    assert event_count(device_id) == 0
    assert state_count(setting_id) == 1
  end

  test "a percentage threshold ignores a high counter whose rate is under the link share", %{
    device_id: device_id
  } do
    insert_setting!(device_id, %{
      "comparison" => "gt",
      "value" => 50,
      "threshold_type" => "percentage"
    })

    insert_speed!(device_id, 8_000)
    insert_sample!(device_id, 10_000.0, -1)
    insert_sample!(device_id, 10_200.0, 0)

    assert :ok = InterfaceThresholdWorker.perform(%Oban.Job{args: %{}})

    assert event_count(device_id) == 0
  end

  test "a percentage threshold fires when the rate exceeds the link share", %{
    device_id: device_id
  } do
    insert_setting!(device_id, %{
      "comparison" => "gt",
      "value" => 50,
      "threshold_type" => "percentage"
    })

    insert_speed!(device_id, 8_000)
    insert_sample!(device_id, 10_000.0, -1)
    insert_sample!(device_id, 10_900.0, 0)

    assert :ok = InterfaceThresholdWorker.perform(%Oban.Job{args: %{}})

    assert event_count(device_id) == 1
  end

  test "a percentage threshold without a link speed emits nothing", %{device_id: device_id} do
    insert_setting!(device_id, %{
      "comparison" => "gt",
      "value" => 50,
      "threshold_type" => "percentage"
    })

    insert_rate!(device_id, 900.0)

    assert :ok = InterfaceThresholdWorker.run(now: DateTime.utc_now())

    assert event_count(device_id) == 0
  end

  test "a percentage on a counter that is not octets is skipped and kept until made absolute", %{
    device_id: device_id
  } do
    for {metric, stored} <- [{"ifInErrors", "ifInErrors"}, {"ifOutUcastPkts", "ifHCOutUcastPkts"}] do
      threshold = %{"comparison" => "gt", "value" => 50, "threshold_type" => "percentage"}

      for {type, events} <- [{"percentage", 0}, {"absolute", 1}] do
        id = "#{device_id}-#{metric}-#{type}"
        insert_speed!(id, 8_000)
        setting_id = insert_setting!(id, %{threshold | "threshold_type" => type}, metric)
        insert_rate!(id, 900.0, metric: stored)

        assert :ok = InterfaceThresholdWorker.run(now: DateTime.utc_now())
        assert {metric, type, event_count(id)} == {metric, type, events}
        assert %{^metric => %{"threshold_type" => ^type}} = stored_thresholds(setting_id)
      end
    end
  end

  test "a warehouse rate stored under the 64-bit name fires a 32-bit threshold", %{
    device_id: device_id
  } do
    setting_id = insert_setting!(device_id, %{"comparison" => "gt", "value" => 500})
    enable_warehouse!()

    insert_rate!(device_id, 900.0, metric: "ifHCInOctets")
    insert_rate!(device_id, 100.0, metric: "ifHCOutOctets")

    assert :ok =
             InterfaceThresholdWorker.run(
               now: DateTime.utc_now(),
               metric_query: &warehouse_query/1
             )

    assert event_count(device_id) == 1
    assert state_metrics(setting_id) == [@metric]
  end

  test "a warehouse wrapped rate emits a threshold event", %{device_id: device_id} do
    insert_setting!(device_id, %{"comparison" => "gt", "value" => 100})
    enable_warehouse!()

    query = fn sql ->
      assert rate_sql?(sql)
      {:ok, %{rows: [[device_id, @if_index, @metric, 146.0]]}}
    end

    assert :ok = InterfaceThresholdWorker.run(now: DateTime.utc_now(), metric_query: query)
    assert event_count(device_id) == 1
  end

  test "a warehouse reset leaves an open violation in place", %{device_id: device_id} do
    setting_id =
      insert_setting!(device_id, %{
        "comparison" => "gt",
        "value" => 500,
        "duration_seconds" => 120
      })

    enable_warehouse!()
    query = sequenced_query(device_id, [900.0, :empty])
    t0 = DateTime.utc_now()

    assert :ok = InterfaceThresholdWorker.run(now: t0, metric_query: query)
    assert event_count(device_id) == 0
    assert state_count(setting_id) == 1

    assert :ok =
             InterfaceThresholdWorker.run(
               now: DateTime.shift(t0, second: 30),
               metric_query: query
             )

    assert event_count(device_id) == 0
    assert state_count(setting_id) == 1
  end

  test "a warehouse rate under the threshold clears a fired alert", %{device_id: device_id} do
    setting_id = insert_setting!(device_id, %{"comparison" => "gt", "value" => 500})
    enable_warehouse!()
    query = sequenced_query(device_id, [900.0, 100.0])
    t0 = DateTime.utc_now()

    assert :ok = InterfaceThresholdWorker.run(now: t0, metric_query: query)
    assert event_count(device_id) == 1
    assert state_count(setting_id) == 1

    assert :ok =
             InterfaceThresholdWorker.run(
               now: DateTime.shift(t0, second: 400),
               metric_query: query
             )

    assert event_count(device_id) == 1
    assert state_count(setting_id) == 0
  end

  defp enable_warehouse! do
    config = Application.get_env(:serviceradar_core, StarRocks, [])
    Application.put_env(:serviceradar_core, StarRocks, Keyword.put(config, :enabled, true))
  end

  # Runs the warehouse SQL on the fixture's samples in the PostgreSQL dialect.
  defp warehouse_query(sql) do
    sql
    |> String.replace("serviceradar.timeseries_metrics", "platform.timeseries_metrics")
    |> String.replace("`", "\"")
    |> String.replace("AS DOUBLE)", "AS double precision)")
    |> String.replace("DATE_ADD(NOW(), INTERVAL -5 MINUTE)", "now() - interval '5 minutes'")
    |> String.replace(
      ~r/TIMESTAMPDIFF\(MILLISECOND, ([^,()]+), ([^,()]+)\)/,
      "(extract(epoch FROM \\2 - \\1) * 1000)"
    )
    |> Repo.query()
  end

  defp stored_thresholds(setting_id) do
    %{rows: [[thresholds]]} =
      Repo.query!("SELECT metric_thresholds FROM platform.interface_settings WHERE id = $1", [
        Ecto.UUID.dump!(setting_id)
      ])

    thresholds
  end

  defp insert_setting!(device_id, threshold, metric \\ @metric) do
    config = Map.put_new(threshold, "enabled", true)

    %{rows: [[id]]} =
      Repo.query!(
        """
        INSERT INTO platform.interface_settings
          (device_id, interface_uid, metrics_selected, metric_thresholds)
        VALUES ($1, $2, $3, $4)
        RETURNING id
        """,
        [device_id, "#{device_id}:#{@if_index}", [metric], %{metric => config}]
      )

    Ecto.UUID.load!(id)
  end

  # One second between a zero baseline and `rate` makes the per-second rate
  # equal to `rate`. `offset_seconds` only orders samples; each one stays inside
  # the worker's five-minute lookback.
  defp insert_rate!(device_id, rate, opts \\ []) do
    insert_sample!(device_id, 0.0, -1, opts)
    insert_sample!(device_id, rate, 0, opts)
  end

  defp insert_sample!(device_id, value, offset_seconds, opts \\ []) do
    metric = Keyword.get(opts, :metric, @metric)
    producer = Keyword.get(opts, :producer, "first")

    Repo.query!(
      """
      INSERT INTO platform.timeseries_metrics
        ("timestamp", gateway_id, metric_name, metric_type, device_id, value,
         if_index, series_key, counter_width, agent_id)
      VALUES (now() + make_interval(secs => $1), 'test-gateway', $2, $3, $4, $5, $6, $7, $8, $9)
      """,
      [
        offset_seconds,
        metric,
        Keyword.get(opts, :type, "snmp"),
        device_id,
        value,
        @if_index,
        "#{device_id}:#{metric}",
        Keyword.get(opts, :width),
        producer
      ]
    )
  end

  defp insert_device!(device_id) do
    Repo.query!(
      """
      INSERT INTO platform.ocsf_devices (uid)
      VALUES ($1)
      ON CONFLICT (uid) DO NOTHING
      """,
      [device_id]
    )
  end

  defp insert_speed!(device_id, speed_bps) do
    insert_device!(device_id)

    Repo.query!(
      """
      INSERT INTO platform.discovered_interfaces
        ("timestamp", device_id, if_index, interface_uid, speed_bps)
      VALUES (now(), $1, $2, $3, $4)
      """,
      [device_id, @if_index, "#{device_id}:#{@if_index}", speed_bps]
    )
  end

  defp sequenced_query(device_id, rates) do
    {:ok, calls} = Agent.start_link(fn -> rates end)

    fn sql ->
      assert rate_sql?(sql)
      {:ok, %{rows: rate_rows(device_id, Agent.get_and_update(calls, &pop_rate/1))}}
    end
  end

  defp pop_rate([rate | rest]), do: {rate, rest}
  defp pop_rate([]), do: {:empty, []}

  defp rate_rows(_device_id, :empty), do: []
  defp rate_rows(device_id, rate), do: [[device_id, @if_index, @metric, rate]]

  defp rate_sql?(sql) do
    compact = String.replace(sql, ~r/\s+/, " ")

    String.contains?(compact, "previous_value") and
      String.contains?(compact, "4294967296") and
      String.contains?(compact, "18446744073709551616")
  end

  # An event is in exactly one store, so the stores are summed.
  defp event_count(device_id) do
    warehouse =
      Enum.count(loaded_rows(), fn row ->
        match?(%{"uid" => ^device_id}, Jason.decode!(row["device"] || "{}"))
      end)

    %{rows: [[cnpg]]} =
      Repo.query!(
        "SELECT count(*) FROM platform.ocsf_events WHERE device->>'uid' = $1",
        [device_id]
      )

    cnpg + warehouse
  end

  # `StreamLoadFE` mails each load to the test; a test counts more than once.
  defp loaded_rows do
    receive do
      {:wire_request, rows} ->
        Process.put(:loaded_rows, rows ++ Process.get(:loaded_rows, []))
        loaded_rows()
    after
      0 -> Process.get(:loaded_rows, [])
    end
  end

  defp state_count(setting_id) do
    %{rows: [[count]]} =
      Repo.query!(
        "SELECT count(*) FROM platform.interface_threshold_states WHERE interface_settings_id = $1",
        [Ecto.UUID.dump!(setting_id)]
      )

    count
  end

  defp state_metrics(setting_id) do
    %{rows: rows} =
      Repo.query!(
        "SELECT metric_name FROM platform.interface_threshold_states WHERE interface_settings_id = $1",
        [Ecto.UUID.dump!(setting_id)]
      )

    List.flatten(rows)
  end
end
