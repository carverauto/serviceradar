defmodule ServiceRadarWebNGWeb.Api.CollectorController do
  @moduledoc """
  JSON API controller for collector package operations.

  Provides REST endpoints for managing collector packages (flowgger, trapd, netflow, otel),
  including creation, listing, download, and revocation.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadar.Edge.CollectorPackage
  alias ServiceRadar.Edge.NatsCredential
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Capabilities
  alias ServiceRadarWebNG.Edge.CollectorBundleGenerator
  alias ServiceRadarWebNG.Edge.CollectorEnrollment
  alias ServiceRadarWebNG.Edge.NatsDeploymentStatus
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.ClientIP

  require Ash.Query
  require Logger

  action_fallback ServiceRadarWebNGWeb.Api.FallbackController

  @doc """
  GET /api/admin/collectors

  Lists collector packages.
  """
  def index(conn, params) do
    limit = parse_int(params["limit"]) || 50

    query =
      CollectorPackage
      |> Ash.Query.for_read(:read)
      |> Ash.Query.load(edge_site: :nats_leaf_server)
      |> Ash.Query.limit(limit)

    query =
      if status = params["status"] do
        case parse_status(status) do
          nil -> query
          status_atom -> Ash.Query.filter(query, status == ^status_atom)
        end
      else
        query
      end

    query =
      if collector_type = params["collector_type"] do
        case parse_collector_type(collector_type) do
          nil -> query
          type_atom -> Ash.Query.filter(query, collector_type == ^type_atom)
        end
      else
        query
      end

    with :ok <- require_authenticated(conn),
         :ok <- require_permission(conn, "settings.edge.manage") do
      actor = get_user_actor(conn)

      case Ash.read(query, actor: actor) do
        {:ok, packages} ->
          json(conn, Enum.map(packages, &package_to_json/1))

        {:error, error} ->
          {:error, error}
      end
    end
  end

  @doc """
  POST /api/admin/collectors

  Creates a new collector package.

  Request body:
    - collector_type: flowgger, trapd, netflow, or otel (required)
    - site: deployment site/location (optional)
    - hostname: target hostname (optional)
    - config_overrides: collector-specific config overrides (optional)
    - edge_site_id: ID of edge site for local NATS leaf connection (optional)
  """
  def create(conn, params) do
    collector_type = params["collector_type"]

    if collector_type in ["flowgger", "trapd", "netflow", "sflow", "otel", "falcosidekick", "bmp", "gnmi"] do
      with :ok <- require_authenticated(conn),
           :ok <- require_collectors_enabled(conn),
           :ok <- require_permission(conn, "settings.edge.manage") do
        attrs = %{
          collector_type: parse_collector_type(collector_type),
          site: params["site"],
          hostname: params["hostname"],
          config_overrides: params["config_overrides"] || %{},
          edge_site_id: params["edge_site_id"]
        }

        actor = get_user_actor(conn)

        case CollectorEnrollment.issue(attrs, actor, ServiceRadarWebNGWeb.Endpoint.url()) do
          {:ok, package, enrollment_token} ->
            conn
            |> put_status(:created)
            |> json(Map.put(package_to_json(package), :enrollment_token, enrollment_token))

          {:error, changeset} ->
            {:error, changeset}
        end
      end
    else
      return_error(
        conn,
        :bad_request,
        "collector_type must be one of: flowgger, trapd, netflow, sflow, otel, falcosidekick, bmp, gnmi"
      )
    end
  end

  @doc """
  GET /api/admin/collectors/:id

  Gets a single collector package by ID.
  """
  def show(conn, %{"id" => id}) do
    with :ok <- require_authenticated(conn),
         :ok <- require_permission(conn, "settings.edge.manage") do
      actor = get_user_actor(conn)

      case CollectorPackage
           |> Ash.Query.for_read(:read)
           |> Ash.Query.filter(id == ^id)
           |> Ash.Query.load(edge_site: :nats_leaf_server)
           |> Ash.read_one(actor: actor) do
        {:ok, nil} -> {:error, :not_found}
        {:ok, package} -> json(conn, package_to_json(package))
        {:error, error} -> {:error, error}
      end
    end
  end

  @doc """
  POST /api/admin/collectors/:id/download

  Send the signed token for this package in the `download_token` body field.
  The JSON response includes `package` and a `files` map from relative paths
  to file contents. Preserve those paths when installing the bundle.
  `collector_config`, `collector_config_filename`, `install_script` and
  `nats_creds_file` expose the primary configuration, its name, the installer
  and the credential separately. The primary configuration alone can omit
  required files. See `ServiceRadarWebNG.Edge.CollectorBundleGenerator` for
  the layout and TLS prerequisites.

  Both download endpoints accept `X-ServiceRadar-Host-Certs` (`complete`,
  `partial` or `absent`) to check host certificates before consuming the token.
  Send `X-ServiceRadar-Skip-Overwrite: true` to protect existing certificates
  when the bundle includes a key. A failed check returns HTTP 412 with
  `X-ServiceRadar-Preflight-Error` set to `host_certs_required` or `certs_exist`.
  BMP and Falcosidekick skip this check.
  """
  def download(conn, %{"id" => id}) do
    download_token = conn |> body_param("download_token") |> normalize_download_token()
    source_ip = ClientIP.get(conn)

    if download_token in [nil, ""] do
      return_error(conn, :bad_request, "download_token is required")
    else
      with :ok <- require_collectors_enabled(conn),
           {:ok, preflight} <- extract_preflight_opts(conn),
           {:ok, package, result} <- CollectorEnrollment.redeem(id, download_token, source_ip, :files, preflight) do
        conn
        |> put_resp_header("cache-control", "private, no-store")
        |> json(Map.put(result, :package, package_to_json(package)))
      else
        {:error, reason} -> handle_download_error(conn, reason)
        %Plug.Conn{} = conn -> conn
      end
    end
  end

  @doc """
  POST /api/collectors/:id/bundle

  Send the signed package token in the `x-serviceradar-download-token`
  header or the `download_token` body field. The gzip-compressed tarball
  wraps the same files described in `download/2` in a package directory.
  Redeeming the token through either endpoint consumes it for both.
  """
  def bundle(conn, %{"id" => id}) do
    download_token = extract_download_token(conn)
    source_ip = ClientIP.get(conn)

    if download_token in [nil, ""] do
      return_error(conn, :bad_request, "download token is required")
    else
      with :ok <- require_collectors_enabled(conn),
           {:ok, preflight} <- extract_preflight_opts(conn),
           {:ok, package, tarball} <- CollectorEnrollment.redeem(id, download_token, source_ip, :tarball, preflight) do
        filename = CollectorBundleGenerator.bundle_filename(package)

        conn
        |> put_resp_header("cache-control", "private, no-store")
        |> put_resp_content_type("application/gzip")
        |> put_resp_header("content-disposition", "attachment; filename=\"#{filename}\"")
        |> send_resp(200, tarball)
      else
        {:error, reason} -> handle_download_error(conn, reason)
        %Plug.Conn{} = conn -> conn
      end
    end
  end

  defp extract_download_token(conn) do
    header_value(conn, "x-serviceradar-download-token") ||
      conn |> body_param("download_token") |> normalize_download_token()
  end

  defp extract_preflight_opts(conn) do
    CollectorEnrollment.parse_preflight_headers(
      header_value(conn, "x-serviceradar-host-certs"),
      header_value(conn, "x-serviceradar-skip-overwrite")
    )
  end

  defp header_value(conn, name) do
    conn |> Plug.Conn.get_req_header(name) |> List.first() |> normalize_download_token()
  end

  defp normalize_download_token(value) when is_binary(value) do
    value = String.trim(value)
    if value == "", do: nil, else: value
  end

  defp normalize_download_token(_value), do: nil

  defp body_param(conn, key) when is_binary(key) do
    case conn.body_params do
      %Plug.Conn.Unfetched{} -> nil
      body when is_map(body) -> Map.get(body, key)
      _ -> nil
    end
  end

  @doc """
  POST /api/admin/collectors/:id/revoke

  Revokes a collector package and its associated NATS credentials.
  """
  def revoke(conn, %{"id" => id} = params) do
    reason = params["reason"]

    with :ok <- require_authenticated(conn),
         :ok <- require_permission(conn, "settings.edge.manage") do
      actor = get_user_actor(conn)
      opts = [actor: actor]

      case CollectorPackage
           |> Ash.Query.for_read(:read)
           |> Ash.Query.filter(id == ^id)
           |> Ash.read_one(opts) do
        {:ok, nil} ->
          {:error, :not_found}

        {:ok, package} ->
          case package
               |> Ash.Changeset.for_update(:revoke)
               |> Ash.Changeset.set_argument(:reason, reason)
               |> Ash.update(opts) do
            {:ok, updated_package} ->
              json(conn, package_to_json(updated_package))

            {:error, changeset} ->
              {:error, changeset}
          end

        {:error, error} ->
          {:error, error}
      end
    end
  end

  @doc """
  GET /api/admin/nats/credentials

  Lists NATS credentials.
  """
  def credentials(conn, params) do
    limit = parse_int(params["limit"]) || 50

    query =
      NatsCredential
      |> Ash.Query.for_read(:read)
      |> Ash.Query.sort(inserted_at: :desc)
      |> Ash.Query.limit(limit)

    query =
      if status = params["status"] do
        case parse_status(status) do
          nil -> query
          status_atom -> Ash.Query.filter(query, status == ^status_atom)
        end
      else
        query
      end

    query =
      if collector_type = params["collector_type"] do
        case parse_collector_type(collector_type) do
          nil -> query
          type_atom -> Ash.Query.filter(query, collector_type == ^type_atom)
        end
      else
        query
      end

    with :ok <- require_authenticated(conn),
         :ok <- require_permission(conn, "settings.edge.manage") do
      actor = get_user_actor(conn)

      case Ash.read(query, actor: actor) do
        {:ok, credentials} ->
          json(conn, Enum.map(credentials, &credential_to_json/1))

        {:error, error} ->
          {:error, error}
      end
    end
  end

  @doc """
  GET /api/admin/nats/account

  Returns whether this dedicated deployment has a NATS URL for collector
  enrollment. There is no per-account provisioning step.
  """
  def account_status(conn, _params) do
    with :ok <- require_authenticated(conn),
         :ok <- require_permission(conn, "settings.edge.manage") do
      status = NatsDeploymentStatus.current()

      json(conn, %{
        status: Atom.to_string(status.status),
        nats_url: status.nats_url,
        account_public_key: status.account_public_key
      })
    end
  end

  # Private helpers

  defp parse_status("issued"), do: :issued
  defp parse_status("delivered"), do: :delivered
  defp parse_status("ready"), do: :ready
  defp parse_status("activated"), do: :activated
  defp parse_status("revoked"), do: :revoked
  defp parse_status("expired"), do: :expired
  defp parse_status("deleted"), do: :deleted
  defp parse_status(_), do: nil

  defp parse_collector_type("bmp"), do: :bmp
  defp parse_collector_type("flowgger"), do: :flowgger
  defp parse_collector_type("trapd"), do: :trapd
  defp parse_collector_type("netflow"), do: :netflow
  defp parse_collector_type("sflow"), do: :sflow
  defp parse_collector_type("otel"), do: :otel
  defp parse_collector_type("falcosidekick"), do: :falcosidekick
  defp parse_collector_type("gnmi"), do: :gnmi
  defp parse_collector_type(_), do: nil

  defp package_to_json(package) do
    base = %{
      id: package.id,
      collector_type: to_string(package.collector_type),
      user_name: package.user_name,
      site: package.site,
      hostname: package.hostname,
      status: to_string(package.status),
      nats_credential_id: package.nats_credential_id,
      edge_site_id: package.edge_site_id,
      downloaded_at: format_datetime(package.downloaded_at),
      installed_at: format_datetime(package.installed_at),
      revoked_at: format_datetime(package.revoked_at),
      revoke_reason: package.revoke_reason,
      error_message: package.error_message,
      inserted_at: format_datetime(package.inserted_at),
      updated_at: format_datetime(package.updated_at)
    }

    # Add edge site details if loaded
    case package do
      %{edge_site: %{id: _, name: name, slug: slug, nats_leaf_url: url} = site} ->
        Map.put(base, :edge_site, %{
          name: name,
          slug: slug,
          nats_leaf_url: url,
          nats_url: CollectorBundleGenerator.get_nats_url(%CollectorPackage{edge_site: site})
        })

      _ ->
        base
    end
  end

  defp credential_to_json(credential) do
    %{
      id: credential.id,
      user_name: credential.user_name,
      user_public_key: credential.user_public_key,
      credential_type: to_string(credential.credential_type),
      collector_type: if(credential.collector_type, do: to_string(credential.collector_type)),
      status: to_string(credential.status),
      issued_at: format_datetime(credential.issued_at),
      expires_at: format_datetime(credential.expires_at),
      revoked_at: format_datetime(credential.revoked_at),
      revoke_reason: credential.revoke_reason
    }
  end

  defp return_error(conn, status, message), do: conn |> put_status(status) |> json(%{error: message})

  defp handle_download_error(_conn, :not_found), do: {:error, :not_found}
  defp handle_download_error(conn, :not_ready), do: return_error(conn, :conflict, "package is not ready for download")
  defp handle_download_error(conn, :invalid_token), do: return_error(conn, :unauthorized, "invalid download token")
  defp handle_download_error(conn, :token_expired), do: return_error(conn, :gone, "download token expired")

  defp handle_download_error(conn, :invalid_preflight_header),
    do: return_error(conn, :bad_request, "invalid enrollment preflight header")

  defp handle_download_error(conn, :host_certs_required) do
    conn
    |> put_resp_header("x-serviceradar-preflight-error", "host_certs_required")
    |> return_error(:precondition_failed, "host TLS certificates are required before enrollment")
  end

  defp handle_download_error(conn, :certs_exist) do
    conn
    |> put_resp_header("x-serviceradar-preflight-error", "certs_exist")
    |> return_error(:precondition_failed, "collector certificates already exist")
  end

  defp handle_download_error(conn, :nats_creds_not_found),
    do: return_error(conn, :internal_server_error, "NATS credentials not provisioned")

  defp handle_download_error(conn, reason) when reason in [:tls_key_not_found, :tls_cert_not_found],
    do: return_error(conn, :internal_server_error, "TLS certificates not provisioned")

  defp handle_download_error(conn, :managed_enrollment_required),
    do: return_error(conn, :conflict, "managed enrollment required")

  defp handle_download_error(conn, _reason) do
    Logger.error("Collector bundle request failed")
    return_error(conn, :internal_server_error, "bundle creation failed")
  end

  defp require_authenticated(conn) do
    case conn.assigns[:current_scope] do
      %Scope{user: user} when not is_nil(user) -> :ok
      _ -> {:error, :unauthorized}
    end
  end

  defp require_collectors_enabled(conn) do
    if Capabilities.collectors_enabled?(),
      do: :ok,
      else: return_error(conn, :forbidden, "collector onboarding is disabled for this deployment")
  end

  defp require_permission(conn, permission) do
    if RBAC.can?(conn.assigns[:current_scope], permission), do: :ok, else: {:error, :forbidden}
  end

  defp get_user_actor(conn) do
    case conn.assigns[:current_scope] do
      %Scope{user: user} when not is_nil(user) -> conn.assigns[:ash_actor] || user
      _ -> nil
    end
  end

  defp format_datetime(nil), do: nil

  defp format_datetime(%DateTime{} = dt) do
    DateTime.to_iso8601(dt)
  end

  defp parse_int(nil), do: nil
  defp parse_int(""), do: nil

  defp parse_int(str) when is_binary(str) do
    case Integer.parse(str) do
      {n, _} when n > 0 -> n
      _ -> nil
    end
  end
end
