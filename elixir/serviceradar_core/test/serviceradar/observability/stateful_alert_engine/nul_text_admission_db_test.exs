defmodule ServiceRadar.Observability.StatefulAlertEngine.NulTextAdmissionDbTest do
  @moduledoc """
  Accepted alert input is stored as jsonb, which refuses NUL, and a batch is
  admitted together. An event that holds NUL is stored and evaluated with
  U+FFFD in its place, and so are the events beside it.
  """

  use ServiceRadar.DataCase, async: false

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals
  alias ServiceRadar.EventWriter.Processors.AxisMqttEvents
  alias ServiceRadar.EventWriter.Processors.Events
  alias ServiceRadar.EventWriter.Processors.FalcoEvents
  alias ServiceRadar.EventWriter.Processors.TrivyReports
  alias ServiceRadar.Observability.AlertEvaluationWork
  alias ServiceRadar.Observability.StatefulAlertEngine.Input
  alias ServiceRadar.Observability.StatefulAlertRule
  alias ServiceRadar.Observability.StatefulEvaluationLedger
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport

  require Ash.Query

  @moduletag :integration

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup do
    previous = Application.fetch_env(:serviceradar_core, :alert_evaluation_mode)
    Application.put_env(:serviceradar_core, :alert_evaluation_mode, :active)

    on_exit(fn ->
      case previous do
        {:ok, mode} -> Application.put_env(:serviceradar_core, :alert_evaluation_mode, mode)
        :error -> Application.delete_env(:serviceradar_core, :alert_evaluation_mode)
      end
    end)

    # Only this test's rule evaluates its events; the sandbox rolls this back.
    Repo.query!("UPDATE platform.stateful_alert_rules SET enabled = FALSE")
    actor = SystemActor.system(:alert_engine)

    rule =
      StatefulAlertRule
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "synthetic-nul-text-#{Ash.UUID.generate()}",
          signal: :event,
          match: %{"always" => true},
          group_by: [],
          threshold: 100,
          window_seconds: 120,
          bucket_seconds: 60
        },
        actor: actor
      )
      |> Ash.create!()

    # The first id holds 0x00 in its 16-byte form, which is not text.
    nul_id = "00" <> String.slice(Ash.UUID.generate(), 2..-1//1)

    {:ok, rule: rule, actor: actor, nul_id: nul_id, valid_id: Ash.UUID.generate()}
  end

  test "a processed batch stores and admits every event", context do
    %{nul_id: nul_id, valid_id: valid_id} = context

    messages =
      for event <- events(context) do
        payload =
          Map.merge(event, %{
            class_uid: 1008,
            category_uid: 1,
            type_uid: 100_801,
            activity_id: 1
          })

        %{data: Jason.encode!(payload), metadata: %{subject: "events.ocsf.processed"}}
      end

    assert {:ok, 2} = Events.process_batch(messages)

    # Readers cast raw_data, the payload as received, to jsonb.
    %{rows: rows} =
      Repo.query!(
        """
        SELECT id::text, message, unmapped, raw_data::jsonb ->> 'message'
        FROM platform.ocsf_events
        WHERE id = ANY($1::uuid[])
        """,
        [Enum.map([nul_id, valid_id], &Ecto.UUID.dump!/1)]
      )

    stored = Map.new(rows, fn [id, message, unmapped, _raw] -> {id, {message, unmapped}} end)
    assert stored == expected(context)
    assert Enum.all?(rows, fn [_id, message, _unmapped, raw] -> raw == message end)

    assert admitted(context) == expected(context)
  end

  # Each of these processors builds and stores its own rows.
  for {processor, subject} <- [
        {AxisMqttEvents, "mqtt.events.axis.site-alpha.cam-001.motion"},
        {AnalyticsSignals, "siem.events.alert"},
        {FalcoEvents, "falco.logs"},
        {TrivyReports, "trivy.report.vulnerability"}
      ] do
    test "#{inspect(processor)} stores a batch in which one payload holds NUL" do
      marker = "synthetic-nul-#{Ash.UUID.generate()}"

      messages =
        for text <- ["be\0fore", "valid"] do
          %{
            data: Jason.encode!(source_payload(unquote(processor), marker, text)),
            metadata: %{subject: unquote(subject), received_at: DateTime.utc_now()}
          }
        end

      assert {:ok, 2} = unquote(processor).process_batch(messages)

      %{rows: rows} =
        Repo.query!(
          "SELECT raw_data::jsonb FROM platform.ocsf_events WHERE raw_data LIKE '%' || $1 || '%'",
          [marker]
        )

      expected =
        for text <- ["be\uFFFDfore", "valid"],
            do: [source_payload(unquote(processor), marker, text)]

      assert Enum.sort(rows) == Enum.sort(expected)
    end
  end

  test "events evaluated without a processor are admitted together", context do
    assert :ok = context |> events() |> StatefulEvaluationLedger.evaluate_once()
    assert admitted(context) == expected(context)
  end

  test "direct admission charges the size of the payload it keeps" do
    id = "6f1e2d3c-4b5a-4978-8a6b-5c4d3e2f1a0b"
    time = ~U[2026-01-02 03:04:05Z]

    {:ok, nul} = Input.prepare(:event, %{id: id, time: time, message: "be\0fore"})
    {:ok, cleaned} = Input.prepare(:event, %{id: id, time: time, message: "be\uFFFDfore"})

    assert nul.payload == cleaned.payload
    assert nul.bytes == cleaned.bytes
    assert nul.source_key == cleaned.source_key

    record = %{id: id, time: time, message: "synthetic agent disconnected"}
    {:ok, plain} = Input.prepare(:event, record)

    assert plain.bytes == byte_size(Jason.encode!(%{record | id: plain.payload["id"]}))
  end

  # `text` is in a field of its own column, in a nested value and in a key.
  defp source_payload(AxisMqttEvents, marker, text) do
    %{
      "topic" => "tns1:Device/#{text}",
      "timestamp" => 1_767_225_600_123,
      "marker" => marker,
      "message" => %{"source" => %{"source #{text}" => "1"}, "data" => %{"note" => text}}
    }
  end

  defp source_payload(AnalyticsSignals, marker, text) do
    %{
      "time" => "2026-01-02T03:04:05Z",
      "severity_id" => 2,
      "message" => "synthetic signal #{text}",
      "marker" => marker,
      "detail" => %{"key #{text}" => [text]}
    }
  end

  defp source_payload(FalcoEvents, marker, text) do
    %{
      "time" => "2026-01-02T03:04:05Z",
      "priority" => "Warning",
      "rule" => "Synthetic rule #{text}",
      "output" => "synthetic output #{text}",
      "hostname" => "host01.example.com",
      "source" => "syscall",
      "marker" => marker,
      "output_fields" => %{"proc.name" => text, "field #{text}" => "1"}
    }
  end

  # A high finding is promoted to an event; the finding is stored too.
  defp source_payload(TrivyReports, marker, text) do
    %{
      "report_kind" => "VulnerabilityReport",
      "cluster_id" => "example-cluster",
      "namespace" => "example",
      "name" => "report #{text}",
      "observed_at" => "2026-01-02T03:04:05Z",
      "marker" => marker,
      "summary" => %{"highCount" => 1},
      "report" => %{
        "report" => %{
          "scanner" => %{"name" => "Trivy", "version" => "0.0.0 #{text}"},
          "vulnerabilities" => [
            %{
              "vulnerabilityID" => "CVE-2026-99999",
              "severity" => "HIGH",
              "title" => "synthetic finding #{text}",
              "pkgName" => "example",
              "key #{text}" => "1"
            }
          ]
        }
      }
    }
  end

  defp events(%{nul_id: nul_id, valid_id: valid_id}) do
    for {id, message, unmapped} <- [
          {nul_id, "before\0after", %{"no\0te" => ["be\0fore", 1]}},
          {valid_id, "synthetic agent disconnected", %{"state" => "disconnected"}}
        ] do
      %{
        id: id,
        time: DateTime.utc_now(),
        message: message,
        severity_id: 4,
        log_name: "synthetic.check",
        log_provider: "example.collector",
        unmapped: unmapped
      }
    end
  end

  defp expected(%{nul_id: nul_id, valid_id: valid_id}) do
    %{
      nul_id => {"before\uFFFDafter", %{"no\uFFFDte" => ["be\uFFFDfore", 1]}},
      valid_id => {"synthetic agent disconnected", %{"state" => "disconnected"}}
    }
  end

  defp admitted(%{rule: rule, actor: actor}) do
    AlertEvaluationWork
    |> Ash.Query.filter(rule_id == ^rule.id)
    |> Ash.read!(actor: actor)
    |> Map.new(&{&1.payload["id"], {&1.payload["message"], &1.payload["unmapped"]}})
  end
end
