defmodule ServiceRadar.NetworkDiscovery.Changes.NormalizeSeedQuery do
  @moduledoc """
  Normalizes a job's seed query and checks the settings and targets it saves.

  The editor stores manual seeds in the same transaction as the job. It passes
  the submitted list as `mapper_seeds` in the changeset context, so that the
  query is read once with the list that will be saved.

  These checks compare an update with the record it was built from. An update is
  refused when the stored settings or manual seeds have changed since then.
  """
  use Ash.Resource.Change

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.NetworkDiscovery.MapperJob
  alias ServiceRadar.NetworkDiscovery.MapperTargets

  require Ash.Query

  @changed "This job changed after it was opened. Reload it and make your changes again."
  @missing_seeds "Add a manual IP address or network, or keep the job disabled, before using it without an SRQL query."

  @impl true
  def change(%{action_type: :update} = changeset, _opts, context) do
    changeset
    |> normalize(context)
    |> Ash.Changeset.before_action(&check_stored_job/1)
  end

  def change(changeset, _opts, context), do: normalize(changeset, context)

  defp normalize(changeset, context) do
    options = Ash.Changeset.get_attribute(changeset, :options) || %{}
    interval = Ash.Changeset.get_attribute(changeset, :interval)

    case MapperTargets.put_query(options, MapperTargets.query(%{options: options})) do
      {:ok, %{"seed_query" => _} = normalized} ->
        changeset
        |> Ash.Changeset.change_attribute(:options, normalized)
        |> check_core_interval(interval)
        |> check_execution()
        |> check_selection(context)

      {:ok, normalized} ->
        changeset
        |> Ash.Changeset.change_attribute(:options, normalized)
        |> check_local_schedule(interval)

      {:error, message} ->
        Ash.Changeset.add_error(changeset, field: :options, message: message)
    end
  end

  defp check_selection(changeset, context) do
    if changeset.valid? and saves_selection?(changeset) do
      actor = context.actor || SystemActor.system(:mapper_seed_validation)
      partition = Ash.Changeset.get_attribute(changeset, :partition)

      job = %{
        id: changeset.data.id,
        name: Ash.Changeset.get_attribute(changeset, :name),
        options: Ash.Changeset.get_attribute(changeset, :options)
      }

      with {:ok, seeds} <- manual_seeds(changeset),
           {:ok, _} <- MapperTargets.resolve_run(job, seeds, partition, actor: actor) do
        changeset
      else
        {:error, message} -> reject(changeset, :options, message)
      end
    else
      changeset
    end
  end

  defp saves_selection?(%{context: %{mapper_seeds: _}}), do: true

  defp saves_selection?(%{action_type: :update, data: job} = changeset) do
    options = Ash.Changeset.get_attribute(changeset, :options)

    (Ash.Changeset.get_attribute(changeset, :enabled) and not job.enabled) or
      Ash.Changeset.get_attribute(changeset, :partition) != job.partition or
      Ash.Changeset.get_attribute(changeset, :name) != job.name or
      MapperTargets.query(%{options: options}) != MapperTargets.query(job)
  end

  defp saves_selection?(_changeset), do: true

  defp manual_seeds(%{context: %{mapper_seeds: seeds}}), do: {:ok, seeds}
  defp manual_seeds(%{action_type: :update, data: job}), do: stored_seeds(job)
  defp manual_seeds(_changeset), do: {:ok, []}

  defp stored_seeds(job) do
    actor = SystemActor.system(:mapper_seed_validation)

    case Ash.load(job, :seeds, actor: actor, reuse_values?: false) do
      {:ok, loaded} -> {:ok, MapperTargets.manual_seeds(loaded)}
      {:error, _} -> {:error, "Could not read this job's manual seeds. Retry the change."}
    end
  end

  # The collector rejects its whole configuration when an enabled job has no
  # seeds or a bad setting. Check a job when its local timer takes over.
  defp check_local_schedule(changeset, interval) do
    if starts_local_schedule?(changeset) do
      changeset
      |> check_local_interval(interval)
      |> check_execution()
    else
      changeset
    end
  end

  defp starts_local_schedule?(%{action_type: :update, data: job} = changeset) do
    options = Ash.Changeset.get_attribute(changeset, :options)

    Ash.Changeset.get_attribute(changeset, :enabled) and
      not MapperTargets.dynamic?(%{options: options}) and
      (not job.enabled or MapperTargets.dynamic?(job))
  end

  defp starts_local_schedule?(_changeset), do: false

  # The lock keeps the job unchanged until this update commits.
  defp check_stored_job(%{data: job} = changeset) do
    MapperJob
    |> Ash.Query.filter(id == ^job.id)
    |> Ash.Query.lock(:for_update)
    |> Ash.read_one(actor: SystemActor.system(:mapper_seed_validation))
    |> case do
      {:ok, nil} ->
        changeset

      {:ok, stored} ->
        with :ok <- check_unchanged(changeset, stored),
             :ok <- check_manual_seed(changeset) do
          changeset
        else
          {:error, message} -> reject(changeset, :options, message)
        end

      {:error, _} ->
        reject(changeset, :options, "Could not read this job. Retry the change.")
    end
  end

  defp check_unchanged(%{data: job} = changeset, stored) do
    if MapperTargets.settings(stored) == MapperTargets.settings(job),
      do: check_seeds_unchanged(changeset),
      else: {:error, @changed}
  end

  # Only the editor replaces the whole list, so only it can undo another edit.
  defp check_seeds_unchanged(%{context: %{mapper_seeds: _}, data: %{seeds: seeds} = job})
       when is_list(seeds) do
    with {:ok, stored} <- stored_seeds(job) do
      if Enum.sort(stored) == Enum.sort(MapperTargets.manual_seeds(job)),
        do: :ok,
        else: {:error, @changed}
    end
  end

  defp check_seeds_unchanged(_changeset), do: :ok

  defp check_manual_seed(changeset) do
    if starts_local_schedule?(changeset) do
      with {:ok, seeds} <- manual_seeds(changeset) do
        if Enum.any?(seeds, &MapperTargets.collector_seed?/1),
          do: :ok,
          else: {:error, @missing_seeds}
      end
    else
      :ok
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
