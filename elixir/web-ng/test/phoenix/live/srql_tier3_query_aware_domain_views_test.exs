defmodule ServiceRadarWebNGWeb.SrqlTier3QueryAwareDomainViewsTest do
  use ExUnit.Case, async: false

  import Phoenix.LiveViewTest

  alias Phoenix.LiveView.Socket
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.Admin.AddonFleetLive
  alias ServiceRadarWebNGWeb.DeduplicationLive
  alias ServiceRadarWebNGWeb.DiagnosticsLive.Mtr
  alias ServiceRadarWebNGWeb.Plugins.InstalledLive
  alias ServiceRadarWebNGWeb.Security.ThreatIntelLive
  alias ServiceRadarWebNGWeb.SecurityLive
  alias ServiceRadarWebNGWeb.Settings.CompositeChecksLive
  alias ServiceRadarWebNGWeb.Settings.NetworksLive
  alias ServiceRadarWebNGWeb.SRQLQueryPanel

  @moduletag :db_free

  defmodule RecordingSRQLStub do
    @moduledoc false
    def query(query, opts) do
      if pid = Process.get(:srql_test_pid) do
        send(pid, {:srql_query, query, opts})
      end

      case Process.get(:srql_stub_response) do
        {:error, reason} ->
          {:error, reason}

        rows when is_list(rows) ->
          {:ok, %{"results" => rows, "pagination" => %{"next_cursor" => "cursor-next-1"}}}

        _ ->
          {:ok, %{"results" => [], "pagination" => %{}}}
      end
    end
  end

  setup do
    previous = Application.get_env(:serviceradar_web_ng, :srql_module)
    Application.put_env(:serviceradar_web_ng, :srql_module, RecordingSRQLStub)
    Process.put(:srql_test_pid, self())

    on_exit(fn ->
      Process.delete(:srql_test_pid)
      Process.delete(:srql_stub_response)

      if is_nil(previous) do
        Application.delete_env(:serviceradar_web_ng, :srql_module)
      else
        Application.put_env(:serviceradar_web_ng, :srql_module, previous)
      end
    end)

    :ok
  end

  describe "SRQLQueryPanel presenter & zero-raw-JSON rendering" do
    test "omits empty and unknown placeholder columns while preserving 0 and false" do
      rows = [
        %{
          "time" => ~U[2026-10-15 14:30:00Z],
          "severity" => "High",
          "finding_title" => "Synthetic open port finding",
          "retry_count" => 0,
          "resolved" => false,
          "agent_id" => "unknown",
          "gateway_id" => "",
          "empty_meta" => "{}",
          "empty_tags" => "[]",
          "null_field" => nil
        }
      ]

      cols = SRQLQueryPanel.visible_columns(rows, :all)

      assert "time" in cols
      assert "severity" in cols
      assert "finding_title" in cols
      assert "retry_count" in cols
      assert "resolved" in cols

      refute "agent_id" in cols
      refute "gateway_id" in cols
      refute "empty_meta" in cols
      refute "empty_tags" in cols
      refute "null_field" in cols
    end

    test "recursively decodes JSON strings in table cells and modal without raw JSON blobs" do
      row = %{
        "time" => "2026-10-15T14:30:00Z",
        "severity" => "Critical",
        "finding_title" => "Synthetic CVE finding",
        "target_ip" => "198.51.100.42",
        "metadata" => ~s({"owner":"platform-sec","ports":[443,8443],"empty_nested":""}),
        "labels" => ~s(["edge","critical-tier"]),
        "retry_count" => 0,
        "resolved" => false
      }

      srql = %{
        entity: "security_findings",
        query: "in:security_findings severity:Critical",
        loading: false,
        error: nil,
        pagination: %{"next_cursor" => "cursor-next-1"}
      }

      html =
        render_component(&SRQLQueryPanel.srql_query_panel/1,
          id: "test-panel",
          srql: srql,
          rows: [row],
          selected_row: row,
          clear_path: "/security",
          timezone: "Etc/UTC",
          title: "Security Query Results"
        )

      # Header badge, active query, clear link, pagination
      assert html =~ "Security Query Results"
      assert html =~ "in:security_findings severity:Critical"
      assert html =~ ~s(id="test-panel-clear")
      assert html =~ ~s(href="/security")
      assert html =~ ~s(id="test-panel-next")

      # Timestamp via <.user_time>
      assert html =~ ~s(phx-hook="UserTime")
      assert html =~ "2026-10-15T14:30:00Z"

      # Numeric 0 and boolean false preserved
      assert html =~ ">0<"
      assert html =~ "false"

      # Humanized nested metadata/labels rendered cleanly
      assert html =~ "platform-sec"
      assert html =~ "443"
      assert html =~ "8443"
      assert html =~ "edge"
      assert html =~ "critical-tier"
      assert html =~ ~s(id="test-panel-detail-modal")

      # Zero raw JSON payloads in rendered HTML
      refute html =~ ~s({"owner":"platform-sec")
      refute html =~ ~s(["edge","critical-tier"])
      refute html =~ ~s(&quot;owner&quot;:&quot;platform-sec&quot;)
      refute html =~ ~s([&quot;edge&quot;)
    end

    test "renders clear error alert when srql.error is present" do
      srql = %{
        entity: "threat_intel_matches",
        query: "in:threat_intel_matches",
        loading: false,
        error: "Forbidden: missing observability.netflow.view",
        pagination: %{}
      }

      html =
        render_component(&SRQLQueryPanel.srql_query_panel/1,
          id: "err-panel",
          srql: srql,
          rows: [],
          selected_row: nil,
          clear_path: "/security/threat-intel",
          timezone: "Etc/UTC"
        )

      assert html =~ ~s(id="err-panel-error")
      assert html =~ "Forbidden: missing observability.netflow.view"
    end
  end

  describe "alias resolution and sync_query execution across Tier 3 entity families" do
    test "executes matching ?q= queries through SRQLPage with current_scope and skips when absent" do
      cases = [
        {"/security", ~w(security_findings scan_activity dns_activity security_events), "security_findings",
         "in:findings severity:High"},
        {"/security", ~w(security_findings scan_activity dns_activity security_events), "security_findings",
         "in:pdns source:powerdns"},
        {"/security/threat-intel", ~w(threat_intel_matches), "threat_intel_matches",
         "in:ioc_matches observed_ip:198.51.100.10"},
        {"/diagnostics/mtr", ~w(mtr_traces mtr_hops), "mtr_traces", "in:mtr_hop_stats addr:198.51.100.1"},
        {"/devices/deduplication", ~w(deduplication_tasks), "deduplication_tasks", "in:dedup_tasks status:open"},
        {"/settings/networks",
         ~w(sweep_groups sweep_profiles sweep_executions sweep_results sweep_coverage device_sweep_overlap),
         "sweep_groups", "in:sweep_overlap"},
        {"/settings/networks/composite-checks", ~w(composite_results), "composite_results", "in:composite_verdicts"},
        {"/settings/agents/addons/fleet", ~w(addon_fleet addon_statuses), "addon_fleet", "in:addon_status state:healthy"},
        {"/settings/agents/plugins", ~w(plugin_fleet), "plugin_fleet", "in:plugin_fleets"}
      ]

      Process.put(:srql_stub_response, [%{"id" => "row-1", "status" => "ok", "count" => 0}])

      for {path, allowed, default_entity, query} <- cases do
        scope = synthetic_scope()

        socket =
          scope
          |> base_socket(path, connected?: true)
          |> SRQLQueryPanel.init_srql(default_entity, default_limit: 50)

        # No ?q= => inactive, no SRQL query executed
        idle =
          SRQLQueryPanel.sync_query(socket, %{}, path, allowed, default_entity,
            fallback_path: path,
            default_limit: 50,
            max_limit: 100
          )

        refute idle.assigns.srql_query_active
        assert idle.assigns.srql_results == []
        refute_received {:srql_query, _, _}

        # Matching ?q= => active, executed with scope
        active =
          SRQLQueryPanel.sync_query(socket, %{"q" => query}, path, allowed, default_entity,
            fallback_path: path,
            default_limit: 50,
            max_limit: 100
          )

        assert active.assigns.srql_query_active
        assert [%{"id" => "row-1", "status" => "ok", "count" => 0}] = active.assigns.srql_results
        assert_received {:srql_query, ^query, opts}
        assert opts[:scope] == scope or match?(%{scope: ^scope}, opts)

        # Row selection and modal close
        selected = SRQLQueryPanel.handle_srql_event(active, "srql_query_select_row", %{"index" => "0"}, [])
        assert selected.assigns.srql_selected_row == %{"id" => "row-1", "status" => "ok", "count" => 0}

        closed = SRQLQueryPanel.handle_srql_event(selected, "srql_query_close_modal", %{}, [])
        assert is_nil(closed.assigns.srql_selected_row)
      end
    end
  end

  describe "cross-page srql_submit navigation across all 8 Tier 3 LiveViews" do
    test "submitting in:devices navigates to /devices?q=in%3Adevices from every upgraded LiveView" do
      modules = [
        {SecurityLive.Index, "/security", "security_findings"},
        {ThreatIntelLive.Index, "/security/threat-intel", "threat_intel_matches"},
        {Mtr, "/diagnostics/mtr", "mtr_traces"},
        {DeduplicationLive.Index, "/devices/deduplication", "deduplication_tasks"},
        {NetworksLive.Index, "/settings/networks", "sweep_groups"},
        {CompositeChecksLive.Index, "/settings/networks/composite-checks", "composite_results"},
        {AddonFleetLive.Index, "/settings/agents/addons/fleet", "addon_fleet"},
        {InstalledLive, "/settings/agents/plugins", "plugin_fleet"}
      ]

      for {mod, path, entity} <- modules do
        socket =
          synthetic_scope()
          |> base_socket(path, connected?: true)
          |> SRQLQueryPanel.init_srql(entity, default_limit: 50)
          |> assign_page_path(path)
          |> Phoenix.Component.assign(:filter_target, "")
          |> Phoenix.Component.assign(:filter_agent, "")
          |> Phoenix.Component.assign(:current_path, path)
          |> Phoenix.Component.assign(:plugins_base_path, path)

        assert {:noreply, updated} = mod.handle_event("srql_submit", %{"q" => "in:devices"}, socket)

        assert {:live, :redirect, %{kind: :push, to: "/devices?q=in%3Adevices"}} =
                 updated.redirected,
               "Expected #{inspect(mod)} to cross-navigate to /devices?q=in%3Adevices"
      end
    end
  end

  defp base_socket(scope, path, opts) do
    %Socket{
      transport_pid: if(Keyword.get(opts, :connected?, false), do: self()),
      assigns: %{
        __changed__: %{},
        flash: %{},
        current_scope: scope,
        current_path: path
      }
    }
  end

  defp assign_page_path(socket, path) do
    Phoenix.Component.assign(socket, :srql, Map.put(socket.assigns.srql, :page_path, path))
  end

  defp synthetic_scope do
    %Scope{
      user: %{
        id: "sr:11111111-2222-3333-4444-555555555555",
        email: "operator@example.test",
        timezone: "Etc/UTC"
      },
      permissions:
        MapSet.new([
          "devices.view",
          "observability.events.view",
          "observability.netflow.view",
          "observability.traces.view",
          "networks.sweeps.view",
          "services.view",
          "plugins.view",
          "settings.audit.view"
        ])
    }
  end
end
