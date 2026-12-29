defmodule ServiceRadar.ClusterHealth.EdgePipeline do
  @moduledoc false

  alias ServiceRadar.Edge.ContractRegistryTransition
  alias ServiceRadar.Edge.PipelineReadiness
  alias ServiceRadar.Edge.PipelineStats

  @awaiting_roll_forward_reason "awaiting_roll_forward"
  @dlq_subject_class "edge_record_dlq"

  # Project one set of cluster replies into both roll-forward and dead-letter
  # summaries. Both counts have the same gaps when a node is unavailable.
  def summarize(results, transition_status, epochs_result, key_result, runtime_agents) do
    {snapshots, unreachable} = collect_snapshots(results)
    error = snapshot_error(snapshots, Enum.sort(unreachable))

    %{
      node: to_string(node()),
      issuer_key_present: match?({:ok, _}, key_result),
      epochs: pipeline_epochs(epochs_result),
      transition: transition_summary(transition_status),
      awaiting_roll_forward: roll_forward_counts(snapshots, error),
      dead_letters: dead_letter_counts(snapshots, error),
      spools: spool_summary(runtime_agents)
    }
  end

  defp pipeline_epochs({:ok, %{epochs: epochs, invalid: invalid}}) do
    by_state = Enum.group_by(epochs, & &1.state)

    %{
      active: epoch_number(by_state, :active),
      candidate: epoch_number(by_state, :candidate),
      draining: by_state |> Map.get(:draining, []) |> Enum.map(& &1.epoch) |> Enum.sort(),
      error: refused_epochs(invalid)
    }
  end

  defp pipeline_epochs({:error, reason}),
    do: %{active: nil, candidate: nil, draining: [], error: inspect(reason)}

  defp refused_epochs([]), do: nil

  defp refused_epochs(invalid) do
    Enum.map_join(invalid, "; ", fn %{epoch: epoch, state: state, reason: reason} ->
      "#{state} epoch #{epoch} refused: #{reason}"
    end)
  end

  defp epoch_number(by_state, state) do
    case Map.get(by_state, state, []) do
      [%{epoch: epoch} | _] -> epoch
      [] -> nil
    end
  end

  defp transition_summary(%{outcome: :no_candidate, evaluated_at: evaluated_at}),
    do: %{outcome: "no_candidate", evaluated_at: evaluated_at, epoch: nil, waiting_on: []}

  defp transition_summary(%{outcome: {:activated, epoch, _previous}, evaluated_at: evaluated_at}),
    do: %{outcome: "activated", evaluated_at: evaluated_at, epoch: epoch, waiting_on: []}

  defp transition_summary(%{outcome: {:waiting, epoch, blockers}, evaluated_at: evaluated_at}),
    do: %{
      outcome: "waiting",
      evaluated_at: evaluated_at,
      epoch: epoch,
      waiting_on: Enum.map(blockers, &ContractRegistryTransition.describe/1)
    }

  defp transition_summary(%{outcome: {:abandoned, epoch}, evaluated_at: evaluated_at}),
    do: %{outcome: "abandoned", evaluated_at: evaluated_at, epoch: epoch, waiting_on: []}

  defp transition_summary(%{outcome: {:error, reason}, evaluated_at: evaluated_at}),
    do: %{
      outcome: "error",
      evaluated_at: evaluated_at,
      epoch: nil,
      waiting_on: [],
      detail: inspect(reason)
    }

  defp transition_summary(_status),
    do: %{outcome: "unknown", evaluated_at: nil, epoch: nil, waiting_on: []}

  # A node that runs no stats table (or predates it) counts nothing; a node
  # that did not answer leaves the sums incomplete, which `error` says.
  defp roll_forward_counts(snapshots, error) do
    %{
      withheld_by_contract: withheld_by_contract(snapshots),
      dead_lettered_by_contract: dead_lettered_by_contract(snapshots),
      overflow: nil,
      nodes: snapshots |> Enum.map(& &1.node) |> Enum.sort(),
      error: error
    }
  end

  defp dead_letter_counts(snapshots, error) do
    %{
      held_messages: dlq_held_messages(snapshots),
      by_reason: dead_letters_by_reason(snapshots),
      error: error
    }
  end

  defp collect_snapshots(results) do
    Enum.reduce(results, {[], []}, fn
      {_node, {:ok, {:ok, snapshot}}}, {ok, bad} -> {[snapshot | ok], bad}
      {_node, {:ok, {:error, :unavailable}}}, acc -> acc
      {_node, {:error, {:exception, :undef, [{PipelineStats, _, _, _} | _]}}}, acc -> acc
      {node, _error}, {ok, bad} -> {ok, [to_string(node) | bad]}
    end)
  end

  defp dlq_held_messages(snapshots) do
    samples_by_stream =
      snapshots
      |> Enum.flat_map(&Map.get(&1, :consumers, []))
      |> Enum.filter(&(Map.get(&1, :subject_class) == @dlq_subject_class))
      |> Enum.group_by(&Map.get(&1, :stream))

    if map_size(samples_by_stream) == 0 do
      nil
    else
      samples_by_stream
      |> Map.values()
      |> Enum.reduce_while(0, fn samples, sum ->
        latest = Enum.max_by(samples, &Map.get(&1, :sampled_at_ms, 0))
        count = Map.get(latest, :stream_messages)

        if Map.get(latest, :poll_failed) != true and is_integer(count) do
          {:cont, sum + count}
        else
          {:halt, nil}
        end
      end)
    end
  end

  defp dead_letters_by_reason(snapshots) do
    snapshots
    |> Enum.flat_map(&Map.get(&1, :dead_letter_reasons, []))
    |> Enum.group_by(&{&1.contract, &1.reason}, & &1.count)
    |> Enum.map(fn {{contract, reason}, counts} ->
      %{contract: contract, reason: reason, count: Enum.sum(counts)}
    end)
    |> Enum.filter(&(&1.count > 0))
    |> Enum.sort_by(&{-&1.count, &1.contract, &1.reason})
  end

  defp spool_summary({:ok, agents}) when is_map(agents) do
    unhealthy_agents =
      agents
      |> Enum.flat_map(fn
        {agent_id, %{active: true, edge_record_spool: %{} = spool}} ->
          spool
          |> PipelineReadiness.spool_alert_conditions()
          |> Enum.map(fn %{reason: reason, detail: detail} ->
            %{
              agent_id: to_string(agent_id),
              reason: Atom.to_string(reason),
              detail: detail
            }
          end)

        _inactive_or_unreported ->
          []
      end)
      |> Enum.sort_by(&{&1.agent_id, &1.reason})

    %{unhealthy_agents: unhealthy_agents, error: nil}
  end

  defp spool_summary({:error, reason}), do: %{unhealthy_agents: [], error: inspect(reason)}

  defp spool_summary(_other), do: %{unhealthy_agents: [], error: "agent_runtime_unavailable"}

  defp withheld_by_contract(snapshots) do
    snapshots
    |> Enum.flat_map(& &1.contracts)
    |> Enum.group_by(& &1.contract, &Map.get(&1, :gateway_withheld, 0))
    |> Enum.map(fn {contract, counts} -> %{contract: contract, count: Enum.sum(counts)} end)
    |> Enum.filter(&(&1.count > 0))
    |> Enum.sort_by(& &1.contract)
  end

  defp dead_lettered_by_contract(snapshots) do
    snapshots
    |> Enum.flat_map(&Map.get(&1, :dead_letter_reasons, []))
    |> Enum.filter(&(&1.reason == @awaiting_roll_forward_reason))
    |> Enum.group_by(& &1.contract, & &1.count)
    |> Enum.map(fn {contract, counts} ->
      %{contract: contract, reason: @awaiting_roll_forward_reason, count: Enum.sum(counts)}
    end)
    |> Enum.sort_by(& &1.contract)
  end

  defp snapshot_error([], []), do: "no node reported pipeline stats"
  defp snapshot_error(_snapshots, []), do: nil

  defp snapshot_error(_snapshots, unreachable),
    do: "pipeline stats unavailable from: #{Enum.join(unreachable, ", ")}"
end
