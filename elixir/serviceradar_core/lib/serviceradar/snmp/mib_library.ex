defmodule ServiceRadar.SNMP.MibLibrary do
  @moduledoc """
  Shared API-first domain service for the SNMP MIB library, browser, operator
  uploads, and notification severity overrides.

  Both HTTP/JSON controllers (`ServiceRadarWebNGWeb.Api.SnmpMibController`) and
  LiveViews (`DiagnosticsLive.Mibs`, `Settings.SnmpMibsLive`) call this module
  so authorization, validation, compilation, persistence, and auditing share one
  boundary.
  """

  alias ServiceRadar.Identity.RBAC
  alias ServiceRadar.SNMP.MibCatalogLoader
  alias ServiceRadar.SNMP.MibCompilerRunner
  alias ServiceRadar.SNMP.Mibs.MibCatalog
  alias ServiceRadar.SNMP.Mibs.MibModule
  alias ServiceRadar.SNMP.Mibs.MibObject
  alias ServiceRadar.SNMP.Mibs.MibSeverityOverride
  alias ServiceRadar.SNMP.Mibs.MibUpload

  require Logger

  @view_permission "snmp.mibs.view"
  @manage_permission "settings.snmp_mibs.manage"
  @default_limit 50
  @max_limit 200

  @doc "Returns active catalog status and digests."
  @spec catalog_status(term()) :: {:ok, map()} | {:error, term()}
  def catalog_status(scope) do
    with :ok <- authorize(scope, @view_permission) do
      snap = MibCatalogLoader.snapshot()

      {:ok,
       %{
         shipped: format_layer_status(snap.shipped),
         operator: format_layer_status(snap.operator),
         severity_override_count: map_size(snap.severity_overrides),
         loaded_at: snap.loaded_at,
         last_error: snap.last_error
       }}
    end
  end

  @doc "Lists direct child OID nodes for lazy MIB tree expansion."
  @spec tree_children(term(), String.t() | nil, keyword()) :: {:ok, [map()]} | {:error, term()}
  def tree_children(scope, parent_oid \\ nil, opts \\ []) do
    with :ok <- authorize(scope, @view_permission) do
      limit = clamp_limit(Keyword.get(opts, :limit, 200))
      normalized_parent = normalize_optional_oid(parent_oid)

      with {:ok, catalog_ids} <- active_catalog_ids(scope),
           {:ok, objects} <- list_children(catalog_ids, normalized_parent, limit, scope) do
        {:ok, Enum.map(dedupe_by_oid(objects), &serialize_object/1)}
      end
    end
  end

  @doc "Searches MIB modules and objects by name, module, or OID substring."
  @spec search(term(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def search(scope, query, opts \\ []) do
    with :ok <- authorize(scope, @view_permission) do
      trimmed = query |> to_string() |> String.trim()
      kind = normalize_optional_string(Keyword.get(opts, :kind))
      limit = clamp_limit(Keyword.get(opts, :limit, @default_limit))

      if trimmed == "" do
        {:ok, %{objects: [], modules: []}}
      else
        with {:ok, catalog_ids} <- active_catalog_ids(scope),
             {:ok, objects} <- search_objects(catalog_ids, trimmed, kind, limit, scope),
             {:ok, modules} <- search_modules(catalog_ids, trimmed, limit, scope) do
          {:ok,
           %{
             objects: Enum.map(dedupe_by_oid(objects), &serialize_object/1),
             modules: Enum.map(modules, &serialize_module/1)
           }}
        end
      end
    end
  end

  @doc "Fetches detail metadata for a single OID, enriched with live NIF lookup and severity override."
  @spec get_object(term(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def get_object(scope, oid, opts \\ []) do
    with :ok <- authorize(scope, @view_permission),
         {:ok, normalized} <- validate_oid(oid) do
      lookup_fn = Keyword.get(opts, :lookup, &MibCatalogLoader.lookup_oid/1)

      db_record = fetch_db_object(scope, normalized)
      nif_entry = fetch_nif_object(lookup_fn, normalized)
      override = fetch_severity_override(scope, normalized)

      case {db_record, nif_entry} do
        {nil, nil} -> {:error, :not_found}
        _ -> {:ok, merge_object_detail(normalized, db_record, nif_entry, override)}
      end
    end
  end

  @doc "Lists recent operator MIB uploads."
  @spec list_uploads(term()) :: {:ok, [map()]} | {:error, term()}
  def list_uploads(scope) do
    with :ok <- authorize(scope, @manage_permission),
         {:ok, uploads} <- MibUpload.list_recent(scope: scope) do
      {:ok, Enum.map(uploads, &serialize_upload/1)}
    end
  end

  @doc "Validates, records, and compiles an operator MIB upload via the external compiler binary."
  @spec upload_and_compile(term(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def upload_and_compile(scope, params, opts \\ []) when is_map(params) do
    with :ok <- authorize(scope, @manage_permission),
         {:ok, filename, files} <- extract_upload_files(params),
         :ok <- MibCompilerRunner.validate_files(files) do
      compiler_fn = Keyword.get(opts, :compile, &MibCompilerRunner.compile/2)
      sha = files |> Enum.map_join("", & &1.content) |> MibCatalogLoader.sha256_hex()
      version = next_upload_version(scope)

      create_attrs = %{
        filename: filename,
        sha256: sha,
        version: version,
        files: Enum.map(files, fn f -> %{"path" => f.path, "bytes" => byte_size(f.content)} end),
        uploaded_by_id: actor_id(scope),
        status: "pending"
      }

      with {:ok, upload} <- MibUpload.create(create_attrs, scope: scope) do
        case compiler_fn.(files, opts) do
          {:ok, compiled} ->
            update_attrs = %{
              module_count: compiled.module_count,
              oid_count: compiled.oid_count,
              catalog_sha256: compiled.catalog_sha256,
              catalog_byte_size: compiled.catalog_byte_size,
              report: compiled.report,
              findings_summary: compiled.findings_summary
            }

            with {:ok, updated} <- MibUpload.mark_compiled(upload, update_attrs, scope: scope) do
              audit(
                "snmp_mib.upload_compiled",
                scope,
                "upload_id=#{updated.id} sha=#{updated.catalog_sha256}"
              )

              {:ok, serialize_upload(updated)}
            end

          {:error, reason} ->
            _ =
              MibUpload.mark_failed(
                upload,
                %{error_message: format_reason(reason), report: %{}, findings_summary: %{}},
                scope: scope
              )

            {:error, reason}
        end
      end
    end
  end

  @doc "Activates a compiled operator MIB upload and broadcasts catalog reload."
  @spec activate_upload(term(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def activate_upload(scope, upload_id, opts \\ []) do
    with :ok <- authorize(scope, @manage_permission),
         {:ok, upload} <- MibUpload.by_id(upload_id, scope: scope) do
      if upload.status in ["compiled", "superseded"] do
        with :ok <- maybe_publish_bytes(upload, opts),
             {:ok, activated} <- MibUpload.activate(upload, scope: scope) do
          broadcast_fn = Keyword.get(opts, :broadcast, &MibCatalogLoader.broadcast_reload/1)
          _ = broadcast_fn.(%{layer: "operator", upload_id: activated.id})
          audit("snmp_mib.upload_activated", scope, "upload_id=#{activated.id}")
          {:ok, serialize_upload(activated)}
        end
      else
        {:error, :invalid_upload_state}
      end
    end
  end

  @doc "Marks an operator MIB upload as removed and broadcasts catalog reload."
  @spec remove_upload(term(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def remove_upload(scope, upload_id, opts \\ []) do
    with :ok <- authorize(scope, @manage_permission),
         {:ok, upload} <- MibUpload.by_id(upload_id, scope: scope),
         {:ok, removed} <- MibUpload.mark_removed(upload, scope: scope) do
      broadcast_fn = Keyword.get(opts, :broadcast, &MibCatalogLoader.broadcast_reload/1)
      _ = broadcast_fn.(%{layer: "operator", removed_upload_id: removed.id})
      audit("snmp_mib.upload_removed", scope, "upload_id=#{removed.id}")
      {:ok, serialize_upload(removed)}
    end
  end

  @doc "Rolls back the active operator catalog layer to its previous version."
  @spec rollback_operator_layer(term(), keyword()) :: {:ok, map()} | {:error, term()}
  def rollback_operator_layer(scope, opts \\ []) do
    with :ok <- authorize(scope, @manage_permission) do
      rollback_fn = Keyword.get(opts, :rollback, &MibCompilerRunner.rollback_operator_layer/1)

      with {:ok, pointer} <- rollback_fn.(opts) do
        broadcast_fn = Keyword.get(opts, :broadcast, &MibCatalogLoader.broadcast_reload/1)
        _ = broadcast_fn.(%{layer: "operator", rollback: true, sha256: pointer["sha256"]})
        audit("snmp_mib.operator_rollback", scope, "sha=#{pointer["sha256"]}")
        {:ok, pointer}
      end
    end
  end

  @doc "Sets or updates an operator severity override for a notification OID."
  @spec set_severity_override(term(), String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def set_severity_override(scope, oid, severity, opts \\ []) do
    with :ok <- authorize(scope, @manage_permission),
         {:ok, normalized_oid} <- validate_oid(oid),
         :ok <- validate_severity(severity) do
      attrs = %{
        oid: normalized_oid,
        severity: severity,
        module_name: Keyword.get(opts, :module_name, ""),
        notification_name: Keyword.get(opts, :notification_name, ""),
        reason: Keyword.get(opts, :reason),
        updated_by_id: actor_id(scope)
      }

      with {:ok, record} <- MibSeverityOverride.upsert(attrs, scope: scope) do
        broadcast_fn = Keyword.get(opts, :broadcast, &MibCatalogLoader.broadcast_reload/1)
        _ = broadcast_fn.(%{layer: "overrides", oid: normalized_oid})

        audit(
          "snmp_mib.severity_override_set",
          scope,
          "oid=#{normalized_oid} severity=#{severity}"
        )

        {:ok, serialize_override(record)}
      end
    end
  end

  @doc "Clears an operator severity override for a notification OID."
  @spec clear_severity_override(term(), String.t(), keyword()) :: :ok | {:error, term()}
  def clear_severity_override(scope, oid, opts \\ []) do
    with :ok <- authorize(scope, @manage_permission),
         {:ok, normalized_oid} <- validate_oid(oid) do
      case MibSeverityOverride.by_oid(normalized_oid, scope: scope) do
        {:ok, nil} ->
          :ok

        {:ok, record} ->
          with :ok <- MibSeverityOverride.destroy(record, scope: scope) do
            broadcast_fn = Keyword.get(opts, :broadcast, &MibCatalogLoader.broadcast_reload/1)
            _ = broadcast_fn.(%{layer: "overrides", oid: normalized_oid})
            audit("snmp_mib.severity_override_cleared", scope, "oid=#{normalized_oid}")
            :ok
          end

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  # --- Authorization & validation helpers ------------------------------------

  defp authorize(scope, permission) do
    actor = extract_actor(scope)

    cond do
      is_nil(actor) ->
        {:error, :unauthorized}

      Map.get(actor, :role) == :system ->
        :ok

      RBAC.has_permission?(actor, permission) ->
        :ok

      true ->
        {:error, :forbidden}
    end
  end

  defp extract_actor(%{user: user}) when not is_nil(user), do: user
  defp extract_actor(%{} = actor) when is_map_key(actor, :role), do: actor
  defp extract_actor(_), do: nil

  defp actor_id(scope) do
    case extract_actor(scope) do
      %{id: id} when is_binary(id) -> id
      _ -> nil
    end
  end

  defp validate_oid(oid) when is_binary(oid) do
    normalized = oid |> String.trim() |> String.trim_leading(".")

    if Regex.match?(~r/^\d+(?:\.\d+)*$/, normalized) do
      {:ok, normalized}
    else
      {:error, :invalid_oid}
    end
  end

  defp validate_oid(_), do: {:error, :invalid_oid}

  defp validate_severity(severity) do
    if severity in MibSeverityOverride.allowed_severities() do
      :ok
    else
      {:error, :invalid_severity}
    end
  end

  defp normalize_optional_oid(nil), do: nil

  defp normalize_optional_oid(oid) when is_binary(oid) do
    case oid |> String.trim() |> String.trim_leading(".") do
      "" -> nil
      cleaned -> cleaned
    end
  end

  defp normalize_optional_oid(_), do: nil

  defp normalize_optional_string(nil), do: nil

  defp normalize_optional_string(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      cleaned -> cleaned
    end
  end

  defp normalize_optional_string(_), do: nil

  defp clamp_limit(limit) when is_integer(limit), do: limit |> max(1) |> min(@max_limit)

  defp clamp_limit(limit) when is_binary(limit) do
    case Integer.parse(limit) do
      {n, ""} -> clamp_limit(n)
      _ -> @default_limit
    end
  end

  defp clamp_limit(_), do: @default_limit

  defp extract_upload_files(params) do
    filename = params["filename"] || params[:filename] || "operator-upload.mib"
    raw_files = params["files"] || params[:files]

    cond do
      is_list(raw_files) ->
        files =
          Enum.map(raw_files, fn f ->
            %{
              path: f["path"] || f[:path] || "",
              content: f["content"] || f[:content] || ""
            }
          end)

        {:ok, to_string(filename), files}

      is_binary(params["content"] || params[:content]) ->
        content = params["content"] || params[:content]
        {:ok, to_string(filename), [%{path: to_string(filename), content: content}]}

      true ->
        {:error, :no_files}
    end
  end

  defp maybe_publish_bytes(upload, opts) do
    case Keyword.get(opts, :catalog_bytes) do
      bytes when is_binary(bytes) ->
        publish_fn = Keyword.get(opts, :publish, &MibCompilerRunner.publish_operator_layer/3)

        case publish_fn.(bytes, upload.version, opts) do
          {:ok, _pointer} -> :ok
          {:error, reason} -> {:error, reason}
        end

      _ ->
        :ok
    end
  end

  defp next_upload_version(scope) do
    case MibUpload.list_recent(scope: scope) do
      {:ok, [latest | _]} -> (latest.version || 0) + 1
      _ -> 1
    end
  end

  # --- Query helpers ---------------------------------------------------------

  defp active_catalog_ids(scope) do
    case MibCatalog.list_active(scope: scope) do
      {:ok, catalogs} -> {:ok, Enum.map(catalogs, & &1.id)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp list_children([], _parent_oid, _limit, _scope), do: {:ok, []}

  defp list_children(catalog_ids, parent_oid, limit, scope) do
    MibObject.children(catalog_ids, parent_oid, limit, scope: scope)
  end

  defp search_objects([], _query, _kind, _limit, _scope), do: {:ok, []}

  defp search_objects(catalog_ids, query, kind, limit, scope) do
    MibObject.search(catalog_ids, query, kind, limit, scope: scope)
  end

  defp search_modules([], _query, _limit, _scope), do: {:ok, []}

  defp search_modules(catalog_ids, query, limit, scope) do
    MibModule.search(catalog_ids, query, limit, scope: scope)
  end

  defp fetch_db_object(scope, oid) do
    with {:ok, catalog_ids} when catalog_ids != [] <- active_catalog_ids(scope),
         {:ok, [first | _]} <- MibObject.by_oid(catalog_ids, oid, scope: scope) do
      first
    else
      _ -> nil
    end
  end

  defp fetch_nif_object(lookup_fn, oid) do
    case lookup_fn.(oid) do
      {:ok, %{} = entry} -> entry
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp fetch_severity_override(scope, oid) do
    case MibSeverityOverride.by_oid(oid, scope: scope) do
      {:ok, %{} = record} -> record
      _ -> nil
    end
  end

  defp dedupe_by_oid(objects) do
    Enum.uniq_by(objects, & &1.oid)
  end

  # --- Serializers -----------------------------------------------------------

  defp format_layer_status(nil), do: nil

  defp format_layer_status(layer) do
    %{
      sha256: layer.sha256,
      entry_count: layer.entry_count,
      byte_len: layer.byte_len,
      loaded_at: layer.loaded_at
    }
  end

  defp serialize_module(mod) do
    %{
      id: mod.id,
      pack: mod.pack,
      name: mod.name,
      revision: mod.revision,
      organization: mod.organization,
      description: mod.description,
      imports: mod.imports
    }
  end

  defp serialize_object(obj) do
    %{
      id: obj.id,
      oid: obj.oid,
      parent_oid: obj.parent_oid,
      name: obj.name,
      module_name: obj.module_name,
      pack: obj.pack,
      kind: obj.kind,
      status: obj.status,
      access: obj.access,
      syntax: obj.syntax,
      index_names: obj.index_names,
      description: obj.description,
      reference: obj.reference,
      severity: obj.severity,
      display_hint: obj.display_hint,
      units: obj.units,
      enumerations: obj.enumerations,
      notification_objects: obj.notification_objects
    }
  end

  defp merge_object_detail(oid, db_record, nif_entry, override) do
    base = if db_record, do: serialize_object(db_record), else: %{oid: oid}

    nif_enums =
      case nif_entry && Map.get(nif_entry, :enumerations) do
        list when is_list(list) and list != [] ->
          Map.new(list, fn {k, v} -> {to_string(k), v} end)

        _ ->
          Map.get(base, :enumerations, %{})
      end

    nif_objects =
      case nif_entry && Map.get(nif_entry, :objects) do
        list when is_list(list) and list != [] ->
          Enum.map(list, fn {name, obj_oid} -> %{"name" => name, "oid" => obj_oid} end)

        _ ->
          Map.get(base, :notification_objects, [])
      end

    catalog_severity =
      (nif_entry && Map.get(nif_entry, :severity)) || Map.get(base, :severity)

    effective_severity =
      (override && override.severity) || catalog_severity || "informational"

    base
    |> Map.put(:oid, (nif_entry && Map.get(nif_entry, :oid)) || oid)
    |> Map.put(:name, Map.get(base, :name) || (nif_entry && Map.get(nif_entry, :name)))
    |> Map.put(
      :module_name,
      Map.get(base, :module_name) || (nif_entry && Map.get(nif_entry, :module))
    )
    |> Map.put(:pack, Map.get(base, :pack) || (nif_entry && Map.get(nif_entry, :pack)))
    |> Map.put(:kind, Map.get(base, :kind) || (nif_entry && Map.get(nif_entry, :kind)))
    |> Map.put(
      :display_hint,
      Map.get(base, :display_hint) || (nif_entry && Map.get(nif_entry, :display_hint))
    )
    |> Map.put(:units, Map.get(base, :units) || (nif_entry && Map.get(nif_entry, :units)))
    |> Map.put(:enumerations, nif_enums)
    |> Map.put(:notification_objects, nif_objects)
    |> Map.put(:severity, effective_severity)
    |> Map.put(:severity_overridden, not is_nil(override))
    |> Map.put(:severity_override_reason, override && override.reason)
  end

  defp serialize_upload(upload) do
    %{
      id: upload.id,
      filename: upload.filename,
      sha256: upload.sha256,
      status: upload.status,
      version: upload.version,
      module_count: upload.module_count,
      oid_count: upload.oid_count,
      catalog_sha256: upload.catalog_sha256,
      catalog_byte_size: upload.catalog_byte_size,
      report: upload.report,
      findings_summary: upload.findings_summary,
      files: upload.files,
      uploaded_by_id: upload.uploaded_by_id,
      activated_at: upload.activated_at,
      error_message: upload.error_message,
      inserted_at: upload.inserted_at
    }
  end

  defp serialize_override(override) do
    %{
      id: override.id,
      oid: override.oid,
      module_name: override.module_name,
      notification_name: override.notification_name,
      severity: override.severity,
      reason: override.reason,
      updated_by_id: override.updated_by_id,
      updated_at: override.updated_at
    }
  end

  defp audit(event, scope, details) do
    Logger.info("SNMP MIB audit event=#{event} actor_id=#{actor_id(scope)} #{details}")
  end

  defp format_reason(reason) when is_binary(reason), do: reason
  defp format_reason(reason), do: inspect(reason)
end
