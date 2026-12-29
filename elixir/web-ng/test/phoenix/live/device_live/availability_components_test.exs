defmodule ServiceRadarWebNGWeb.DeviceLive.AvailabilityComponentsTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias ServiceRadarWebNG.Devices.MergedAvailability
  alias ServiceRadarWebNGWeb.DeviceLive.AvailabilityComponents
  alias ServiceRadarWebNGWeb.DeviceLive.AvailabilityData

  @moduletag :db_free

  test "online, offline and unknown buckets retain explicit status and coverage" do
    availability = %{
      source: :agent_probe,
      uptime_pct: 50.0,
      total_checks: 2,
      online_checks: 1,
      offline_checks: 1,
      unknown_checks: 1,
      segments: Enum.map([:online, :offline, :unknown], &segment/1)
    }

    document = render(availability)

    assert document
           |> LazyHTML.query("[data-availability-status]")
           |> LazyHTML.attribute("data-availability-status") == ["online", "offline", "unknown"]

    assert document |> LazyHTML.query("#device-availability-percent") |> LazyHTML.text() |> String.trim() ==
             "50.0%"

    assert LazyHTML.text(document) =~ "probe history of the selected agent"
    assert LazyHTML.text(document) =~ "online among observed buckets"
    assert LazyHTML.text(document) =~ "2 observed of 3 buckets"
  end

  test "merged history renders partial buckets and the available share of known time" do
    availability =
      AvailabilityData.load_availability(__MODULE__, "device-timeline", :synthetic,
        now: ~U[1999-06-16 00:15:00Z],
        converged?: true,
        merged_availability: %{state: :unavailable, changed_at: ~U[1999-06-16 00:10:00Z]}
      )

    document = render(availability)
    timeline = LazyHTML.query(document, "#device-availability-timeline")
    chart = LazyHTML.query(timeline, "svg#device-availability-bar.sr-chart-uptime")
    source = LazyHTML.query(timeline, "#device-availability-source")

    assert LazyHTML.attribute(source, "data-source") == ["merged"]
    assert LazyHTML.text(source) =~ "merged availability"
    assert LazyHTML.text(timeline) =~ "Last 24h"
    assert LazyHTML.text(timeline) =~ "available share of known time"
    assert LazyHTML.text(timeline) =~ "3 observed of 49 buckets"
    assert timeline |> LazyHTML.query("#device-availability-percent") |> LazyHTML.text() |> String.trim() == "91.7%"

    rects = LazyHTML.query(chart, "rect")
    assert LazyHTML.attribute(rects, "data-bucket-start") == Enum.map(availability.segments, & &1.timestamp)
    assert LazyHTML.attribute(rects, "width") == Enum.map(availability.segments, &to_string(&1.width))
    assert LazyHTML.attribute(rects, "style") == []

    offline = LazyHTML.query(chart, "rect[data-availability-status=offline]")
    assert LazyHTML.attribute(offline, "data-bucket-start") == ["1999-06-16T00:00:00Z"]
    assert LazyHTML.attribute(offline, "title") == ["Offline (5 min down)"]

    for {swatch, status, count} <- [
          {"bg-emerald-500", "online", "2"},
          {"bg-red-500", "offline", "1"},
          {"bg-sr-line-strong", "unknown", "46"}
        ] do
      assert timeline |> LazyHTML.query("span.#{swatch} + span") |> LazyHTML.text() == count
      buckets = LazyHTML.query(chart, "rect[data-availability-status=#{status}]")
      assert Enum.count(buckets) == String.to_integer(count)
    end
  end

  test "empty probe history retains the source and empty message without a chart" do
    document = render(%{source: :probe, segments: []})

    assert LazyHTML.text(document) =~ "probe history (not the merged availability)"
    assert LazyHTML.text(document) =~ "No availability data found."
    assert Enum.empty?(LazyHTML.query(document, "svg"))
  end

  test "unknown-only coverage does not present a healthy percentage" do
    document =
      render(%{
        uptime_pct: nil,
        total_checks: 0,
        unknown_checks: 48,
        segments: List.duplicate(segment(:unknown), 48)
      })

    assert document |> LazyHTML.query("#device-availability-percent") |> LazyHTML.text() |> String.trim() ==
             "—"

    assert document |> LazyHTML.query("[data-availability-status=unknown]") |> LazyHTML.attribute("title") |> length() ==
             48

    assert LazyHTML.text(document) =~ "0 observed of 48 buckets"
  end

  test "the details page marks each agent's role and the record that decided the state" do
    merged =
      %{
        "availability_state" => "available",
        "availability_decided_by" => %{
          "source_kind" => "wifi_map",
          "source_instance" => "controller-01",
          "reporter_agent_id" => "",
          "authority_class" => "managing_controller"
        },
        "availability_changed_at" => "1999-06-15T00:00:00Z",
        "availability_conflict" => true,
        "availability_agents" => %{"up" => 0, "down" => 1, "total" => 1, "blocked_verified" => 1}
      }
      |> MergedAvailability.from_columns()
      |> Map.merge(%{
        expectations: %{"agent-witness" => :reachable, "agent-control" => :blocked},
        evidence: [
          evidence("wifi_map", "controller-01", "up"),
          evidence("inventory_file", "import-01", "down")
        ]
      })

    decision =
      (&AvailabilityComponents.merged_availability_section/1)
      |> render_component(availability: merged)
      |> LazyHTML.from_fragment()

    assert decision |> LazyHTML.query("[data-availability-state]") |> LazyHTML.attribute("data-availability-state") ==
             ["available"]

    assert decision |> LazyHTML.query("[data-availability-conflict]") |> Enum.count() == 1

    decided =
      for row <- LazyHTML.query(decision, "tbody tr"),
          row |> LazyHTML.query("[data-evidence-decided]") |> Enum.count() > 0,
          do: row |> LazyHTML.attribute("data-evidence-source") |> hd()

    assert decided == ["wifi_map"]

    agents =
      (&AvailabilityComponents.agent_availability_section/1)
      |> render_component(
        rows: [
          ledger_row("agent-witness", false, %{}),
          ledger_row("agent-control", false, %{}),
          ledger_row("agent-pinned", true, %{"sweep_reporter_expectation" => "unexpected"}),
          ledger_row("agent-other", true, %{"sweep_reporter_expectation" => "unknown"})
        ],
        device_row: %{"availability_source_agent_id" => "agent-pinned"},
        merged_availability: merged
      )
      |> LazyHTML.from_fragment()

    roles =
      Map.new(LazyHTML.query(agents, "tbody tr"), fn row ->
        [time_id] = row |> LazyHTML.query("time") |> LazyHTML.attribute("id")
        {time_id, row |> LazyHTML.query("[data-agent-role]") |> LazyHTML.attribute("data-agent-role")}
      end)

    assert roles == %{
             "device-agent-availability-agent-witness-checked-at" => ["witness"],
             "device-agent-availability-agent-control-checked-at" => ["negative control"],
             "device-agent-availability-agent-pinned-checked-at" => ["pinned"],
             "device-agent-availability-agent-other-checked-at" => ["ineligible"]
           }
  end

  def query("in:device_availability_history " <> _, %{scope: :synthetic}) do
    closed = %{
      "from_state" => "available",
      "from_since" => "1999-06-15T23:15:00Z",
      "changed_at" => "1999-06-16T00:10:00Z"
    }

    {:ok, %{"results" => [closed]}}
  end

  defp evidence(kind, instance, state) do
    %{
      source_kind: kind,
      source_instance: instance,
      reporter_agent_id: "",
      authority_class: "managing_controller",
      state: state,
      observed_at: ~U[1999-06-15 00:00:00Z],
      expires_at: ~U[1999-06-15 03:00:00Z],
      confirmations: 1,
      reporter_eligible: true
    }
  end

  defp ledger_row(agent_id, available?, metadata) do
    %{
      agent_id: agent_id,
      agent_name: nil,
      is_available: available?,
      checked_at: ~U[1999-06-15 00:00:00Z],
      response_time_ms: nil,
      open_ports: [],
      sweep_modes_results: %{},
      metadata: metadata
    }
  end

  defp render(availability) do
    (&AvailabilityComponents.availability_section/1)
    |> render_component(availability: availability)
    |> LazyHTML.from_fragment()
  end

  defp segment(status) do
    %{status: status, width: 1.0, timestamp: "1999-06-15T00:00:00Z", title: "Invented #{status} bucket"}
  end
end
