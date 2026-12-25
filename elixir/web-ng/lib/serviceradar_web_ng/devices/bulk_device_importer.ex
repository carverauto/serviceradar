defmodule ServiceRadarWebNG.Devices.BulkDeviceImporter do
  @moduledoc """
  Chunked bulk device and camera import service shared by Web-NG LiveView,
  the bulk import Oban worker, and API workflows.

  Processes batches in bounded chunks (see `chunk_devices/2`), tracks progress,
  limits retained error messages, and supports dry-run validation. When
  reconciliation is enabled and at least one row was written, the importer
  requests one reconciliation after processing the final chunk.
  """

  use Boundary,
    top_level?: true,
    deps: [ServiceRadarWebNG, ServiceRadarWebNG.DeviceGroups, ServiceRadarWebNG.RBAC],
    exports: :all

  alias Ash.Error.Changes.InvalidAttribute
  alias Ash.Error.Changes.Required
  alias Ash.Error.Changes.StaleRecord
  alias Ash.Error.Invalid
  alias ServiceRadar.Credentials.PluginCredentialRuleReconcileWorker
  alias ServiceRadarWebNG.Devices.BulkDeviceImporter.Groups
  alias ServiceRadarWebNG.Devices.CredentialRuleMatchPreview
  alias ServiceRadarWebNG.Devices.ManualDeviceCreator

  require Logger

  @default_chunk_size 250
  @max_chunk_size 500
  @background_threshold 250
  @max_hostname_only_per_chunk 100
  @max_reported_errors 200
  @dns_max_concurrency 10
  @dns_timeout 2_000
  @mac_pattern ~r/^[0-9A-Fa-f]{2}([:-])[0-9A-Fa-f]{2}(?:\1[0-9A-Fa-f]{2}){4}$/

  @type progress :: %{
          status: :running,
          total: non_neg_integer(),
          processed: non_neg_integer(),
          created: non_neg_integer(),
          updated: non_neg_integer(),
          failed: non_neg_integer(),
          chunk_index: non_neg_integer(),
          total_chunks: non_neg_integer(),
          percent: non_neg_integer()
        }

  @type import_summary :: %{
          dry_run: boolean(),
          total: non_neg_integer(),
          processed: non_neg_integer(),
          valid: non_neg_integer(),
          invalid: non_neg_integer(),
          created: non_neg_integer(),
          updated: non_neg_integer(),
          failed: non_neg_integer(),
          chunks: non_neg_integer(),
          errors: [String.t()],
          warnings: [String.t()],
          group_errors: [String.t()],
          group_failed: non_neg_integer(),
          reconcile_enqueued: boolean(),
          persisted: [map()]
        }

  @spec default_chunk_size() :: pos_integer()
  def default_chunk_size, do: @default_chunk_size

  @spec max_chunk_size() :: pos_integer()
  def max_chunk_size, do: @max_chunk_size

  @spec background_threshold() :: pos_integer()
  def background_threshold, do: @background_threshold

  @spec max_hostname_only_per_chunk() :: pos_integer()
  def max_hostname_only_per_chunk, do: @max_hostname_only_per_chunk

  @spec max_reported_errors() :: pos_integer()
  def max_reported_errors, do: @max_reported_errors

  @doc """
  Splits a list of device maps into bounded chunks respecting both the row limit
  (`chunk_size`, clamped to `1..500`) and the hostname-only DNS resolution cap
  per chunk (`max_hostname_only_per_chunk`, default 100).
  """
  @spec chunk_devices([map()], keyword()) :: [[map()]]
  def chunk_devices(devices, opts \\ []) when is_list(devices) do
    chunk_size = clamp_chunk_size(Keyword.get(opts, :chunk_size, @default_chunk_size))
    max_hostname_only = Keyword.get(opts, :max_hostname_only_per_chunk, @max_hostname_only_per_chunk)

    {chunks_rev, current_rev, _current_len, _hostname_only} =
      Enum.reduce(devices, {[], [], 0, 0}, fn device, {chunks, current, len, host_only} ->
        needs_dns = hostname_only?(device)

        if len >= chunk_size or (needs_dns and host_only >= max_hostname_only) do
          next_host_only = if needs_dns, do: 1, else: 0
          {[Enum.reverse(current) | chunks], [device], 1, next_host_only}
        else
          next_host_only = if needs_dns, do: host_only + 1, else: host_only
          {chunks, [device | current], len + 1, next_host_only}
        end
      end)

    chunks_rev =
      case current_rev do
        [] -> chunks_rev
        non_empty -> [Enum.reverse(non_empty) | chunks_rev]
      end

    Enum.reverse(chunks_rev)
  end

  @doc """
  Validates a single normalized device row without writing to inventory.
  """
  @spec validate_row(map(), String.t()) :: {:ok, map()} | {:error, String.t()}
  def validate_row(device, default_partition \\ "default") when is_map(device) do
    normalized = normalize_row(device, default_partition)

    with :ok <- validate_address(normalized),
         :ok <- validate_ip(normalized),
         :ok <- validate_mac(normalized),
         :ok <- validate_partition(normalized) do
      {:ok, normalized}
    end
  end

  @doc """
  Processes a single chunk of devices, supporting dry-run validation or live
  upserts with bounded parallel DNS resolution for hostname-only rows.
  """
  @spec import_chunk(term(), [map()], keyword()) :: %{
          processed: non_neg_integer(),
          valid: non_neg_integer(),
          invalid: non_neg_integer(),
          created: non_neg_integer(),
          updated: non_neg_integer(),
          failed: non_neg_integer(),
          errors: [String.t()],
          warnings: [String.t()],
          group_errors: [String.t()],
          group_failed: non_neg_integer(),
          persisted: [map()]
        }
  def import_chunk(scope, devices, opts \\ []) when is_list(devices) do
    do_import_chunk(scope, devices, opts, Groups.index(scope, devices))
  end

  defp do_import_chunk(scope, devices, opts, index) do
    default_partition = ManualDeviceCreator.coerce_partition(Keyword.get(opts, :default_partition, "default"))
    dry_run? = Keyword.get(opts, :dry_run, false) == true

    {validated_rev, validation_errors_rev} =
      Enum.reduce(devices, {[], []}, fn device, {valid, errs} ->
        case validate_row(device, default_partition) do
          {:ok, normalized} -> {[normalized | valid], errs}
          {:error, message} -> {valid, [message | errs]}
        end
      end)

    validated = Enum.reverse(validated_rev)
    validation_errors = Enum.reverse(validation_errors_rev)

    if dry_run? do
      group_errors = Groups.process(scope, Enum.map(validated, &{&1, nil}), index, &row_label/1)

      %{
        processed: length(devices),
        valid: length(validated),
        invalid: length(validation_errors),
        created: 0,
        updated: 0,
        failed: length(validation_errors),
        errors: validation_errors,
        warnings: [],
        group_errors: group_errors,
        group_failed: length(group_errors),
        persisted: []
      }
    else
      resolve_fn = Keyword.get(opts, :resolve_hostname_fn, &ManualDeviceCreator.resolve_hostname/1)
      upsert_fn = Keyword.get(opts, :upsert_fn, &ManualDeviceCreator.upsert/2)

      prepared = resolve_hostname_rows(validated, resolve_fn, opts)

      {created, updated, persist_errors_rev, warnings_rev, persisted_rev} =
        Enum.reduce(prepared, {0, 0, [], [], []}, fn
          {:device, device_data}, acc ->
            persist_device(device_data, scope, acc, upsert_fn)

          {:error, message}, {c, u, errs, warns, persisted} ->
            {c, u, [message | errs], warns, persisted}
        end)

      pairs = Enum.reverse(persisted_rev)
      all_errors = validation_errors ++ Enum.reverse(persist_errors_rev)
      group_errors = Groups.process(scope, pairs, index, &row_label/1)

      %{
        processed: length(devices),
        valid: length(validated),
        invalid: length(validation_errors),
        created: created,
        updated: updated,
        failed: length(all_errors),
        errors: all_errors,
        warnings: Enum.reverse(warnings_rev),
        group_errors: group_errors,
        group_failed: length(group_errors),
        persisted: Enum.map(pairs, &elem(&1, 1))
      }
    end
  end

  @doc """
  Processes a full batch of devices across bounded chunks, invoking `:on_progress`
  after each chunk and triggering at most one coalesced
  `PluginCredentialRuleReconcileWorker.enqueue_immediate/0` after the final chunk.
  """
  @spec import_chunks(term(), [map()], keyword()) :: {:ok, import_summary()}
  def import_chunks(scope, devices, opts \\ []) when is_list(devices) do
    dry_run? = Keyword.get(opts, :dry_run, false) == true
    reconcile? = Keyword.get(opts, :reconcile, true) == true
    reconcile_fn = Keyword.get(opts, :reconcile_fn, &PluginCredentialRuleReconcileWorker.enqueue_immediate/0)
    on_progress = Keyword.get(opts, :on_progress)
    max_errors = Keyword.get(opts, :max_reported_errors, @max_reported_errors)

    index = Groups.index(scope, devices)
    chunks = chunk_devices(devices, opts)
    total = length(devices)
    total_chunks = length(chunks)

    initial = %{
      processed: 0,
      valid: 0,
      invalid: 0,
      created: 0,
      updated: 0,
      failed: 0,
      errors: [],
      errors_dropped: 0,
      warnings: [],
      warnings_dropped: 0,
      group_errors: [],
      groups_dropped: 0,
      group_failed: 0,
      persisted_rev: []
    }

    acc =
      chunks
      |> Enum.with_index(1)
      |> Enum.reduce(initial, fn {chunk, chunk_index}, state ->
        chunk_result = do_import_chunk(scope, chunk, opts, index)

        {group_errors, groups_dropped} =
          append_bounded_errors(state.group_errors, state.groups_dropped, chunk_result.group_errors, max_errors)

        {next_errors, next_dropped} =
          append_bounded_errors(state.errors, state.errors_dropped, chunk_result.errors, max_errors)

        {next_warnings, next_warnings_dropped} =
          append_bounded_errors(state.warnings, state.warnings_dropped, chunk_result.warnings, max_errors)

        next_state = %{
          processed: state.processed + chunk_result.processed,
          valid: state.valid + chunk_result.valid,
          invalid: state.invalid + chunk_result.invalid,
          created: state.created + chunk_result.created,
          updated: state.updated + chunk_result.updated,
          failed: state.failed + chunk_result.failed,
          errors: next_errors,
          errors_dropped: next_dropped,
          warnings: next_warnings,
          warnings_dropped: next_warnings_dropped,
          group_errors: group_errors,
          groups_dropped: groups_dropped,
          group_failed: state.group_failed + chunk_result.group_failed,
          persisted_rev: Enum.reverse(chunk_result.persisted, state.persisted_rev)
        }

        maybe_report_progress(on_progress, %{
          status: :running,
          total: total,
          processed: next_state.processed,
          created: next_state.created,
          updated: next_state.updated,
          failed: next_state.failed,
          chunk_index: chunk_index,
          total_chunks: total_chunks,
          percent: compute_percent(next_state.processed, total)
        })

        next_state
      end)

    reconcile_enqueued =
      if not dry_run? and reconcile? and acc.created + acc.updated > 0 do
        enqueue_reconcile(reconcile_fn)
      else
        false
      end

    errors = finalize_errors(acc.errors, acc.errors_dropped)
    warnings = finalize_warnings(acc.warnings, acc.warnings_dropped)

    {:ok,
     %{
       dry_run: dry_run?,
       total: total,
       processed: acc.processed,
       valid: acc.valid,
       invalid: acc.invalid,
       created: acc.created,
       updated: acc.updated,
       failed: acc.failed,
       chunks: total_chunks,
       errors: errors,
       warnings: warnings,
       group_errors: finalize_errors(acc.group_errors, acc.groups_dropped),
       group_failed: acc.group_failed,
       reconcile_enqueued: reconcile_enqueued,
       persisted: Enum.reverse(acc.persisted_rev)
     }}
  end

  @doc """
  Replaces a live import summary's `:persisted` devices with a post-import
  `CredentialRuleMatchPreview` evaluated against the inventory rows the import
  actually wrote. A dry run or an import that wrote nothing gets a nil preview.
  """
  @spec attach_credential_preview(map(), term(), keyword()) :: map()
  def attach_credential_preview(summary, scope, opts \\ []) when is_map(summary) do
    {persisted, summary} = Map.pop(summary, :persisted, [])
    preview_fn = Keyword.get(opts, :preview_fn, &CredentialRuleMatchPreview.preview_batch/3)

    preview =
      if Map.get(summary, :dry_run) != true and persisted != [] do
        {:ok, preview} = preview_fn.(scope, persisted, Keyword.take(opts, [:default_partition]))
        preview
      end

    Map.put(summary, :credential_preview, preview)
  end

  defp clamp_chunk_size(size) when is_integer(size) and size > 0, do: min(size, @max_chunk_size)
  defp clamp_chunk_size(_size), do: @default_chunk_size

  defp normalize_row(device, default_partition) do
    raw_partition = field_string(device, :partition)
    partition = if raw_partition == "", do: default_partition, else: raw_partition

    %{
      name: field_string(device, :name),
      hostname: field_string(device, :hostname),
      ip: field_string(device, :ip),
      mac: field_string(device, :mac),
      vendor_name: field_string(device, :vendor_name),
      model: field_string(device, :model),
      zone: field_string(device, :zone),
      partition: partition,
      type: field_string(device, :type),
      device_groups: Groups.paths(device),
      tags: normalize_tags(Map.get(device, :tags) || Map.get(device, "tags")),
      metadata: normalize_metadata(Map.get(device, :metadata) || Map.get(device, "metadata")),
      source_line: Map.get(device, :source_line) || Map.get(device, "source_line")
    }
  end

  defp validate_address(%{ip: "", hostname: ""} = row), do: {:error, "#{row_label(row)}: needs a hostname or an ip"}

  defp validate_address(_row), do: :ok

  defp validate_ip(%{ip: ""}), do: :ok

  defp validate_ip(%{ip: ip} = row) do
    case :inet.parse_strict_address(String.to_charlist(ip)) do
      {:ok, _} -> :ok
      {:error, _} -> {:error, "#{row_label(row)}: invalid ip '#{ip}'"}
    end
  end

  defp validate_mac(%{mac: ""}), do: :ok

  defp validate_mac(%{mac: mac} = row) do
    if Regex.match?(@mac_pattern, mac) do
      :ok
    else
      {:error, "#{row_label(row)}: invalid mac '#{mac}'"}
    end
  end

  defp validate_partition(%{partition: partition} = row) do
    case ManualDeviceCreator.parse_partition(partition) do
      {:ok, _} -> :ok
      {:error, slug} -> {:error, "#{row_label(row)}: invalid partition '#{slug}'"}
    end
  end

  defp resolve_hostname_rows(devices, resolve_hostname, opts) do
    candidates =
      devices
      |> Enum.with_index()
      |> Enum.filter(fn {device, _index} -> hostname_only?(device) end)

    if candidates == [] do
      Enum.map(devices, &{:device, &1})
    else
      task_opts = [
        max_concurrency: Keyword.get(opts, :dns_max_concurrency, @dns_max_concurrency),
        timeout: Keyword.get(opts, :dns_timeout, @dns_timeout),
        on_timeout: :kill_task,
        ordered: true
      ]

      resolutions =
        candidates
        |> Task.async_stream(
          fn {device, _index} -> resolve_hostname.(device.hostname) end,
          task_opts
        )
        |> Enum.zip(candidates)
        |> Enum.reduce(%{}, fn {task_result, {device, index}}, acc ->
          Map.put(acc, index, resolution_result(device, task_result))
        end)

      devices
      |> Enum.with_index()
      |> Enum.map(fn {device, index} -> Map.get(resolutions, index, {:device, device}) end)
    end
  end

  defp resolution_result(device, {:ok, {:ok, ip}}) when is_binary(ip) do
    case String.trim(ip) do
      "" -> resolution_error(device, :empty_address)
      resolved_ip -> {:device, Map.put(device, :ip, resolved_ip)}
    end
  end

  defp resolution_result(device, {:ok, {:error, reason}}), do: resolution_error(device, reason)

  defp resolution_result(device, {:exit, :timeout}) do
    {:error, "#{row_label(device)}: hostname resolution timed out for '#{device.hostname}'"}
  end

  defp resolution_result(device, {:exit, reason}), do: resolution_error(device, {:resolver_exit, reason})

  defp resolution_result(device, {:ok, result}), do: resolution_error(device, {:unexpected_resolver_result, result})

  defp resolution_error(device, reason) do
    {:error, "#{row_label(device)}: unable to resolve hostname '#{device.hostname}': #{inspect(reason)}"}
  end

  defp persist_device(device_data, scope, {created, updated, errors, warnings, persisted}, upsert_fn) do
    case upsert_fn.(scope, device_data) do
      {:ok, :created, device} ->
        {created + 1, updated, errors, warnings, [{device_data, device} | persisted]}

      {:ok, :created, device, notice} ->
        {created + 1, updated, errors, [format_row_notice(device_data, notice) | warnings],
         [{device_data, device} | persisted]}

      {:ok, :updated, device} ->
        {created, updated + 1, errors, warnings, [{device_data, device} | persisted]}

      {:ok, :updated, device, notice} ->
        {created, updated + 1, errors, [format_row_notice(device_data, notice) | warnings],
         [{device_data, device} | persisted]}

      {:ok, device} ->
        {created + 1, updated, errors, warnings, [{device_data, device} | persisted]}

      {:ok, device, notice} ->
        {created + 1, updated, errors, [format_row_notice(device_data, notice) | warnings],
         [{device_data, device} | persisted]}

      {:error, :already_exists} ->
        {created, updated, ["#{row_label(device_data)}: device already exists and could not be updated" | errors],
         warnings, persisted}

      {:error, reason} ->
        Logger.warning("Bulk device import failed for #{row_label(device_data)}: #{inspect(reason)}")
        {created, updated, ["#{row_label(device_data)}: #{format_create_error(reason)}" | errors], warnings, persisted}
    end
  end

  defp format_row_notice(device_data, {:hostname_collision, %{hostname: hostname, partition: partition, count: count}}) do
    "#{row_label(device_data)}: #{count} other live devices in partition '#{partition}' already share hostname '#{hostname}'; no de-duplication task was opened"
  end

  defp format_row_notice(device_data, notice), do: "#{row_label(device_data)}: #{inspect(notice)}"

  defp enqueue_reconcile(reconcile_fn) do
    case reconcile_fn.() do
      {:ok, _} -> true
      _ -> false
    end
  end

  defp append_bounded_errors(existing, dropped, incoming, max_errors) do
    remaining = max(max_errors - length(existing), 0)

    cond do
      incoming == [] ->
        {existing, dropped}

      remaining == 0 ->
        {existing, dropped + length(incoming)}

      length(incoming) <= remaining ->
        {existing ++ incoming, dropped}

      true ->
        taken = Enum.take(incoming, remaining)
        {existing ++ taken, dropped + (length(incoming) - remaining)}
    end
  end

  defp finalize_errors(errors, 0), do: errors
  defp finalize_errors(errors, dropped), do: errors ++ ["... and #{dropped} more error(s)"]

  defp finalize_warnings(warnings, 0), do: warnings
  defp finalize_warnings(warnings, dropped), do: warnings ++ ["... and #{dropped} more warning(s)"]

  defp maybe_report_progress(fun, progress) when is_function(fun, 1) do
    _ = fun.(progress)
    :ok
  end

  defp maybe_report_progress(_fun, _progress), do: :ok

  defp compute_percent(_processed, 0), do: 100
  defp compute_percent(processed, total), do: min(100, div(processed * 100, total))

  defp hostname_only?(device) do
    field_string(device, :ip) == "" and field_string(device, :hostname) != ""
  end

  defp field_string(map, key) when is_map(map) do
    value = Map.get(map, key) || Map.get(map, Atom.to_string(key))

    case value do
      bin when is_binary(bin) -> String.trim(bin)
      _ -> ""
    end
  end

  defp normalize_tags(tags) when is_list(tags) do
    tags
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp normalize_tags(tags) when is_map(tags), do: tags
  defp normalize_tags(_tags), do: []

  defp normalize_metadata(metadata) when is_map(metadata), do: metadata
  defp normalize_metadata(_metadata), do: %{}

  defp row_label(%{source_line: line}) when is_integer(line), do: "Row #{line}"
  defp row_label(_device), do: "Row (unknown)"

  defp format_create_error(%Invalid{errors: errors}) do
    Enum.map_join(errors, ", ", &format_single_error/1)
  end

  defp format_create_error(%StaleRecord{} = error), do: format_single_error(error)
  defp format_create_error(error), do: inspect(error)

  defp format_single_error(%InvalidAttribute{field: field, message: msg}), do: "#{field}: #{msg}"
  defp format_single_error(%Required{field: field}), do: "#{field} is required"
  defp format_single_error(%Ash.Error.Query.NotFound{}), do: "Device not found"

  defp format_single_error(%StaleRecord{}), do: "device was updated by another writer during import; retry this row"

  defp format_single_error(%{message: msg}) when is_binary(msg), do: msg
  defp format_single_error(err), do: inspect(err)
end
