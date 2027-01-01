defmodule ServiceRadarWebNGWeb.Api.AccountingController do
  @moduledoc """
  Authenticated, RBAC-protected HTTP/JSON endpoints for 95th-percentile traffic
  billing accounts, port memberships, period finalization, immutable PDF
  statement downloads/email dispatch, aggregated backbone capacity, and
  dual-axis traffic + error/discard analytics.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadar.Accounting.StatementDispatch
  alias ServiceRadar.Accounting.TrafficService
  alias ServiceRadar.Identity.RBAC, as: CoreRBAC

  @doc "GET /api/v1/billing/accounts"
  def index_accounts(conn, _params) do
    with {:ok, actor} <- authorize(conn, "accounting.view"),
         {:ok, accounts} <- TrafficService.list_accounts(actor: actor) do
      json(conn, %{"data" => Enum.map(accounts, &serialize_account/1)})
    else
      error -> render_error(conn, error)
    end
  end

  @doc "POST /api/v1/billing/accounts"
  def create_account(conn, params) do
    with {:ok, actor} <- authorize(conn, "accounting.manage"),
         {:ok, account} <- TrafficService.create_account(params, actor: actor) do
      conn
      |> put_status(:created)
      |> json(%{"data" => serialize_account(account)})
    else
      error -> render_error(conn, error)
    end
  end

  @doc "GET /api/v1/billing/accounts/:id"
  def show_account(conn, %{"id" => id}) do
    with {:ok, actor} <- authorize(conn, "accounting.view"),
         {:ok, account} <- TrafficService.get_account(id, actor: actor) do
      json(conn, %{"data" => serialize_account(account)})
    else
      error -> render_error(conn, error)
    end
  end

  @doc "PATCH /api/v1/billing/accounts/:id"
  def update_account(conn, %{"id" => id} = params) do
    with {:ok, actor} <- authorize(conn, "accounting.manage"),
         {:ok, account} <- TrafficService.get_account(id, actor: actor),
         {:ok, updated} <- TrafficService.update_account(account, Map.delete(params, "id"), actor: actor) do
      json(conn, %{"data" => serialize_account(updated)})
    else
      error -> render_error(conn, error)
    end
  end

  @doc "DELETE /api/v1/billing/accounts/:id"
  def delete_account(conn, %{"id" => id}) do
    with {:ok, actor} <- authorize(conn, "accounting.manage"),
         {:ok, account} <- TrafficService.get_account(id, actor: actor),
         :ok <- TrafficService.delete_account(account, actor: actor) do
      send_resp(conn, :no_content, "")
    else
      error -> render_error(conn, error)
    end
  end

  @doc "POST /api/v1/billing/accounts/:id/ports"
  def add_port(conn, %{"id" => id} = params) do
    with {:ok, actor} <- authorize(conn, "accounting.manage"),
         {:ok, member} <- TrafficService.add_port_member(id, Map.delete(params, "id"), actor: actor) do
      conn
      |> put_status(:created)
      |> json(%{"data" => serialize_port(member)})
    else
      error -> render_error(conn, error)
    end
  end

  @doc "DELETE /api/v1/billing/accounts/:id/ports/:port_id"
  def remove_port(conn, %{"id" => id, "port_id" => port_id}) do
    with {:ok, actor} <- authorize(conn, "accounting.manage"),
         :ok <- TrafficService.remove_port_member(id, port_id, actor: actor) do
      send_resp(conn, :no_content, "")
    else
      error -> render_error(conn, error)
    end
  end

  @doc "GET /api/v1/billing/accounts/:id/periods"
  def list_periods(conn, %{"id" => id}) do
    with {:ok, actor} <- authorize(conn, "accounting.view"),
         {:ok, comparison} <- TrafficService.twelve_period_comparison(id, actor: actor) do
      json(conn, %{
        "data" => %{
          "billing_account_id" => comparison.billing_account_id,
          "total_in_bytes" => comparison.total_in_bytes,
          "total_out_bytes" => comparison.total_out_bytes,
          "max_p95_billable_bps" => comparison.max_p95_billable_bps,
          "periods" => Enum.map(comparison.periods, &serialize_period/1)
        }
      })
    else
      error -> render_error(conn, error)
    end
  end

  @doc "POST /api/v1/billing/accounts/:id/periods/finalize"
  def finalize_period(conn, %{"id" => id} = params) do
    with {:ok, actor} <- authorize(conn, "accounting.manage"),
         {:ok, start_dt} <- parse_datetime(Map.get(params, "period_start")),
         {:ok, end_dt} <- parse_datetime(Map.get(params, "period_end")),
         :ok <- TrafficService.validate_finalizable_window(start_dt, end_dt),
         {:ok, account} <- TrafficService.get_account(id, actor: actor),
         {:ok, period} <- TrafficService.finalize_period(account, start_dt, end_dt, actor: actor) do
      conn
      |> put_status(:created)
      |> json(%{"data" => serialize_period(period)})
    else
      error -> render_error(conn, error)
    end
  end

  @doc "GET /api/v1/billing/periods/:id/statement.pdf"
  def download_statement_pdf(conn, %{"id" => id}) do
    with {:ok, actor} <- authorize(conn, "accounting.view"),
         {:ok, period} <- TrafficService.get_period(id, actor: actor),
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

  @doc "POST /api/v1/billing/periods/:id/send and /api/v1/accounting/billing-periods/:id/email-statement"
  def send_statement(conn, %{"id" => id} = params) do
    recipients = Map.get(params, "recipients", [])
    notes = Map.get(params, "notes")

    with {:ok, actor} <- authorize(conn, "accounting.statements.send"),
         {:ok, _clean_recipients} <- StatementDispatch.validate_recipients(recipients),
         {:ok, _clean_notes} <- StatementDispatch.validate_notes(notes),
         {:ok, period} <- TrafficService.get_period(id, actor: actor),
         {:ok, audit} <-
           StatementDispatch.send_statement_email(period, recipients,
             actor: actor,
             notes: notes
           ) do
      json(conn, %{"data" => audit})
    else
      error -> render_error(conn, error)
    end
  end

  @doc "GET /api/v1/accounting/backbone-groups"
  def list_backbone_groups(conn, _params) do
    with {:ok, actor} <- authorize(conn, "accounting.view"),
         {:ok, groups} <- TrafficService.list_backbone_groups(actor: actor) do
      json(conn, %{"data" => Enum.map(groups, &serialize_backbone_group/1)})
    else
      error -> render_error(conn, error)
    end
  end

  @doc "POST /api/v1/accounting/backbone-groups"
  def create_backbone_group(conn, params) do
    with {:ok, actor} <- authorize(conn, "accounting.manage"),
         {:ok, group} <- TrafficService.create_backbone_group(params, actor: actor) do
      conn
      |> put_status(:created)
      |> json(%{"data" => serialize_backbone_group(group)})
    else
      error -> render_error(conn, error)
    end
  end

  @doc "GET /api/v1/accounting/backbone-groups/:id/series"
  def backbone_group_series(conn, %{"id" => id} = params) do
    with {:ok, actor} <- authorize(conn, "accounting.view"),
         {:ok, start_dt, end_dt} <- parse_window(params),
         {:ok, data} <- TrafficService.backbone_group_series(id, start_dt, end_dt, actor: actor) do
      json(conn, %{"data" => data})
    else
      error -> render_error(conn, error)
    end
  end

  @doc "GET /api/v1/accounting/interfaces/:uid/dual-axis"
  def interface_dual_axis(conn, %{"uid" => uid} = params) do
    device_uid = Map.get(params, "device_uid")

    with {:ok, _actor} <- authorize(conn, "accounting.view"),
         {:ok, start_dt, end_dt} <- parse_window(params),
         {:ok, data} <-
           TrafficService.dual_axis_interface_series(uid, start_dt, end_dt, device_uid: device_uid) do
      json(conn, %{"data" => data})
    else
      error -> render_error(conn, error)
    end
  end

  defp serialize_account(account) do
    ports =
      case account.port_members do
        list when is_list(list) -> Enum.map(list, &serialize_port/1)
        _ -> []
      end

    %{
      "id" => account.id,
      "name" => account.name,
      "customer_name" => account.customer_name,
      "account_type" => account.account_type,
      "calculation_method" => account.calculation_method,
      "commitment_bps" => account.commitment_bps,
      "currency" => account.currency,
      "rate_per_mbps" => Decimal.to_string(account.rate_per_mbps),
      "billing_day" => account.billing_day,
      "recipient_emails" => account.recipient_emails,
      "auto_email_on_close" => account.auto_email_on_close,
      "notes" => account.notes,
      "status" => account.status,
      "port_members" => ports
    }
  end

  defp serialize_port(member) do
    %{
      "id" => member.id,
      "billing_account_id" => member.billing_account_id,
      "device_uid" => member.device_uid,
      "interface_uid" => member.interface_uid,
      "if_index" => member.if_index,
      "label" => member.label,
      "capacity_bps" => member.capacity_bps,
      "active" => member.active
    }
  end

  defp serialize_period(period) do
    %{
      "id" => period.id,
      "billing_account_id" => period.billing_account_id,
      "period_start" => DateTime.to_iso8601(period.period_start),
      "period_end" => DateTime.to_iso8601(period.period_end),
      "status" => period.status,
      "calculation_method" => period.calculation_method,
      "commitment_bps" => period.commitment_bps,
      "p95_in_bps" => period.p95_in_bps,
      "p95_out_bps" => period.p95_out_bps,
      "p95_billable_bps" => period.p95_billable_bps,
      "avg_in_bps" => period.avg_in_bps,
      "avg_out_bps" => period.avg_out_bps,
      "max_in_bps" => period.max_in_bps,
      "max_out_bps" => period.max_out_bps,
      "total_in_bytes" => period.total_in_bytes,
      "total_out_bytes" => period.total_out_bytes,
      "overage_bps" => period.overage_bps,
      "headroom_bps" => period.headroom_bps,
      "estimated_amount" => Decimal.to_string(period.estimated_amount),
      "observed_bucket_count" => period.observed_bucket_count,
      "expected_bucket_count" => period.expected_bucket_count,
      "incomplete_bucket_count" => period.incomplete_bucket_count,
      "statement_artifact_ref" => period.statement_artifact_ref,
      "statement_sha256" => period.statement_sha256,
      "closed_at" => period.closed_at && DateTime.to_iso8601(period.closed_at),
      "email_dispatched_at" => period.email_dispatched_at && DateTime.to_iso8601(period.email_dispatched_at),
      "auto_email_dispatched_at" =>
        period.auto_email_dispatched_at && DateTime.to_iso8601(period.auto_email_dispatched_at)
    }
  end

  defp serialize_backbone_group(group) do
    %{
      "id" => group.id,
      "name" => group.name,
      "description" => group.description,
      "members" => group.members,
      "metadata" => group.metadata
    }
  end

  defp authorize(conn, permission) do
    case conn.assigns[:current_scope] do
      %{user: user} = scope when not is_nil(user) ->
        if has_permission?(scope, permission) do
          {:ok,
           Map.get(conn.assigns, :ash_actor) || %{id: user.id, role: user.role, permissions: scope_permissions(scope)}}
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

  defp parse_window(params) do
    now = DateTime.utc_now()
    default_start = DateTime.shift(now, day: -1)

    with {:ok, start_dt} <- parse_optional_datetime(Map.get(params, "start"), default_start, "start"),
         {:ok, end_dt} <- parse_optional_datetime(Map.get(params, "end"), now, "end") do
      {:ok, start_dt, end_dt}
    end
  end

  defp parse_optional_datetime(nil, default, _field), do: {:ok, default}

  defp parse_optional_datetime(raw, _default, field) when is_binary(raw) do
    case DateTime.from_iso8601(raw) do
      {:ok, dt, _} -> {:ok, dt}
      _ -> {:error, {:invalid, "invalid #{field} ISO-8601 timestamp"}}
    end
  end

  defp parse_optional_datetime(_raw, _default, field), do: {:error, {:invalid, "invalid #{field} ISO-8601 timestamp"}}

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

  defp render_error(conn, {:error, :missing_device_uid}),
    do: conn |> put_status(:bad_request) |> json(%{"error" => "device_uid query parameter is required"})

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

  defp render_error(conn, {:error, :no_active_ports}),
    do:
      conn
      |> put_status(:unprocessable_entity)
      |> json(%{"error" => "billing account must have at least one active port member"})

  defp render_error(conn, {:error, :oban_unavailable}),
    do: conn |> put_status(:service_unavailable) |> json(%{"error" => "background job runner unavailable"})

  defp render_error(conn, {:error, _reason}),
    do: conn |> put_status(:unprocessable_entity) |> json(%{"error" => "request failed"})
end
