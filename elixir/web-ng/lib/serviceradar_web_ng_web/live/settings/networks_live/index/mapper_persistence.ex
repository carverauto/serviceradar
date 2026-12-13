defmodule ServiceRadarWebNGWeb.Settings.NetworksLive.Index.MapperPersistence do
  @moduledoc false

  import ServiceRadarWebNGWeb.Settings.NetworksLive.Index.Data, only: [load_mapper_job: 2]

  alias ServiceRadar.Ash.NotificationQueue
  alias ServiceRadar.Credentials.NetworkCredentialSecret
  alias ServiceRadar.NetworkDiscovery.MapperJob
  alias ServiceRadar.NetworkDiscovery.MapperMikrotikController
  alias ServiceRadar.NetworkDiscovery.MapperSeed
  alias ServiceRadar.NetworkDiscovery.MapperTargets
  alias ServiceRadar.NetworkDiscovery.MapperUnifiController

  def save_mapper_job(job, job_params, seeds, unifi_params, mikrotik_params, scope) do
    {query, attrs} = Map.pop(job_params, "seed_query", MapperTargets.query(job))
    options = if job, do: job.options, else: %{}

    with {:ok, options} <- MapperTargets.put_query(options, query),
         :ok <- check_selection(job, attrs, options, seeds, scope),
         :ok <- validate_unifi_credential(job, unifi_params, scope) do
      params = Map.put(attrs, "options", MapperTargets.put_seed_order(options, seeds))

      # Publish the config change only when the job, seeds and controller
      # bindings can be read together. A failed edit keeps the prior inputs.
      NotificationQueue.transact(
        [MapperJob, MapperSeed, MapperUnifiController, MapperMikrotikController],
        fn ->
          with {:ok, saved} <- upsert_job_with_seeds(job, params, seeds, scope),
               :ok <- upsert_unifi_controller(saved, unifi_params, scope),
               :ok <- upsert_mikrotik_controller(saved, mikrotik_params, scope) do
            saved
          end
        end
      )
    end
  end

  defp check_selection(job, attrs, options, seeds, scope) do
    saved = job || %{id: nil, name: nil, partition: "default"}
    partition = String.trim(attrs["partition"] || saved.partition)
    submitted = %{id: saved.id, name: Map.get(attrs, "name", saved.name), options: options}

    if MapperTargets.dynamic?(submitted) do
      actor = Keyword.fetch!(Ash.Scope.to_opts(scope), :actor)

      with {:ok, _} <- MapperTargets.resolve_run(submitted, seeds, partition, actor: actor), do: :ok
    else
      :ok
    end
  end

  defp upsert_job_with_seeds(nil, params, seeds, scope) do
    with {:ok, saved} <- upsert_mapper_job(nil, params, scope),
         :ok <- reconcile_mapper_seeds(saved, seeds, scope) do
      {:ok, saved}
    end
  end

  # The job rejects removing its query without a usable manual seed, so the
  # submitted list has to be in place before the job is updated.
  defp upsert_job_with_seeds(job, params, seeds, scope) do
    with :ok <- reconcile_mapper_seeds(job, seeds, scope) do
      upsert_mapper_job(job, params, scope)
    end
  end

  defp validate_unifi_credential(
         %{unifi_controllers: [%{credential_secret_id: id} | _]},
         %{"credential_secret_id" => id},
         _scope
       ), do: :ok

  defp validate_unifi_credential(_, %{"credential_secret_id" => id}, scope) when is_binary(id) do
    case NetworkCredentialSecret.get_by_id(id, scope: scope) do
      {:ok, %{provider: "unifi", credential_kind: :api_token}} -> :ok
      _ -> {:error, "Choose an available UniFi Network API credential."}
    end
  end

  defp validate_unifi_credential(_, _, _), do: :ok

  def upsert_mapper_job(nil, params, scope) do
    MapperJob
    |> Ash.Changeset.for_create(:create, params)
    |> Ash.create(scope: scope)
  end

  def upsert_mapper_job(job, params, scope) do
    job
    |> Ash.Changeset.for_update(:update, params)
    |> Ash.update(scope: scope)
  end

  def reconcile_mapper_seeds(job, seeds, scope) do
    with {:ok, loaded} <- Ash.load(job, :seeds, scope: scope, reuse_values?: false),
         removed = Enum.reject(loaded.seeds, &(&1.seed in seeds)),
         :ok <- delete_seeds(removed, scope) do
      create_seeds(job, seeds -- Enum.map(loaded.seeds, & &1.seed), scope)
    end
  end

  defp delete_seeds(existing, scope) do
    Enum.reduce_while(existing, :ok, fn seed, _ ->
      case Ash.destroy(seed, scope: scope) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp create_seeds(job, seeds, scope) do
    Enum.reduce_while(seeds, :ok, fn seed, _acc ->
      case MapperSeed
           |> Ash.Changeset.for_create(:create, %{seed: seed, mapper_job_id: job.id})
           |> Ash.create(scope: scope) do
        {:ok, _} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  def upsert_unifi_controller(_job, params, _scope) when map_size(params) == 0, do: :ok

  def upsert_unifi_controller(job, params, scope) do
    base_url = params |> Map.get("base_url") |> to_string() |> String.trim()

    if base_url == "" do
      :ok
    else
      persist_unifi_controller(job, params, scope)
    end
  end

  def upsert_mikrotik_controller(_job, params, _scope) when map_size(params) == 0, do: :ok

  def upsert_mikrotik_controller(job, params, scope) do
    base_url = params |> Map.get("base_url") |> to_string() |> String.trim()

    if base_url == "" do
      :ok
    else
      persist_mikrotik_controller(job, params, scope)
    end
  end

  def fetch_mapper_job(scope, id) do
    case load_mapper_job(scope, id) do
      nil -> {:error, :not_found}
      job -> {:ok, job}
    end
  end

  def persist_unifi_controller(job, params, scope) do
    # Load the unifi_controllers relationship if not already loaded
    existing =
      case Ash.load(job, [:unifi_controllers], scope: scope) do
        {:ok, loaded} -> List.first(loaded.unifi_controllers || [])
        {:error, _} -> nil
      end

    result =
      case existing do
        nil ->
          create_params = Map.put(params, "mapper_job_id", job.id)

          MapperUnifiController
          |> Ash.Changeset.for_create(:create, create_params)
          |> Ash.create(scope: scope)

        controller ->
          # Don't include mapper_job_id in update - it's not accepted
          controller
          |> Ash.Changeset.for_update(:update, params)
          |> Ash.update(scope: scope)
      end

    case result do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  def persist_mikrotik_controller(job, params, scope) do
    existing =
      case Ash.load(job, [:mikrotik_controllers], scope: scope) do
        {:ok, loaded} -> List.first(loaded.mikrotik_controllers || [])
        {:error, _} -> nil
      end

    result =
      case existing do
        nil ->
          create_params = Map.put(params, "mapper_job_id", job.id)

          MapperMikrotikController
          |> Ash.Changeset.for_create(:create, create_params)
          |> Ash.create(scope: scope)

        controller ->
          controller
          |> Ash.Changeset.for_update(:update, params)
          |> Ash.update(scope: scope)
      end

    case result do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end
end
