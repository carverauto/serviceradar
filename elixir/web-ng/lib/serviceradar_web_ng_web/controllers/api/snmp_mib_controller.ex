defmodule ServiceRadarWebNGWeb.Api.SnmpMibController do
  @moduledoc """
  Authenticated, RBAC-protected HTTP/JSON API for the SNMP MIB library, browser,
  operator uploads, and notification severity overrides.

  Read endpoints require `snmp.mibs.view`:
  - `GET /api/v1/snmp/mibs/status`
  - `GET /api/v1/snmp/mibs/tree`
  - `GET /api/v1/snmp/mibs/search`
  - `GET /api/v1/snmp/mibs/objects/:oid`

  Management endpoints require `settings.snmp_mibs.manage`:
  - `GET /api/v1/snmp/mibs/uploads`
  - `POST /api/v1/snmp/mibs/uploads`
  - `POST /api/v1/snmp/mibs/uploads/:id/activate`
  - `POST /api/v1/snmp/mibs/uploads/rollback`
  - `DELETE /api/v1/snmp/mibs/uploads/:id`
  - `PUT /api/v1/snmp/mibs/severities/:oid`
  - `DELETE /api/v1/snmp/mibs/severities/:oid`
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadar.SNMP.MibLibrary
  alias ServiceRadarWebNGWeb.Api.UserScope

  @doc "GET /api/v1/snmp/mibs/status"
  def status(conn, _params) do
    with {:ok, scope} <- UserScope.fetch(conn),
         {:ok, data} <- library_module().catalog_status(scope) do
      json(conn, %{"data" => data})
    else
      {:error, reason} -> render_error(conn, reason)
    end
  end

  @doc "GET /api/v1/snmp/mibs/tree"
  def tree(conn, params) do
    parent_oid = params["parent_oid"]
    opts = maybe_put_limit([], params["limit"])

    with {:ok, scope} <- UserScope.fetch(conn),
         {:ok, children} <- library_module().tree_children(scope, parent_oid, opts) do
      json(conn, %{"data" => children})
    else
      {:error, reason} -> render_error(conn, reason)
    end
  end

  @doc "GET /api/v1/snmp/mibs/search"
  def search(conn, params) do
    query = params["q"] || ""
    opts = maybe_put_limit([kind: params["kind"]], params["limit"])

    with {:ok, scope} <- UserScope.fetch(conn),
         {:ok, results} <- library_module().search(scope, query, opts) do
      json(conn, %{"data" => results})
    else
      {:error, reason} -> render_error(conn, reason)
    end
  end

  @doc "GET /api/v1/snmp/mibs/objects/:oid"
  def show_object(conn, %{"oid" => oid}) do
    with {:ok, scope} <- UserScope.fetch(conn),
         {:ok, object} <- library_module().get_object(scope, oid) do
      json(conn, %{"data" => object})
    else
      {:error, reason} -> render_error(conn, reason)
    end
  end

  @doc "GET /api/v1/snmp/mibs/uploads"
  def list_uploads(conn, _params) do
    with {:ok, scope} <- UserScope.fetch(conn),
         {:ok, uploads} <- library_module().list_uploads(scope) do
      json(conn, %{"data" => uploads})
    else
      {:error, reason} -> render_error(conn, reason)
    end
  end

  @doc "POST /api/v1/snmp/mibs/uploads"
  def create_upload(conn, params) do
    with {:ok, scope} <- UserScope.fetch(conn),
         {:ok, upload} <- library_module().upload_and_compile(scope, params) do
      conn
      |> put_status(:created)
      |> json(%{"data" => upload})
    else
      {:error, reason} -> render_error(conn, reason)
    end
  end

  @doc "POST /api/v1/snmp/mibs/uploads/:id/activate"
  def activate_upload(conn, %{"id" => id}) do
    with {:ok, scope} <- UserScope.fetch(conn),
         {:ok, upload} <- library_module().activate_upload(scope, id) do
      json(conn, %{"data" => upload})
    else
      {:error, reason} -> render_error(conn, reason)
    end
  end

  @doc "POST /api/v1/snmp/mibs/uploads/rollback"
  def rollback_upload(conn, _params) do
    with {:ok, scope} <- UserScope.fetch(conn),
         {:ok, pointer} <- library_module().rollback_operator_layer(scope) do
      json(conn, %{"data" => pointer})
    else
      {:error, reason} -> render_error(conn, reason)
    end
  end

  @doc "DELETE /api/v1/snmp/mibs/uploads/:id"
  def delete_upload(conn, %{"id" => id}) do
    with {:ok, scope} <- UserScope.fetch(conn),
         {:ok, upload} <- library_module().remove_upload(scope, id) do
      json(conn, %{"data" => upload})
    else
      {:error, reason} -> render_error(conn, reason)
    end
  end

  @doc "PUT /api/v1/snmp/mibs/severities/:oid"
  def put_severity(conn, %{"oid" => oid} = params) do
    severity = params["severity"] || ""

    opts = [
      module_name: params["module_name"] || "",
      notification_name: params["notification_name"] || "",
      reason: params["reason"]
    ]

    with {:ok, scope} <- UserScope.fetch(conn),
         {:ok, override} <- library_module().set_severity_override(scope, oid, severity, opts) do
      json(conn, %{"data" => override})
    else
      {:error, reason} -> render_error(conn, reason)
    end
  end

  @doc "DELETE /api/v1/snmp/mibs/severities/:oid"
  def delete_severity(conn, %{"oid" => oid}) do
    with {:ok, scope} <- UserScope.fetch(conn),
         :ok <- library_module().clear_severity_override(scope, oid) do
      send_resp(conn, :no_content, "")
    else
      {:error, reason} -> render_error(conn, reason)
    end
  end

  defp library_module do
    Application.get_env(:serviceradar_web_ng, :snmp_mib_library_module, MibLibrary)
  end

  defp maybe_put_limit(opts, nil), do: opts
  defp maybe_put_limit(opts, limit), do: Keyword.put(opts, :limit, limit)

  defp render_error(conn, :unauthorized) do
    send_error(conn, :unauthorized, "unauthorized", "Authentication required")
  end

  defp render_error(conn, :forbidden) do
    send_error(conn, :forbidden, "forbidden", "Insufficient permissions for SNMP MIB operation")
  end

  defp render_error(conn, :not_found) do
    send_error(conn, :not_found, "not_found", "SNMP MIB record not found")
  end

  defp render_error(conn, :invalid_oid) do
    send_error(conn, :bad_request, "invalid_oid", "OID must contain dot-separated unsigned integers")
  end

  defp render_error(conn, :invalid_severity) do
    send_error(
      conn,
      :bad_request,
      "invalid_severity",
      "Severity must be informational, low, medium, high, critical, or fatal"
    )
  end

  defp render_error(conn, :no_files) do
    send_error(conn, :bad_request, "no_files", "At least one MIB file or content string is required")
  end

  defp render_error(conn, {:unsafe_path, path}) do
    send_error(conn, :bad_request, "unsafe_path", "Unsafe file path rejected: #{path}")
  end

  defp render_error(conn, {:file_too_large, path, size, max}) do
    send_error(
      conn,
      :unprocessable_entity,
      "file_too_large",
      "File #{path} (#{size} bytes) exceeds maximum #{max} bytes"
    )
  end

  defp render_error(conn, {:operator_catalog_too_large, size, max}) do
    send_error(
      conn,
      :unprocessable_entity,
      "operator_catalog_too_large",
      "Compiled operator catalog (#{size} bytes) exceeds maximum #{max} bytes"
    )
  end

  defp render_error(conn, :invalid_upload_state) do
    send_error(conn, :conflict, "invalid_upload_state", "Upload is not ready for activation")
  end

  defp render_error(conn, :no_previous_version) do
    send_error(conn, :conflict, "no_previous_version", "No previous operator catalog version available")
  end

  defp render_error(conn, :compiler_not_found) do
    send_error(conn, :service_unavailable, "compiler_not_found", "snmp-mib-compile binary is unavailable")
  end

  defp render_error(conn, :compiler_timeout) do
    send_error(conn, :gateway_timeout, "compiler_timeout", "MIB compiler timed out")
  end

  defp render_error(conn, reason) do
    send_error(conn, :unprocessable_entity, "snmp_mib_error", inspect(reason))
  end

  defp send_error(conn, status, code, message) do
    conn
    |> put_status(status)
    |> json(%{"error" => code, "message" => message})
  end
end
