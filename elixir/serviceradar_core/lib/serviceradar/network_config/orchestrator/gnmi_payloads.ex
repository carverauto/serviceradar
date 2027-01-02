defmodule ServiceRadar.NetworkConfig.Orchestrator.GnmiPayloads do
  @moduledoc """
  Builds gNMI operation payloads (`gnmi_capabilities`, `gnmi_get`, `gnmi_set`,
  and atomic subtree `replace`/`delete` rollback payloads) from snapshotted
  `NcmExecution` templates, unified CNPG credentials, and pre-backup
  `serviceradar.gnmi_config_snapshot.v1` revisions.

  All mutating `gnmi_set` operations travel inside `sealed_secrets` so neither
  secret script variables nor saved configuration secrets appear in plaintext
  in `ADDON_RETURNS`.
  """

  alias ServiceRadar.NetworkConfig.CredentialResolver.Gnmi, as: GnmiCreds
  alias ServiceRadar.NetworkConfig.Diagnostic
  alias ServiceRadar.NetworkConfig.GnmiCompiler
  alias ServiceRadar.NetworkConfig.GnmiPath
  alias ServiceRadar.NetworkConfig.Orchestrator.TargetTransportValidator, as: Validator
  alias ServiceRadar.NetworkConfig.Revision
  alias ServiceRadar.NetworkConfig.Script
  alias ServiceRadar.NetworkConfig.TransportResolver

  def compile_script_scope_targets(%Script{execution_kind: kind} = script, non_secret_vars)
      when kind in ["gnmi_set", "dual"] do
    GnmiCompiler.derive_rollback_targets(
      script.gnmi_operations || [],
      script.variables || [],
      non_secret_vars
    )
  end

  def compile_script_scope_targets(_script, _non_secret_vars), do: {:ok, []}

  def compile_diagnostic_scope_targets(%Diagnostic{execution_kind: kind} = diag, origin, inputs)
      when kind in ["gnmi_get", "dual"] do
    with {:ok, compiled} <-
           GnmiCompiler.compile_diagnostic_paths(
             origin,
             diag.gnmi_paths || [],
             diag.variables || [],
             inputs
           ) do
      {:ok, compiled.scope_paths}
    end
  end

  def compile_diagnostic_scope_targets(_diag, _origin, _inputs), do: {:ok, []}

  @spec expected_gnmi_operation(atom(), atom(), map()) :: String.t()
  def expected_gnmi_operation(_kind, _state, %{"reconciling_dispatch" => true}), do: "gnmi_get"
  def expected_gnmi_operation(_kind, :pre_backup, _meta), do: "gnmi_get"
  def expected_gnmi_operation(_kind, :post_backup, _meta), do: "gnmi_get"
  def expected_gnmi_operation(_kind, :rolling_back, %{"verify_rollback" => true}), do: "gnmi_get"
  def expected_gnmi_operation(_kind, :rolling_back, _meta), do: "gnmi_set"
  def expected_gnmi_operation(:backup, :executing, _meta), do: "gnmi_get"

  def expected_gnmi_operation(:diagnostic, :executing, %{"probe_capabilities" => true}),
    do: "gnmi_capabilities"

  def expected_gnmi_operation(:diagnostic, :executing, _meta), do: "gnmi_get"
  def expected_gnmi_operation(:script, :executing, _meta), do: "gnmi_set"
  def expected_gnmi_operation(:restore, :executing, _meta), do: "gnmi_set"

  @spec build_operation_payload(map(), map(), String.t(), map(), map(), map()) ::
          {:ok, map(), map(), map(), [map()]} | {:error, term()}
  def build_operation_payload(execution, target, op, secret_vars, creds, actor) do
    meta = execution.metadata || %{}
    encoding = meta["gnmi_encoding"] || "json_ietf"
    origin = GnmiPath.fetch_origin(meta, "gnmi_origin", "openconfig")

    with {:ok, tls_mode} <- resolve_tls_mode(meta["gnmi_tls_mode"], creds) do
      server_name = meta["gnmi_server_name"] || Map.get(creds, :tls_server_name)

      base = %{
        gnmi_encoding: encoding,
        gnmi_origin: origin,
        gnmi_tls_mode: tls_mode,
        gnmi_server_name: server_name
      }

      case {op, execution.kind, target.state} do
        {"gnmi_get", :diagnostic, :executing} ->
          build_gnmi_diagnostic_payload(execution, base, secret_vars)

        {"gnmi_get", _other, _} ->
          with {:ok, scope_payload} <- backup_scope_payload(execution, target, meta, origin) do
            {:ok, Map.merge(base, Map.put(scope_payload, :gnmi_data_type, "CONFIG")), %{}, %{},
             []}
          end

        {"gnmi_set", :script, :executing} ->
          build_gnmi_script_payload(execution, base, secret_vars)

        {"gnmi_set", _kind, state} when state == :rolling_back or execution.kind == :restore ->
          build_gnmi_rollback_payload(execution, target, base, actor)

        {"gnmi_capabilities", _, _} ->
          paths =
            case meta["gnmi_paths"] do
              [_ | _] = list -> list
              _ -> ["/"]
            end

          {:ok, Map.merge(base, %{gnmi_paths: paths, timeout_seconds: 30}), %{}, %{}, []}

        _ ->
          {:error, {:unsupported_gnmi_operation, op}}
      end
    end
  end

  @spec build_gnmi_secret_bundle(map(), map(), [map()]) :: map()
  def build_gnmi_secret_bundle(creds, runtime_secrets, sealed_gnmi_ops \\ []) do
    bundle = %{
      "username" => creds.username || "",
      "password" => creds.password || "",
      "private_key_pem" => creds.private_key_pem || "",
      "client_cert_pem" => Map.get(creds, :client_cert_pem) || "",
      "client_key_pem" => Map.get(creds, :client_key_pem) || "",
      "ca_cert_pem" => Map.get(creds, :ca_cert_pem) || "",
      "secret_variables" => runtime_secrets || %{}
    }

    if sealed_gnmi_ops == [],
      do: bundle,
      else: Map.put(bundle, "gnmi_operations", sealed_gnmi_ops)
  end

  @spec default_port_for(map(), map()) :: pos_integer()
  def default_port_for(execution, target) do
    get_in(target.metadata || %{}, ["resolved_port"]) ||
      get_in(execution.metadata || %{}, ["gnmi_port"]) ||
      TransportResolver.default_gnmi_port(target.vendor_syntax)
  end

  @spec resolve_template_rollback_paths(atom(), map(), map()) ::
          {:ok, [map()]} | {:error, term()}
  def resolve_template_rollback_paths(:script, meta, runtime_variables) do
    snap = Map.get(meta || %{}, "template_snapshot") || %{}
    ops = snap["gnmi_operations"] || []
    vars = snap["variables"] || []

    GnmiCompiler.derive_rollback_targets(ops, vars, runtime_variables || %{})
  end

  def resolve_template_rollback_paths(:restore, meta, _runtime_variables) do
    origin = GnmiPath.fetch_origin(meta || %{}, "gnmi_origin", "openconfig")

    case Map.get(meta || %{}, "scope_paths") do
      list when is_list(list) and list != [] ->
        {:ok, normalize_scope_paths(list, origin)}

      _ ->
        {:ok, [%{"origin" => origin, "path" => "/"}]}
    end
  end

  def resolve_template_rollback_paths(:backup, meta, _runtime_variables) do
    origin = GnmiPath.fetch_origin(meta || %{}, "gnmi_origin", "openconfig")
    paths = Map.get(meta || %{}, "gnmi_paths") || ["/"]
    {:ok, normalize_scope_paths(paths, origin)}
  end

  def resolve_template_rollback_paths(_kind, _meta, _runtime_variables), do: {:ok, []}

  defp build_gnmi_diagnostic_payload(execution, base, secret_vars) do
    case get_in(execution.metadata || %{}, ["template_snapshot"]) do
      %{"gnmi_paths" => paths} = snap when is_list(paths) and paths != [] ->
        origin = GnmiPath.fetch_origin(snap, "gnmi_origin", base.gnmi_origin)
        merged_vars = Map.merge(execution.runtime_variables || %{}, secret_vars || %{})

        with {:ok, compiled} <-
               GnmiCompiler.compile_diagnostic_paths(
                 origin,
                 paths,
                 snap["variables"] || [],
                 merged_vars
               ) do
          payload =
            Map.merge(base, %{
              gnmi_origin: compiled.origin,
              gnmi_paths: compiled.paths,
              gnmi_scope_paths: compiled.scope_paths,
              gnmi_data_type: snap["gnmi_data_type"] || "CONFIG",
              gnmi_encoding: snap["gnmi_encoding"] || base.gnmi_encoding,
              timeout_seconds: snap["timeout_seconds"] || 60
            })

          {:ok, payload, compiled.variables, compiled.secret_variables, []}
        end

      _ ->
        {:error, :missing_gnmi_diagnostic_paths}
    end
  end

  defp build_gnmi_script_payload(execution, base, secret_vars) do
    case get_in(execution.metadata || %{}, ["template_snapshot"]) do
      %{"gnmi_operations" => ops} = snap when is_list(ops) and ops != [] ->
        merged = Map.merge(execution.runtime_variables || %{}, secret_vars)

        case GnmiCompiler.compile_operations(ops, snap["variables"] || [], merged) do
          {:ok, compiled} ->
            payload =
              Map.merge(base, %{
                gnmi_encoding: "json_ietf",
                timeout_seconds: snap["timeout_seconds"] || 90
              })

            {:ok, payload, compiled.variables, compiled.secret_variables, compiled.operations}

          {:error, errs} ->
            {:error, errs}
        end

      _ ->
        {:error, :missing_gnmi_script_operations}
    end
  end

  defp build_gnmi_rollback_payload(execution, target, base, actor) do
    rev_id =
      if target.state == :rolling_back do
        target.pre_revision_id
      else
        execution.restore_revision_id
      end

    with true <- is_binary(rev_id) and rev_id != "",
         {:ok, %Revision{body: body, device_uid: rev_uid, scope_paths: rev_scopes} = rev} <-
           Revision.get_by_id(rev_id, actor: actor),
         :ok <- Validator.validate_restore_allowed(rev),
         true <- rev_uid == target.device_uid,
         {:ok, targets} <-
           rollback_targets_for(execution.kind, target, rev_scopes, base.gnmi_origin),
         {:ok, ops} <- GnmiCompiler.derive_rollback_operations(body, targets, base.gnmi_origin) do
      {:ok, Map.put(base, :gnmi_encoding, "json_ietf"), %{}, %{}, ops}
    else
      false -> {:error, :missing_or_mismatched_restore_revision}
      {:error, reason} -> {:error, reason}
    end
  end

  defp rollback_targets_for(:script, target, _rev_scopes, default_origin) do
    case target.rollback_paths do
      list when is_list(list) and list != [] ->
        {:ok, normalize_scope_paths(list, default_origin)}

      _ ->
        {:error, :missing_gnmi_rollback_paths}
    end
  end

  defp rollback_targets_for(_other, target, rev_scopes, default_origin) do
    cond do
      is_list(target.rollback_paths) and target.rollback_paths != [] ->
        {:ok, normalize_scope_paths(target.rollback_paths, default_origin)}

      is_list(rev_scopes) and rev_scopes != [] ->
        {:ok, normalize_scope_paths(rev_scopes, default_origin)}

      true ->
        {:ok, [%{"origin" => default_origin, "path" => "/"}]}
    end
  end

  defp backup_scope_payload(execution, target, meta, default_origin) do
    cond do
      is_list(target.rollback_paths) and target.rollback_paths != [] ->
        scopes = normalize_scope_paths(target.rollback_paths, default_origin)
        {:ok, %{gnmi_scope_paths: scopes, gnmi_paths: Enum.map(scopes, & &1["path"])}}

      execution.kind == :script ->
        {:error, :missing_gnmi_rollback_paths}

      is_list(meta["gnmi_paths"]) and meta["gnmi_paths"] != [] ->
        scopes = normalize_scope_paths(meta["gnmi_paths"], default_origin)
        {:ok, %{gnmi_scope_paths: scopes, gnmi_paths: Enum.map(scopes, & &1["path"])}}

      true ->
        {:ok,
         %{
           gnmi_scope_paths: [%{"origin" => default_origin, "path" => "/"}],
           gnmi_paths: ["/"]
         }}
    end
  end

  defp normalize_scope_paths(items, default_origin) do
    resolved_default = GnmiPath.resolve_origin(default_origin, "openconfig")

    items
    |> Enum.map(fn
      %{"path" => p} = m ->
        %{"origin" => GnmiPath.fetch_origin(m, "origin", resolved_default), "path" => p}

      %{path: p} = m ->
        %{"origin" => GnmiPath.fetch_origin(m, :origin, resolved_default), "path" => p}

      p when is_binary(p) ->
        %{"origin" => resolved_default, "path" => p}
    end)
    |> Enum.uniq()
  end

  defp resolve_tls_mode(mode, creds), do: GnmiCreds.resolve_tls_mode(mode, creds)
end
