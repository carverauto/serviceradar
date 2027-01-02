defmodule ServiceRadar.NetworkConfig.CapabilitiesProbe.Store do
  @moduledoc """
  Persistence, write-eligibility toggling, and durable probe execution
  checkpointing for `ServiceRadar.NetworkConfig.CapabilitiesProbe`.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.NetworkConfig.DeviceGnmiCapability
  alias ServiceRadar.NetworkConfig.NcmExecution
  alias ServiceRadar.NetworkConfig.NcmExecutionTarget
  alias ServiceRadar.NetworkConfig.Orchestrator.TargetLifecycle
  alias ServiceRadar.NetworkConfig.TargetResolver
  alias ServiceRadar.NetworkConfig.TransportResolver
  alias ServiceRadar.NetworkConfig.TransportResolver.Eligibility

  @spec get_cached(String.t(), keyword()) :: {:ok, map() | nil} | {:error, term()}
  def get_cached(device_uid, opts \\ []) when is_binary(device_uid) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:ncm_capabilities_probe))
    candidate? = dpi_candidate_for_device?(device_uid, actor, opts)

    if Process.whereis(ServiceRadar.Repo) do
      case DeviceGnmiCapability.get_by_device(device_uid, actor: actor) do
        {:ok, %DeviceGnmiCapability{} = cap} ->
          {:ok, format_cached_capability(cap, candidate?, opts)}

        _ ->
          if candidate?, do: {:ok, unprobed_candidate_capability(device_uid)}, else: {:ok, nil}
      end
    else
      if candidate?, do: {:ok, unprobed_candidate_capability(device_uid)}, else: {:ok, nil}
    end
  end

  @spec set_write_enabled(String.t(), boolean(), keyword()) :: {:ok, map()} | {:error, term()}
  def set_write_enabled(device_uid, enabled?, opts \\ [])

  def set_write_enabled(device_uid, enabled?, opts)
      when is_binary(device_uid) and is_boolean(enabled?) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:ncm_capabilities_probe))
    sys_actor = SystemActor.system(:ncm_capabilities_probe)

    if Process.whereis(ServiceRadar.Repo) do
      case DeviceGnmiCapability.get_by_device(device_uid, actor: actor) do
        {:ok, %DeviceGnmiCapability{probe_status: "succeeded", read_verified: true} = cap} ->
          attrs = %{
            write_enabled: enabled?,
            config_eligibility: if(enabled?, do: "write_enabled", else: "read_verified")
          }

          with {:ok, updated} <- DeviceGnmiCapability.set_write_enabled(cap, attrs, actor: actor) do
            candidate? = dpi_candidate_for_device?(device_uid, sys_actor, opts)
            {:ok, format_cached_capability(updated, candidate?, opts)}
          end

        {:ok, %DeviceGnmiCapability{} = cap} when enabled? == false ->
          attrs = %{write_enabled: false, config_eligibility: "unverified"}

          with {:ok, updated} <- DeviceGnmiCapability.set_write_enabled(cap, attrs, actor: actor) do
            candidate? = dpi_candidate_for_device?(device_uid, sys_actor, opts)
            {:ok, format_cached_capability(updated, candidate?, opts)}
          end

        {:ok, %DeviceGnmiCapability{}} ->
          {:error, :gnmi_read_not_verified}

        _ ->
          {:error, :gnmi_capabilities_missing}
      end
    else
      {:error, :gnmi_capabilities_missing}
    end
  end

  def set_write_enabled(_, _, _), do: {:error, :invalid_write_enabled_flag}

  @spec preserve_write_grant?(
          DeviceGnmiCapability.t() | map() | nil,
          String.t(),
          pos_integer(),
          String.t()
        ) ::
          boolean()
  def preserve_write_grant?(cap, endpoint, port, origin) when is_map(cap) do
    write_granted? = Map.get(cap, :write_enabled) == true
    cap_ep = Map.get(cap, :endpoint)
    cap_port = Map.get(cap, :port) || TransportResolver.parse_endpoint_port(cap_ep)
    cap_origin = Map.get(cap, :verified_origin)

    write_granted? and
      normalize_endpoint(cap_ep) == normalize_endpoint(endpoint) and
      cap_port == port and
      is_binary(cap_origin) and is_binary(origin) and
      String.downcase(cap_origin) == String.downcase(origin)
  end

  def preserve_write_grant?(_, _, _, _), do: false

  @spec preserved_write_for_binding?(String.t(), String.t(), pos_integer(), String.t(), map()) ::
          boolean()
  def preserved_write_for_binding?(device_uid, endpoint, port, origin, actor) do
    if Process.whereis(ServiceRadar.Repo) do
      case DeviceGnmiCapability.get_by_device(device_uid, actor: actor) do
        {:ok, %DeviceGnmiCapability{} = cap} ->
          preserve_write_grant?(cap, endpoint, port, origin)

        _ ->
          false
      end
    else
      false
    end
  end

  @spec persist_capability(map(), map(), map(), String.t(), map(), keyword()) ::
          :ok | {:error, term()}
  def persist_capability(target, creds, report, origin, actor, opts) do
    case Keyword.get(opts, :persist_capability) do
      fun when is_function(fun, 1) ->
        normalize_persist_result(fun.(report))

      nil ->
        if report["probe_status"] in ["succeeded", "failed"] and
             Process.whereis(ServiceRadar.Repo) do
          device_write? = report["device_write_enabled"] == true

          verified_origin =
            if report["read_verified"] == true or device_write?,
              do: report["verified_origin"] || origin

          %{
            device_uid: target.device_uid,
            endpoint: format_endpoint(target.host, creds.port),
            port: creds.port,
            gnmi_version: report["gnmi_version"],
            supported_encodings: report["supported_encodings"],
            supported_models: report["supported_models"],
            probe_status: report["probe_status"],
            config_eligibility: report["config_eligibility"],
            read_verified: report["read_verified"],
            write_enabled: device_write?,
            verified_origin: verified_origin,
            verified_paths: report["verified_paths"] || [],
            last_error: report["error_detail"] || report["error_code"],
            probed_at: DateTime.utc_now()
          }
          |> DeviceGnmiCapability.upsert_probe(actor: actor)
          |> normalize_persist_result()
        else
          :ok
        end
    end
  end

  @spec maybe_checkpoint_probe_execution(
          map(),
          map(),
          map(),
          String.t(),
          map(),
          String.t() | nil,
          map(),
          keyword()
        ) ::
          {:ok, map() | nil} | {:error, term()}
  def maybe_checkpoint_probe_execution(
        target,
        assignment,
        cmd,
        origin,
        creds,
        rule_id,
        actor,
        opts
      ) do
    if Keyword.get(opts, :persist_probe_execution, true) and Process.whereis(ServiceRadar.Repo) do
      deadline = DateTime.shift(DateTime.utc_now(), minute: 2)

      exec_meta = %{
        "probe_capabilities" => true,
        "gnmi_origin" => origin,
        "gnmi_paths" => cmd.gnmi_paths,
        "gnmi_tls_mode" => cmd.gnmi_tls_mode,
        "gnmi_server_name" => cmd.gnmi_server_name,
        "gnmi_port" => creds.port,
        "credential_rule_id" => rule_id
      }

      target_meta = %{
        "agent_id" => assignment.agent_id,
        "addon_instance" => assignment.addon_instance,
        "expected_operation" => "gnmi_capabilities",
        "config_kind" => "scoped_gnmi",
        "probe_capabilities" => true,
        "gnmi_origin" => origin,
        "resolved_port" => creds.port,
        "dispatched_return_id" => cmd.return_id
      }

      with {:ok, exec} <-
             NcmExecution.create(
               %{
                 kind: :diagnostic,
                 target_query: "in:devices uid:#{target.device_uid}",
                 vendor_syntax: target.vendor_syntax,
                 canary_count: 0,
                 max_concurrency: 1,
                 metadata: exec_meta
               },
               actor: actor
             ),
           {:ok, running} <- NcmExecution.start_execution(exec, %{}, actor: actor),
           {:ok, exec_target} <-
             NcmExecutionTarget.create(
               %{
                 execution_id: running.id,
                 device_uid: target.device_uid,
                 host: target.host,
                 vendor_syntax: target.vendor_syntax,
                 transport_used: "gnmi",
                 config_format: "yang_json_ietf",
                 is_canary: false,
                 next_run_at: deadline,
                 metadata: target_meta
               },
               actor: actor
             ),
           {:ok, executing} <-
             NcmExecutionTarget.begin_executing(
               exec_target,
               %{
                 return_id: cmd.return_id,
                 attempt_count: 1,
                 next_run_at: deadline,
                 metadata: target_meta
               },
               actor: actor
             ) do
        {:ok, %{execution_id: running.id, target: executing}}
      end
    else
      {:ok, nil}
    end
  end

  @spec fail_probe_checkpoint(
          map() | nil,
          map(),
          map(),
          String.t(),
          map(),
          term(),
          map(),
          keyword()
        ) :: :ok
  def fail_probe_checkpoint(checkpoint, target, creds, origin, failed_report, reason, actor, opts) do
    err_str = if is_binary(reason), do: reason, else: inspect(reason)
    _ = persist_capability(target, creds, failed_report, origin, actor, opts)

    if is_map(checkpoint) do
      _ =
        TargetLifecycle.settle_and_finalize(checkpoint.execution_id, actor, fn ->
          NcmExecutionTarget.fail(checkpoint.target, %{last_error: err_str}, actor: actor)
        end)
    end

    :ok
  end

  @spec format_endpoint(term(), pos_integer()) :: String.t()
  def format_endpoint(host, port) when is_binary(host) do
    trimmed = String.trim(host)

    if String.contains?(trimmed, ":") and not String.starts_with?(trimmed, "["),
      do: "[#{trimmed}]:#{port}",
      else: "#{trimmed}:#{port}"
  end

  def format_endpoint(host, port), do: "#{host}:#{port}"

  defp dpi_candidate_for_device?(device_uid, actor, opts) do
    case Keyword.fetch(opts, :device_metadata) do
      {:ok, meta} ->
        TransportResolver.dpi_gnmi_candidate?(meta)

      :error ->
        resolver = Keyword.get(opts, :target_resolver)

        res =
          cond do
            is_function(resolver, 1) ->
              resolver.(device_uid)

            Process.whereis(ServiceRadar.Repo) ->
              TargetResolver.resolve_device(device_uid, actor: actor)

            true ->
              :error
          end

        case res do
          {:ok, %{device_metadata: meta}} -> TransportResolver.dpi_gnmi_candidate?(meta)
          _ -> false
        end
    end
  rescue
    _ -> false
  end

  defp unprobed_candidate_capability(device_uid) do
    %{
      "device_uid" => device_uid,
      "endpoint" => nil,
      "port" => nil,
      "supported" => false,
      "probe_status" => "unprobed",
      "gnmi_version" => nil,
      "supported_encodings" => [],
      "supported_models" => [],
      "config_eligibility" => "unverified",
      "read_verified" => false,
      "write_enabled" => false,
      "device_write_enabled" => false,
      "profile_write_enabled" => false,
      "verified_origin" => nil,
      "verified_paths" => [],
      "gnmi_candidate" => true,
      "needs_probe" => true,
      "error_code" => nil,
      "error_detail" => nil,
      "probed_at" => nil
    }
  end

  defp format_cached_capability(%DeviceGnmiCapability{} = cap, candidate?, opts) do
    profile_write? = Eligibility.matching_write_profile?(cap.device_uid, opts)
    verified_ok? = cap.probe_status == "succeeded" and cap.read_verified == true
    effective_write? = verified_ok? and (cap.write_enabled or profile_write?)

    eligibility =
      cond do
        effective_write? -> "write_enabled"
        verified_ok? -> "read_verified"
        true -> "unverified"
      end

    %{
      "device_uid" => cap.device_uid,
      "endpoint" => cap.endpoint,
      "port" => cap.port,
      "supported" => cap.probe_status == "succeeded",
      "probe_status" => cap.probe_status,
      "gnmi_version" => cap.gnmi_version,
      "supported_encodings" => cap.supported_encodings || [],
      "supported_models" => cap.supported_models || [],
      "config_eligibility" => eligibility,
      "read_verified" => verified_ok?,
      "write_enabled" => effective_write?,
      "device_write_enabled" => cap.write_enabled,
      "profile_write_enabled" => profile_write?,
      "verified_origin" => cap.verified_origin,
      "verified_paths" => cap.verified_paths || [],
      "gnmi_candidate" => candidate?,
      "needs_probe" => candidate? and cap.probe_status == "unprobed",
      "error_code" => if(cap.probe_status == "failed", do: cap.last_error),
      "error_detail" => cap.last_error,
      "probed_at" => cap.probed_at
    }
  end

  defp normalize_endpoint(ep) when is_binary(ep), do: ep |> String.trim() |> String.downcase()
  defp normalize_endpoint(_), do: nil

  defp normalize_persist_result(:ok), do: :ok
  defp normalize_persist_result({:ok, _}), do: :ok
  defp normalize_persist_result({:error, _} = err), do: err
  defp normalize_persist_result(other), do: {:error, {:capability_persist_failed, other}}
end
