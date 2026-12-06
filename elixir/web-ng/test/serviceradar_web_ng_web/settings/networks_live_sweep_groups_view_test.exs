defmodule ServiceRadarWebNGWeb.Settings.NetworksLive.SweepGroupsViewTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ServiceRadarWebNGWeb.Settings.NetworksLive.Index.View.SweepGroups

  @moduletag :db_free

  test "renders muted-group warning and Enable Events action when deployment events are disabled with emitting groups" do
    html =
      render_component(&SweepGroups.render/1,
        groups: [
          synthetic_group("group-1", "Core Availability", true),
          synthetic_group("group-2", "Discovery Only", false)
        ],
        availability_transition_events: false,
        can_manage_networks: true,
        timezone: "Etc/UTC"
      )

    document = LazyHTML.from_fragment(html)

    assert has_selector?(document, "#availability-transition-events-panel")
    assert text(document, "#availability-transition-events-status") == "Disabled"

    assert text(document, "#availability-transition-events-muted-warning") =~
             "1 sweep group(s) have availability events enabled"

    assert text(document, "#toggle-availability-transition-events") == "Enable Events"

    assert has_selector?(
             document,
             "#toggle-availability-transition-events[phx-click='toggle_availability_transition_events']"
           )
  end

  test "hides muted-group warning and renders Disable Events action when deployment events are enabled" do
    html =
      render_component(&SweepGroups.render/1,
        groups: [synthetic_group("group-1", "Core Availability", true)],
        availability_transition_events: true,
        can_manage_networks: true,
        timezone: "Etc/UTC"
      )

    document = LazyHTML.from_fragment(html)

    assert has_selector?(document, "#availability-transition-events-panel")
    assert text(document, "#availability-transition-events-status") == "Enabled"
    refute has_selector?(document, "#availability-transition-events-muted-warning")
    assert text(document, "#toggle-availability-transition-events") == "Disable Events"
  end

  test "hides muted-group warning when disabled and no sweep groups emit availability events" do
    html =
      render_component(&SweepGroups.render/1,
        groups: [synthetic_group("group-2", "Discovery Only", false)],
        availability_transition_events: false,
        can_manage_networks: true,
        timezone: "Etc/UTC"
      )

    document = LazyHTML.from_fragment(html)

    assert has_selector?(document, "#availability-transition-events-panel")
    assert text(document, "#availability-transition-events-status") == "Disabled"
    refute has_selector?(document, "#availability-transition-events-muted-warning")
  end

  test "hides toggle button when viewer lacks can_manage_networks" do
    html =
      render_component(&SweepGroups.render/1,
        groups: [synthetic_group("group-1", "Core Availability", true)],
        availability_transition_events: false,
        can_manage_networks: false,
        timezone: "Etc/UTC"
      )

    document = LazyHTML.from_fragment(html)

    assert has_selector?(document, "#availability-transition-events-panel")
    assert text(document, "#availability-transition-events-status") == "Disabled"
    refute has_selector?(document, "#toggle-availability-transition-events")
  end

  test "omits the panel when availability_transition_events is nil" do
    html =
      render_component(&SweepGroups.render/1,
        groups: [synthetic_group("group-1", "Core Availability", true)],
        availability_transition_events: nil,
        can_manage_networks: true,
        timezone: "Etc/UTC"
      )

    document = LazyHTML.from_fragment(html)

    refute has_selector?(document, "#availability-transition-events-panel")
  end

  defp synthetic_group(id, name, emit_availability_events) do
    %{
      id: id,
      name: name,
      description: "Synthetic RFC 5737 test group",
      enabled: true,
      schedule_type: :interval,
      interval: "5m",
      cron_expression: nil,
      partition: "default",
      agent_ids: [],
      execution_count: 0,
      last_run_at: nil,
      last_execution: nil,
      emit_availability_events: emit_availability_events
    }
  end

  defp has_selector?(document, selector) do
    document |> LazyHTML.query(selector) |> LazyHTML.to_tree() != []
  end

  defp text(document, selector) do
    document |> LazyHTML.query(selector) |> LazyHTML.text() |> String.trim()
  end
end
