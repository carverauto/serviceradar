defmodule ServiceRadar.NetworkConfig.Orchestrator.GnmiReconcile do
  @moduledoc """
  gNMI-specific reconciliation, ambiguous mutation detection, capability-probe
  completion, and restored-revision equivalence helpers for `ResultReconciler`.
  """

  alias ServiceRadar.NetworkConfig.CapabilitiesProbe
  alias ServiceRadar.NetworkConfig.NcmExecutionTarget
  alias ServiceRadar.NetworkConfig.Orchestrator.TargetLifecycle
  alias ServiceRadar.NetworkConfig.Revision

  def revisions_match_restored?(a, b, _actor) when is_binary(a) and a == b, do: true

  def revisions_match_restored?(post_id, want_id, actor)
      when is_binary(post_id) and is_binary(want_id) do
    with {:ok, %Revision{} = post} <- Revision.get_by_id(post_id, actor: actor),
         {:ok, %Revision{} = want} <- Revision.get_by_id(want_id, actor: actor) do
      post.device_uid == want.device_uid and
        post.content_hash == want.content_hash and
        post.config_format == want.config_format and
        normalized_scopes(post.scope_paths) == normalized_scopes(want.scope_paths)
    else
      _ -> false
    end
  end

  def revisions_match_restored?(_, _, _), do: false

  def ambiguous_gnmi_mutation?(target, operation, err) do
    target.transport_used == "gnmi" and
      target.state in [:executing, :rolling_back] and
      operation == "gnmi_set" and
      is_binary(err) and
      (String.contains?(err, "ambiguous_set_outcome") or
         String.contains?(err, "interrupted_during_execution_ambiguous_outcome") or
         String.contains?(err, "journal_result_sidecar_missing"))
  end

  def finish_reconciliation_outcome(execution, target, rev_id, trace, actor) do
    attrs = %{
      reconciliation_snapshot_revision_id: rev_id,
      last_error: "dispatch_outcome_indeterminate",
      redacted_trace: trace
    }

    TargetLifecycle.settle_and_finalize(execution.id, actor, fn ->
      if target.state == :rolling_back,
        do: NcmExecutionTarget.mark_rollback_failed(target, attrs, actor: actor),
        else: NcmExecutionTarget.mark_indeterminate(target, attrs, actor: actor)
    end)
  end

  def finish_capabilities_probe(execution, target, result, body, trace, err, actor, opts) do
    with {:ok, _report} <-
           CapabilitiesProbe.record_relay_probe_result(target, result, actor, opts) do
      TargetLifecycle.settle_and_finalize(execution.id, actor, fn ->
        if Map.get(result, "status") == "succeeded" do
          NcmExecutionTarget.complete(
            target,
            %{output_body: body, redacted_trace: trace},
            actor: actor
          )
        else
          NcmExecutionTarget.fail(
            target,
            %{last_error: err || "probe_failed", redacted_trace: trace},
            actor: actor
          )
        end
      end)
    end
  end

  defp normalized_scopes(list) when is_list(list) do
    list
    |> Enum.map(fn
      %{"path" => p} = m -> {Map.get(m, "origin") || "", p}
      p when is_binary(p) -> {"", p}
      other -> other
    end)
    |> Enum.sort()
  end

  defp normalized_scopes(_), do: []
end
