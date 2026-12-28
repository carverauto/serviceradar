defmodule ServiceRadar.EventWriter.Processors.AnalyticsSignalsTest do
  use ServiceRadar.DataCase, async: false

  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals

  defmodule ExistingTimeRepo do
    def query(sql, [ids]) do
      # Mirror the real DB: production binds 16-byte UUID binaries (Postgrex `uuid[]`)
      # and `SELECT id::text`, so canonicalize the bound binaries back to their string
      # identity before echoing/keying — same currency the result-map lookup uses.
      text_ids = Enum.map(ids, &Ecto.UUID.load!/1)
      send(Process.get(:causal_signals_test_pid), {:existing_time_query, sql, text_ids})

      rows =
        Enum.flat_map(text_ids, fn id ->
          case Process.get({:existing_ocsf_time, id}) do
            %DateTime{} = time -> [[id, time]]
            _ -> []
          end
        end)

      {:ok, %{rows: rows}}
    end
  end

  describe "table_name/0" do
    test "returns ocsf_events" do
      assert AnalyticsSignals.table_name() == "ocsf_events"
    end
  end

  describe "align_existing_ocsf_event_times/2" do
    test "reuses the first persisted time for a deterministic causal finding id" do
      event_id = Ecto.UUID.generate()
      existing_time = ~U[2026-06-12 12:00:00Z]
      next_time = ~U[2026-06-12 12:05:00Z]

      Process.put(:causal_signals_test_pid, self())
      Process.put({:existing_ocsf_time, event_id}, existing_time)

      row = %{
        id: event_id,
        time: next_time,
        class_uid: 2004,
        metadata: %{"signal_type" => "prediction", "event_type" => "capacity_forecast"},
        unmapped: %{}
      }

      assert [%{time: ^existing_time}] =
               AnalyticsSignals.align_existing_ocsf_event_times([row], ExistingTimeRepo)

      assert_received {:existing_time_query, sql, [^event_id]}
      assert sql =~ "min(time)"
      assert sql =~ "platform.ocsf_events"
    end

    test "deduplicates and sorts OCSF event rows in deterministic (time, id) order when built from a map above 32 keys" do
      Process.put(:causal_signals_test_pid, self())
      base_time = ~U[2026-06-12 12:00:00Z]

      rows_by_key =
        Map.new(64..1//-1, fn index ->
          id =
            "00000000-0000-4000-8000-~12..0B"
            |> :io_lib.format([index])
            |> IO.iodata_to_binary()

          time = DateTime.shift(base_time, second: rem(index, 8))

          {"finding-#{index}",
           %{
             id: id,
             time: time,
             class_uid: 2004,
             metadata: %{"signal_type" => "prediction", "event_type" => "capacity_forecast"},
             unmapped: %{}
           }}
        end)

      aligned =
        AnalyticsSignals.align_existing_ocsf_event_times(
          Map.values(rows_by_key),
          ExistingTimeRepo
        )

      assert length(aligned) == 64

      keys =
        Enum.map(aligned, fn row ->
          {DateTime.to_unix(row.time, :microsecond), row.id}
        end)

      assert keys == Enum.sort(keys)
    end
  end

  describe "process_batch/1 error logging" do
    test "logs the first failing statement error and SQLSTATE instead of 25P02 in_failed_sql_transaction" do
      first_error = %Postgrex.Error{
        postgres: %{
          code: :deadlock_detected,
          pg_code: "40P01",
          message: "deadlock detected"
        }
      }

      aborted_tx_error = %Postgrex.Error{
        postgres: %{
          code: :in_failed_sql_transaction,
          pg_code: "25P02",
          message:
            "current transaction is aborted, commands ignored until end of transaction block"
        }
      }

      messages =
        Stream.resource(
          fn -> :init end,
          fn :init ->
            :telemetry.execute(
              [:service_radar, :repo, :query],
              %{total_time: 1},
              %{
                result: {:error, first_error},
                query: "SELECT id::text, min(time) FROM platform.ocsf_events"
              }
            )

            raise aborted_tx_error
          end,
          fn _ -> :ok end
        )

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, _} = AnalyticsSignals.process_batch(messages)
        end)

      assert log =~ "Causal signals batch insert failed"
      assert log =~ "sqlstate=40P01"
      assert log =~ "deadlock_detected"
      refute log =~ "25P02"
      refute log =~ "in_failed_sql_transaction"
    end
  end

  describe "parse_message/1" do
    test "collector traffic cannot enter the Elixir JSON processor" do
      for subject <- [
            "bmp.events.route_update",
            "arancini.peers.example",
            "arancini.updates.example",
            "arancini.routers.example"
          ] do
        message = %{
          data: Jason.encode!(%{event_type: "peer_down", peer_asn: 64_512, state: "down"}),
          metadata: %{subject: subject, received_at: DateTime.utc_now()}
        }

        refute AnalyticsSignals.parse_message(message)
        assert {:ok, 0} = AnalyticsSignals.process_batch([message])
      end
    end

    test "normalizes SIEM payload and clamps numeric severity" do
      payload = %{
        "id" => "siem-evt-1",
        "time" => "2026-02-16T12:10:00Z",
        "severity_id" => 9,
        "message" => "intrusion detected"
      }

      message = %{
        data: Jason.encode!(payload),
        metadata: %{subject: "siem.events.alert", received_at: DateTime.utc_now()}
      }

      row = AnalyticsSignals.parse_message(message)

      assert row
      assert row.type_uid == 100_812
      assert row.severity_id == 6
      assert row.severity == "Fatal"
      assert row.metadata["signal_type"] == "siem"
      assert row.metadata["primary_domain"] == "security"
    end

    test "preserves causal finding producer timestamps in common Unix units" do
      event_time = ~U[2026-06-12 12:00:00Z]

      for {unit, value} <- [
            second: DateTime.to_unix(event_time, :second),
            millisecond: DateTime.to_unix(event_time, :millisecond),
            microsecond: DateTime.to_unix(event_time, :microsecond),
            nanosecond: DateTime.to_unix(event_time, :nanosecond)
          ] do
        payload = %{
          "event_id" => "anomaly-time-#{unit}",
          "signal_type" => "prediction",
          "event_type" => "anomaly",
          "class_uid" => 2004,
          "time" => value,
          "severity_id" => 4,
          "device_uid" => "sr:anomaly-device",
          "anomaly" => %{
            "series_key" => "sysmon:cpu:sr:anomaly-device:0",
            "metric_class" => "sysmon.cpu",
            "state" => "anomaly_open"
          }
        }

        row =
          AnalyticsSignals.parse_message(%{
            data: Jason.encode!(payload),
            metadata: %{
              subject: "signals.analytics.predictions.sysmon:cpu:sr:anomaly-device:0",
              received_at: DateTime.shift(event_time, second: 1_000)
            }
          })

        assert DateTime.compare(row.time, event_time) == :eq
      end
    end

    test "emits bounded diagnostics when malformed producer time falls back to ingest time" do
      test_pid = self()
      handler_id = {__MODULE__, :timestamp_fallback, make_ref()}

      :telemetry.attach(
        handler_id,
        [:serviceradar, :event_writer, :causal_signals, :timestamp_fallback],
        fn event, measurements, metadata, _config ->
          send(test_pid, {:timestamp_fallback, event, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      payload = %{
        "event_id" => "anomaly-bad-time",
        "signal_type" => "prediction",
        "event_type" => "anomaly",
        "class_uid" => 2004,
        "time" => "not-a-timestamp",
        "severity_id" => 4,
        "device_uid" => "sr:anomaly-device",
        "anomaly" => %{
          "series_key" => "sysmon:cpu:sr:anomaly-device:0",
          "metric_class" => "sysmon.cpu",
          "state" => "anomaly_open"
        }
      }

      row =
        AnalyticsSignals.parse_message(%{
          data: Jason.encode!(payload),
          metadata: %{
            subject: "signals.analytics.predictions.sysmon:cpu:sr:anomaly-device:0",
            received_at: ~U[2026-06-12 12:00:00Z]
          }
        })

      assert %DateTime{} = row.time

      assert_receive {:timestamp_fallback,
                      [:serviceradar, :event_writer, :causal_signals, :timestamp_fallback],
                      %{count: 1}, %{subject_class: "analytics", reason: :malformed_timestamp}}
    end
  end
end
