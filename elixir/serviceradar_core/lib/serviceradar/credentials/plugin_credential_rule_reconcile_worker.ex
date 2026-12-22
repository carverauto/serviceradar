defmodule ServiceRadar.Credentials.PluginCredentialRuleReconcileWorker do
  @moduledoc """
  Periodically materializes package-declared credential target policies.

  Every approved plugin package with a `target_policy` credential profile is
  discovered through the integration catalog. Adding a provider does not
  require a new worker or scheduler registration in core.
  """

  use Oban.Worker,
    queue: :integrations,
    max_attempts: 3,
    unique: [period: :infinity, states: :incomplete]

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Credentials.PluginAssignmentMaterializer
  alias ServiceRadar.Infrastructure.Agent
  alias ServiceRadar.Jobs.SelfScheduling
  alias ServiceRadar.SweepJobs.ObanSupport

  require Logger

  @default_reschedule_seconds 60

  @spec ensure_scheduled() :: {:ok, Oban.Job.t()} | {:ok, :already_scheduled} | {:error, term()}
  def ensure_scheduled do
    if ObanSupport.available?() do
      if scheduled?(),
        do: {:ok, :already_scheduled},
        else: %{} |> new() |> ObanSupport.safe_insert()
    else
      {:error, :oban_unavailable}
    end
  end

  @doc """
  Enqueues an immediate credential-rule reconciliation run, pulling forward an
  already-scheduled future run when one exists.

  Uniqueness spans only `scheduled` jobs, so a run that is already executing
  (and may have scanned agents before the caller's writes committed) does not
  absorb the request: a pending successor is inserted alongside it.
  """
  @spec enqueue_immediate() :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue_immediate do
    if ObanSupport.available?() do
      %{}
      |> new(
        scheduled_at: DateTime.utc_now(),
        unique: Keyword.put(SelfScheduling.successor_unique(), :period, :infinity),
        replace: [scheduled: [:scheduled_at]]
      )
      |> ObanSupport.safe_insert()
      |> case do
        {:ok, %Oban.Job{conflict?: true, state: state}} when state != "scheduled" ->
          {:error, {:unique_conflict, state}}

        result ->
          result
      end
    else
      {:error, :oban_unavailable}
    end
  end

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    actor = SystemActor.system(:plugin_credential_rule_reconcile_worker)

    case load_connected_agents(actor) do
      {:ok, agents} ->
        summary = reconcile_agents(agents, actor: actor)

        Logger.info("Reconciled plugin credential rules: #{format_summary(summary)}",
          summary: inspect(summary)
        )

        schedule_next()
        :ok

      {:error, reason} ->
        Logger.warning("Failed to load agents for plugin credential reconciliation",
          reason: inspect(reason)
        )

        schedule_next()
        {:error, reason}
    end
  end

  @doc false
  @spec reconcile_agents([map()], keyword()) :: map()
  def reconcile_agents(agents, opts \\ []) when is_list(agents) do
    materializer = Keyword.get(opts, :materializer, PluginAssignmentMaterializer)
    candidate_selection_cache = :ets.new(:plugin_credential_candidate_selection, [:set, :private])

    reconcile_opts =
      opts
      |> Keyword.put_new(:connected_agents, agents)
      |> Keyword.put(:candidate_selection_cache, candidate_selection_cache)

    try do
      reconcile_each_agent(agents, materializer, reconcile_opts)
    after
      :ets.delete(candidate_selection_cache)
    end
  end

  defp reconcile_each_agent(agents, materializer, reconcile_opts) do
    Enum.reduce(agents, empty_summary(), fn agent, acc ->
      case agent_uid(agent) do
        nil ->
          %{acc | skipped_agents: acc.skipped_agents + 1}

        uid ->
          case materializer.reconcile_all_for_agent(uid, reconcile_opts) do
            {:ok, summary} ->
              acc
              |> Map.update!(:agents, &(&1 + 1))
              |> merge_summary(summary)

            {:error, reason} ->
              # In the message: the console formatter prints no call-site metadata.
              Logger.warning(
                "Failed to reconcile plugin credential rules for agent " <>
                  "agent_uid=#{uid} reason=#{inspect(reason)}"
              )

              %{acc | failed_agents: acc.failed_agents + 1}
          end
      end
    end)
  end

  defp load_connected_agents(actor) do
    Agent
    |> Ash.Query.for_read(:connected, %{}, actor: actor)
    |> Ash.read(actor: actor)
  end

  defp scheduled? do
    import Ecto.Query

    query =
      from(j in Oban.Job,
        where: j.worker == ^Oban.Worker.to_string(__MODULE__),
        where: j.state in ["available", "scheduled", "executing", "retryable"],
        limit: 1
      )

    ServiceRadar.Repo.exists?(query, prefix: ObanSupport.prefix())
  end

  defp schedule_next do
    seconds =
      Application.get_env(
        :serviceradar_core,
        :plugin_credential_rule_reconcile_interval_seconds,
        @default_reschedule_seconds
      )

    _ =
      ObanSupport.safe_insert(
        SelfScheduling.successor_changeset(__MODULE__, %{}, max(seconds, 10))
      )

    :ok
  end

  defp agent_uid(agent) when is_map(agent) do
    case Map.get(agent, :uid) || Map.get(agent, "uid") do
      value when is_binary(value) and value != "" -> value
      _ -> nil
    end
  end

  defp agent_uid(_agent), do: nil

  defp empty_summary do
    %{
      agents: 0,
      failed_agents: 0,
      skipped_agents: 0,
      rules: 0,
      resolved_inputs: 0,
      desired_assignments: 0,
      upserted: 0,
      unchanged: 0,
      disabled: 0,
      skips: %{}
    }
  end

  defp merge_summary(acc, summary) do
    %{
      acc
      | rules: acc.rules + Map.get(summary, :rules, 0),
        resolved_inputs: acc.resolved_inputs + Map.get(summary, :resolved_inputs, 0),
        desired_assignments: acc.desired_assignments + Map.get(summary, :desired_assignments, 0),
        upserted: acc.upserted + Map.get(summary, :upserted, 0),
        unchanged: acc.unchanged + Map.get(summary, :unchanged, 0),
        disabled: acc.disabled + Map.get(summary, :disabled, 0),
        skips: merge_skips(acc.skips, Map.get(summary, :skips, %{}))
    }
  end

  defp merge_skips(left, right) when is_map(left) and is_map(right) do
    Map.merge(left, right, fn _reason, a, b -> a + b end)
  end

  defp format_summary(summary) do
    skips =
      summary
      |> Map.get(:skips, %{})
      |> Enum.sort()
      |> Enum.map_join(",", fn {reason, count} -> "#{inspect(reason)}=#{count}" end)

    base =
      "agents=#{summary.agents} failed_agents=#{summary.failed_agents} " <>
        "skipped_agents=#{summary.skipped_agents} rules_matched=#{summary.rules} " <>
        "targets_resolved=#{summary.resolved_inputs} desired=#{summary.desired_assignments} " <>
        "written=#{summary.upserted} unchanged=#{summary.unchanged} disabled=#{summary.disabled}"

    if skips == "", do: base, else: base <> " skips[#{skips}]"
  end
end
