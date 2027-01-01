defmodule ServiceRadarWebNGWeb.Api.AccountingApiAndLiveTest do
  use ExUnit.Case, async: true

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  import Plug.Conn

  alias Phoenix.LiveView.Socket
  alias ServiceRadar.Identity.RBAC.Catalog, as: RBACCatalog
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.AccountingLive
  alias ServiceRadarWebNGWeb.Api.AccountingController
  alias ServiceRadarWebNGWeb.Api.PowerController
  alias ServiceRadarWebNGWeb.PowerLive

  @moduletag :db_free

  defp viewer_scope do
    %Scope{
      user: %{id: Ecto.UUID.generate(), role: :viewer, email: "viewer@example.net"},
      permissions: RBACCatalog.permissions_for_role(:viewer)
    }
  end

  defp operator_scope do
    %Scope{
      user: %{id: Ecto.UUID.generate(), role: :operator, email: "operator@example.net"},
      permissions: RBACCatalog.permissions_for_role(:operator)
    }
  end

  describe "controller RBAC boundaries (default viewer denied, unauthenticated 401)" do
    test "unauthenticated callers receive 401 on traffic and power accounting endpoints" do
      conn1 =
        :get
        |> build_conn("/api/v1/billing/accounts")
        |> AccountingController.index_accounts(%{})

      assert conn1.status == 401

      conn2 =
        :get
        |> build_conn("/api/v1/power/accounts")
        |> PowerController.list_accounts(%{})

      assert conn2.status == 401
    end

    test "default viewer role receives 403 on billing accounts, power accounts, statements, and mutations" do
      scope = viewer_scope()
      id = Ecto.UUID.generate()

      for {mod, action, params} <- [
            {AccountingController, :index_accounts, %{}},
            {AccountingController, :show_account, %{"id" => id}},
            {AccountingController, :list_periods, %{"id" => id}},
            {AccountingController, :download_statement_pdf, %{"id" => id}},
            {AccountingController, :send_statement, %{"id" => id, "recipients" => ["a@example.net"]}},
            {PowerController, :device_power, %{"uid" => "ups-1.example.net"}},
            {PowerController, :topology, %{}},
            {PowerController, :update_edge, %{"id" => id, "rated_kw" => "25.0"}},
            {PowerController, :list_accounts, %{}},
            {PowerController, :update_account, %{"id" => id, "status" => "suspended"}},
            {PowerController, :download_statement_pdf, %{"id" => id}},
            {PowerController, :send_statement, %{"id" => id, "recipients" => ["a@example.net"]}}
          ] do
        conn =
          :get
          |> build_conn("/api/v1/billing/accounts")
          |> assign(:current_scope, scope)
          |> then(&apply(mod, action, [&1, params]))

        assert conn.status == 403,
               "expected default viewer to receive 403 from #{inspect(mod)}.#{action}"
      end
    end

    test "operator with accounting.manage gets 400 on malformed or future period timestamps before hitting DB" do
      scope = operator_scope()
      id = Ecto.UUID.generate()

      conn =
        :post
        |> build_conn("/api/v1/billing/accounts/#{id}/periods/finalize")
        |> assign(:current_scope, scope)
        |> AccountingController.finalize_period(%{
          "id" => id,
          "period_start" => "not-a-date",
          "period_end" => "2026-11-02T00:00:00Z"
        })

      assert conn.status in [400, 422]

      future_start =
        DateTime.utc_now()
        |> DateTime.truncate(:second)
        |> then(fn dt -> DateTime.from_unix!(div(DateTime.to_unix(dt), 300) * 300) end)

      future_end = DateTime.shift(future_start, hour: 1)

      conn_future_traffic =
        :post
        |> build_conn("/api/v1/billing/accounts/#{id}/periods/finalize")
        |> assign(:current_scope, scope)
        |> AccountingController.finalize_period(%{
          "id" => id,
          "period_start" => DateTime.to_iso8601(future_start),
          "period_end" => DateTime.to_iso8601(future_end)
        })

      assert conn_future_traffic.status == 400

      conn_future_power =
        :post
        |> build_conn("/api/v1/power/billing-accounts/#{id}/periods/finalize")
        |> assign(:current_scope, scope)
        |> PowerController.finalize_period(%{
          "id" => id,
          "period_start" => DateTime.to_iso8601(future_start),
          "period_end" => DateTime.to_iso8601(future_end)
        })

      assert conn_future_power.status == 400
    end

    test "analytics endpoints reject malformed or empty start/end timestamps and missing device_uid" do
      scope = operator_scope()
      id = Ecto.UUID.generate()

      for bad_params <- [
            %{"id" => id, "start" => "not-a-date"},
            %{"id" => id, "start" => ""},
            %{"id" => id, "end" => ""}
          ] do
        conn_bb =
          :get
          |> build_conn("/api/v1/accounting/backbone-groups/#{id}/series")
          |> assign(:current_scope, scope)
          |> AccountingController.backbone_group_series(bad_params)

        assert conn_bb.status == 400
      end

      for bad_params <- [
            %{"uid" => "ifindex:7", "device_uid" => "rtr-1.example.net", "end" => "not-a-date"},
            %{"uid" => "ifindex:7", "device_uid" => "rtr-1.example.net", "start" => ""},
            %{"uid" => "ifindex:7", "device_uid" => "rtr-1.example.net", "end" => ""}
          ] do
        conn_da =
          :get
          |> build_conn("/api/v1/accounting/interfaces/ifindex:7/dual-axis")
          |> assign(:current_scope, scope)
          |> AccountingController.interface_dual_axis(bad_params)

        assert conn_da.status == 400
      end

      conn_da_missing_dev =
        :get
        |> build_conn("/api/v1/accounting/interfaces/ifindex:7/dual-axis")
        |> assign(:current_scope, scope)
        |> AccountingController.interface_dual_axis(%{"uid" => "ifindex:7"})

      assert conn_da_missing_dev.status == 400
    end

    test "manage-only operator without accounting.statements.send gets 403 when configuring auto-email recipients" do
      manage_only_scope = %Scope{
        user: %{id: Ecto.UUID.generate(), role: :operator, email: "mgr@example.net"},
        permissions: MapSet.new(["accounting.view", "accounting.manage"])
      }

      conn_traffic =
        :post
        |> build_conn("/api/v1/billing/accounts")
        |> assign(:current_scope, manage_only_scope)
        |> AccountingController.create_account(%{
          "name" => "Escalate-Traffic",
          "customer_name" => "Example LLC",
          "recipient_emails" => ["external@example.net"],
          "auto_email_on_close" => true
        })

      assert conn_traffic.status == 403

      conn_power =
        :post
        |> build_conn("/api/v1/power/billing-accounts")
        |> assign(:current_scope, manage_only_scope)
        |> PowerController.create_account(%{
          "name" => "Escalate-Power",
          "customer_name" => "Example Colo",
          "scope_ref" => "DC1-A1",
          "recipient_emails" => ["external@example.net"],
          "auto_email_on_close" => true
        })

      assert conn_power.status == 403
    end

    test "statement send endpoints reject non-string notes and invalid recipient entries with 400" do
      scope = operator_scope()
      id = Ecto.UUID.generate()

      for {mod, path} <- [
            {AccountingController, "/api/v1/billing/periods/#{id}/send"},
            {AccountingController, "/api/v1/accounting/billing-periods/#{id}/email-statement"},
            {PowerController, "/api/v1/power/billing-periods/#{id}/send"}
          ] do
        conn_bad_notes =
          :post
          |> build_conn(path)
          |> assign(:current_scope, scope)
          |> mod.send_statement(%{
            "id" => id,
            "recipients" => ["billing@example.net"],
            "notes" => %{"unexpected" => true}
          })

        assert conn_bad_notes.status == 400

        conn_bad_recipient =
          :post
          |> build_conn(path)
          |> assign(:current_scope, scope)
          |> mod.send_statement(%{
            "id" => id,
            "recipients" => ["billing@example.net", 42],
            "notes" => "ok"
          })

        assert conn_bad_recipient.status == 400
      end
    end
  end

  describe "LiveView RBAC mount and authorization boundaries" do
    test "AccountingLive.Index and PowerLive.Index deny viewer and grant operator" do
      viewer_socket = %Socket{
        assigns: %{__changed__: %{}, current_scope: viewer_scope(), flash: %{}}
      }

      {:ok, acc_viewer} = AccountingLive.Index.mount(%{}, %{}, viewer_socket)
      refute acc_viewer.assigns.can_view?
      refute acc_viewer.assigns.can_manage?
      refute acc_viewer.assigns.can_send?

      {:ok, pwr_viewer} = PowerLive.Index.mount(%{}, %{}, viewer_socket)
      refute pwr_viewer.assigns.can_view?
      refute pwr_viewer.assigns.can_send?

      operator_socket = %Socket{
        assigns: %{__changed__: %{}, current_scope: operator_scope(), flash: %{}}
      }

      {:ok, acc_op} = AccountingLive.Index.mount(%{}, %{}, operator_socket)
      assert acc_op.assigns.can_view?
      assert acc_op.assigns.can_manage?
      assert acc_op.assigns.can_send?

      {:ok, pwr_op} = PowerLive.Index.mount(%{}, %{}, operator_socket)
      assert pwr_op.assigns.can_view?
      assert pwr_op.assigns.can_send?
    end

    test "PowerLive.Index selects arbitrary device UID via handle_params independently of topology" do
      operator_socket = %Socket{
        assigns: %{__changed__: %{}, current_scope: operator_scope(), flash: %{}}
      }

      {:ok, mounted} = PowerLive.Index.mount(%{}, %{}, operator_socket)

      {:noreply, updated} =
        PowerLive.Index.handle_params(
          %{"uid" => "standalone-ups.example.net"},
          "https://example.net/devices/standalone-ups.example.net/power",
          mounted
        )

      assert updated.assigns.selected_device_uid == "standalone-ups.example.net"

      device_power = %{
        device_uid: "standalone-ups.example.net",
        backend: "cnpg",
        phase_imbalance_pct: 4.5,
        input_phases: [
          %{phase: "total", voltage_v: 209.0, current_a: 30.0, power_kw: 12.0, apparent_kva: 13.0, energy_kwh: 350.0}
        ],
        rectifier: %{},
        dc_bus: %{},
        inverter: %{},
        bypass_phases: [],
        battery: %{},
        output_phases: []
      }

      html =
        render_component(
          &PowerLive.Index.render/1,
          Map.put(updated.assigns, :device_power, device_power)
        )

      assert html =~ "device-power-inspector-form"
      assert html =~ "standalone-ups.example.net"
      assert html =~ "12.0 kW"
      assert html =~ "13.0 kVA"
      assert html =~ "350.0 kWh"
    end

    test "AccountingLive.Index renders stacked per-link SVG polygons and combined summary row" do
      operator_socket = %Socket{
        assigns: %{__changed__: %{}, current_scope: operator_scope(), flash: %{}}
      }

      {:ok, mounted} = AccountingLive.Index.mount(%{}, %{}, operator_socket)

      backbone_series = %{
        series: [
          %{bucket_start: 1_735_689_600, in_bps: 3_000_000, out_bps: 1_500_000},
          %{bucket_start: 1_735_689_900, in_bps: 4_000_000, out_bps: 2_000_000}
        ],
        links: [
          %{
            port_key: "core-a:et0",
            now_in_bps: 2_500_000,
            now_out_bps: 1_200_000,
            avg_in_bps: 2_000_000,
            avg_out_bps: 1_000_000,
            max_in_bps: 2_500_000,
            max_out_bps: 1_200_000,
            p95_billable_bps: 2_500_000,
            total_in_bytes: 150_000_000,
            total_out_bytes: 75_000_000,
            series: [
              %{bucket_start: 1_735_689_600, in_bps: 1_500_000, out_bps: 800_000},
              %{bucket_start: 1_735_689_900, in_bps: 2_500_000, out_bps: 1_200_000}
            ]
          },
          %{
            port_key: "core-b:et0",
            now_in_bps: 1_500_000,
            now_out_bps: 800_000,
            avg_in_bps: 1_500_000,
            avg_out_bps: 750_000,
            max_in_bps: 1_500_000,
            max_out_bps: 800_000,
            p95_billable_bps: 1_500_000,
            total_in_bytes: 112_500_000,
            total_out_bytes: 56_250_000,
            series: [
              %{bucket_start: 1_735_689_600, in_bps: 1_500_000, out_bps: 700_000},
              %{bucket_start: 1_735_689_900, in_bps: 1_500_000, out_bps: 800_000}
            ]
          }
        ],
        combined: %{
          now_in_bps: 4_000_000,
          now_out_bps: 2_000_000,
          avg_in_bps: 3_500_000,
          avg_out_bps: 1_750_000,
          max_in_bps: 4_000_000,
          max_out_bps: 2_000_000,
          p95_billable_bps: 4_000_000,
          total_in_bytes: 262_500_000,
          total_out_bytes: 131_250_000
        }
      }

      assigns =
        mounted.assigns
        |> Map.put(:backbone_groups, [%{id: "grp-1", name: "Core Uplinks"}])
        |> Map.put(:selected_group, %{id: "grp-1", name: "Core Uplinks"})
        |> Map.put(:backbone_series, backbone_series)

      html = render_component(&AccountingLive.Index.render/1, assigns)
      assert html =~ ~s(data-link-stack="core-a:et0")
      assert html =~ ~s(data-link-stack="core-b:et0")
      assert html =~ "backbone-combined-row"
      assert html =~ "Combined Avg (In / Out)"
      assert html =~ "Combined Max (In / Out)"
      assert html =~ "Combined Total Transfer"
    end
  end
end
