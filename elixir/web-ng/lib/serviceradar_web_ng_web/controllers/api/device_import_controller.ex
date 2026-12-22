defmodule ServiceRadarWebNGWeb.Api.DeviceImportController do
  @moduledoc """
  Bulk JSON device and camera onboarding API for CLI and automation workflows.

  Accepts bounded batches (up to 500 devices per request, of which at most
  `IndexCsvImport.max_hostname_only_rows/0` may lack an IP) of device records,
  upserts them via `ServiceRadarWebNG.Devices.BulkDeviceImporter`, and
  optionally enqueues immediate SRQL credential-rule reconciliation so matching
  rules (such as `axis-camera`) materialize onto edge agents without waiting
  for the periodic timer. A non-dry-run request with `reconcile` set enqueues
  reconciliation even when its own rows all fail, so a multi-request import
  that sets it only on its final request still reconciles rows committed by
  earlier requests.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadar.Credentials.PluginCredentialRuleReconcileWorker
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Devices.BulkDeviceImporter
  alias ServiceRadarWebNG.Devices.CredentialRuleMatchPreview
  alias ServiceRadarWebNG.Devices.ManualDeviceCreator
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.DeviceLive.IndexCsvImport

  action_fallback(ServiceRadarWebNGWeb.Api.FallbackController)

  @permission "devices.import"
  @max_batch_size 500
  @string_fields [:name, :hostname, :ip, :mac, :vendor_name, :model, :zone, :type, :device_groups]
  @mac_pattern ~r/^[0-9A-Fa-f]{2}([:-])[0-9A-Fa-f]{2}(?:\1[0-9A-Fa-f]{2}){4}$/

  def create(conn, params) when is_map(params) do
    with :ok <- require_authenticated(conn),
         :ok <- require_permission(conn, @permission),
         {:ok, req} <- parse_request(params) do
      if req.dry_run do
        scope = get_scope(conn)

        {:ok, summary} =
          BulkDeviceImporter.import_chunks(scope, req.valid, dry_run: true, default_partition: req.default_partition)

        payload =
          maybe_put_credential_rule_preview(
            %{
              "dry_run" => true,
              "valid" => length(req.valid),
              "invalid" => length(req.errors),
              "created" => 0,
              "updated" => 0,
              "failed" => length(req.errors),
              "errors" => req.errors,
              "group_errors" => summary.group_errors,
              "reconcile_enqueued" => false
            },
            scope,
            req.valid,
            req.default_partition
          )

        json(conn, payload)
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

  defp execute_import(conn, %{valid: [], errors: errors} = req) do
    reconcile_enqueued = maybe_enqueue_reconcile(req.reconcile)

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
      "group_errors" => [],
      "reconcile_enqueued" => reconcile_enqueued
    })
  end

  defp execute_import(conn, req) do
    scope = get_scope(conn)
    importer = device_importer()

    {:ok, summary} = importer.(scope, req.valid, default_partition: req.default_partition, reconcile: false)
    %{created: created, updated: updated, failed: import_failed, persisted: persisted} = summary

    all_errors = req.errors ++ summary.errors
    reconcile_enqueued = maybe_enqueue_reconcile(req.reconcile)

    status = if created + updated == 0 and all_errors != [], do: :unprocessable_entity, else: :ok

    payload =
      maybe_put_credential_rule_preview(
        %{
          "dry_run" => false,
          "valid" => length(req.valid),
          "invalid" => length(req.errors),
          "created" => created,
          "updated" => updated,
          "failed" => length(req.errors) + import_failed,
          "errors" => all_errors,
          "group_errors" => Map.get(summary, :group_errors, []),
          "reconcile_enqueued" => reconcile_enqueued
        },
        scope,
        persisted,
        req.default_partition
      )

    conn
    |> put_status(status)
    |> json(payload)
  end

  defp parse_request(params) do
    with {:ok, items} <- validate_items_list(params["devices"]),
         {:ok, default_partition} <- parse_default_partition(params["default_partition"]),
         {:ok, dry_run} <- parse_bool(params["dry_run"], false, "dry_run"),
         {:ok, reconcile} <- parse_bool(params["reconcile"], true, "reconcile"),
         {valid, errors} = parse_rows(items, default_partition),
         :ok <- validate_hostname_only_count(valid) do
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

  defp validate_items_list(items) when is_list(items) and length(items) > @max_batch_size do
    {:error, :invalid_request, "batch contains #{length(items)} devices; maximum is #{@max_batch_size} per request"}
  end

  defp validate_items_list(items) when is_list(items) and items != [], do: {:ok, items}

  defp validate_items_list(_items), do: {:error, :invalid_request, "devices must be a non-empty JSON array"}

  defp validate_hostname_only_count(valid) do
    max_rows = IndexCsvImport.max_hostname_only_rows()
    count = Enum.count(valid, &(&1.ip == "" and &1.hostname != ""))

    if count > max_rows do
      {:error, :invalid_request, "batch contains #{count} hostname-only devices; maximum is #{max_rows} per request"}
    else
      :ok
    end
  end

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
    with {:ok, fields} <- normalize_string_fields(item, index),
         :ok <- validate_address_present(fields, index),
         :ok <- validate_ip(fields.ip, index),
         :ok <- validate_mac(fields.mac, index),
         {:ok, partition} <- normalize_row_partition(item["partition"], default_partition, index),
         {:ok, tags} <- normalize_row_tags(item["tags"], index),
         {:ok, metadata} <- normalize_row_metadata(item["metadata"], index) do
      {:ok,
       Map.merge(fields, %{
         partition: partition,
         tags: tags,
         metadata: Map.merge(IndexCsvImport.tag_pairs_as_metadata(tags), metadata),
         source_line: index
       })}
    end
  end

  defp normalize_string_fields(item, index) do
    Enum.reduce_while(@string_fields, {:ok, %{}}, fn field, {:ok, acc} ->
      case Map.get(item, Atom.to_string(field)) do
        nil -> {:cont, {:ok, Map.put(acc, field, "")}}
        value when is_binary(value) -> {:cont, {:ok, Map.put(acc, field, String.trim(value))}}
        _ -> {:halt, {:error, "Item #{index}: #{field} must be a string"}}
      end
    end)
  end

  defp validate_address_present(%{ip: "", hostname: ""}, index), do: {:error, "Item #{index}: needs an ip or hostname"}

  defp validate_address_present(_fields, _index), do: :ok

  defp validate_ip("", _index), do: :ok

  defp validate_ip(ip, index) do
    case :inet.parse_strict_address(String.to_charlist(ip)) do
      {:ok, _} -> :ok
      {:error, _} -> {:error, "Item #{index}: invalid ip '#{ip}'"}
    end
  end

  defp validate_mac("", _index), do: :ok

  defp validate_mac(mac, index) do
    if Regex.match?(@mac_pattern, mac), do: :ok, else: {:error, "Item #{index}: invalid mac '#{mac}'"}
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

  defp normalize_row_tags(tags, index) when is_list(tags) do
    if Enum.all?(tags, &is_binary/1) do
      {:ok, tags |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))}
    else
      {:error, "Item #{index}: tags must be a list of strings"}
    end
  end

  defp normalize_row_tags(_tags, index), do: {:error, "Item #{index}: tags must be a list of strings"}

  defp normalize_row_metadata(nil, _index), do: {:ok, %{}}
  defp normalize_row_metadata(metadata, _index) when is_map(metadata), do: {:ok, metadata}

  defp normalize_row_metadata(_metadata, index), do: {:error, "Item #{index}: metadata must be an object"}

  defp maybe_enqueue_reconcile(true) do
    case reconciler().() do
      {:ok, _} -> true
      _ -> false
    end
  end

  defp maybe_enqueue_reconcile(_reconcile), do: false

  defp device_importer do
    Application.get_env(:serviceradar_web_ng, :device_bulk_importer, &BulkDeviceImporter.import_chunks/3)
  end

  defp reconciler do
    Application.get_env(
      :serviceradar_web_ng,
      :device_import_reconciler,
      &PluginCredentialRuleReconcileWorker.enqueue_immediate/0
    )
  end

  defp maybe_put_credential_rule_preview(payload, _scope, [], _default_partition), do: payload

  defp maybe_put_credential_rule_preview(payload, scope, devices, default_partition) do
    if RBAC.can?(scope, "settings.credentials.manage") do
      case credential_rule_previewer().(scope, devices, default_partition: default_partition) do
        {:ok, %{authorized: true} = preview} ->
          payload
          |> Map.put("matching_credential_rules", CredentialRuleMatchPreview.serialize_rules(preview.matched_rules))
          |> maybe_put_suggested_target_query(preview)

        _ ->
          payload
      end
    else
      payload
    end
  end

  defp maybe_put_suggested_target_query(payload, %{unmatched_device_count: unmatched} = preview) when unmatched > 0 do
    Map.put(payload, "suggested_target_query", preview.suggested_target_query)
  end

  defp maybe_put_suggested_target_query(payload, _preview), do: payload

  defp credential_rule_previewer do
    Application.get_env(
      :serviceradar_web_ng,
      :device_import_credential_previewer,
      &CredentialRuleMatchPreview.preview_batch/3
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
