defmodule ServiceRadarWebNGWeb.Security.VisibilityLiveTest do
  use ExUnit.Case, async: false

  import Phoenix.LiveViewTest

  alias Phoenix.LiveView.Socket
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.Security.VisibilityLive.Index

  @moduletag :db_free

  defmodule FakeVisibilityService do
    @moduledoc false

    def summary(_scope, opts) do
      {:ok,
       %{
         "partition" => opts[:partition] || "default",
         "time_window" => opts[:time] || "7d",
         "total_devices" => 24,
         "observed_by_netprobe_count" => 15,
         "classified_count" => 18,
         "unclassified_count" => 6,
         "unique_protocol_count" => 4,
         "active_sensor_count" => 1,
         "recent_change_count" => 1
       }}
    end

    def protocols(_scope, _opts) do
      {:ok,
       %{
         "items" => [
           %{
             "protocol" => "ssh",
             "label" => "SSH",
             "category" => "management",
             "sensitivity" => "elevated",
             "device_count" => 7,
             "observation_count" => 42,
             "avg_confidence" => 0.96,
             "last_observed_at" => "2026-12-30T10:00:00Z",
             "drilldown_query" => "in:devices dpi_protocol:ssh"
           },
           %{
             "protocol" => "gnmi.candidate",
             "label" => "gNMI Candidate",
             "category" => "management",
             "sensitivity" => "elevated",
             "device_count" => 2,
             "observation_count" => 11,
             "avg_confidence" => 0.88,
             "last_observed_at" => "2026-12-30T10:05:00Z",
             "drilldown_query" => "in:devices dpi_protocol:gnmi.candidate"
           }
         ],
         "pagination" => %{"limit" => 50, "offset" => 0, "total" => 2, "has_more" => false}
       }}
    end

    def classification(_scope, _opts) do
      {:ok,
       %{
         "rule_pack_version" => "2026.1",
         "classified_count" => 18,
         "unclassified_count" => 6,
         "confidence_tiers" => %{"high" => 12, "medium" => 4, "low" => 2, "none" => 6},
         "evidence_families" => [
           %{
             "family" => "ot_identity",
             "device_count" => 3,
             "drilldown_query" => "in:devices metadata.classification_chain.winning_family:ot_identity"
           }
         ],
         "sources" => [
           %{
             "source" => "passive",
             "device_count" => 10,
             "drilldown_query" => "in:devices classification_source:passive"
           }
         ]
       }}
    end

    def fingerprints(_scope, opts) do
      kind = opts[:kind] || "ja4"
      value = if kind == "hassh", do: "0123456789abcdef0123456789abcdef", else: "t13d0000h2_000000000001_000000000002"

      {:ok,
       %{
         "items" => [
           %{
             "kind" => kind,
             "value" => value,
             "os_family" => "Linux",
             "device_count" => 5,
             "sensor_count" => 1,
             "last_observed_at" => "2026-12-30T10:00:00Z",
             "drilldown_query" => "in:devices #{kind}:#{value}"
           }
         ],
         "pagination" => %{"limit" => 50, "offset" => 0, "total" => 1, "has_more" => false}
       }}
    end

    def sensors(_scope, opts) do
      mode = Application.get_env(:serviceradar_web_ng, :test_sensors_mode, :populated)

      items =
        if mode == :empty do
          []
        else
          base = %{
            "agent_id" => "agent-pve-01",
            "agent_name" => "pve-node-01",
            "capture_mode" => "hypervisor_bridge",
            "capture_interfaces" => [%{"name" => "vmbr0", "kind" => "bridge"}],
            "observed_device_count" => 15,
            "observed_protocol_count" => 4,
            "last_report_at" => "2026-12-30T10:00:00Z"
          }

          item =
            if opts[:include_profiles],
              do: Map.put(base, "profiles", [%{"name" => "bridge-default"}]),
              else: base

          [item]
        end

      {:ok,
       %{
         "items" => items,
         "guidance" => %{
           "hypervisor_bridge" => "Attach netprobe to vmbr0 for east-west visibility.",
           "span_mirror" => "Mirror to ens18 for physical segments.",
           "broadcast_domain" => "L2 discovery covers attached broadcast domains."
         }
       }}
    end

    def changes(_scope, _opts) do
      {:ok,
       %{
         "items" => [
           %{
             "id" => "evt-0001",
             "event_code" => "passive.new_protocol",
             "severity" => "Medium",
             "message" => "New protocol ssh observed",
             "device_uid" => "dev-synthetic-01",
             "device_ip" => "192.0.2.20",
             "time" => "2026-12-30T10:00:00Z",
             "passive_change" => %{"new_value" => "ssh", "interface" => "vmbr0"}
           }
         ]
       }}
    end
  end

  setup do
    orig_svc = Application.get_env(:serviceradar_web_ng, :passive_visibility_service)
    orig_mode = Application.get_env(:serviceradar_web_ng, :test_sensors_mode)
    Application.put_env(:serviceradar_web_ng, :passive_visibility_service, FakeVisibilityService)
    Application.put_env(:serviceradar_web_ng, :test_sensors_mode, :populated)

    on_exit(fn ->
      restore_env(:passive_visibility_service, orig_svc)
      restore_env(:test_sensors_mode, orig_mode)
    end)

    :ok
  end

  test "redirects unauthorized caller lacking devices.view" do
    scope = scope_with_permissions([])
    {:ok, socket} = Index.mount(%{}, %{}, base_socket(scope))

    {:noreply, redirected} = Index.handle_params(%{}, "https://example.test/security/visibility", socket)
    assert redirected.redirected == {:live, :redirect, %{to: "/dashboard", kind: :push}}
  end

  test "renders protocols tab with SRQL pivot links and no raw JSON blobs" do
    scope = scope_with_permissions(["devices.view", "visibility_profiles:read"])
    {:ok, summary} = FakeVisibilityService.summary(scope, [])
    {:ok, protocols} = FakeVisibilityService.protocols(scope, [])

    html = render_tab(scope, "protocols", summary, protocols)

    assert html =~ "Observed L7 Protocols"
    assert html =~ "SSH"
    assert html =~ "gnmi.candidate"
    assert html =~ "dpi_protocol%3Assh"
    assert html =~ "dpi_protocol%3Agnmi.candidate"

    panel = html |> LazyHTML.from_fragment() |> LazyHTML.query("#visibility-protocols-panel")
    assert panel |> LazyHTML.query("pre") |> Enum.empty?()
    panel_text = LazyHTML.text(panel)
    refute panel_text =~ ~r/\{\s*"/
  end

  test "renders classification coverage tab with rule pack version and family pivots" do
    scope = scope_with_permissions(["devices.view"])
    {:ok, summary} = FakeVisibilityService.summary(scope, [])
    {:ok, data} = FakeVisibilityService.classification(scope, [])

    html = render_tab(scope, "classification", summary, data)

    assert html =~ "Rule Pack 2026.1"
    assert html =~ "ot_identity"
    assert html =~ "classification_source%3Apassive"
    assert html =~ "unclassified%3Atrue"
  end

  test "renders JA4 fingerprint pivot tab with exact drilldown link" do
    scope = scope_with_permissions(["devices.view"])
    {:ok, summary} = FakeVisibilityService.summary(scope, [])
    {:ok, data} = FakeVisibilityService.fingerprints(scope, kind: "ja4")

    html = render_tab(scope, "fingerprints", summary, data, fingerprint_kind: "ja4")

    assert html =~ "t13d0000h2_000000000001_000000000002"
    assert html =~ "ja4%3At13d0000h2_000000000001_000000000002"
  end

  test "renders sensor vantage empty state guiding operators to visibility profiles" do
    Application.put_env(:serviceradar_web_ng, :test_sensors_mode, :empty)
    scope = scope_with_permissions(["devices.view", "visibility_profiles:read"])
    {:ok, summary} = FakeVisibilityService.summary(scope, [])
    {:ok, data} = FakeVisibilityService.sensors(scope, include_profiles: true)

    html = render_tab(scope, "sensors", summary, data, can_read_profiles: true)

    assert html =~ "No active netprobe sensors reporting in this partition"
    assert html =~ "/settings/networks/visibility-profiles"
    assert html =~ "vmbr0"
    assert html =~ "ens18"
  end

  test "renders passive changes tab with device link and formatted drift summary" do
    scope = scope_with_permissions(["devices.view"])
    {:ok, summary} = FakeVisibilityService.summary(scope, [])
    {:ok, data} = FakeVisibilityService.changes(scope, [])

    html = render_tab(scope, "changes", summary, data)

    assert html =~ "passive.new_protocol"
    assert html =~ "/devices/dev-synthetic-01"
    assert html =~ "ssh via vmbr0"
  end

  test "handle_async updates assigns only for the active tab" do
    scope = scope_with_permissions(["devices.view"])
    {:ok, socket} = Index.mount(%{}, %{}, base_socket(scope))

    {:noreply, socket} =
      Index.handle_params(%{"tab" => "protocols"}, "https://example.test/security/visibility?tab=protocols", socket)

    {:noreply, updated} =
      Index.handle_async(
        :load_visibility,
        {:ok, {:ok, %{"total_devices" => 5}, "protocols", %{"items" => []}}},
        socket
      )

    assert updated.assigns.loading == false
    assert updated.assigns.summary == %{"total_devices" => 5}
    assert updated.assigns.tab_data == %{"items" => []}
  end

  defp render_tab(scope, tab, summary, tab_data, extra \\ []) do
    assigns =
      %{
        __changed__: nil,
        flash: %{},
        current_scope: scope,
        page_title: "Passive Visibility",
        tab: tab,
        time_window: "7d",
        partition: "default",
        category: "",
        search: "",
        fingerprint_kind: Keyword.get(extra, :fingerprint_kind, "ja4"),
        offset: 0,
        limit: 50,
        summary: summary,
        tab_data: tab_data,
        loading: false,
        load_error: nil,
        can_read_profiles: Keyword.get(extra, :can_read_profiles, true),
        can_write_profiles: Keyword.get(extra, :can_write_profiles, false)
      }

    rendered_to_string(Index.render(assigns))
  end

  defp base_socket(scope) do
    %Socket{
      assigns: %{
        __changed__: %{},
        flash: %{},
        current_scope: scope
      }
    }
  end

  defp scope_with_permissions(permissions) do
    %Scope{
      user: %{
        id: "user-synthetic-01",
        email: "analyst@example.test",
        role: :viewer,
        timezone: "Etc/UTC"
      },
      permissions: MapSet.new(permissions)
    }
  end

  defp restore_env(key, nil), do: Application.delete_env(:serviceradar_web_ng, key)
  defp restore_env(key, val), do: Application.put_env(:serviceradar_web_ng, key, val)
end
