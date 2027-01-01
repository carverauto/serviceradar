defmodule ServiceRadar.NetworkConfig.Orchestrator.ExecutionLauncher do
  @moduledoc """
  Validates, authorizes, snapshots approved templates, encrypts secret runtime
  variables, and atomically creates `NcmExecution` and `NcmExecutionTarget`
  rows.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.RBAC
  alias ServiceRadar.NetworkConfig.ChasmCompiler
  alias ServiceRadar.NetworkConfig.Checks.ExecutionKindPermission
  alias ServiceRadar.NetworkConfig.Diagnostic
  alias ServiceRadar.NetworkConfig.NcmExecution
  alias ServiceRadar.NetworkConfig.NcmExecutionTarget
  alias ServiceRadar.NetworkConfig.Revision
  alias ServiceRadar.NetworkConfig.Script
  alias ServiceRadar.Repo

  @valid_kinds [:script, :diagnostic, :backup, :restore]

  @doc """
  Validate, authorize, split & encrypt secret variables, and atomically create
  an `NcmExecution` plus its per-device `NcmExecutionTarget` rows.
  """
  @spec launch_execution(map(), [map()], keyword()) ::
          {:ok, NcmExecution.t(), [NcmExecutionTarget.t()]} | {:error, term()}
  def launch_execution(attrs, devices, opts \\ []) when is_map(attrs) and is_list(devices) do
    caller_actor = Keyword.get(opts, :actor, SystemActor.system(:ncm_orchestrator))
    system_actor = SystemActor.system(:ncm_orchestrator)

    with {:ok, kind} <- validate_kind(Map.get(attrs, :kind)),
         :ok <- authorize_launch(caller_actor, kind),
         {:ok, normalized_devices} <- validate_devices(devices, attrs),
         {:ok, validated} <-
           validate_kind_and_variables(kind, attrs, normalized_devices, system_actor),
         :ok <- authorize_rollback(caller_actor, validated.rollback_on_failure?),
         {:ok, canary_count, max_concurrency} <- validate_rollout_bounds(attrs) do
      approval_required? = validated.approval_required?
      rollback_on_failure? = validated.rollback_on_failure?

      encrypted_json =
        if map_size(validated.secret_variables) > 0,
          do: Jason.encode!(validated.secret_variables)

      initial_state = if approval_required?, do: :awaiting_approval, else: :pending

      create_attrs =
        attrs
        |> Map.drop([:approval_required, :variables, :config_kind])
        |> Map.put(:kind, kind)
        |> Map.put(:state, initial_state)
        |> maybe_normalize_vendor_attr()
        |> Map.put(:runtime_variables, validated.variables)
        |> Map.put(:secret_variables, encrypted_json)
        |> Map.put(:canary_count, canary_count)
        |> Map.put(:max_concurrency, max_concurrency)
        |> Map.put(:rollback_on_failure, rollback_on_failure?)
        |> Map.put(:metadata, Map.merge(Map.get(attrs, :metadata) || %{}, validated.metadata))

      case Repo.transaction(fn ->
             with {:ok, exec} <- NcmExecution.create(create_attrs, actor: caller_actor),
                  {:ok, exec} <- maybe_start_immediately(exec, approval_required?, caller_actor),
                  {:ok, targets} <-
                    create_targets(exec, normalized_devices, canary_count, system_actor) do
               {exec, targets}
             else
               {:error, reason} -> Repo.rollback(reason)
             end
           end) do
        {:ok, {execution, targets}} -> {:ok, execution, targets}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp validate_kind(kind) when kind in @valid_kinds, do: {:ok, kind}
  defp validate_kind(other), do: {:error, {:invalid_execution_kind, other}}

  defp authorize_launch(%{role: :system}, _kind), do: :ok

  defp authorize_launch(actor, kind) when is_map(actor) do
    case ExecutionKindPermission.permission_for_kind(kind) do
      nil ->
        {:error, :forbidden}

      perm ->
        if RBAC.has_permission?(actor, perm), do: :ok, else: {:error, :forbidden}
    end
  end

  defp authorize_launch(_, _), do: {:error, :forbidden}

  defp authorize_rollback(_actor, false), do: :ok
  defp authorize_rollback(%{role: :system}, true), do: :ok

  defp authorize_rollback(actor, true) when is_map(actor) do
    if RBAC.has_permission?(actor, "ncm.configs.restore"), do: :ok, else: {:error, :forbidden}
  end

  defp validate_devices([], _attrs), do: {:error, :no_targets}

  defp validate_devices(devices, attrs) do
    default_vendor = Map.get(attrs, :vendor_syntax)

    devices
    |> Enum.reduce_while({:ok, [], MapSet.new()}, fn dev, {:ok, acc, seen} ->
      uid = Map.get(dev, :device_uid) || Map.get(dev, "device_uid")
      host = Map.get(dev, :host) || Map.get(dev, "host")
      vendor = Map.get(dev, :vendor_syntax) || Map.get(dev, "vendor_syntax") || default_vendor

      cond do
        not is_binary(uid) or String.trim(uid) == "" ->
          {:halt, {:error, :invalid_target}}

        MapSet.member?(seen, uid) ->
          {:halt, {:error, {:duplicate_target, uid}}}

        not is_binary(host) or String.trim(host) == "" ->
          {:halt, {:error, {:missing_device_host, uid}}}

        not ChasmCompiler.supported_vendor?(vendor) ->
          {:halt, {:error, {:unsupported_vendor_syntax, vendor}}}

        true ->
          entry = %{
            device_uid: String.trim(uid),
            host: String.trim(host),
            vendor_syntax: String.downcase(String.trim(vendor)),
            agent_id: Map.get(dev, :agent_id) || Map.get(dev, "agent_id"),
            gateway_id: Map.get(dev, :gateway_id) || Map.get(dev, "gateway_id"),
            partition: Map.get(dev, :partition) || Map.get(dev, "partition"),
            pool_id: Map.get(dev, :pool_id) || Map.get(dev, "pool_id")
          }

          {:cont, {:ok, [entry | acc], MapSet.put(seen, uid)}}
      end
    end)
    |> case do
      {:ok, list, _seen} -> {:ok, Enum.reverse(list)}
      {:error, _} = err -> err
    end
  end

  defp validate_kind_and_variables(:backup, attrs, devices, _actor) do
    cfg_kind = get_in(attrs, [:metadata, "config_kind"]) || "running"

    with :ok <- reject_option_if_present(attrs, :rollback_on_failure, :backup),
         :ok <- reject_cross_kind_ids(attrs, :backup),
         :ok <- validate_targets_config_kind(devices, cfg_kind) do
      {:ok,
       %{
         variables: %{},
         secret_variables: %{},
         approval_required?: Map.get(attrs, :approval_required, false) == true,
         rollback_on_failure?: false,
         metadata: %{}
       }}
    end
  end

  defp validate_kind_and_variables(:restore, attrs, devices, actor) do
    rev_id = Map.get(attrs, :restore_revision_id)
    cfg_kind = get_in(attrs, [:metadata, "config_kind"]) || "running"

    with :ok <- reject_option_if_present(attrs, :rollback_on_failure, :restore),
         :ok <- reject_cross_kind_ids(attrs, :restore),
         true <- is_binary(rev_id) and rev_id != "",
         :ok <- validate_targets_config_kind(devices, cfg_kind),
         {:ok, %Revision{body: body, device_uid: rev_device_uid, vendor_syntax: rev_vendor}} <-
           Revision.get_by_id(rev_id, actor: actor),
         :ok <- validate_targets_restore_owner(devices, rev_device_uid, rev_vendor),
         :ok <- validate_targets_restore(devices, body) do
      {:ok,
       %{
         variables: %{},
         secret_variables: %{},
         approval_required?: Map.get(attrs, :approval_required, false) == true,
         rollback_on_failure?: false,
         metadata: %{}
       }}
    else
      false -> {:error, :missing_restore_revision_id}
      {:error, reason} -> {:error, reason}
    end
  end

  defp validate_kind_and_variables(:script, attrs, devices, actor) do
    script_id = Map.get(attrs, :script_id)
    inputs = Map.get(attrs, :variables) || %{}

    with :ok <- reject_config_kind_if_present(attrs, :script),
         :ok <- reject_cross_kind_ids(attrs, :script),
         true <- is_binary(script_id) and script_id != "",
         {:ok, %Script{} = script} <- Script.get_by_id(script_id, actor: actor),
         :ok <- validate_targets_match_syntaxes(devices, script.vendor_syntaxes),
         :ok <- ChasmCompiler.validate_template_references(script.cli_template, script.variables),
         {:ok, split} <- ChasmCompiler.validate_and_split_variables(script.variables, inputs) do
      approval? = script.approval_required or Map.get(attrs, :approval_required, false) == true

      rollback? =
        case Map.fetch(attrs, :rollback_on_failure) do
          {:ok, val} when is_boolean(val) -> val
          _ -> script.rollback_on_failure
        end

      with :ok <- validate_script_rollback(rollback?, script, devices) do
        normalized_syntaxes = ChasmCompiler.normalize_vendor_list(script.vendor_syntaxes || [])

        {:ok,
         %{
           variables: split.variables,
           secret_variables: split.secret_variables,
           approval_required?: approval?,
           rollback_on_failure?: rollback?,
           metadata: %{
             "pre_backup" => script.pre_backup,
             "post_backup" => script.post_backup,
             "timeout_seconds" => script.timeout_seconds,
             "template_snapshot" => %{
               "name" => script.name,
               "cli_template" => script.cli_template,
               "variables" => script.variables,
               "vendor_syntaxes" => normalized_syntaxes,
               "timeout_seconds" => script.timeout_seconds
             }
           }
         }}
      end
    else
      false -> {:error, :missing_script_id}
      {:error, reason} -> {:error, reason}
    end
  end

  defp validate_kind_and_variables(:diagnostic, attrs, devices, actor) do
    diag_id = Map.get(attrs, :diagnostic_id)
    inputs = Map.get(attrs, :variables) || %{}

    with :ok <- reject_config_kind_if_present(attrs, :diagnostic),
         :ok <- reject_cross_kind_ids(attrs, :diagnostic),
         :ok <- reject_option_if_present(attrs, :approval_required, :diagnostic),
         :ok <- reject_option_if_present(attrs, :rollback_on_failure, :diagnostic),
         true <- is_binary(diag_id) and diag_id != "",
         {:ok, %Diagnostic{} = diag} <- Diagnostic.get_by_id(diag_id, actor: actor),
         :ok <- validate_targets_match_syntaxes(devices, diag.vendor_syntaxes),
         :ok <- ChasmCompiler.validate_template_references(diag.cli_template, diag.variables),
         {:ok, split} <- ChasmCompiler.validate_and_split_variables(diag.variables, inputs),
         :ok <- validate_diagnostic_for_devices(diag, devices, inputs) do
      normalized_syntaxes = ChasmCompiler.normalize_vendor_list(diag.vendor_syntaxes || [])

      {:ok,
       %{
         variables: split.variables,
         secret_variables: split.secret_variables,
         approval_required?: false,
         rollback_on_failure?: false,
         metadata: %{
           "timeout_seconds" => diag.timeout_seconds,
           "template_snapshot" => %{
             "name" => diag.name,
             "cli_template" => diag.cli_template,
             "variables" => diag.variables,
             "vendor_syntaxes" => normalized_syntaxes,
             "timeout_seconds" => diag.timeout_seconds
           }
         }
       }}
    else
      false -> {:error, :missing_diagnostic_id}
      {:error, reason} -> {:error, reason}
    end
  end

  defp reject_config_kind_if_present(attrs, kind) do
    raw = Map.get(attrs, :config_kind) || get_in(attrs, [:metadata, "config_kind"])

    if is_nil(raw),
      do: :ok,
      else: {:error, {:unsupported_option_for_kind, kind, :config_kind}}
  end

  defp reject_option_if_present(attrs, key, kind) do
    if is_nil(Map.get(attrs, key)),
      do: :ok,
      else: {:error, {:unsupported_option_for_kind, kind, key}}
  end

  @doc "Reject template or restore IDs that do not belong to `kind`."
  @spec reject_cross_kind_ids(map(), atom()) ::
          :ok | {:error, {:unsupported_option_for_kind, atom(), atom()}}
  def reject_cross_kind_ids(attrs, kind) when is_map(attrs) do
    forbidden =
      case kind do
        :backup -> [:script_id, :diagnostic_id, :restore_revision_id]
        :restore -> [:script_id, :diagnostic_id]
        :script -> [:diagnostic_id, :restore_revision_id]
        :diagnostic -> [:script_id, :restore_revision_id]
        _ -> []
      end

    Enum.reduce_while(forbidden, :ok, fn key, :ok ->
      case Map.get(attrs, key) do
        nil -> {:cont, :ok}
        "" -> {:cont, :ok}
        _present -> {:halt, {:error, {:unsupported_option_for_kind, kind, key}}}
      end
    end)
  end

  defp maybe_normalize_vendor_attr(attrs) do
    case Map.get(attrs, :vendor_syntax) do
      v when is_binary(v) -> Map.put(attrs, :vendor_syntax, ChasmCompiler.normalize_vendor(v))
      _ -> attrs
    end
  end

  defp validate_targets_restore_owner(devices, rev_device_uid, rev_vendor) do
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

  defp validate_script_rollback(false, _script, _devices), do: :ok

  defp validate_script_rollback(true, %Script{pre_backup: false}, _devices),
    do: {:error, :rollback_requires_pre_backup}

  defp validate_script_rollback(true, %Script{pre_backup: true}, devices) do
    Enum.reduce_while(devices, :ok, fn dev, :ok ->
      case ChasmCompiler.validate_restore_vendor(dev.vendor_syntax) do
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

  defp validate_targets_config_kind(devices, cfg_kind) do
    Enum.reduce_while(devices, :ok, fn dev, :ok ->
      case ChasmCompiler.validate_config_kind(dev.vendor_syntax, cfg_kind) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp validate_targets_match_syntaxes(devices, allowed_syntaxes) do
    normalized = ChasmCompiler.normalize_vendor_list(allowed_syntaxes || [])

    case Enum.find(devices, &(&1.vendor_syntax not in normalized)) do
      nil -> :ok
      bad -> {:error, {:vendor_not_supported_by_template, bad.vendor_syntax}}
    end
  end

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

  defp validate_rollout_bounds(attrs) do
    canary = Map.get(attrs, :canary_count, 1)
    max_conc = Map.get(attrs, :max_concurrency, 4)

    cond do
      not is_integer(canary) or canary < 0 ->
        {:error, :invalid_canary_count}

      not is_integer(max_conc) or max_conc < 1 or max_conc > 64 ->
        {:error, :invalid_max_concurrency}

      true ->
        {:ok, canary, max_conc}
    end
  end

  defp maybe_start_immediately(exec, true, _actor), do: {:ok, exec}

  defp maybe_start_immediately(exec, false, actor) do
    NcmExecution.start_execution(exec, %{}, actor: actor)
  end

  defp create_targets(execution, devices, canary_count, actor) do
    devices
    |> Enum.with_index()
    |> Enum.reduce_while([], fn {dev, idx}, acc ->
      meta =
        %{}
        |> maybe_put("agent_id", dev.agent_id)
        |> maybe_put("gateway_id", dev.gateway_id)
        |> maybe_put("partition", dev.partition)
        |> maybe_put("pool_id", Map.get(dev, :pool_id))

      attrs = %{
        execution_id: execution.id,
        device_uid: dev.device_uid,
        host: dev.host,
        vendor_syntax: dev.vendor_syntax,
        is_canary: idx < canary_count,
        next_run_at: DateTime.utc_now(),
        metadata: meta
      }

      case NcmExecutionTarget.create(attrs, actor: actor) do
        {:ok, target} -> {:cont, [target | acc]}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:error, reason} -> {:error, reason}
      list -> {:ok, Enum.reverse(list)}
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, val), do: Map.put(map, key, val)
end
