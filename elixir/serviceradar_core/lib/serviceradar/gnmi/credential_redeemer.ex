defmodule ServiceRadar.Gnmi.CredentialRedeemer do
  @moduledoc """
  Shared Core boundary for redeeming a scoped gNMI `CredentialBrokerGrant`.

  Validates:
  1. Collector component identity (`ManagedComponent` with
     `component_type == "gnmi-collector"` and `blocked == false`), plus pool
     affinity when bound on the component or collector package.
  2. Active `CredentialBrokerGrant` (`consumer_kind: :gnmi`,
     `purpose: "gnmi_subscribe"`, `status in [:issued, :active]`,
     unexpired `expires_at`).
  3. Exact `device_uid` (`target_id`) and `endpoint` (`allowed_hosts` +
     `allowed_ports`) scope match.
  4. Resolves the encrypted secret through `SecretBroker.resolve_with_grant/2`
     (which also writes the `CredentialSecretResolutionAudit` trail).
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Credentials.CredentialBrokerGrant
  alias ServiceRadar.Credentials.SecretBroker
  alias ServiceRadar.Edge.CollectorPackage
  alias ServiceRadar.Edge.ManagedComponent

  @schema "serviceradar.gnmi.credential_redemption.v1"

  @doc """
  Redeems a gNMI credential grant for an enrolled `gnmi-collector`.

  Accepts string or atom keys: `component_id`, `grant_id`, `device_uid`,
  `endpoint`, and optional `pool_id`.
  """
  @spec redeem(map(), keyword()) :: {:ok, map()} | {:error, atom() | {atom(), term()}}
  def redeem(params, opts \\ []) when is_map(params) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:gnmi_credential_redeemer))
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    load_component = Keyword.get(opts, :load_component, &default_load_component/2)
    load_grant = Keyword.get(opts, :load_grant, &default_load_grant/2)
    resolve_grant = Keyword.get(opts, :resolve_grant, &default_resolve_grant/2)

    with {:ok, req} <- normalize_request(params),
         {:ok, component} <- verify_component(req, load_component, actor),
         {:ok, grant} <- verify_grant(req, component, load_grant, actor, now),
         {:ok, resolved} <-
           resolve_grant.(grant,
             actor: actor,
             now: now,
             consumer_kind: :gnmi,
             consumer_id: grant.consumer_id,
             purpose: "gnmi_subscribe",
             target_kind: "device",
             target_id: req.device_uid,
             agent_id: grant.agent_id,
             resolution_location: :control_plane,
             audit?: Keyword.get(opts, :audit?, true)
           ) do
      {:ok, build_response(grant, req, resolved)}
    end
  end

  defp normalize_request(params) do
    component_id = param(params, :component_id)
    grant_id = param(params, :grant_id)
    device_uid = param(params, :device_uid)
    endpoint = param(params, :endpoint)
    pool_id = param(params, :pool_id)

    with true <- present?(component_id),
         true <- present?(grant_id),
         true <- present?(device_uid),
         true <- present?(endpoint),
         {:ok, host, port} <- parse_endpoint(endpoint) do
      {:ok,
       %{
         component_id: component_id,
         grant_id: grant_id,
         device_uid: device_uid,
         endpoint: endpoint,
         host: host,
         port: port,
         pool_id: pool_id
       }}
    else
      false -> {:error, :missing_required_fields}
      {:error, _} = err -> err
    end
  end

  defp verify_component(req, load_component, actor) do
    case load_component.(req.component_id, actor) do
      {:ok, nil} ->
        {:error, :unauthorized_component}

      {:ok, %{blocked: true}} ->
        {:error, :component_blocked}

      {:ok, %{component_type: "gnmi-collector"} = component} ->
        verify_component_pool(component, req)

      {:ok, _other} ->
        {:error, :unauthorized_component}

      {:error, _reason} ->
        {:error, :unauthorized_component}
    end
  end

  defp verify_component_pool(component, req) do
    component_pool = component_pool_id(component)

    cond_result =
      cond do
        is_nil(component_pool) -> :ok
        is_binary(req.pool_id) and req.pool_id != component_pool -> {:error, :pool_mismatch}
        true -> :ok
      end

    case cond_result do
      :ok -> {:ok, component}
      err -> err
    end
  end

  defp verify_grant(req, component, load_grant, actor, now) do
    with {:ok, grant} when not is_nil(grant) <- load_grant.(req.grant_id, actor),
         :ok <- validate_grant_pool(grant, component, req),
         :ok <- validate_endpoint_scope(grant, req.host, req.port),
         :ok <-
           CredentialBrokerGrant.validate_loaded_grant(grant,
             now: now,
             consumer_kind: :gnmi,
             purpose: "gnmi_subscribe",
             target_kind: "device",
             target_id: req.device_uid,
             resolution_location: :control_plane
           ) do
      {:ok, grant}
    else
      {:ok, nil} -> {:error, :grant_not_found}
      {:error, _} = err -> err
    end
  end

  defp validate_grant_pool(grant, component, req) do
    grant_pool = get_in(grant.metadata || %{}, ["pool_id"]) || grant.agent_id
    comp_pool = component_pool_id(component)

    cond do
      is_binary(comp_pool) and is_binary(grant_pool) and comp_pool != grant_pool ->
        {:error, {:grant_scope_mismatch, :pool_id}}

      is_binary(req.pool_id) and is_binary(grant_pool) and req.pool_id != grant_pool ->
        {:error, {:grant_scope_mismatch, :pool_id}}

      true ->
        :ok
    end
  end

  defp validate_endpoint_scope(grant, host, port) do
    allowed_hosts = List.wrap(grant.allowed_hosts)
    allowed_ports = List.wrap(grant.allowed_ports)

    cond do
      allowed_hosts != [] and host not in allowed_hosts ->
        {:error, {:grant_scope_mismatch, :allowed_hosts}}

      allowed_ports != [] and port not in allowed_ports ->
        {:error, {:grant_scope_mismatch, :allowed_ports}}

      true ->
        :ok
    end
  end

  defp build_response(grant, req, resolved) do
    fields = decode_secret_fields(resolved.value)

    %{
      "schema" => @schema,
      "grant_id" => to_string(grant.id),
      "device_uid" => req.device_uid,
      "endpoint" => req.endpoint,
      "expires_at" => DateTime.to_iso8601(grant.expires_at),
      "username" => fields["username"],
      "password" => fields["password"],
      "ca_pem" => fields["ca_pem"],
      "client_cert_pem" => fields["client_cert_pem"],
      "client_key_pem" => fields["client_key_pem"],
      "client_cert_ref" => fields["client_cert_ref"],
      "tls_server_name" => fields["tls_server_name"],
      "verify_tls" => normalize_verify_tls(fields["verify_tls"])
    }
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)
    |> Map.new()
  end

  defp decode_secret_fields(value) when is_binary(value) do
    case Jason.decode(value) do
      {:ok, map} when is_map(map) -> map
      _ -> %{"password" => value}
    end
  end

  defp normalize_verify_tls("true"), do: true
  defp normalize_verify_tls("false"), do: false
  defp normalize_verify_tls(val) when is_boolean(val), do: val
  defp normalize_verify_tls(_), do: true

  defp parse_endpoint(endpoint) do
    case Regex.run(~r/\A\[([^\]]+)\]:(\d+)\z/, endpoint) do
      [_, host, port_str] ->
        parse_port(host, port_str)

      nil ->
        case String.split(endpoint, ":", parts: 2) do
          [host, port_str] when host != "" -> parse_port(host, port_str)
          _ -> {:error, :invalid_endpoint}
        end
    end
  end

  defp parse_port(host, port_str) do
    case Integer.parse(port_str) do
      {port, ""} when port in 1..65_535 -> {:ok, String.trim(host), port}
      _ -> {:error, :invalid_endpoint}
    end
  end

  defp default_load_component(component_id, actor) do
    case Ash.get(ManagedComponent, component_id, actor: actor, not_found_error?: false) do
      {:ok, %ManagedComponent{collector_id: collector_id} = comp} when is_binary(collector_id) ->
        case Ash.get(CollectorPackage, collector_id, actor: actor, not_found_error?: false) do
          {:ok, %CollectorPackage{} = pkg} -> {:ok, Map.put(comp, :collector, pkg)}
          _ -> {:ok, comp}
        end

      other ->
        other
    end
  end

  defp default_load_grant(grant_id, actor) do
    CredentialBrokerGrant.get_by_id(grant_id, actor: actor, not_found_error?: false)
  end

  defp default_resolve_grant(grant, opts) do
    SecretBroker.resolve_with_grant(grant, opts)
  end

  defp component_pool_id(component) do
    safe_map_get(component, :pool_id) ||
      component
      |> safe_map_get(:collector)
      |> safe_map_get(:config_overrides)
      |> safe_map_get("pool_id") ||
      component |> safe_map_get(:nats_permissions) |> safe_map_get("pool_id")
  end

  defp safe_map_get(%_{} = struct, key) when is_atom(key), do: Map.get(struct, key)
  defp safe_map_get(%_{}, _key), do: nil
  defp safe_map_get(map, key) when is_map(map), do: Map.get(map, key)
  defp safe_map_get(_, _), do: nil

  defp param(map, key) do
    case Map.get(map, key) || Map.get(map, Atom.to_string(key)) do
      val when is_binary(val) -> String.trim(val)
      _ -> nil
    end
  end

  defp present?(val) when is_binary(val), do: val != ""
  defp present?(_), do: false
end
