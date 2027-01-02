defmodule ServiceRadar.NetworkConfig.CapabilitiesProbe do
  @moduledoc """
  NCM-native gNMI Capabilities and read-only `Get(CONFIG)` eligibility probe.

  Uses exclusively unified CNPG `gnmi` credentials bound to `purpose: "gnmi_config"`,
  dispatches through `serviceradar-ncm-chasm` (`ReturnDispatcher`), and persists
  independent control-plane eligibility (`unverified | read_verified | write_enabled`)
  in `platform.ncm_device_gnmi_capabilities`.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.NetworkConfig.CapabilitiesProbe.Store
  alias ServiceRadar.NetworkConfig.CredentialResolver
  alias ServiceRadar.NetworkConfig.CredentialResolver.Gnmi, as: GnmiCreds
  alias ServiceRadar.NetworkConfig.GnmiPath
  alias ServiceRadar.NetworkConfig.NcmExecutionTarget
  alias ServiceRadar.NetworkConfig.Orchestrator.GnmiPayloads
  alias ServiceRadar.NetworkConfig.ReturnDispatcher
  alias ServiceRadar.NetworkConfig.TargetResolver
  alias ServiceRadar.NetworkConfig.TransportResolver
  alias ServiceRadar.NetworkConfig.TransportResolver.Eligibility

  @forbidden_raw_credential_keys ~w(
    username password secret private_key private_key_pem client_key client_key_pem
    client_cert client_cert_pem ca_cert ca_cert_pem ca_pem
  )a

  @spec has_raw_credentials?(map()) :: boolean()
  def has_raw_credentials?(params) when is_map(params) do
    Enum.any?(@forbidden_raw_credential_keys, fn atom_key ->
      present_value?(Map.get(params, Atom.to_string(atom_key))) or
        present_value?(Map.get(params, atom_key))
    end)
  end

  def has_raw_credentials?(_), do: false

  defdelegate get_cached(device_uid, opts \\ []), to: Store
  defdelegate set_write_enabled(device_uid, enabled?, opts \\ []), to: Store

  @spec record_relay_probe_result(NcmExecutionTarget.t(), map(), map(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def record_relay_probe_result(%NcmExecutionTarget{} = target, result, actor, opts \\ []) do
    sys_actor = SystemActor.system(:ncm_capabilities_probe)
    meta = target.metadata || %{}
    origin = GnmiPath.fetch_origin(meta, "gnmi_origin", "openconfig")
    port = meta["resolved_port"] || TransportResolver.default_gnmi_port(target.vendor_syntax)
    status = Map.get(result, "status")
    body = Map.get(result, "body", "")
    err = Map.get(result, "error")

    decoded =
      case Jason.decode(body || "") do
        {:ok, map} when is_map(map) -> map
        _ -> %{}
      end

    endpoint = Store.format_endpoint(target.host, port)

    preserved_write? =
      Store.preserved_write_for_binding?(target.device_uid, endpoint, port, origin, sys_actor)

    raw =
      if status == "succeeded" do
        verified_paths = valid_verified_paths(Map.get(decoded, "verified_paths"))
        read_ok? = Map.get(decoded, "read_verified") == true and verified_paths != []

        %{
          "supported" => true,
          "probe_status" => "succeeded",
          "gnmi_version" => Map.get(decoded, "gnmi_version") || Map.get(result, "gnmi_version"),
          "supported_encodings" =>
            Map.get(decoded, "supported_encodings") || Map.get(result, "supported_encodings") ||
              [],
          "supported_models" =>
            Map.get(decoded, "supported_models") || Map.get(result, "yang_models") || [],
          "read_verified" => read_ok?,
          "verified_paths" => if(read_ok?, do: verified_paths, else: []),
          "return_id" => target.return_id,
          "error_code" => if(not read_ok?, do: "gnmi_read_verify_failed"),
          "error_detail" =>
            Map.get(decoded, "read_verify_error") ||
              if(not read_ok?, do: "gnmi_read_verify_incomplete_coverage")
        }
      else
        %{
          "supported" => false,
          "probe_status" => "failed",
          "read_verified" => false,
          "return_id" => target.return_id,
          "error_code" => "gnmi_probe_failed",
          "error_detail" => err || "probe_failed"
        }
      end

    normalized = normalize_report(raw, target, %{port: port}, origin, preserved_write?)

    with :ok <-
           Store.persist_capability(
             target,
             %{port: port},
             normalized,
             origin,
             actor || sys_actor,
             opts
           ) do
      {:ok, normalized}
    end
  end

  @spec probe(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def probe(params, opts \\ []) when is_map(params) do
    if has_raw_credentials?(params) do
      {:error, :raw_credentials_not_allowed}
    else
      sys_actor = SystemActor.system(:ncm_capabilities_probe)
      runner = Keyword.get(opts, :probe_runner)
      device_uid = non_blank(param(params, :device_uid))
      origin = GnmiPath.fetch_origin(params, :gnmi_origin, "openconfig")
      tls_override = non_blank(param(params, :gnmi_tls_mode))
      rule_id = non_blank(param(params, :credential_rule_id))

      with true <- is_binary(device_uid) || {:error, :invalid_device_uid},
           :ok <- validate_tls_override(tls_override),
           :ok <- validate_origin(origin),
           {:ok, probe_paths} <- validate_probe_paths(params),
           {:ok, server_name} <- validate_server_name(params),
           {:ok, target} <- resolve_target(device_uid, sys_actor, opts),
           {:ok, port} <- parse_explicit_port(params, target.vendor_syntax),
           {:ok, assignment} <- resolve_assignment(target, params, opts),
           cred_ctx = %{
             device_uid: target.device_uid,
             agent_id: assignment.agent_id,
             gateway_id: target.gateway_id,
             partition: target.partition,
             pool_id: target.pool_id,
             provider: "gnmi",
             purpose: "gnmi_config",
             operation: "gnmi_capabilities",
             port: port,
             credential_rule_id: rule_id
           },
           {:ok, creds} <- CredentialResolver.resolve_for_target(cred_ctx, opts),
           {:ok, tls_mode} <- resolve_tls_mode(tls_override, creds),
           {:ok, cmd} <-
             build_probe_command(
               target,
               creds,
               assignment,
               tls_mode,
               origin,
               probe_paths,
               server_name,
               opts
             ) do
        execute_and_persist(
          target,
          assignment,
          cmd,
          origin,
          creds,
          rule_id,
          runner,
          sys_actor,
          opts
        )
      end
    end
  end

  defp execute_and_persist(target, assignment, cmd, origin, creds, rule_id, runner, actor, opts) do
    case run_probe(target, assignment, cmd, origin, creds, rule_id, runner, actor, opts) do
      {:ok, raw_report} when is_map(raw_report) ->
        endpoint = Store.format_endpoint(target.host, creds.port)

        preserved_write? =
          Store.preserved_write_for_binding?(
            target.device_uid,
            endpoint,
            creds.port,
            origin,
            actor
          )

        normalized = normalize_report(raw_report, target, creds, origin, preserved_write?)

        with :ok <- Store.persist_capability(target, creds, normalized, origin, actor, opts) do
          {:ok, normalized}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp run_probe(_target, assignment, cmd, _origin, _creds, _rule_id, fun, _actor, opts)
       when is_function(fun, 3),
       do: fun.(assignment, cmd, opts)

  defp run_probe(target, assignment, cmd, origin, creds, rule_id, nil, actor, opts) do
    dispatcher = Keyword.get(opts, :dispatcher, &ReturnDispatcher.dispatch/4)

    with {:ok, checkpoint} <-
           Store.maybe_checkpoint_probe_execution(
             target,
             assignment,
             cmd,
             origin,
             creds,
             rule_id,
             actor,
             opts
           ) do
      case dispatcher.(assignment.agent_id, assignment.addon_instance, cmd, opts) do
        :ok ->
          {:ok,
           %{
             "supported" => false,
             "probe_status" => "queued",
             "execution_id" => checkpoint && checkpoint.execution_id,
             "return_id" => cmd.return_id,
             "gnmi_version" => nil,
             "supported_encodings" => [],
             "supported_models" => [],
             "read_verified" => false,
             "write_enabled" => false,
             "config_eligibility" => "unverified",
             "error_code" => nil,
             "error_detail" => nil
           }}

        {:error, reason} ->
          err_str = if is_binary(reason), do: reason, else: inspect(reason)
          endpoint = Store.format_endpoint(target.host, creds.port)

          preserved_write? =
            Store.preserved_write_for_binding?(
              target.device_uid,
              endpoint,
              creds.port,
              origin,
              actor
            )

          failed =
            normalize_report(
              %{
                "supported" => false,
                "probe_status" => "failed",
                "read_verified" => false,
                "error_code" => "gnmi_probe_dispatch_failed",
                "error_detail" => err_str
              },
              target,
              creds,
              origin,
              preserved_write?
            )

          Store.fail_probe_checkpoint(
            checkpoint,
            target,
            creds,
            origin,
            failed,
            reason,
            actor,
            opts
          )

          {:error, reason}
      end
    end
  end

  defp build_probe_command(
         target,
         creds,
         assignment,
         tls_mode,
         origin,
         probe_paths,
         server_name,
         opts
       ) do
    return_id = "ncm-cap-" <> Ash.UUIDv7.generate()
    key_b64 = Keyword.get(opts, :envelope_key_b64) || assignment.envelope_key_b64
    bundle = GnmiPayloads.build_gnmi_secret_bundle(creds, %{})
    effective_server_name = server_name || Map.get(creds, :tls_server_name)

    with {:ok, sealed} <- ReturnDispatcher.seal_secrets(key_b64, return_id, bundle) do
      cmd = %{
        return_id: return_id,
        operation: "gnmi_capabilities",
        device_uid: target.device_uid,
        host: target.host,
        port: creds.port,
        transport: "gnmi",
        config_kind: "scoped_gnmi",
        vendor_syntax: target.vendor_syntax,
        gnmi_encoding: "json_ietf",
        gnmi_origin: origin,
        gnmi_paths: probe_paths,
        gnmi_tls_mode: tls_mode,
        gnmi_server_name: effective_server_name,
        timeout_seconds: 30,
        expires_at_unix: DateTime.to_unix(DateTime.shift(DateTime.utc_now(), second: 90)),
        variables: %{},
        sealed_secrets: sealed
      }

      with :ok <- ReturnDispatcher.validate_payload_size(cmd), do: {:ok, cmd}
    end
  end

  defp normalize_report(raw, target, creds, origin, preserved_write?) do
    supported = field(raw, :supported) == true

    models =
      Eligibility.normalize_models(
        field(raw, :supported_models) || field(raw, :yang_models) || []
      )

    encodings = Enum.map(List.wrap(field(raw, :supported_encodings)), &to_string/1)
    verified_paths = valid_verified_paths(field(raw, :verified_paths))
    claimed_read = field(raw, :read_verified) == true
    read_verified = supported and claimed_read and verified_paths != []
    device_write_enabled = preserved_write? == true
    write_enabled = read_verified and device_write_enabled

    eligibility =
      cond do
        write_enabled -> "write_enabled"
        read_verified -> "read_verified"
        true -> "unverified"
      end

    error_code =
      field(raw, :error_code) ||
        if(supported and claimed_read and verified_paths == [], do: "gnmi_read_verify_failed")

    error_detail =
      field(raw, :error_detail) ||
        if(supported and claimed_read and verified_paths == [],
          do: "gnmi_read_verify_incomplete_coverage"
        )

    %{
      "device_uid" => target.device_uid,
      "endpoint" => Store.format_endpoint(target.host, creds.port),
      "port" => creds.port,
      "supported" => supported,
      "probe_status" =>
        field(raw, :probe_status) || if(supported, do: "succeeded", else: "failed"),
      "gnmi_version" => field(raw, :gnmi_version),
      "supported_encodings" => encodings,
      "supported_models" => models,
      "config_eligibility" => eligibility,
      "read_verified" => read_verified,
      "write_enabled" => write_enabled,
      "device_write_enabled" => device_write_enabled,
      "verified_origin" => if(read_verified or device_write_enabled, do: origin),
      "verified_paths" => if(read_verified, do: verified_paths, else: []),
      "execution_id" => field(raw, :execution_id),
      "return_id" => field(raw, :return_id),
      "error_code" => error_code,
      "error_detail" => error_detail
    }
  end

  defp valid_verified_paths(paths) when is_list(paths) do
    paths
    |> Enum.filter(&(is_binary(&1) and GnmiPath.validate_path_syntax(&1) == :ok))
    |> Enum.map(fn p ->
      case GnmiPath.canonical_path(p) do
        {:ok, canonical} -> canonical
        _ -> String.trim(p)
      end
    end)
    |> Enum.uniq()
  end

  defp valid_verified_paths(_), do: []

  defp resolve_target(uid, actor, opts) do
    case Keyword.get(opts, :target_resolver) do
      fun when is_function(fun, 1) -> fun.(uid)
      nil -> TargetResolver.resolve_device(uid, Keyword.put(opts, :actor, actor))
    end
  end

  defp resolve_assignment(target, params, opts) do
    caller_agent = non_blank(param(params, :agent_id))
    target_agent = non_blank(target.agent_id)

    if is_binary(caller_agent) and is_binary(target_agent) and caller_agent != target_agent do
      {:error, :unauthorized_agent_override}
    else
      ctx = %{
        device_uid: target.device_uid,
        agent_id: target_agent || caller_agent,
        addon_instance: non_blank(param(params, :addon_instance))
      }

      TargetResolver.resolve_addon_assignment(ctx, opts)
    end
  end

  defp resolve_tls_mode(mode, creds), do: GnmiCreds.resolve_tls_mode(mode, creds)

  defp validate_tls_override(nil), do: :ok
  defp validate_tls_override(mode) when mode in ["mtls", "tls"], do: :ok
  defp validate_tls_override(other), do: {:error, {:invalid_gnmi_tls_mode, other}}

  defp validate_origin(origin) do
    case GnmiPath.validate_origin(origin) do
      :ok -> :ok
      {:error, _} -> {:error, {:invalid_gnmi_origin, origin}}
    end
  end

  defp parse_explicit_port(params, vendor_syntax) do
    case fetch_param(params, :gnmi_port) do
      value when value in [nil, ""] ->
        {:ok, TransportResolver.default_gnmi_port(vendor_syntax)}

      p when is_integer(p) and p in 1..65_535 ->
        {:ok, p}

      p when is_binary(p) ->
        case Integer.parse(String.trim(p)) do
          {n, ""} when n in 1..65_535 -> {:ok, n}
          _ -> {:error, :invalid_gnmi_port}
        end

      _ ->
        {:error, :invalid_gnmi_port}
    end
  end

  defp validate_probe_paths(params) do
    case fetch_param(params, :gnmi_paths) do
      nil ->
        {:ok, ["/"]}

      list when is_list(list) and list != [] ->
        if Enum.all?(list, &(GnmiPath.validate_path_syntax(&1) == :ok)),
          do: {:ok, Enum.map(list, &String.trim/1)},
          else: {:error, :invalid_gnmi_paths}

      _ ->
        {:error, :invalid_gnmi_paths}
    end
  end

  defp validate_server_name(params) do
    case fetch_param(params, :gnmi_server_name) do
      nil ->
        {:ok, nil}

      s when is_binary(s) ->
        if String.contains?(s, ["\n", "\r", "\0"]),
          do: {:error, :invalid_gnmi_server_name},
          else: {:ok, non_blank(s)}

      _ ->
        {:error, :invalid_gnmi_server_name}
    end
  end

  defp fetch_param(map, key), do: Map.get(map, Atom.to_string(key), Map.get(map, key))

  defp present_value?(nil), do: false
  defp present_value?(v) when is_binary(v), do: String.trim(v) != ""
  defp present_value?(_), do: true
  defp param(map, key), do: Map.get(map, Atom.to_string(key)) || Map.get(map, key)

  defp field(map, key) when is_map(map),
    do: Map.get(map, Atom.to_string(key)) || Map.get(map, key)

  defp field(_, _), do: nil

  defp non_blank(v) when is_binary(v) do
    t = String.trim(v)
    if t == "", do: nil, else: t
  end

  defp non_blank(_), do: nil
end
