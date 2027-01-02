defmodule ServiceRadar.NetworkConfig.Orchestrator.BackupResult do
  @moduledoc "Persists backup results and advances eligible pre-backup targets to execution."

  alias ServiceRadar.NetworkConfig.Ingest
  alias ServiceRadar.NetworkConfig.NcmExecutionTarget
  alias ServiceRadar.NetworkConfig.Orchestrator.TargetDispatcher
  alias ServiceRadar.NetworkConfig.Orchestrator.TargetLifecycle
  alias ServiceRadar.NetworkConfig.Revision

  def ingest(target, result, actor, opts) do
    body = Map.get(result, "body", "")

    if not is_binary(body) or body == "" do
      {:error, :empty_backup_body}
    else
      models =
        non_empty_list(
          Map.get(result, "yang_models"),
          get_in(target.metadata || %{}, ["yang_models"]) || []
        )

      scopes = non_empty_list(Map.get(result, "scope_paths"), target.rollback_paths || [])

      config_kind =
        get_in(target.metadata || %{}, ["config_kind"]) || Map.get(result, "config_kind") ||
          "running"

      attrs = %{
        device_uid: target.device_uid,
        source: "ncm-chasm",
        config_kind: config_kind,
        vendor_syntax: Map.get(result, "vendor_syntax"),
        transport_used: Map.get(result, "transport_used") || target.transport_used,
        config_format: Map.get(result, "config_format") || target.config_format || "cli_text",
        yang_models: models,
        scope_paths: scopes,
        return_id: target.return_id,
        execution_target_id: target.id,
        includes_implicit_defaults: Map.get(result, "includes_implicit_defaults") == true,
        body: body
      }

      ingest_opts =
        Keyword.merge(
          [actor: actor],
          Keyword.take(opts, [
            :parser,
            :projector,
            :evaluate_compliance?,
            :evaluate_ir?,
            :ir_projector
          ])
        )

      case Ingest.submit(attrs, ingest_opts) do
        {:ok, _status, %Revision{id: rev_id}} when is_binary(rev_id) -> {:ok, rev_id}
        {:ok, _status, %Revision{id: rev_id}, _facts} when is_binary(rev_id) -> {:ok, rev_id}
        {:error, reason} -> {:error, reason}
        other -> {:error, {:unexpected_ingest_result, other}}
      end
    end
  end

  defp non_empty_list([_ | _] = list, _fallback), do: list
  defp non_empty_list(_, fallback), do: fallback

  def advance_from_pre_backup(execution, target, rev_id, trace, next_meta, actor, opts) do
    if execution.state in [:cancelled, :failed, :completed] do
      NcmExecutionTarget.fail(
        target,
        %{
          pre_revision_id: rev_id,
          last_error: "execution #{execution.state}",
          redacted_trace: trace,
          metadata: next_meta
        },
        actor: actor
      )
    else
      case TargetLifecycle.validate_pre_backup_for_rollback(
             execution,
             target,
             rev_id,
             Keyword.put(opts, :actor, actor)
           ) do
        :ok ->
          next_return =
            TargetLifecycle.deterministic_return_id(
              target.execution_id,
              target.device_uid,
              :executing,
              1
            )

          op =
            TargetLifecycle.expected_operation_for(
              execution.kind,
              :executing,
              %{},
              target.transport_used
            )

          meta = TargetLifecycle.reset_phase_metadata(next_meta, op)

          attrs = %{
            pre_revision_id: rev_id,
            return_id: next_return,
            attempt_count: target.attempt_count + 1,
            next_run_at: DateTime.utc_now(),
            metadata: meta
          }

          with {:ok, updated} <- NcmExecutionTarget.begin_executing(target, attrs, actor: actor) do
            TargetDispatcher.maybe_dispatch_current_phase(execution, updated, opts)
          end

        {:error, {:rollback_ineligible, reason}} ->
          error_str = if is_atom(reason), do: Atom.to_string(reason), else: inspect(reason)

          TargetLifecycle.settle_and_finalize(execution.id, actor, fn ->
            NcmExecutionTarget.fail(
              target,
              %{
                pre_revision_id: rev_id,
                last_error: error_str,
                redacted_trace: trace,
                metadata: next_meta
              },
              actor: actor
            )
          end)

        {:error, reason} ->
          {:error, reason}
      end
    end
  end
end
