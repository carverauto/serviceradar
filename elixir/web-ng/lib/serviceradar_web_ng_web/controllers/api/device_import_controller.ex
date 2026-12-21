defmodule ServiceRadarWebNGWeb.Api.DeviceImportController do
  @moduledoc """
  Bulk JSON device and camera onboarding API for CLI and automation workflows.

  Accepts bounded batches (up to 500 devices per request) of device records,
  upserts them via `ServiceRadarWebNGWeb.DeviceLive.IndexCsvImport`, and
  optionally enqueues immediate SRQL credential-rule reconciliation so matching
  rules (such as `axis-camera`) materialize onto edge agents without waiting
  for the periodic timer.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadar.Credentials.PluginCredentialRuleReconcileWorker
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Devices.ManualDeviceCreator
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.DeviceLive.IndexCsvImport

  action_fallback(ServiceRadarWebNGWeb.Api.FallbackController)

  @permission "devices.import"
  @max_batch_size 500

  def create(conn, params) when is_map(params) do
    with :ok <- require_authenticated(conn),
         :ok <- require_permission(conn, @permission),
         {:ok, req} <- parse_request(params) do
      if req.dry_run do
        json(conn, %{
          "dry_run" => true,
          "valid" => length(req.valid),
          "invalid" => length(req.errors),
          "created" => 0,
          "updated" => 0,
          "failed" => length(req.errors),
          "errors" => req.errors,
          "reconcile_enqueued" => false
        })
      else
        execute_import(conn, req)
      end
    else
      {:error, :invalid_request, message} ->
        conn
        |> put_status(:bad_request)
        |> json(%{"error" => "invalid_request", "message" => message})

      other ->
        other
    end
  end

  defp execute_import(conn, %{valid: [], errors: errors}) do
    conn
    |> put_status(:unprocessable_entity)
    |> json(%{
      "dry_run" => false,
      "valid" => 0,
      "invalid" => length(errors),
      "created" => 0,
      "updated" => 0,
      "failed" => length(errors),
      "errors" => errors,
      "reconcile_enqueued" => false
    })
  end

  defp execute_import(conn, req) do
    scope = get_scope(conn)
    importer = device_importer()

    {created, updated, import_errors} =
      case importer.(scope, req.valid, default_partition: req.default_partition) do
        {:ok, {c, u}} -> {c, u, []}
        {:error, %{created: c, updated: u, errors: errs}} -> {c, u, List.wrap(errs)}
        {:error, reason} -> {0, 0, ["import failed: #{inspect(reason)}"]}
      end

    all_errors = req.errors ++ import_errors
    reconcile_enqueued = maybe_enqueue_reconcile(req.reconcile, created + updated)

    status = if created + updated == 0 and all_errors != [], do: :unprocessable_entity, else: :ok

    conn
    |> put_status(status)
    |> json(%{
      "dry_run" => false,
      "valid" => length(req.valid),
      "invalid" => length(req.errors),
      "created" => created,
      "updated" => updated,
      "failed" => length(all_errors),
      "errors" => all_errors,
      "reconcile_enqueued" => reconcile_enqueued
    })
  end

  defp parse_request(params) do
    raw_items =
      cond do
        is_list(params["devices"]) -> params["devices"]
        is_list(params["cameras"]) -> params["cameras"]
        true -> nil
      end

    with {:ok, items} <- validate_items_list(raw_items),
         {:ok, default_partition} <- parse_default_partition(params["default_partition"]),
         {:ok, dry_run} <- parse_bool(params["dry_run"], false, "dry_run"),
         {:ok, reconcile} <- parse_bool(params["reconcile"], true, "reconcile") do
      {valid, errors} = parse_rows(items, default_partition)

      {:ok,
       %{
         valid: valid,
         errors: errors,
         default_partition: default_partition,
         dry_run: dry_run,
         reconcile: reconcile
       }}
    end
  end

  defp validate_items_list(nil), do: {:error, :invalid_request, "devices must be a non-empty JSON array"}

  defp validate_items_list([]), do: {:error, :invalid_request, "devices must be a non-empty JSON array"}

  defp validate_items_list(items) when length(items) > @max_batch_size do
    {:error, :invalid_request, "batch contains #{length(items)} devices; maximum is #{@max_batch_size} per request"}
  end

  defp validate_items_list(items), do: {:ok, items}

  defp parse_default_partition(nil), do: {:ok, "default"}
  defp parse_default_partition(""), do: {:ok, "default"}

  defp parse_default_partition(value) when is_binary(value) do
    case ManualDeviceCreator.parse_partition(value) do
      {:ok, ""} -> {:ok, "default"}
      {:ok, slug} -> {:ok, slug}
      {:error, slug} -> {:error, :invalid_request, "invalid default_partition '#{slug}'"}
    end
  end

  defp parse_default_partition(_), do: {:error, :invalid_request, "default_partition must be a string"}

  defp parse_bool(nil, default, _field), do: {:ok, default}
  defp parse_bool(value, _default, _field) when is_boolean(value), do: {:ok, value}

  defp parse_bool(_value, _default, field), do: {:error, :invalid_request, "#{field} must be a boolean"}

  defp parse_rows(items, default_partition) do
    {valid_rev, errors_rev} =
      items
      |> Enum.with_index(1)
      |> Enum.reduce({[], []}, fn {item, index}, {valid, errors} ->
        case normalize_item(item, index, default_partition) do
          {:ok, row} -> {[row | valid], errors}
          {:error, message} -> {valid, [message | errors]}
        end
      end)

    {Enum.reverse(valid_rev), Enum.reverse(errors_rev)}
  end

  defp normalize_item(item, index, _default_partition) when not is_map(item) do
    {:error, "Item #{index}: expected a JSON object"}
  end

  defp normalize_item(item, index, default_partition) do
    ip = trim_string(item["ip"])
    hostname = trim_string(item["hostname"])

    if ip == "" and hostname == "" do
      {:error, "Item #{index}: needs an ip or hostname"}
    else
      with {:ok, partition} <- normalize_row_partition(item["partition"], default_partition, index),
           {:ok, tags} <- normalize_row_tags(item["tags"], index),
           {:ok, metadata} <- normalize_row_metadata(item["metadata"], index) do
        {:ok,
         %{
           name: trim_string(item["name"]),
           hostname: hostname,
           ip: ip,
           mac: trim_string(item["mac"]),
           vendor_name: trim_string(item["vendor_name"]),
           model: trim_string(item["model"]),
           zone: trim_string(item["zone"]),
           partition: partition,
           type: trim_string(item["type"]),
           tags: tags,
           metadata: merge_tag_pairs_into_metadata(tags, metadata),
           source_line: index
         }}
      end
    end
  end

  defp normalize_row_partition(nil, default_partition, _index), do: {:ok, default_partition}
  defp normalize_row_partition("", default_partition, _index), do: {:ok, default_partition}

  defp normalize_row_partition(value, default_partition, index) when is_binary(value) do
    case ManualDeviceCreator.parse_partition(value) do
      {:ok, ""} -> {:ok, default_partition}
      {:ok, slug} -> {:ok, slug}
      {:error, slug} -> {:error, "Item #{index}: invalid partition '#{slug}'"}
    end
  end

  defp normalize_row_partition(_value, _default_partition, index),
    do: {:error, "Item #{index}: partition must be a string"}

  defp normalize_row_tags(nil, _index), do: {:ok, []}

  defp normalize_row_tags(tags, _index) when is_list(tags) do
    normalized =
      tags
      |> Enum.map(fn
        tag when is_binary(tag) -> String.trim(tag)
        tag -> tag |> to_string() |> String.trim()
      end)
      |> Enum.reject(&(&1 == ""))

    {:ok, normalized}
  end

  defp normalize_row_tags(tags, _index) when is_map(tags) do
    normalized =
      Enum.reduce(tags, %{}, fn {key, value}, acc ->
        k = key |> to_string() |> String.trim()

        if k == "" do
          acc
        else
          v = if is_nil(value), do: nil, else: value |> to_string() |> String.trim()
          Map.put(acc, k, v)
        end
      end)

    {:ok, normalized}
  end

  defp normalize_row_tags(_tags, index), do: {:error, "Item #{index}: tags must be a list of strings or an object"}

  defp normalize_row_metadata(nil, _index), do: {:ok, %{}}
  defp normalize_row_metadata(metadata, _index) when is_map(metadata), do: {:ok, metadata}

  defp normalize_row_metadata(_metadata, index), do: {:error, "Item #{index}: metadata must be an object"}

  defp merge_tag_pairs_into_metadata(tags, metadata) when is_list(tags) do
    tag_meta =
      Enum.reduce(tags, %{}, fn tag, acc ->
        case String.split(tag, "=", parts: 2) do
          [k, v] ->
            k = String.trim(k)
            v = String.trim(v)
            if k == "" or v == "", do: acc, else: Map.put(acc, k, v)

          _ ->
            acc
        end
      end)

    Map.merge(tag_meta, metadata)
  end

  defp merge_tag_pairs_into_metadata(tags, metadata) when is_map(tags) do
    tag_meta =
      Enum.reduce(tags, %{}, fn {k, v}, acc ->
        if is_binary(v) and v != "", do: Map.put(acc, k, v), else: acc
      end)

    Map.merge(tag_meta, metadata)
  end

  defp trim_string(value) when is_binary(value), do: String.trim(value)
  defp trim_string(_value), do: ""

  defp maybe_enqueue_reconcile(true, count) when count > 0 do
    case reconciler().() do
      {:ok, _} -> true
      _ -> false
    end
  end

  defp maybe_enqueue_reconcile(_reconcile, _count), do: false

  defp device_importer do
    Application.get_env(:serviceradar_web_ng, :device_bulk_importer, fn scope, devices, opts ->
      IndexCsvImport.import_devices(
        scope,
        devices,
        &ManualDeviceCreator.upsert/2,
        &ManualDeviceCreator.resolve_hostname/1,
        opts
      )
    end)
  end

  defp reconciler do
    Application.get_env(
      :serviceradar_web_ng,
      :device_import_reconciler,
      &PluginCredentialRuleReconcileWorker.enqueue_immediate/0
    )
  end

  defp require_authenticated(conn) do
    case get_scope(conn) do
      %Scope{user: %{}} -> :ok
      _ -> {:error, :unauthorized}
    end
  end

  defp require_permission(conn, permission) do
    if RBAC.can?(get_scope(conn), permission) do
      :ok
    else
      {:error, :forbidden}
    end
  end

  defp get_scope(conn) do
    case conn.assigns[:current_scope] do
      %Scope{} = scope -> scope
      _ -> Scope.for_user(conn.assigns[:current_user])
    end
  end
end
