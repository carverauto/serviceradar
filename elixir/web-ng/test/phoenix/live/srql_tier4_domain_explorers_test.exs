defmodule ServiceRadarWebNGWeb.SRQLTier4DomainExplorersTest do
  @moduledoc """
  Synthetic contract tests for the four Tier 4 dedicated SRQL domain explorer
  LiveViews (`/inventory/virtualization`, `/inventory/software`,
  `/observability/horizon`, `/devices/identity`).
  """
  use ExUnit.Case, async: false

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias Phoenix.LiveView.Socket
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.HorizonLive
  alias ServiceRadarWebNGWeb.IdentityAuditLive
  alias ServiceRadarWebNGWeb.SoftwareInventoryLive
  alias ServiceRadarWebNGWeb.SRQL.DomainExplorer
  alias ServiceRadarWebNGWeb.VirtualizationLive

  @moduletag :db_free

  setup do
    previous = Application.get_env(:serviceradar_web_ng, :srql_module)
    Application.put_env(:serviceradar_web_ng, :srql_module, __MODULE__)
    Process.put(:tier4_test_pid, self())

    on_exit(fn ->
      Process.delete(:tier4_test_pid)
      Process.delete(:tier4_srql_response)

      if previous do
        Application.put_env(:serviceradar_web_ng, :srql_module, previous)
      else
        Application.delete_env(:serviceradar_web_ng, :srql_module)
      end
    end)

    :ok
  end

  def query(query, opts) do
    if pid = Process.get(:tier4_test_pid) do
      send(pid, {:tier4_srql_query, query, opts})
    end

    Process.get(:tier4_srql_response, {:ok, %{"results" => []}})
  end

  describe "DomainExplorer.default_query/2" do
    test "preserves blank default_sort_field for compound-sorted entities" do
      assert DomainExplorer.default_query("endpoint_vulnerability_assessments", 50) ==
               "in:endpoint_vulnerability_assessments limit:50"

      assert DomainExplorer.default_query("virtualization_guests", 100) ==
               "in:virtualization_guests sort:observed_at:desc limit:100"

      assert DomainExplorer.default_query("horizon_outages", 50) ==
               "in:horizon_outages time:last_24h sort:time:desc limit:50"
    end
  end

  describe "VirtualizationLive.Index (/inventory/virtualization)" do
    test "mounts, switches tabs, executes ?q=, renders KPIs/charts/drilldowns with zero raw JSON, opens modal, and cross-routes" do
      host_rows = [
        %{
          "name" => "hv-example-01",
          "cluster_name" => "cluster-alpha",
          "status" => "online",
          "device_uid" => "sr:11111111-2222-3333-4444-555555555555",
          "metadata" => Jason.encode!(%{"role" => "hypervisor", "zone" => "lab-a"})
        },
        %{
          "name" => "hv-example-02",
          "cluster_name" => "cluster-alpha",
          "status" => "maintenance",
          "metadata" => Jason.encode!(%{"role" => "hypervisor", "zone" => "lab-b"})
        }
      ]

      Process.put(:tier4_srql_response, {:ok, %{"results" => host_rows}})

      {:ok, socket} = VirtualizationLive.Index.mount(%{}, %{}, connected_socket())
      assert socket.assigns.active_entity == "virtualization_guests"

      query_str = "in:virtualization_hosts limit:25"

      {:noreply, socket} =
        VirtualizationLive.Index.handle_params(
          %{"q" => query_str},
          "/inventory/virtualization?q=#{URI.encode_www_form(query_str)}",
          socket
        )

      assert_receive {:tier4_srql_query, ^query_str, _opts}
      assert socket.assigns.active_entity == "virtualization_hosts"

      html = render_live(VirtualizationLive.Index, socket)
      assert has_id?(html, "#virtualization-live")
      assert has_id?(html, "#virtualization-tab-virtualization_clusters")
      assert has_id?(html, "#virtualization-tab-virtualization_storage_systems")
      assert has_id?(html, "#virtualization-kpis")
      assert has_id?(html, "#virtualization-charts-bar")
      assert has_id?(html, "#virtualization-drill-host-0")
      refute html =~ ~s({"role":"hypervisor")

      {:noreply, opened} =
        VirtualizationLive.Index.handle_event("open_srql_result_detail", %{"index" => "0"}, socket)

      modal_html = render_live(VirtualizationLive.Index, opened)
      assert has_id?(modal_html, "#virtualization-detail-modal")
      assert modal_html =~ "Record Details"
      refute modal_html =~ ~s({"role":"hypervisor")

      {:noreply, closed} =
        VirtualizationLive.Index.handle_event("close_srql_result_detail", %{}, opened)

      assert is_nil(closed.assigns.selected_result)

      # Cross-page srql_submit routing to another domain explorer
      {:noreply, redirected} =
        VirtualizationLive.Index.handle_event(
          "srql_submit",
          %{"q" => "in:packages limit:10"},
          closed
        )

      assert {:live, :redirect, %{to: to}} = redirected.redirected
      assert URI.parse(to).path == "/inventory/software"
    end

    test "renders guest memory utilization gauge from returned rows" do
      guest_rows = [
        %{
          "name" => "vm-web-01",
          "status" => "running",
          "guest_type" => "qemu",
          "memory_used_bytes" => 4_294_967_296,
          "memory_total_bytes" => 8_589_934_592,
          "cluster_name" => "cluster-alpha"
        }
      ]

      Process.put(:tier4_srql_response, {:ok, %{"results" => guest_rows}})

      {:ok, socket} = VirtualizationLive.Index.mount(%{}, %{}, connected_socket())

      {:noreply, socket} =
        VirtualizationLive.Index.handle_params(
          %{"q" => "in:virtualization_guests limit:10"},
          "/inventory/virtualization",
          socket
        )

      html = render_live(VirtualizationLive.Index, socket)
      assert has_id?(html, "#virtualization-charts-gauge")
      assert html =~ "4 GiB"
      assert html =~ "of 8 GiB"
    end
  end

  describe "SoftwareInventoryLive.Index (/inventory/software)" do
    test "renders vulnerability severity bar chart, CVSS gauge, KEV KPI, zero raw JSON, and routes stats queries to /explore" do
      vuln_rows = [
        %{
          "cve_id" => "CVE-2099-0001",
          "package_name" => "openssl-example",
          "severity" => "critical",
          "kev" => true,
          "cvss_score" => 9.8,
          "device_uid" => "sr:11111111-2222-3333-4444-555555555555",
          "details" => Jason.encode!(%{"advisory" => "ADV-2099-1", "fixed" => true})
        },
        %{
          "cve_id" => "CVE-2099-0002",
          "package_name" => "curl-example",
          "severity" => "medium",
          "kev" => false,
          "cvss_score" => 5.4,
          "device_uid" => "sr:11111111-2222-3333-4444-555555555555"
        }
      ]

      Process.put(:tier4_srql_response, {:ok, %{"results" => vuln_rows}})

      {:ok, socket} = SoftwareInventoryLive.Index.mount(%{}, %{}, connected_socket())

      {:noreply, socket} =
        SoftwareInventoryLive.Index.handle_params(
          %{"q" => "in:endpoint_vulnerability_assessments limit:20"},
          "/inventory/software",
          socket
        )

      assert_receive {:tier4_srql_query, "in:endpoint_vulnerability_assessments limit:20", _}
      assert socket.assigns.active_entity == "endpoint_vulnerability_assessments"

      html = render_live(SoftwareInventoryLive.Index, socket)
      assert has_id?(html, "#software-inventory-live")
      assert has_id?(html, "#software-tab-endpoint_package_catalog")
      assert has_id?(html, "#software-tab-endpoint_inventory_status")
      assert has_id?(html, "#software-charts-bar")
      assert has_id?(html, "#software-charts-gauge")
      assert html =~ "7.60"
      refute html =~ ~s({"advisory":"ADV-2099-1")

      {:noreply, stats_nav} =
        SoftwareInventoryLive.Index.handle_event(
          "srql_submit",
          %{"q" => ~s|in:endpoint_vulnerability_assessments stats:"count() as total by severity"|},
          socket
        )

      assert {:live, :redirect, %{to: to}} = stats_nav.redirected
      assert URI.parse(to).path == "/explore"
    end
  end

  describe "HorizonLive.Index (/observability/horizon)" do
    test "switches across all 5 horizon entities, renders outage charts and modal with zero raw JSON" do
      outage_rows = [
        %{
          "time" => "2026-06-15T12:00:00Z",
          "outage_id" => "out-example-01",
          "status" => "active",
          "severity" => "critical",
          "origin_asn" => 64_512,
          "covering_prefix" => "198.51.100.0/24",
          "avg_forwarding_loss_pct" => 42.5,
          "metadata" => Jason.encode!(%{"region" => "example-region"})
        }
      ]

      Process.put(:tier4_srql_response, {:ok, %{"results" => outage_rows}})

      {:ok, socket} = HorizonLive.Index.mount(%{}, %{}, connected_socket())

      {:noreply, socket} =
        HorizonLive.Index.handle_params(
          %{"q" => "in:horizon_outages time:last_24h limit:10"},
          "/observability/horizon",
          socket
        )

      assert socket.assigns.active_entity == "horizon_outages"
      html = render_live(HorizonLive.Index, socket)
      assert has_id?(html, "#horizon-live")
      assert has_id?(html, "#horizon-tab-horizon_bgp")
      assert has_id?(html, "#horizon-tab-horizon_zombies")
      assert has_id?(html, "#horizon-tab-horizon_paths")
      assert has_id?(html, "#horizon-tab-horizon_isp_accountability")
      assert has_id?(html, "#horizon-charts-bar")
      assert has_id?(html, "#horizon-charts-gauge")
      refute html =~ ~s({"region":"example-region"})

      {:noreply, opened} =
        HorizonLive.Index.handle_event("open_srql_result_detail", %{"index" => "0"}, socket)

      assert has_id?(render_live(HorizonLive.Index, opened), "#horizon-detail-modal")

      {:noreply, routed} =
        HorizonLive.Index.handle_event(
          "srql_submit",
          %{"q" => "in:merge_audit limit:10"},
          opened
        )

      assert {:live, :redirect, %{to: to}} = routed.redirected
      assert URI.parse(to).path == "/devices/identity"
    end
  end

  describe "IdentityAuditLive.Index (/devices/identity)" do
    test "exposes all 8 identity tabs, renders KPIs and breakdown chart, clickable device links, and zero raw JSON" do
      decision_rows = [
        %{
          "last_decided_at" => "2026-06-15T12:00:00Z",
          "device_id" => "sr:11111111-2222-3333-4444-555555555555",
          "decision_kind" => "policy_block",
          "reason" => "synthetic_guard",
          "source" => "sweep",
          "details" => Jason.encode!(%{"rule" => "no-auto-merge"})
        }
      ]

      Process.put(:tier4_srql_response, {:ok, %{"results" => decision_rows}})

      {:ok, socket} = IdentityAuditLive.Index.mount(%{}, %{}, connected_socket())

      {:noreply, socket} =
        IdentityAuditLive.Index.handle_params(
          %{"q" => "in:identity_decisions limit:25"},
          "/devices/identity",
          socket
        )

      assert socket.assigns.active_entity == "identity_decisions"
      html = render_live(IdentityAuditLive.Index, socket)
      assert has_id?(html, "#identity-audit-live")

      for tab_id <- ~w(
            merge_audit
            device_revival_audit
            device_identifiers
            device_availability_history
            source_fact_disagreements
            identity_reconciliation_runs
            identity_evidence_edges
            identity_decisions
          ) do
        assert has_id?(html, "#identity-tab-#{tab_id}")
      end

      assert has_id?(html, "#identity-kpis")
      assert has_id?(html, "#identity-charts-bar")
      assert has_id?(html, ~s(a[href="/devices/sr%3A11111111-2222-3333-4444-555555555555"]))
      refute html =~ ~s({"rule":"no-auto-merge"})

      {:noreply, routed} =
        IdentityAuditLive.Index.handle_event(
          "srql_submit",
          %{"q" => "in:horizon_bgp limit:10"},
          socket
        )

      assert {:live, :redirect, %{to: to}} = routed.redirected
      assert URI.parse(to).path == "/observability/horizon"
    end
  end

  defp connected_socket do
    %Socket{
      transport_pid: self(),
      assigns: %{
        __changed__: %{},
        flash: %{},
        current_scope: %Scope{
          user: %{
            id: "00000000-0000-4000-8000-000000000010",
            email: "operator@example.test",
            role: :admin,
            timezone: "Etc/UTC"
          }
        }
      }
    }
  end

  defp render_live(module, socket) do
    render_component(&module.render/1, socket.assigns)
  end

  defp has_id?(html, selector) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> Enum.any?()
  end
end
