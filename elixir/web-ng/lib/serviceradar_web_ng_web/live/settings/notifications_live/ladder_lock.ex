defmodule ServiceRadarWebNGWeb.Settings.NotificationsLive.LadderLock do
  @moduledoc """
  The one serialization point for writers of an escalation policy's steps.

  Every writer - the JSON API's step create, update, delete and reorder, and
  the LiveView's wholesale ladder replacement - takes the policy row `FOR UPDATE`
  and reads the current steps inside the same transaction before validating and
  writing, so no writer acts on a ladder another writer is halfway through
  changing.
  """

  alias ServiceRadar.Notifications.NotificationEscalationPolicy
  alias ServiceRadar.Notifications.NotificationEscalationStep
  alias ServiceRadar.Repo
  alias ServiceRadarWebNG.ConfigurationRequest

  require Ash.Query

  @doc """
  Runs `fun` with the policy's current steps while holding the policy row lock.

  `fun` returns `{:ok, result}`, `{:error, reason}` or `{:error, tag, message}`;
  either error rolls the whole transaction back and is returned unchanged.
  """
  @spec run(term(), term(), ([struct()] -> {:ok, term()} | {:error, term()} | {:error, atom(), String.t()})) ::
          {:ok, term()} | {:error, term()} | {:error, atom(), String.t()}
  def run(scope, policy_id, fun) when is_function(fun, 1) do
    fn ->
      with {:ok, _policy} <- lock_policy(scope, policy_id),
           {:ok, steps} <- list_steps(scope, policy_id),
           {:ok, result} <- fun.(steps) do
        result
      else
        {:error, tag, message} -> Repo.rollback({:rejected, tag, message})
        {:error, reason} -> Repo.rollback(reason)
      end
    end
    |> Repo.transaction()
    |> case do
      {:ok, result} -> {:ok, result}
      {:error, {:rejected, tag, message}} -> {:error, tag, message}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Steps fire by absolute delay, so a ladder's `delay_seconds` in step order must
  never decrease.
  """
  @spec ensure_monotonic_delays([integer()]) :: :ok | {:error, :non_monotonic_delay, String.t()}
  def ensure_monotonic_delays(delays) do
    if delays == Enum.sort(delays) do
      :ok
    else
      {:error, :non_monotonic_delay,
       "escalation step delay_seconds must not decrease as step_number increases, because steps fire by absolute delay"}
    end
  end

  @doc "The policy's steps in ladder order, with their channel attachments."
  @spec list_steps(term(), term()) :: {:ok, [struct()]} | {:error, term()}
  def list_steps(scope, policy_id) do
    NotificationEscalationStep
    |> Ash.Query.for_read(:for_policy, %{policy_id: policy_id}, scope: scope)
    |> Ash.Query.load([:step_channels])
    |> Ash.read(scope: scope)
  end

  defp lock_policy(scope, policy_id) do
    NotificationEscalationPolicy
    |> Ash.Query.for_read(:read, %{}, scope: scope)
    |> Ash.Query.filter(id == ^policy_id)
    |> Ash.Query.lock(:for_update)
    |> Ash.read_one(scope: scope)
    |> ConfigurationRequest.require_record()
  end
end
