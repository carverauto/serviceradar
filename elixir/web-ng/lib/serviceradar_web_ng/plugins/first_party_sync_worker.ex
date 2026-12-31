defmodule ServiceRadarWebNG.Plugins.FirstPartySyncWorker do
  @moduledoc """
  Periodically imports verified first-party Wasm plugin packages from GitHub Releases.
  """

  use Oban.Worker,
    queue: :web_maintenance,
    max_attempts: 3,
    unique: [period: :infinity, states: :incomplete]

  import Ecto.Query, only: [from: 2]

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Events.OcsfEventPublisher
  alias ServiceRadar.EventWriter.OCSF
  alias ServiceRadar.Jobs.SelfScheduling
  alias ServiceRadar.Observability.OutboundFeedPolicy
  alias ServiceRadar.Repo
  alias ServiceRadar.Security.RuntimeFeatureSettingsRuntime
  alias ServiceRadar.SweepJobs.ObanSupport
  alias ServiceRadarWebNG.Plugins.BulkImport
  alias ServiceRadarWebNG.Plugins.FirstPartyReleaseClient
  alias ServiceRadarWebNG.Plugins.ImportFailureMessages
  alias ServiceRadarWebNG.Plugins.Packages
  alias ServiceRadarWebNG.Plugins.Repositories

  require Logger

  @default_release_limit 10
  @default_reschedule_seconds 3_600
  @retry_backoff_seconds {120, 600, 1_800}
  @bootstrap_unique [period: :infinity, states: :incomplete]
  @bootstrap_states ["available", "scheduled", "executing", "retryable", "suspended"]
  @manual_unique [period: :infinity, states: :incomplete, keys: [:force]]

  @spec ensure_scheduled() :: {:ok, Oban.Job.t()} | {:ok, :already_scheduled} | {:error, term()}
  def ensure_scheduled do
    if ObanSupport.available?() do
      if check_existing_job() do
        {:ok, :already_scheduled}
      else
        %{} |> bootstrap_job(schedule_in: 60) |> ObanSupport.safe_insert()
      end
    else
      {:error, :oban_unavailable}
    end
  end

  @doc """
  Runs the first-party sync immediately when the deployed version changed.

  A new release's plugin index would otherwise wait for the next hourly tick.
  The run each repository last completed recorded the release tag it targeted
  (`last_sync_summary["release_tag"]`); when the deployed version differs from
  that on any enabled repository, enqueue a forced run now. No-op when the
  version is unknown or nothing changed.
  """
  @spec enqueue_if_version_changed() :: {:ok, Oban.Job.t()} | {:ok, :unchanged} | {:error, term()}
  def enqueue_if_version_changed do
    current = normalize_optional_string(System.get_env("SERVICERADAR_RELEASE_VERSION"))

    if is_nil(current) or not ObanSupport.available?() or not auto_sync_enabled?() do
      {:ok, :unchanged}
    else
      actor = SystemActor.system(:first_party_plugin_sync)

      stale? =
        [actor: actor]
        |> Repositories.list_enabled()
        |> Enum.any?(&repository_version_stale?(&1, current))

      if stale? do
        Logger.info("First-party plugin sync version changed to #{current}; syncing now")
        enqueue_now()
      else
        {:ok, :unchanged}
      end
    end
  end

  @doc """
  True when a repository's last completed run targeted a different release
  tag than `current` (including never having run).
  """
  @spec repository_version_stale?(map() | nil, String.t()) :: boolean()
  def repository_version_stale?(repository, current) when is_binary(current) do
    summary = Map.get(repository || %{}, :last_sync_summary) || %{}
    summary["release_tag"] != current
  end

  @doc """
  True when an unattended sync can skip querying GitHub for `repository`
  because its last run cleanly imported exactly `release_tag` and, for every
  release entry that run recorded, `BulkImport.action/2` against `index` (the
  packages stored now) would import nothing. A summary that records no entries,
  an entry without a bundle digest, entries from the recent-release fallback,
  or a release whose index lists an entry left out of import
  (`"complete_release"` not true) never allows the skip.
  """
  @spec repository_already_synced?(map() | nil, String.t() | nil, BulkImport.index()) :: boolean()
  def repository_already_synced?(repository, release_tag, index) when is_map(index) do
    case synced_release_entries(repository, release_tag) do
      {:ok, entries} -> Enum.all?(entries, &(BulkImport.action(index, &1) != :import))
      :error -> false
    end
  end

  def repository_already_synced?(_repository, _release_tag, _index), do: false

  @spec enqueue_now(keyword()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue_now(opts \\ []) do
    args =
      %{"force" => true}
      |> maybe_put("repo_url", Keyword.get(opts, :repo_url))
      |> maybe_put("release_tag", Keyword.get(opts, :release_tag))
      |> maybe_put("limit", Keyword.get(opts, :limit))

    args
    |> manual_job()
    |> ObanSupport.safe_insert()
  end

  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: attempt}) when is_integer(attempt) and attempt >= 1 do
    index = min(attempt - 1, tuple_size(@retry_backoff_seconds) - 1)
    elem(@retry_backoff_seconds, index)
  end

  def backoff(_job), do: elem(@retry_backoff_seconds, 0)

  @doc """
  True when a failed periodic attempt is the job's final Oban attempt and Oban
  will discard the job rather than retry it.
  """
  @spec terminal_attempt?(Oban.Job.t(), term()) :: boolean()
  def terminal_attempt?(%Oban.Job{attempt: attempt, max_attempts: max_attempts}, {:error, _reason})
      when is_integer(attempt) and attempt > 0 and is_integer(max_attempts) and max_attempts > 0 do
    attempt >= max_attempts
  end

  def terminal_attempt?(_job, _result), do: false

  # Downloads and verifies one package after the other.
  @impl Oban.Worker
  def timeout(_job), do: to_timeout(hour: 1)

  @impl Oban.Worker
  def perform(%Oban.Job{args: args} = job) do
    force? = Map.get(args || %{}, "force") == true

    result =
      if force? or auto_sync_enabled?() do
        run_sync(args || %{})
      else
        Logger.debug("First-party Wasm plugin sync skipped because auto-sync is disabled")
        :ok
      end

    if !force? and (result == :ok or terminal_attempt?(job, result)) do
      schedule_next()
    end

    result
  end

  defp run_sync(args) do
    actor = SystemActor.system(:first_party_plugin_sync)

    case target_repositories(args, actor) do
      [] ->
        Logger.info("Wasm plugin sync found no enabled repositories")
        :ok

      repositories ->
        # Each repository is synced independently on purpose. One unreachable
        # private source -- an expired token, a repo that moved -- must not stop
        # the others from importing, and before repositories were records there
        # was only one source so there was nothing to isolate.
        results = Enum.map(repositories, &sync_repository(&1, args, actor))

        aggregate_results(results)
    end
  end

  @doc """
  Folds per-repository sync outcomes into the Oban job result.

  Any failure a retry could still resolve (expired token, GitHub API rate
  limit, HTTP 5xx, invalid settings -- including atom reasons such as
  `:invalid_attributes`) fails the job as `:partial_plugin_sync_failure` so Oban retries, but only after every
  repository has had its turn. A failure that describes the published release
  itself -- an unpublished tag, or a release carrying no plugin index asset --
  reports identically on all three attempts, so the per-repository
  `last_sync_error` records why and the job succeeds, leaving the next attempt
  to the hourly successor.
  """
  @spec aggregate_results([:ok | {:error, term()}]) :: :ok | {:error, :partial_plugin_sync_failure}
  def aggregate_results(results) when is_list(results) do
    retryable? =
      Enum.any?(results, fn
        {:error, reason} -> not FirstPartyReleaseClient.permanent_failure?(reason)
        _ -> false
      end)

    if retryable?, do: {:error, :partial_plugin_sync_failure}, else: :ok
  end

  defp sync_repository(repository, args, actor) do
    force? = Map.get(args || %{}, "force") == true
    target_release_tag = release_tag(args)

    case not force? and repository_already_synced_for_release?(repository, target_release_tag, actor) do
      true ->
        Logger.debug("Skipping Wasm plugin sync for #{repository.repo_url}: release #{target_release_tag} already synced")

        :ok

      false ->
        do_sync_repository(repository, args, target_release_tag, actor)

      {:error, reason} ->
        Logger.warning("Wasm plugin sync could not read the stored packages for #{repository.repo_url}",
          reason: inspect(reason)
        )

        fail_repository(repository, reason, target_release_tag, actor)
    end
  end

  defp do_sync_repository(repository, args, target_release_tag, actor) do
    case Repositories.import_attrs(repository, actor: actor) do
      {:ok, import_attrs} ->
        opts =
          Keyword.put(
            [
              actor: actor,
              allow_release_fallback: true,
              repo_url: import_attrs["repo_url"],
              index_asset_name: import_attrs["index_asset_name"],
              github_token: import_attrs["github_token"],
              trusted_upload_signing_keys: import_attrs["trusted_upload_signing_keys"],
              limit: release_limit(args)
            ],
            :release_tag,
            target_release_tag
          )

        case Packages.sync_first_party_plugins(opts) do
          {:ok, summary} ->
            Logger.info(
              "Wasm plugin sync completed for #{repository.repo_url}: discovered=#{summary.discovered} " <>
                "import_ready=#{summary.import_ready} imported=#{summary.imported} skipped=#{summary.skipped} failed=#{length(summary.failed)}"
            )

            log_import_failures(summary.failed)

            run_summary = sync_summary(summary, target_release_tag, repository)

            record_success(repository, run_summary, actor)

            if summary.failed != [] do
              # A run whose discovery worked but whose imports failed is a
              # partial failure the hourly cadence would otherwise hide: the
              # per-plugin errors are in the summary, and one event makes the
              # run alertable.
              publish_sync_failed_event(repository, run_summary)
            end

            :ok

          {:error, reason} ->
            Logger.warning("Wasm plugin sync failed for #{repository.repo_url}", reason: inspect(reason))
            fail_repository(repository, reason, target_release_tag, actor)
        end

      {:error, reason} ->
        Logger.warning(
          "Wasm plugin sync could not resolve credentials for #{repository.repo_url}",
          reason: inspect(reason)
        )

        fail_repository(repository, reason, target_release_tag, actor)
    end
  end

  defp fail_repository(repository, reason, release_tag, actor) do
    run_summary = error_summary(reason, release_tag, repository)

    record_failure(repository, reason, run_summary, actor)
    publish_sync_failed_event(repository, run_summary)
    {:error, reason}
  end

  defp repository_already_synced_for_release?(repository, release_tag, actor) do
    with {:ok, entries} <- synced_release_entries(repository, release_tag),
         {:ok, index} <- BulkImport.index(entries, actor: actor) do
      repository_already_synced?(repository, release_tag, index)
    else
      :error -> false
      {:error, _reason} = error -> error
    end
  end

  defp synced_release_entries(repository, release_tag)
       when is_map(repository) and is_binary(release_tag) and release_tag != "" do
    summary = Map.get(repository, :last_sync_summary) || %{}

    if Map.get(repository, :builtin) == true and
         is_nil(Map.get(repository, :last_sync_error)) and
         summary["status"] == "success" and
         summary["release_tag"] == release_tag and
         summary["exact_release"] == true and
         summary["complete_release"] == true and
         summary_count(summary, "failed_count") == 0 do
      recorded_entries(summary["expected_packages"])
    else
      :error
    end
  end

  defp synced_release_entries(_repository, _release_tag), do: :error

  defp recorded_entries([_ | _] = packages) do
    entries = Enum.map(packages, &recorded_entry/1)
    if Enum.all?(entries, &is_map/1), do: {:ok, entries}, else: :error
  end

  defp recorded_entries(_packages), do: :error

  defp recorded_entry(%{
         "plugin_id" => plugin_id,
         "version" => version,
         "release_tag" => release_tag,
         "repo_url" => repo_url,
         "bundle_digest" => digest
       })
       when is_binary(plugin_id) and is_binary(version) and is_binary(digest) and digest != "" do
    %{plugin_id: plugin_id, version: version, release_tag: release_tag, repo_url: repo_url, bundle_digest: digest}
  end

  defp recorded_entry(_entry), do: nil

  defp summary_count(summary, key) when is_map(summary) do
    case Map.get(summary, key) do
      value when is_integer(value) and value >= 0 -> value
      _ -> 0
    end
  end

  # An explicit repo_url (from `enqueue_now/1`) still works: it selects one
  # repository rather than bypassing the registry, so a manual sync cannot pull
  # from a source nobody registered.
  defp target_repositories(args, actor) do
    case Map.get(args, "repo_url") do
      url when is_binary(url) and url != "" ->
        case Repositories.get_by_repo_url(url, actor: actor) do
          {:ok, repository} ->
            [repository]

          {:error, _reason} ->
            Logger.warning("Wasm plugin sync requested an unregistered repository: #{url}")
            []
        end

      _ ->
        Repositories.list_enabled(actor: actor)
    end
  end

  defp record_success(repository, summary, actor) do
    repository
    |> Ash.Changeset.for_update(:record_sync_success, %{last_sync_summary: summary}, actor: actor)
    |> Ash.update()
    |> log_stamp_failure(repository)
  end

  defp record_failure(repository, reason, summary, actor) do
    repository
    |> Ash.Changeset.for_update(
      :record_sync_error,
      %{
        last_sync_error: inspect(reason),
        last_sync_summary: summary
      },
      actor: actor
    )
    |> Ash.update()
    |> log_stamp_failure(repository)
  end

  # The run outcome the plugins page renders: counts, the first per-plugin
  # failure as operator text, and the release tag the run targeted (the
  # version-change trigger compares it with the deployed version). Public
  # because the stored map is a contract with the page that renders it.
  @doc """
  Builds the `last_sync_summary` map for a completed run.

  String-keyed (jsonb round-trip shape) so what the page reads after a reload
  is exactly what this builds.
  """
  @spec sync_summary(map(), String.t() | nil, map()) :: map()
  def sync_summary(summary, release_tag, repository) do
    %{
      "status" => if(summary.failed == [], do: "success", else: "partial"),
      "release_tag" => release_tag,
      "discovered" => summary.discovered,
      "imported" => summary.imported,
      "skipped" => summary.skipped,
      "kept_replaced" => Map.get(summary, :kept_replaced, 0),
      "kept_reviewed" => Map.get(summary, :kept_reviewed, 0),
      "kept_other_repository" => Map.get(summary, :kept_other_repository, 0),
      "skipped_other_repository" => Map.get(summary, :skipped_other_repository, 0),
      "failed_count" => length(summary.failed)
    }
    |> maybe_put("expected_packages", Map.get(summary, :expected_packages))
    |> Map.put("exact_release", Map.get(summary, :exact_release) == true)
    |> Map.put("complete_release", Map.get(summary, :complete_release) == true)
    |> Map.put("left_out_entries", Map.get(summary, :left_out, []))
    |> maybe_put_first_failure(summary)
    |> put_repository(repository)
  end

  @doc """
  Builds the `last_sync_summary` map for a run that failed before importing
  (discovery or credential resolution failed), with the mapped reason text.
  """
  @spec error_summary(term(), String.t() | nil, map()) :: map()
  def error_summary(reason, release_tag, repository) do
    put_repository(
      %{
        "status" => "failed",
        "release_tag" => release_tag,
        "discovered" => 0,
        "imported" => 0,
        "skipped" => 0,
        "failed_count" => 0,
        "error" => ImportFailureMessages.reason_to_text(reason)
      },
      repository
    )
  end

  defp maybe_put_first_failure(summary, %{failed: [_ | _] = failed}) do
    first = hd(failed)

    Map.put(summary, "first_error", %{
      "plugin_id" => Map.get(first, :plugin_id),
      "version" => Map.get(first, :version),
      "reason" => ImportFailureMessages.reason_to_text(Map.get(first, :error))
    })
  end

  defp maybe_put_first_failure(summary, _), do: summary

  defp put_repository(summary, repository) do
    Map.put(summary, "repo_url", repository.repo_url)
  end

  # A failed or partially-failed run is published as an internal integration
  # event on JetStream (stored by EventWriter like every event) so it can be
  # alerted on instead of living only in the worker log and a repository
  # attribute.
  defp publish_sync_failed_event(repository, summary) do
    attrs = sync_event_attrs(repository, summary)

    case OcsfEventPublisher.publish(attrs, family: :integration) do
      {:ok, _event} ->
        :ok

      {:error, reason} ->
        Logger.warning("Could not publish first-party plugin sync-failed event",
          repo_url: OutboundFeedPolicy.redact_url(repository.repo_url),
          reason: inspect(reason)
        )
    end
  end

  @doc """
  The JetStream event attrs for a failed or partially-failed run.

  `status_code` is `first_party_plugin_sync_failed`: the alerting key.
  """
  @spec sync_event_attrs(map(), map()) :: map()
  def sync_event_attrs(repository, summary) do
    severity_id = OCSF.severity_high()
    status_id = OCSF.status_failure()
    activity_id = OCSF.activity_log_update()

    %{
      class_uid: OCSF.class_event_log_activity(),
      category_uid: OCSF.category_system_activity(),
      type_uid: OCSF.type_uid(OCSF.class_event_log_activity(), activity_id),
      activity_id: activity_id,
      activity_name: OCSF.log_activity_name(activity_id),
      severity_id: severity_id,
      severity: OCSF.severity_name(severity_id),
      status_id: status_id,
      status: OCSF.status_name(status_id),
      status_code: "first_party_plugin_sync_failed",
      message: "First-party plugin sync failed: #{sync_event_message(summary)}",
      metadata: %{
        "repo_url" => repository.repo_url,
        "release_tag" => summary["release_tag"],
        "imported" => summary["imported"],
        "skipped" => summary["skipped"],
        "failed_count" => summary["failed_count"]
      }
    }
  end

  defp sync_event_message(%{"first_error" => %{"plugin_id" => plugin_id, "reason" => reason}})
       when is_binary(plugin_id) and is_binary(reason), do: "#{plugin_id}: #{reason}"

  defp sync_event_message(%{"error" => error}) when is_binary(error), do: error
  defp sync_event_message(_summary), do: "sync run failed"

  defp log_stamp_failure({:ok, _record}, _repository), do: :ok

  defp log_stamp_failure({:error, error}, repository) do
    Logger.warning("Could not stamp sync state on #{repository.repo_url}", reason: inspect(error))
    :ok
  end

  defp schedule_next do
    if auto_sync_enabled?() and ObanSupport.available?() do
      case SelfScheduling.insert_successor(__MODULE__, %{}, reschedule_seconds()) do
        {:ok, %Oban.Job{}} ->
          :ok

        {:error, reason} ->
          Logger.warning("Failed to schedule the next first-party Wasm plugin sync", reason: inspect(reason))
      end
    end

    :ok
  end

  defp check_existing_job do
    query =
      from(j in Oban.Job,
        where: j.worker == ^Oban.Worker.to_string(__MODULE__),
        where: j.state in ^@bootstrap_states,
        where: fragment("COALESCE(?->>'force', 'false') <> 'true'", j.args),
        limit: 1
      )

    Repo.exists?(query, prefix: ObanSupport.prefix())
  end

  defp auto_sync_enabled? do
    RuntimeFeatureSettingsRuntime.enabled?(:first_party_plugin_auto_sync)
  end

  defp release_tag(args) do
    normalize_optional_string(Map.get(args, "release_tag")) ||
      normalize_optional_string(Keyword.get(config(), :release_tag)) ||
      normalize_optional_string(System.get_env("SERVICERADAR_RELEASE_VERSION"))
  end

  defp release_limit(args) do
    args
    |> Map.get("limit")
    |> normalize_positive_integer(Keyword.get(config(), :sync_release_limit, @default_release_limit))
  end

  defp reschedule_seconds do
    config()
    |> Keyword.get(:sync_interval_seconds, @default_reschedule_seconds)
    |> normalize_positive_integer(@default_reschedule_seconds)
    |> max(300)
  end

  defp normalize_positive_integer(value, _default) when is_integer(value) and value > 0, do: value

  defp normalize_positive_integer(value, default) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {parsed, ""} when parsed > 0 -> parsed
      _ -> default
    end
  end

  defp normalize_positive_integer(_value, default), do: default

  defp normalize_optional_string(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_optional_string(_value), do: nil

  defp config do
    Application.get_env(:serviceradar_web_ng, :first_party_plugin_import, [])
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, _key, ""), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp bootstrap_job(args, opts), do: new(args, Keyword.put(opts, :unique, @bootstrap_unique))
  defp manual_job(args), do: new(args, unique: @manual_unique)

  defp log_import_failures(failures) do
    Enum.each(failures, fn failure ->
      plugin_id = Map.get(failure, :plugin_id)
      reason_text = ImportFailureMessages.reason_to_text(Map.get(failure, :error))

      Logger.warning("First-party Wasm plugin import failed for #{plugin_id}: #{reason_text}",
        plugin_id: plugin_id,
        version: Map.get(failure, :version),
        release_tag: Map.get(failure, :release_tag),
        reason: inspect(Map.get(failure, :error), limit: 20, printable_limit: 1_000)
      )
    end)
  end
end
