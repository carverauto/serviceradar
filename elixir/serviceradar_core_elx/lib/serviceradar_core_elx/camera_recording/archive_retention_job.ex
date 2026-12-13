defmodule ServiceRadarCoreElx.CameraRecording.ArchiveRetentionJob do
  @moduledoc """
  Deletes archive copies of recordings once they are older than the configured
  object retention, or the oldest ones when the archive reaches its space limit
  (design `C3`, `C3a`, `C6`, `C7`).

  One pass runs every five minutes on the `nvr_archive` queue. It first finishes
  entries an earlier pass left in `:deleting`, then takes due entries oldest
  first, then the oldest footage that has to go to bring usage back under the
  space limit. `ServiceRadar.Camera.ArchiveRetention` decides what is due and
  commits each state change, `ServiceRadar.Camera.ArchiveCapacity` decides what
  the space limit requires, and `ArchiveObjects` talks to the provider.

  For each entry the pass compares all objects with the receipt, commits the
  decision to delete after the hold check, deletes each object, and marks the
  copy `:deleted` only after confirming every object's absence with `HEAD`.
  A receipt mismatch during inspection marks the entry `:missing`. An absent
  object also marks it `:missing` before a deletion starts. A resumed deletion
  accepts objects already absent. Local retention still governs the local copy.

  Without a delete credential the pass deletes nothing. A batch with failures in
  which nothing was deleted ends the pass, so an unreachable provider or a key
  without delete permission costs one batch instead of the whole backlog.

  The recovery gate and the pass deadline are checked again before each entry,
  each decision and each `DELETE`. An entry cut off in between stays `:deleting`
  and the next pass resumes it.
  """

  # ServiceRadar runs OSS Oban (Oban.Engines.Basic), not Oban Pro.
  # credo:disable-for-next-line Jump.CredoChecks.UseObanProWorker
  use Oban.Worker,
    queue: :nvr_archive,
    max_attempts: 1,
    unique: [period: :infinity, states: :incomplete]

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Camera.ArchiveBinding
  alias ServiceRadar.Camera.ArchiveCapacity
  alias ServiceRadar.Camera.ArchiveCredentialResolver
  alias ServiceRadar.Camera.ArchiveRetention
  alias ServiceRadar.Camera.NVRArchiveReceipt
  alias ServiceRadar.Camera.RecordingArchiveSettings
  alias ServiceRadar.Events.OcsfEventPublisher
  alias ServiceRadar.HTTP.EgressProxy
  alias ServiceRadar.Storage.StorageEntitlements
  alias ServiceRadarCoreElx.CameraRecording.ArchiveObjects
  alias ServiceRadarRecordingControl.RecoveryGate

  require Ash.Query
  require Logger

  @system_actor SystemActor.system(:camera_archive_retention)
  @max_entries_per_pass 500
  @batch_size 20
  @concurrency 4
  @pass_budget_ms 240_000
  @telemetry_event [:serviceradar, :camera_recording, :archive_retention, :pass]
  @counters %{deleted: 0, skipped: 0, missing: 0, refused: 0, failed: 0}
  @overwritten %{overwritten: 0, overwritten_bytes: 0, overwrite_decisions: %{}}

  @type summary :: %{
          status: :ok | :skipped | :stalled,
          reason: atom() | nil,
          deleted: non_neg_integer(),
          skipped: non_neg_integer(),
          missing: non_neg_integer(),
          refused: non_neg_integer(),
          failed: non_neg_integer(),
          overwritten: non_neg_integer(),
          overwritten_bytes: non_neg_integer(),
          overwrite_decisions: %{map() => {pos_integer(), non_neg_integer()}}
        }

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    case run_pass() do
      {:ok, %{status: :stalled, reason: reason}} -> {:error, {:archive_retention_stalled, reason}}
      {:ok, _summary} -> :ok
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Runs one pass. `opts` replace the catalog and the loaders in tests.
  """
  @spec run_pass(keyword()) :: {:ok, summary()} | {:error, term()}
  def run_pass(opts \\ []) when is_list(opts) do
    with :ok <- check_recovery_gate(opts),
         {:ok, settings} <- load_settings(opts),
         {:ok, secret_id} <- delete_credential(settings),
         ctx = context(settings, secret_id, opts),
         {:ok, entries} <- select_entries(ctx) do
      summary = run_batches(entries, ctx)
      publish_overwritten(summary, ctx)
      finish(summary)
    else
      {:skip, reason} -> finish(empty_summary(:skipped, reason))
      {:error, _reason} = error -> error
    end
  end

  defp context(settings, secret_id, opts) do
    deadline = Keyword.get(opts, :deadline, System.monotonic_time(:millisecond) + @pass_budget_ms)

    %{
      catalog: Keyword.get(opts, :catalog, ArchiveRetention),
      capacity: Keyword.get(opts, :capacity, ArchiveCapacity),
      settings: settings,
      secret_id: secret_id,
      entitlement: Keyword.get_lazy(opts, :entitlement, &StorageEntitlements.effective_state/0),
      http: opts |> Keyword.get_lazy(:http, &http_config/0) |> Map.put(:deadline, deadline),
      now: Keyword.get(opts, :now, DateTime.utc_now()),
      deadline: deadline,
      opts: opts
    }
  end

  # Entries already being deleted may use at most half a pass, so a few that keep
  # failing cannot hold back the rest.
  defp select_entries(%{catalog: catalog, now: now} = ctx) do
    with {:ok, resumable} <- catalog.resumable_entries(now, div(@max_entries_per_pass, 2)),
         remaining = @max_entries_per_pass - length(resumable),
         {:ok, due} <- catalog.due_entries(ctx.settings, ctx.entitlement, now, remaining),
         selected = resumable ++ Enum.map(due, &elem(&1, 0)),
         {:ok, overwritten} <- select_overwritten(selected, ctx) do
      {:ok,
       Enum.map(resumable, &{:resume, &1}) ++
         Enum.map(due, fn {entry, days} -> {:start, {entry, expiry_attrs(days, ctx)}} end) ++
         Enum.map(overwritten, &{:start, {&1, overwrite_attrs(ctx)}})}
    end
  end

  # Expired copies go first. They are due anyway and free space too.
  defp select_overwritten(selected, _ctx) when length(selected) >= @max_entries_per_pass, do: {:ok, []}

  defp select_overwritten(selected, ctx) do
    ctx.capacity.overwritable_entries(
      ctx.settings,
      ctx.entitlement,
      ctx.now,
      selected,
      @max_entries_per_pass - length(selected)
    )
  end

  defp expiry_attrs(days, ctx) do
    %{
      reason: :object_retention,
      settings_revision: settings_revision(ctx.settings),
      effective_settings: %{"archive_retention_days" => days}
    }
  end

  defp overwrite_attrs(ctx) do
    budget = ctx.capacity.budget(ctx.settings, ctx.entitlement)

    %{
      reason: :object_capacity,
      settings_revision: budget.settings_revision,
      effective_settings: %{
        "capacity_policy" => Atom.to_string(budget.policy),
        "limit_bytes" => budget.limit_bytes,
        "high_water_percent" => budget.high_water_percent,
        "low_water_percent" => budget.low_water_percent
      }
    }
  end

  defp run_batches(entries, ctx) do
    start = {empty_summary(:ok, nil), %{}}

    entries
    |> Enum.chunk_every(@batch_size)
    |> Enum.reduce_while(start, &run_batch_within_budget(&1, &2, ctx))
    |> elem(0)
  end

  defp run_batch_within_budget(batch, {summary, providers}, ctx) do
    case check_pass_open(ctx) do
      :ok ->
        providers = load_providers(batch, providers, ctx)
        outcomes = run_batch(batch, providers, ctx)
        summary = Enum.reduce(outcomes, summary, &count/2)
        continue_unless_stalled(stall_reason(outcomes), summary, providers)

      {:skip, reason} ->
        {:halt, {%{summary | reason: reason}, providers}}
    end
  end

  defp check_pass_open(ctx) do
    if System.monotonic_time(:millisecond) >= ctx.deadline,
      do: {:skip, :pass_deadline},
      else: check_recovery_gate(ctx.opts)
  end

  defp empty_summary(status, reason) do
    @counters |> Map.merge(@overwritten) |> Map.merge(%{status: status, reason: reason})
  end

  defp count({:deleted, {%{reason: :object_capacity} = disposition, bytes}}, summary) do
    decision =
      disposition.effective_settings
      |> Map.take(["limit_bytes", "capacity_policy"])
      |> Map.put("settings_revision", disposition.settings_revision)

    %{
      summary
      | deleted: summary.deleted + 1,
        overwritten: summary.overwritten + 1,
        overwritten_bytes: summary.overwritten_bytes + bytes,
        overwrite_decisions:
          Map.update(summary.overwrite_decisions, decision, {1, bytes}, fn {copies, total} ->
            {copies + 1, total + bytes}
          end)
    }
  end

  defp count({kind, _detail}, summary), do: Map.update!(summary, kind, &(&1 + 1))

  defp continue_unless_stalled(nil, summary, providers), do: {:cont, {summary, providers}}

  defp continue_unless_stalled(reason, summary, providers),
    do: {:halt, {%{summary | status: :stalled, reason: reason}, providers}}

  defp run_batch(batch, providers, ctx) do
    receipts = load_receipts(batch, ctx.opts)

    batch
    |> Task.async_stream(&process(&1, receipts, providers, ctx),
      max_concurrency: @concurrency,
      ordered: false,
      timeout: :infinity
    )
    |> Enum.map(fn {:ok, outcome} -> outcome end)
  end

  # Entries that were skipped or went missing left the queue, so a batch of only
  # those does not stop the pass.
  defp stall_reason(outcomes) do
    if not List.keymember?(outcomes, :deleted, 0), do: Enum.find_value(outcomes, &failure_reason/1)
  end

  defp failure_reason({kind, reason}) when kind in [:refused, :failed], do: reason
  defp failure_reason(_outcome), do: nil

  defp process({mode, item}, receipts, providers, ctx) do
    entry = entry(item)

    with :ok <- check_pass_open(ctx),
         {:ok, provider} <- Map.fetch!(providers, entry.archive_binding_id),
         {:ok, objects} <- receipt_objects(entry, receipts, provider) do
      present = ArchiveObjects.inspect_all(ctx.http, provider, objects)
      process_inspected(mode, item, objects, present, provider, ctx)
    else
      {:skip, reason} -> {:skipped, reason}
      {:error, reason} -> unknown(mode, entry, reason, ctx)
    end
  end

  defp entry({entry, _attrs}), do: entry
  defp entry(entry), do: entry

  defp process_inspected(:start, {entry, _}, _objects, {:error, :object_changed}, _provider, ctx),
    do: missing(entry, nil, :object_changed, ctx)

  defp process_inspected(:start, {entry, _}, objects, {:ok, present}, _provider, ctx)
       when length(present) < length(objects), do: missing(entry, nil, :object_absent, ctx)

  defp process_inspected(:start, {entry, attrs}, objects, {:ok, present}, provider, ctx) do
    with :ok <- check_pass_open(ctx),
         {:ok, %{entry: entry, disposition: disposition}} <- ctx.catalog.begin(entry, attrs, DateTime.utc_now()) do
      remove(entry, disposition, objects, present, provider, ctx)
    else
      {:skip, reason} -> {:skipped, reason}
      {:error, reason} -> not_begun(reason)
    end
  end

  defp process_inspected(:resume, entry, objects, inspected, provider, ctx) do
    case {ctx.catalog.requested_disposition(entry), inspected} do
      {{:ok, disposition}, {:ok, present}} -> remove(entry, disposition, objects, present, provider, ctx)
      {{:ok, disposition}, {:error, :object_changed}} -> missing(entry, disposition, :object_changed, ctx)
      {{:ok, _disposition}, {:error, reason}} -> unknown(:resume, entry, reason, ctx)
      {{:error, reason}, _inspected} -> unknown(:resume, entry, reason, ctx)
    end
  end

  defp process_inspected(:start, {entry, _}, _objects, {:error, reason}, _provider, ctx),
    do: unknown(:start, entry, reason, ctx)

  # A hold was accepted, or the entry changed state, since it was selected.
  defp not_begun({:blocked_by_hold, _}), do: {:skipped, :no_longer_due}
  defp not_begun({:archive_copy_not_deletable, _}), do: {:skipped, :no_longer_due}
  defp not_begun(:quarantined_entry_pinned), do: {:skipped, :no_longer_due}
  defp not_begun(_reason), do: {:failed, :catalog_update_failed}

  defp remove(entry, disposition, objects, present, provider, ctx) do
    present
    |> Enum.with_index()
    |> Enum.reduce_while(:ok, fn {object, index}, :ok ->
      with :ok <- check_pass_open(ctx),
           :ok <- ArchiveObjects.delete(ctx.http, provider, object) do
        {:cont, :ok}
      else
        {:skip, reason} -> {:halt, {:skip, reason}}
        {:error, reason} -> {:halt, {:error, reason, index}}
      end
    end)
    |> case do
      :ok ->
        bytes = objects |> Enum.map(& &1.length) |> Enum.sum()

        entry
        |> ctx.catalog.complete(disposition, DateTime.utc_now())
        |> outcome(:deleted, {disposition, bytes})

      {:skip, reason} ->
        {:skipped, reason}

      {:error, :blocked_by_provider, index} ->
        intact? = index == 0 and length(present) == length(objects)

        entry
        |> ctx.catalog.refused(disposition, intact?: intact?, now: DateTime.utc_now())
        |> outcome(:refused, :blocked_by_provider)

      {:error, reason, _index} ->
        unknown(:resume, entry, reason, ctx)
    end
  end

  defp missing(entry, disposition, reason, ctx),
    do: entry |> ctx.catalog.missing(disposition, Atom.to_string(reason), DateTime.utc_now()) |> outcome(:missing)

  # The pass ended mid-way. Whatever state was committed stands.
  defp unknown(_mode, _entry, :pass_deadline, _ctx), do: {:skipped, :pass_deadline}

  # Nothing was deleted from an entry that is still `:verified`, so its state stands.
  defp unknown(:start, _entry, reason, _ctx), do: {:failed, error_atom(reason)}

  defp unknown(:resume, entry, reason, ctx) do
    class = error_atom(reason)
    entry |> ctx.catalog.failed(Atom.to_string(class), DateTime.utc_now()) |> outcome(:failed, class)
  end

  defp outcome(result, kind, reason \\ nil)
  defp outcome({:ok, _}, kind, reason), do: {kind, reason}
  defp outcome({:error, _}, _kind, _reason), do: {:failed, :catalog_update_failed}

  defp error_atom(reason) when is_atom(reason), do: reason
  defp error_atom(_reason), do: :delete_failed

  defp receipt_objects(entry, receipts, provider) do
    case Map.get(receipts, entry.nvr_archive_receipt_id) do
      %{archive_binding_id: id} = receipt when id == entry.archive_binding_id ->
        ArchiveObjects.from_receipt(receipt, provider.binding)

      _missing_or_other_binding ->
        {:error, :invalid_archive_receipt}
    end
  end

  defp load_receipts(batch, opts) do
    ids = batch |> Enum.map(fn {_, item} -> entry(item).nvr_archive_receipt_id end) |> Enum.reject(&is_nil/1)

    loader =
      Keyword.get(opts, :receipt_loader, fn ids ->
        NVRArchiveReceipt |> Ash.Query.filter(id in ^ids) |> Ash.read!(actor: @system_actor)
      end)

    ids |> loader.() |> Map.new(&{&1.id, &1})
  end

  # Each binding's credential is resolved once per pass.
  defp load_providers(batch, providers, ctx) do
    batch
    |> Enum.map(fn {_, item} -> entry(item).archive_binding_id end)
    |> Enum.uniq()
    |> Enum.reduce(providers, fn id, acc -> Map.put_new_lazy(acc, id, fn -> load_provider(id, ctx) end) end)
  end

  defp load_provider(nil, _ctx), do: {:error, :archive_binding_missing}

  defp load_provider(binding_id, ctx) do
    loader =
      Keyword.get(ctx.opts, :binding_loader, fn id ->
        Ash.get(ArchiveBinding, id, actor: @system_actor, not_found_error?: false)
      end)

    resolver = Keyword.get(ctx.opts, :credential_resolver, &ArchiveCredentialResolver.resolve_for_binding/3)

    with {:binding, {:ok, %{} = binding}} <- {:binding, loader.(binding_id)},
         {:credential, {:ok, credential}} <- {:credential, resolver.(binding, :retention, ctx.secret_id)} do
      {:ok,
       %{
         binding: binding,
         credential: credential,
         destination: %{
           "endpoint" => binding.endpoint,
           "region" => binding.region,
           "bucket" => binding.bucket
         }
       }}
    else
      {:binding, _} -> {:error, :archive_binding_missing}
      {:credential, _} -> {:error, :delete_credential_unavailable}
    end
  end

  defp delete_credential(%{retention_credential_secret_id: id}) when is_binary(id), do: {:ok, id}
  defp delete_credential(_settings), do: {:skip, :no_delete_credential}

  defp load_settings(opts) do
    case Keyword.fetch(opts, :settings) do
      {:ok, settings} -> {:ok, settings}
      :error -> RecordingArchiveSettings.get_settings(actor: @system_actor)
    end
  end

  # After a database restore the catalog can lack recent holds, so nothing is
  # deleted until recovery is finished. Deployments without an NVR have no gate.
  defp check_recovery_gate(opts) do
    configured = fn -> Application.get_env(:serviceradar_core, :nvr_recovery_gate) end

    case Keyword.get_lazy(opts, :recovery_gate, configured) do
      nil -> :ok
      gate -> with {:error, reason} <- RecoveryGate.check(gate), do: {:skip, reason}
    end
  end

  defp http_config do
    %{
      proxy: EgressProxy.from_env() || Application.get_env(:serviceradar_core, :egress_proxy),
      cacerts: :public_key.cacerts_get()
    }
  end

  defp settings_revision(%{updated_at: %DateTime{} = updated_at}), do: DateTime.to_iso8601(updated_at)
  defp settings_revision(_settings), do: "default"

  defp publish_overwritten(%{overwritten: 0}, _ctx), do: :ok

  defp publish_overwritten(summary, ctx) do
    publish = Keyword.get(ctx.opts, :publish_event, &OcsfEventPublisher.publish(&1, family: :camera))

    decisions =
      for {decision, {copies, bytes}} <- summary.overwrite_decisions,
          do: Map.merge(decision, %{"deleted_copies" => copies, "deleted_bytes" => bytes})

    event = %{
      time: ctx.now,
      class_uid: 1008,
      category_uid: 1,
      type_uid: 100_801,
      activity_id: 1,
      activity_name: "Create",
      severity_id: 1,
      severity: "Informational",
      message:
        "Overwrote #{summary.overwritten} of the oldest archived recordings to stay within the archive space limit",
      status_id: 1,
      status: "Success",
      status_code: "camera_archive_overwritten",
      metadata: %{
        "deleted_copies" => summary.overwritten,
        "deleted_bytes" => summary.overwritten_bytes,
        "decisions" => decisions
      },
      log_name: "camera.recording.archive",
      log_provider: "serviceradar.core",
      log_level: "info"
    }

    with {:error, reason} <- publish.(event) do
      Logger.error(
        "Archive retention overwrote #{summary.overwritten} archive copies but could not publish the event: " <>
          inspect(reason, limit: 8)
      )
    end
  end

  defp finish(summary) do
    :telemetry.execute(@telemetry_event, Map.take(summary, Map.keys(@counters)), %{
      status: summary.status,
      reason: summary.reason
    })

    cond do
      summary.status == :stalled ->
        Logger.warning("Archive retention stopped: nothing in a batch could be deleted (#{summary.reason})")

      summary.deleted + summary.missing + summary.refused + summary.failed > 0 ->
        Logger.info(
          "Archive retention deleted #{summary.deleted} archive copies, #{summary.overwritten} of them for space " <>
            "(missing #{summary.missing}, refused #{summary.refused}, failed #{summary.failed})"
        )

      true ->
        :ok
    end

    {:ok, summary}
  end
end
