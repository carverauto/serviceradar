defmodule ServiceRadar.NetworkConfig.Orchestrator.TargetTransportValidator do
  @moduledoc """
  Resolves per-device NCM transport and runs transport-specific CLI vs gNMI
  validations for `ExecutionLauncher`.
  """

  alias ServiceRadar.NetworkConfig.ChasmCompiler
  alias ServiceRadar.NetworkConfig.Diagnostic
  alias ServiceRadar.NetworkConfig.GnmiCompiler
  alias ServiceRadar.NetworkConfig.GnmiPath
  alias ServiceRadar.NetworkConfig.Revision
  alias ServiceRadar.NetworkConfig.Script
  alias ServiceRadar.NetworkConfig.TransportResolver

  def resolve_devices_transports(devices, kind, requested, meta, opts) do
    resolver_opts =
      Keyword.take(opts, [
        :capabilities_lookup,
        :gnmi_credential_check,
        :ssh_credential_check,
        :profile_write_check,
        :rule_loader,
        :rules_loader,
        :secret_resolver,
        :target_matcher
      ])

    devices
    |> Enum.reduce_while({:ok, []}, fn dev, {:ok, acc} ->
      ctx = %{
        device_uid: dev.device_uid,
        host: dev.host,
        vendor_syntax: dev.vendor_syntax,
        requested_transport: requested,
        operation: to_string(kind),
        config_kind: meta["config_kind"],
        agent_id: meta["agent_id"] || dev.agent_id,
        gateway_id: dev.gateway_id,
        partition: dev.partition,
        pool_id: dev.pool_id,
        port: meta["port"],
        gnmi_port: meta["gnmi_port"],
        gnmi_tls_mode: meta["gnmi_tls_mode"],
        gnmi_encoding: meta["gnmi_encoding"] || "json_ietf",
        gnmi_origin: GnmiPath.fetch_origin(meta, "gnmi_origin", "openconfig"),
        gnmi_scope_targets: meta["gnmi_scope_targets"],
        gnmi_write_enabled: Map.get(meta, "gnmi_write_enabled"),
        credential_rule_id: meta["credential_rule_id"],
        device_metadata: dev.device_metadata
      }

      case TransportResolver.resolve(ctx, resolver_opts) do
        {:ok, res} -> {:cont, {:ok, [Map.put(dev, :resolved_transport, res) | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      {:error, _} = err -> err
    end
  end

  def requested_transport_for_exec_kind("gnmi_set", _meta), do: "gnmi"
  def requested_transport_for_exec_kind("gnmi_get", _meta), do: "gnmi"
  def requested_transport_for_exec_kind("dual", _meta), do: "auto"
  def requested_transport_for_exec_kind(_cli, meta), do: meta["transport"] || "ssh"

  def cli_targets(resolved),
    do: Enum.filter(resolved, &(&1.resolved_transport.transport != "gnmi"))

  def validate_cli_vendors([]), do: :ok

  def validate_cli_vendors(cli_devices) do
    case Enum.find(cli_devices, &(not ChasmCompiler.supported_vendor?(&1.vendor_syntax))) do
      nil -> :ok
      bad -> {:error, {:unsupported_vendor_syntax, bad.vendor_syntax}}
    end
  end

  @doc """
  Rejects restores targeting a revision whose secrets are masked (`secrets_masked: true`).
  """
  @spec validate_restore_allowed(Revision.t()) :: :ok | {:error, :cannot_restore_masked_revision}
  def validate_restore_allowed(%Revision{secrets_masked: true}),
    do: {:error, :cannot_restore_masked_revision}

  def validate_restore_allowed(%Revision{}), do: :ok

  @doc """
  Resolves the requested direct device transport for a `:restore` execution.
  Never infers `"external_ncm"` as a direct device transport.
  """
  @spec resolve_restore_transport(Revision.t(), map()) :: String.t()
  def resolve_restore_transport(%Revision{} = rev, meta) when is_map(meta) do
    if rev.config_format in ["yang_json_ietf", "yang_json"] do
      "gnmi"
    else
      case meta["transport"] do
        t when t in [nil, "", "external_ncm"] -> "ssh"
        other -> other
      end
    end
  end

  def validate_restore_by_format(_is_yang, %Revision{secrets_masked: true}, _resolved, _meta),
    do: {:error, :cannot_restore_masked_revision}

  def validate_restore_by_format(true, %Revision{} = rev, resolved, meta) do
    if Enum.any?(resolved, &(&1.resolved_transport.transport != "gnmi")) do
      {:error, :unsupported_cli_restore_format}
    else
      origin = GnmiPath.fetch_origin(meta, "gnmi_origin", "openconfig")

      targets =
        case rev.scope_paths do
          list when is_list(list) and list != [] -> list
          _ -> [%{"origin" => origin, "path" => "/"}]
        end

      case GnmiCompiler.derive_rollback_operations(rev.body, targets, origin) do
        {:ok, _ops} -> :ok
        {:error, reason} -> {:error, reason}
      end
    end
  end

  def validate_restore_by_format(false, %Revision{} = rev, resolved, meta) do
    cfg_kind = meta["config_kind"] || to_string(rev.config_kind)

    with :ok <- validate_cli_vendors(resolved),
         :ok <- validate_targets_config_kind(resolved, cfg_kind) do
      validate_targets_restore(resolved, rev.body)
    end
  end

  def validate_script_targets(%Script{execution_kind: "gnmi_set"} = s, _cli),
    do: GnmiCompiler.validate_operations(s.gnmi_operations || [], s.variables || [])

  def validate_script_targets(%Script{execution_kind: "dual"} = s, cli) do
    with :ok <- ChasmCompiler.validate_template_references(s.cli_template, s.variables),
         :ok <- GnmiCompiler.validate_operations(s.gnmi_operations || [], s.variables || []) do
      validate_targets_match_syntaxes(cli, s.vendor_syntaxes)
    end
  end

  def validate_script_targets(%Script{} = s, cli) do
    with :ok <- validate_targets_match_syntaxes(cli, s.vendor_syntaxes) do
      ChasmCompiler.validate_template_references(s.cli_template, s.variables)
    end
  end

  def validate_diagnostic_targets(%Diagnostic{execution_kind: "gnmi_get"} = d, _cli, inputs) do
    case GnmiCompiler.compile_diagnostic_paths(
           GnmiPath.resolve_origin(d.gnmi_origin, "openconfig"),
           d.gnmi_paths || [],
           d.variables || [],
           inputs
         ) do
      {:ok, _} -> :ok
      {:error, errs} -> {:error, errs}
    end
  end

  def validate_diagnostic_targets(%Diagnostic{execution_kind: "dual"} = d, cli, inputs) do
    with {:ok, _} <-
           GnmiCompiler.compile_diagnostic_paths(
             GnmiPath.resolve_origin(d.gnmi_origin, "openconfig"),
             d.gnmi_paths || [],
             d.variables || [],
             inputs
           ),
         :ok <- validate_targets_match_syntaxes(cli, d.vendor_syntaxes),
         :ok <- ChasmCompiler.validate_template_references(d.cli_template, d.variables) do
      validate_diagnostic_for_devices(d, cli, inputs)
    end
  end

  def validate_diagnostic_targets(%Diagnostic{} = d, cli, inputs) do
    with :ok <- validate_targets_match_syntaxes(cli, d.vendor_syntaxes),
         :ok <- ChasmCompiler.validate_template_references(d.cli_template, d.variables) do
      validate_diagnostic_for_devices(d, cli, inputs)
    end
  end

  def validate_targets_restore_owner(devices, rev_device_uid, rev_vendor) do
    Enum.reduce_while(devices, :ok, fn dev, :ok ->
      cond do
        dev.device_uid != rev_device_uid ->
          {:halt, {:error, {:revision_device_mismatch, rev_device_uid, dev.device_uid}}}

        dev.vendor_syntax != rev_vendor ->
          {:halt, {:error, {:revision_vendor_mismatch, rev_vendor, dev.vendor_syntax}}}

        true ->
          {:cont, :ok}
      end
    end)
  end

  def validate_script_rollback(false, _script, _cli), do: :ok

  def validate_script_rollback(true, %Script{pre_backup: false}, _cli),
    do: {:error, :rollback_requires_pre_backup}

  def validate_script_rollback(true, %Script{execution_kind: "gnmi_set"}, _cli), do: :ok

  def validate_script_rollback(true, %Script{pre_backup: true}, cli) do
    Enum.reduce_while(cli, :ok, fn dev, :ok ->
      case ChasmCompiler.validate_restore_vendor(dev.vendor_syntax) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  def validate_targets_config_kind(devices, cfg_kind) do
    Enum.reduce_while(devices, :ok, fn dev, :ok ->
      case ChasmCompiler.validate_config_kind(dev.vendor_syntax, cfg_kind) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp validate_targets_restore(devices, body) do
    Enum.reduce_while(devices, :ok, fn dev, :ok ->
      case ChasmCompiler.validate_restore(dev.vendor_syntax, body) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp validate_targets_match_syntaxes([], _allowed), do: :ok

  defp validate_targets_match_syntaxes(devices, allowed_syntaxes) do
    normalized = ChasmCompiler.normalize_vendor_list(allowed_syntaxes || [])

    case Enum.find(devices, &(&1.vendor_syntax not in normalized)) do
      nil -> :ok
      bad -> {:error, {:vendor_not_supported_by_template, bad.vendor_syntax}}
    end
  end

  defp validate_diagnostic_for_devices(_diag, [], _inputs), do: :ok

  defp validate_diagnostic_for_devices(diag, devices, merged_inputs) do
    devices
    |> Enum.map(& &1.vendor_syntax)
    |> Enum.uniq()
    |> Enum.reduce_while(:ok, fn vendor, :ok ->
      case ChasmCompiler.compile_diagnostic(
             diag.cli_template,
             diag.variables,
             vendor,
             merged_inputs
           ) do
        {:ok, _} -> {:cont, :ok}
        {:error, errs} -> {:halt, {:error, errs}}
      end
    end)
  end
end
