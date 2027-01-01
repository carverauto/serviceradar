defmodule ServiceRadarWebNGWeb.Api.PowerController do
  @moduledoc """
  Authenticated, RBAC-protected HTTP/JSON endpoints for datacenter 3-phase
  UPS/PDU power telemetry, power topology edges, kWh/kW power billing accounts,
  finalized power billing periods, and statement PDF downloads/email dispatch.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadar.Accounting.PowerService
  alias ServiceRadar.Accounting.StatementDispatch
  alias ServiceRadar.Accounting.TrafficService
  alias ServiceRadar.Identity.RBAC, as: CoreRBAC

  @doc "GET /api/v1/devices/:uid/power"
  def device_power(conn, %{"uid" => uid}) do
    with {:ok, _actor} <- authorize(conn, "accounting.view"),
         {:ok, data} <- PowerService.device_power_overview(uid) do
      json(conn, %{"data" => data})
    else
      error -> render_error(conn, error)
    end
  end

  @doc "GET /api/v1/power/topology"
  def topology(conn, _params) do
    with {:ok, actor} <- authorize(conn, "accounting.view"),
         {:ok, graph} <- PowerService.topology_graph(actor: actor) do
      json(conn, %{"data" => graph})
    else
      error -> render_error(conn, error)
    end
  end

  @doc "GET /api/v1/power/topology/edges"
  def list_edges(conn, _params) do
    with {:ok, actor} <- authorize(conn, "accounting.view"),
         {:ok, edges} <- PowerService.list_topology_edges(actor: actor) do
      json(conn, %{"data" => Enum.map(edges, &serialize_edge/1)})
    else
      error -> render_error(conn, error)
    end
  end

  @doc "POST /api/v1/power/topology/edges"
  def create_edge(conn, params) do
    with {:ok, actor} <- authorize(conn, "accounting.manage"),
         {:ok, edge} <- PowerService.create_topology_edge(params, actor: actor) do
      conn
      |> put_status(:created)
      |> json(%{"data" => serialize_edge(edge)})
    else
      error -> render_error(conn, error)
    end
  end

  @doc "PATCH /api/v1/power/topology/edges/:id"
  def update_edge(conn, %{"id" => id} = params) do
    with {:ok, actor} <- authorize(conn, "accounting.manage"),
         {:ok, edge} <- PowerService.get_topology_edge(id, actor: actor),
         {:ok, updated} <- PowerService.update_topology_edge(edge, Map.delete(params, "id"), actor: actor) do
      json(conn, %{"data" => serialize_edge(updated)})
    else
      error -> render_error(conn, error)
    end
  end

  @doc "DELETE /api/v1/power/topology/edges/:id"
  def delete_edge(conn, %{"id" => id}) do
    with {:ok, actor} <- authorize(conn, "accounting.manage"),
         :ok <- PowerService.delete_topology_edge(id, actor: actor) do
      send_resp(conn, :no_content, "")
    else
      error -> render_error(conn, error)
    end
  end

  @doc "GET /api/v1/power/accounts and /api/v1/power/billing-accounts"
  def list_accounts(conn, _params) do
    with {:ok, actor} <- authorize(conn, "accounting.view"),
         {:ok, accounts} <- PowerService.list_billing_accounts(actor: actor) do
      json(conn, %{"data" => Enum.map(accounts, &serialize_account/1)})
    else
      error -> render_error(conn, error)
    end
  end

  @doc "POST /api/v1/power/accounts and /api/v1/power/billing-accounts"
  def create_account(conn, params) do
    with {:ok, actor} <- authorize(conn, "accounting.manage"),
         {:ok, account} <- PowerService.create_billing_account(params, actor: actor) do
      conn
      |> put_status(:created)
      |> json(%{"data" => serialize_account(account)})
    else
      error -> render_error(conn, error)
    end
  end

  @doc "PATCH /api/v1/power/accounts/:id and /api/v1/power/billing-accounts/:id"
  def update_account(conn, %{"id" => id} = params) do
    with {:ok, actor} <- authorize(conn, "accounting.manage"),
         {:ok, account} <- PowerService.get_billing_account(id, actor: actor),
         {:ok, updated} <-
           PowerService.update_billing_account(account, Map.delete(params, "id"), actor: actor) do
      json(conn, %{"data" => serialize_account(updated)})
    else
      error -> render_error(conn, error)
    end
  end

  @doc "GET /api/v1/power/billing-accounts/:id/periods"
  def list_periods(conn, %{"id" => id}) do
    with {:ok, actor} <- authorize(conn, "accounting.view"),
         {:ok, periods} <- PowerService.list_periods(id, actor: actor) do
      json(conn, %{"data" => Enum.map(periods, &serialize_period/1)})
    else
      error -> render_error(conn, error)
    end
  end

  @doc "POST /api/v1/power/billing-accounts/:id/periods/finalize"
  def finalize_period(conn, %{"id" => id} = params) do
    with {:ok, actor} <- authorize(conn, "accounting.manage"),
         {:ok, start_dt} <- parse_datetime(Map.get(params, "period_start")),
         {:ok, end_dt} <- parse_datetime(Map.get(params, "period_end")),
         :ok <- TrafficService.validate_finalizable_window(start_dt, end_dt),
         {:ok, account} <- PowerService.get_billing_account(id, actor: actor),
         {:ok, period} <- PowerService.finalize_period(account, start_dt, end_dt, actor: actor) do
      conn
      |> put_status(:created)
      |> json(%{"data" => serialize_period(period)})
    else
      error -> render_error(conn, error)
    end
  end

  @doc "GET /api/v1/power/billing-periods/:id/statement.pdf"
  def download_statement_pdf(conn, %{"id" => id}) do
    with {:ok, actor} <- authorize(conn, "accounting.view"),
         {:ok, period} <- PowerService.get_period(id, actor: actor),
         {:ok, pdf_bytes, filename} <- StatementDispatch.fetch_statement_pdf(period) do
      conn
      |> put_resp_content_type("application/pdf")
      |> put_resp_header("content-disposition", ~s(attachment; filename="#{filename}"))
      |> put_resp_header("x-statement-sha256", period.statement_sha256 || "")
      |> send_resp(:ok, pdf_bytes)
    else
      error -> render_error(conn, error)
    end
  end

  @doc "POST /api/v1/power/billing-periods/:id/send"
  def send_statement(conn, %{"id" => id} = params) do
    recipients = Map.get(params, "recipients", [])
    notes = Map.get(params, "notes")

    with {:ok, actor} <- authorize(conn, "accounting.statements.send"),
         {:ok, _clean_recipients} <- StatementDispatch.validate_recipients(recipients),
         {:ok, _clean_notes} <- StatementDispatch.validate_notes(notes),
         {:ok, period} <- PowerService.get_period(id, actor: actor),
         {:ok, audit} <-
           StatementDispatch.send_statement_email(
             period,
             recipients,
             actor: actor,
             notes: notes
           ) do
      json(conn, %{"data" => audit})
    else
      error -> render_error(conn, error)
    end
  end

  defp serialize_edge(edge) do
    %{
      "id" => edge.id,
      "source_uid" => edge.source_uid,
      "source_kind" => edge.source_kind,
      "source_label" => edge.source_label,
      "target_uid" => edge.target_uid,
      "target_kind" => edge.target_kind,
      "target_label" => edge.target_label,
      "phase" => edge.phase,
      "feed" => edge.feed,
      "rated_kw" => edge.rated_kw && Decimal.to_string(edge.rated_kw),
      "rated_amps" => edge.rated_amps && Decimal.to_string(edge.rated_amps)
    }
  end

  defp serialize_account(account) do
    %{
      "id" => account.id,
      "name" => account.name,
      "customer_name" => account.customer_name,
      "scope_kind" => account.scope_kind,
      "scope_ref" => account.scope_ref,
      "target_device_uids" => account.target_device_uids,
      "commitment_kw" => Decimal.to_string(account.commitment_kw),
      "kwh_rate" => Decimal.to_string(account.kwh_rate),
      "demand_kw_rate" => Decimal.to_string(account.demand_kw_rate),
      "currency" => account.currency,
      "billing_day" => account.billing_day,
      "recipient_emails" => account.recipient_emails,
      "auto_email_on_close" => account.auto_email_on_close,
      "status" => account.status
    }
  end

  defp serialize_period(period) do
    %{
      "id" => period.id,
      "power_billing_account_id" => period.power_billing_account_id,
      "period_start" => DateTime.to_iso8601(period.period_start),
      "period_end" => DateTime.to_iso8601(period.period_end),
      "status" => period.status,
      "total_kwh" => Decimal.to_string(period.total_kwh),
      "peak_kw" => Decimal.to_string(period.peak_kw),
      "avg_kw" => Decimal.to_string(period.avg_kw),
      "commitment_kw" => Decimal.to_string(period.commitment_kw),
      "overage_kw" => Decimal.to_string(period.overage_kw),
      "phase_imbalance_pct" => Decimal.to_string(period.phase_imbalance_pct),
      "estimated_amount" => Decimal.to_string(period.estimated_amount),
      "observed_bucket_count" => period.observed_bucket_count,
      "expected_bucket_count" => period.expected_bucket_count,
      "statement_artifact_ref" => period.statement_artifact_ref,
      "statement_sha256" => period.statement_sha256,
      "closed_at" => period.closed_at && DateTime.to_iso8601(period.closed_at),
      "email_dispatched_at" => period.email_dispatched_at && DateTime.to_iso8601(period.email_dispatched_at),
      "auto_email_dispatched_at" =>
        period.auto_email_dispatched_at && DateTime.to_iso8601(period.auto_email_dispatched_at)
    }
  end

  defp authorize(conn, permission) do
    case conn.assigns[:current_scope] do
      %{user: user} = scope when not is_nil(user) ->
        if has_permission?(scope, permission) do
          {:ok,
           Map.get(conn.assigns, :ash_actor) ||
             %{id: user.id, role: user.role, permissions: scope_permissions(scope)}}
        else
          {:error, :forbidden}
        end

      _ ->
        {:error, :unauthorized}
    end
  end

  defp has_permission?(%{permissions: %MapSet{} = permissions}, permission),
    do: CoreRBAC.Catalog.holds?(permissions, permission)

  defp has_permission?(%{user: user}, permission) when not is_nil(user), do: CoreRBAC.has_permission?(user, permission)

  defp scope_permissions(%{permissions: %MapSet{} = perms}), do: perms
  defp scope_permissions(%{user: user}), do: CoreRBAC.permissions_for_user(user)

  defp parse_datetime(raw) when is_binary(raw) do
    case DateTime.from_iso8601(raw) do
      {:ok, dt, _} -> {:ok, dt}
      _ -> {:error, {:invalid, "invalid ISO-8601 timestamp"}}
    end
  end

  defp parse_datetime(_), do: {:error, {:invalid, "period_start and period_end are required"}}

  defp render_error(conn, {:error, :unauthorized}),
    do: conn |> put_status(:unauthorized) |> json(%{"error" => "unauthorized"})

  defp render_error(conn, {:error, :forbidden}), do: conn |> put_status(:forbidden) |> json(%{"error" => "forbidden"})

  defp render_error(conn, {:error, %Ash.Error.Forbidden{}}),
    do: conn |> put_status(:forbidden) |> json(%{"error" => "forbidden"})

  defp render_error(conn, {:error, :not_found}), do: conn |> put_status(:not_found) |> json(%{"error" => "not_found"})

  defp render_error(conn, {:error, :period_not_closed}),
    do: conn |> put_status(:conflict) |> json(%{"error" => "billing period is not finalized"})

  defp render_error(conn, {:error, :digest_mismatch}),
    do: conn |> put_status(:conflict) |> json(%{"error" => "statement digest verification failed"})

  defp render_error(conn, {:error, :statement_not_available}),
    do: conn |> put_status(:not_found) |> json(%{"error" => "statement PDF not available"})

  defp render_error(conn, {:error, :missing_recipients}),
    do: conn |> put_status(:bad_request) |> json(%{"error" => "at least one recipient email is required"})

  defp render_error(conn, {:error, :too_many_recipients}),
    do: conn |> put_status(:bad_request) |> json(%{"error" => "too many recipient email addresses"})

  defp render_error(conn, {:error, :invalid_recipient_email}),
    do: conn |> put_status(:bad_request) |> json(%{"error" => "invalid recipient email address"})

  defp render_error(conn, {:error, :invalid_notes}),
    do: conn |> put_status(:bad_request) |> json(%{"error" => "notes must be a string"})

  defp render_error(conn, {:error, {:invalid, reason}}),
    do: conn |> put_status(:bad_request) |> json(%{"error" => reason})

  defp render_error(conn, {:error, :invalid_period_window}),
    do: conn |> put_status(:bad_request) |> json(%{"error" => "period_end must be after period_start"})

  defp render_error(conn, {:error, :unaligned_period_window}),
    do:
      conn
      |> put_status(:bad_request)
      |> json(%{"error" => "period_start and period_end must align to 5-minute UTC boundaries"})

  defp render_error(conn, {:error, :future_period_window}),
    do: conn |> put_status(:bad_request) |> json(%{"error" => "period_end must not be in the future"})

  defp render_error(conn, {:error, :no_target_devices}),
    do:
      conn
      |> put_status(:unprocessable_entity)
      |> json(%{"error" => "power billing account has no resolved target devices"})

  defp render_error(conn, {:error, :oban_unavailable}),
    do: conn |> put_status(:service_unavailable) |> json(%{"error" => "background job runner unavailable"})

  defp render_error(conn, {:error, _reason}),
    do: conn |> put_status(:unprocessable_entity) |> json(%{"error" => "request failed"})
end
