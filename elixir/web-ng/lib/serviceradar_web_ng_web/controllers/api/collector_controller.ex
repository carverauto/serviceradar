defmodule ServiceRadarWebNGWeb.Api.CollectorController do
  @moduledoc """
  JSON API controller for unified collector inventory, lifecycle, and legacy
  collector package operations.

  Provides REST endpoints for managing collectors across Kubernetes, Docker
  Compose, edge host, and edge leaf deployments, including creation, listing,
  instance inspection, active certificate/JWT grants, download, revocation, and
  re-enrollment.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadar.Edge.CollectorFleet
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

  @accepted_collector_types ~w(
    log_collector
    flowgger
    otel
    flow_collector
    netflow
    sflow
    trapd
    bmp
    gnmi
    k8s_inventory
    trivy_sidecar
    falcosidekick
  )

  @doc """
  GET /api/admin/collectors

  Lists logical collectors across all deployment modes with fleet summary
  fields and backward-compatible package fields.
  """
  def index(conn, params) do
    limit = parse_int(params["limit"]) || 50

    filters =
      %{}
      |> maybe_put_filter(:deployment_mode, params["deployment_mode"])
      |> maybe_put_filter(:collector_type, params["collector_type"])
      |> maybe_put_filter(:status, params["status"])

    with :ok <- require_authenticated(conn),
         :ok <- require_permission(conn, "settings.edge.manage") do
      scope = current_scope(conn)

      case CollectorFleet.list_collectors(filters, scope: scope) do
        {:ok, summaries} ->
          limited = Enum.take(summaries, limit)
          extras = load_package_extras(Enum.map(limited, & &1.id), scope)
          json(conn, Enum.map(limited, &fleet_summary_to_json(&1, Map.get(extras, &1.id))))

        {:error, error} ->
          {:error, error}
      end
    end
  end

  @doc """
  POST /api/admin/collectors

  Creates a new collector package.

  Request body:
    - collector_type: one of the supported collector catalog types (required)
    - site: deployment site/location (optional)
    - hostname: target hostname (optional)
    - config_overrides: collector-specific config overrides (optional)
    - edge_site_id: ID of edge site for local NATS leaf connection (optional)
  """
  def create(conn, params) do
    collector_type = params["collector_type"]

    if collector_type in @accepted_collector_types do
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
        "collector_type must be one of: #{Enum.join(@accepted_collector_types, ", ")}"
      )
    end
  end

  @doc """
  GET /api/admin/collectors/:id

  Gets a single logical collector by ID with fleet summary fields and its
  runtime `instances` list.
  """
  def show(conn, %{"id" => id}) do
    with :ok <- require_authenticated(conn),
         :ok <- require_permission(conn, "settings.edge.manage") do
      scope = current_scope(conn)

      case CollectorFleet.get_collector(id, scope: scope) do
        {:ok, detail} ->
          extras = load_package_extras([detail.id], scope)

          payload =
            detail
            |> fleet_summary_to_json(Map.get(extras, detail.id))
            |> Map.put(:instances, Enum.map(detail.instances, &instance_to_json/1))

          json(conn, payload)

        {:error, :not_found} ->
          {:error, :not_found}

        {:error, error} ->
          {:error, error}
      end
    end
  end

  @doc """
  GET /api/admin/collectors/:id/instances

  Lists runtime instances belonging to a logical collector.
  """
  def instances(conn, %{"id" => id}) do
    with :ok <- require_authenticated(conn),
         :ok <- require_permission(conn, "settings.edge.manage") do
      case CollectorFleet.list_instances(id, scope: current_scope(conn)) do
        {:ok, rows} -> json(conn, Enum.map(rows, &instance_to_json/1))
        {:error, :not_found} -> {:error, :not_found}
        {:error, error} -> {:error, error}
      end
    end
  end

  @doc """
  GET /api/admin/collectors/grants

  Returns active PKIX certificate authorization grants and legacy NATS JWT
  credentials in one unified list.
  """
  def grants(conn, _params) do
    with :ok <- require_authenticated(conn),
         :ok <- require_permission(conn, "settings.edge.manage") do
      case CollectorFleet.list_active_grants(scope: current_scope(conn)) do
        {:ok, rows} -> json(conn, Enum.map(rows, &grant_to_json/1))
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

  Revokes a collector package, blocks any linked managed component, and revokes
  all active collector instances.
  """
  def revoke(conn, %{"id" => id} = params) do
    reason = params["reason"]

    with :ok <- require_authenticated(conn),
         :ok <- require_permission(conn, "settings.edge.manage") do
      scope = current_scope(conn)

      case CollectorFleet.revoke_collector(id, reason, scope: scope) do
        {:ok, result} ->
          case CollectorFleet.get_collector(id, scope: scope) do
            {:ok, detail} ->
              extras = load_package_extras([detail.id], scope)

              payload =
                detail
                |> fleet_summary_to_json(Map.get(extras, detail.id))
                |> Map.put(:revoked_instance_count, result.revoked_instance_count)

              json(conn, payload)

            _ ->
              json(conn, %{
                id: result.collector_id,
                collector_id: result.collector_id,
                component_id: result.component_id,
                generation: result.generation,
                status: to_string(result.status),
                revoked_instance_count: result.revoked_instance_count
              })
          end

        {:error, :not_found} ->
          {:error, :not_found}

        {:error, error} ->
          {:error, error}
      end
    end
  end

  @doc """
  POST /api/admin/collectors/:id/reenroll

  Advances a revoked collector's generation so new attested enrollments are
  permitted while prior-generation certificates remain rejected.
  """
  def reenroll(conn, %{"id" => id}) do
    with :ok <- require_authenticated(conn),
         :ok <- require_permission(conn, "settings.edge.manage") do
      case CollectorFleet.reenroll_collector(id, scope: current_scope(conn)) do
        {:ok, result} ->
          json(conn, %{
            collector_id: result.collector_id,
            component_id: result.component_id,
            generation: result.generation,
            status: to_string(result.status)
          })

        {:error, :not_found} ->
          {:error, :not_found}

        {:error, :component_not_found} ->
          return_error(conn, :conflict, "component_not_found")

        {:error, error} ->
          {:error, error}
      end
    end
  end

  @doc """
  POST /api/admin/collectors/:id/instances/:instance_id/revoke

  Revokes a single collector instance and its certificate fingerprint without
  disrupting sibling replicas.
  """
  def revoke_instance(conn, %{"id" => id, "instance_id" => instance_id} = params) do
    reason = params["reason"]

    with :ok <- require_authenticated(conn),
         :ok <- require_permission(conn, "settings.edge.manage") do
      case CollectorFleet.revoke_instance(id, instance_id, reason, scope: current_scope(conn)) do
        {:ok, result} ->
          json(conn, %{
            collector_id: result.collector_id,
            component_id: result.component_id,
            instance_id: result.instance_id,
            revoked_fingerprint: result.revoked_fingerprint,
            status: to_string(result.status)
          })

        {:error, reason} when reason in [:not_found, :instance_not_found] ->
          {:error, :not_found}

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

  defp parse_collector_type("log_collector"), do: :log_collector
  defp parse_collector_type("flowgger"), do: :flowgger
  defp parse_collector_type("otel"), do: :otel
  defp parse_collector_type("flow_collector"), do: :flow_collector
  defp parse_collector_type("netflow"), do: :netflow
  defp parse_collector_type("sflow"), do: :sflow
  defp parse_collector_type("trapd"), do: :trapd
  defp parse_collector_type("bmp"), do: :bmp
  defp parse_collector_type("gnmi"), do: :gnmi
  defp parse_collector_type("k8s_inventory"), do: :k8s_inventory
  defp parse_collector_type("trivy_sidecar"), do: :trivy_sidecar
  defp parse_collector_type("falcosidekick"), do: :falcosidekick
  defp parse_collector_type(_), do: nil

  defp maybe_put_filter(filters, _key, nil), do: filters

  defp maybe_put_filter(filters, key, value) when is_binary(value) do
    trimmed = String.trim(value)
    if trimmed == "", do: filters, else: Map.put(filters, key, trimmed)
  end

  defp maybe_put_filter(filters, _key, _value), do: filters

  defp load_package_extras([], _scope), do: %{}

  defp load_package_extras(ids, scope) do
    case CollectorPackage
         |> Ash.Query.for_read(:read)
         |> Ash.Query.filter(id in ^ids)
         |> Ash.Query.load(edge_site: :nats_leaf_server)
         |> Ash.read(scope: scope) do
      {:ok, packages} -> Map.new(packages, &{&1.id, &1})
      {:error, _} -> %{}
    end
  end

  defp fleet_summary_to_json(summary, package) do
    base = %{
      id: summary.id,
      collector_type: to_string(summary.collector_type),
      user_name: summary.user_name,
      site: summary.site,
      hostname: summary.hostname,
      status: to_string(summary.status),
      deployment_status: summary.deployment_status,
      deployment_mode: to_string(summary.deployment_mode),
      attestation_mode: to_string(summary.attestation_mode),
      workload_identity: summary.workload_identity,
      component_id: summary.component_id,
      generation: summary.generation,
      blocked: summary.blocked,
      instance_count: summary.instance_count,
      connected_instance_count: summary.connected_instance_count,
      revoked_instance_count: summary.revoked_instance_count,
      latest_certificate_expires_at: format_datetime(summary.latest_certificate_expires_at),
      certificate_status: to_string(summary.certificate_status),
      ip_addresses: summary.ip_addresses || [],
      endpoints: summary.endpoints || [],
      nats_credential_id: package && package.nats_credential_id,
      edge_site_id: summary.edge_site_id,
      downloaded_at: format_datetime(package && package.downloaded_at),
      installed_at: format_datetime(package && package.installed_at),
      revoked_at: format_datetime(package && package.revoked_at),
      revoke_reason: package && package.revoke_reason,
      error_message: package && package.error_message,
      inserted_at: format_datetime(summary.inserted_at),
      updated_at: format_datetime(summary.updated_at)
    }

    maybe_put_edge_site(base, package)
  end

  defp instance_to_json(inst) do
    %{
      id: inst.id,
      instance_id: inst.instance_id,
      workload_name: inst.workload_name,
      namespace: inst.namespace,
      node_name: inst.node_name,
      pod_ip: inst.pod_ip,
      host_ip: inst.host_ip,
      image_digest: inst.image_digest,
      generation: inst.generation,
      current_certificate_fingerprint: inst.current_certificate_fingerprint,
      certificate_expires_at: format_datetime(inst.certificate_expires_at),
      status: to_string(inst.status),
      last_enrolled_at: format_datetime(inst.last_enrolled_at),
      last_renewed_at: format_datetime(inst.last_renewed_at),
      last_seen_at: format_datetime(inst.last_seen_at),
      revoked_at: format_datetime(inst.revoked_at),
      revoke_reason: inst.revoke_reason
    }
  end

  defp grant_to_json(grant) do
    %{
      id: grant.id,
      grant_type: to_string(grant.grant_type),
      collector_id: grant.collector_id,
      component_id: grant.component_id,
      instance_id: grant.instance_id,
      collector_type: if(grant.collector_type, do: to_string(grant.collector_type)),
      deployment_mode: if(grant.deployment_mode, do: to_string(grant.deployment_mode)),
      name: grant.name,
      fingerprint: grant.fingerprint,
      user_public_key: grant.user_public_key,
      status: to_string(grant.status),
      expires_at: format_datetime(grant.expires_at),
      generation: grant.generation,
      last_seen_at: format_datetime(grant.last_seen_at),
      subjects: grant.subjects || []
    }
  end

  defp package_to_json(package) do
    base = %{
      id: package.id,
      collector_type: to_string(package.collector_type),
      user_name: package.user_name,
      site: package.site,
      hostname: package.hostname,
      status: to_string(package.status),
      deployment_mode: if(package.deployment_mode, do: to_string(package.deployment_mode)),
      attestation_mode: if(package.attestation_mode, do: to_string(package.attestation_mode)),
      workload_identity: package.workload_identity,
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

    maybe_put_edge_site(base, package)
  end

  defp maybe_put_edge_site(base, %{edge_site: %{id: _, name: name, slug: slug, nats_leaf_url: url} = site}) do
    Map.put(base, :edge_site, %{
      name: name,
      slug: slug,
      nats_leaf_url: url,
      nats_url: CollectorBundleGenerator.get_nats_url(%CollectorPackage{edge_site: site})
    })
  end

  defp maybe_put_edge_site(base, _package), do: base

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

  defp current_scope(conn), do: conn.assigns[:current_scope]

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
