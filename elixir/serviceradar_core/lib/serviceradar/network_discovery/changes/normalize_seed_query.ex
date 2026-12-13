defmodule ServiceRadar.NetworkDiscovery.Changes.NormalizeSeedQuery do
  @moduledoc false
  use Ash.Resource.Change

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.NetworkDiscovery.MapperTargets

  @missing_seeds "Add a manual IP address or network, or keep the job disabled, before using it without an SRQL query."

  @impl true
  def change(changeset, _opts, _context) do
    options = Ash.Changeset.get_attribute(changeset, :options) || %{}
    interval = Ash.Changeset.get_attribute(changeset, :interval)

    case MapperTargets.put_query(options, MapperTargets.query(%{options: options})) do
      {:ok, %{"seed_query" => _} = normalized} ->
        changeset
        |> Ash.Changeset.change_attribute(:options, normalized)
        |> check_core_interval(interval)
        |> check_execution()

      {:ok, normalized} ->
        changeset
        |> Ash.Changeset.change_attribute(:options, normalized)
        |> check_local_schedule(interval)

      {:error, message} ->
        Ash.Changeset.add_error(changeset, field: :options, message: message)
    end
  end

  # The collector rejects its whole configuration when an enabled job has no
  # seeds or a bad setting. Check a job when its local timer takes over.
  defp check_local_schedule(changeset, interval) do
    if starts_local_schedule?(changeset) do
      changeset
      |> check_local_interval(interval)
      |> check_execution()
      |> Ash.Changeset.before_action(&require_manual_seed/1)
    else
      changeset
    end
  end

  defp starts_local_schedule?(%{action_type: :update, data: job} = changeset) do
    Ash.Changeset.get_attribute(changeset, :enabled) and
      (not job.enabled or MapperTargets.dynamic?(job))
  end

  defp starts_local_schedule?(_changeset), do: false

  defp require_manual_seed(changeset) do
    actor = SystemActor.system(:mapper_seed_validation)

    with {:ok, job} <- Ash.load(changeset.data, :seeds, actor: actor, reuse_values?: false),
         true <-
           job |> MapperTargets.manual_seeds() |> Enum.any?(&MapperTargets.collector_seed?/1) do
      changeset
    else
      false ->
        Ash.Changeset.add_error(changeset, field: :options, message: @missing_seeds)

      {:error, _} ->
        Ash.Changeset.add_error(changeset,
          field: :options,
          message: "Could not read this job's manual seeds. Retry the change."
        )
    end
  end

  defp check_core_interval(changeset, interval) do
    case MapperTargets.interval_seconds(interval) do
      {:ok, _} ->
        changeset

      :error ->
        reject(
          changeset,
          :interval,
          "Use a positive whole-second interval in hours, minutes or seconds, such as 15m or 24h."
        )
    end
  end

  defp check_local_interval(changeset, interval) do
    case MapperTargets.duration_ns(interval) do
      {:ok, ns} when ns > 0 -> changeset
      _ -> reject(changeset, :interval, "Use a positive interval such as 15m, 24h or 1500ms.")
    end
  end

  defp check_execution(changeset) do
    changeset
    |> check_timeout(Ash.Changeset.get_attribute(changeset, :timeout))
    |> check_count(:concurrency, "Concurrency cannot be negative.")
    |> check_count(:retries, "Retries cannot be negative.")
  end

  defp check_timeout(changeset, ""), do: changeset

  defp check_timeout(changeset, timeout) do
    case MapperTargets.duration_ns(timeout) do
      {:ok, _} -> changeset
      :error -> reject(changeset, :timeout, "Use a timeout such as 45s or 1m30s.")
    end
  end

  defp check_count(changeset, field, message) do
    case Ash.Changeset.get_attribute(changeset, field) do
      count when is_integer(count) and count < 0 -> reject(changeset, field, message)
      _ -> changeset
    end
  end

  defp reject(changeset, field, message) do
    Ash.Changeset.add_error(changeset, field: field, message: message)
  end
end
