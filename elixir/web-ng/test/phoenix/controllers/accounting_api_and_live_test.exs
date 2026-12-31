defmodule ServiceRadarWebNGWeb.Api.AccountingApiAndLiveTest do
  use ExUnit.Case, async: true

  import Phoenix.ConnTest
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
            {PowerController, :list_accounts, %{}},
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

    test "operator with accounting.manage gets 400 on malformed period timestamps before hitting DB" do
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
  end
end
