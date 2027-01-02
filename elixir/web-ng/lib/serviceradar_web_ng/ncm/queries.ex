defmodule ServiceRadarWebNG.Ncm.Queries do
  @moduledoc """
  Read/authoring operations for NCM profiles, revisions, captures, stanzas,
  diffs, BM25/tsvector search, scripts, diagnostics, and compliance packs/verdicts.
  """

  alias ServiceRadar.NetworkConfig.Capture
  alias ServiceRadar.NetworkConfig.ChasmCompiler
  alias ServiceRadar.NetworkConfig.CompliancePack
  alias ServiceRadar.NetworkConfig.ComplianceResult
  alias ServiceRadar.NetworkConfig.Diagnostic
  alias ServiceRadar.NetworkConfig.Diff
  alias ServiceRadar.NetworkConfig.GnmiCompiler
  alias ServiceRadar.NetworkConfig.Profile
  alias ServiceRadar.NetworkConfig.Revision
  alias ServiceRadar.NetworkConfig.Script
  alias ServiceRadar.NetworkConfig.Search
  alias ServiceRadar.NetworkConfig.Stanza
  alias ServiceRadarWebNG.Ncm

  require Ash.Query

  @perm_view "ncm.configs.view"
  @perm_diag "ncm.diagnostics.run"
  @perm_script "ncm.scripts.execute"
  @perm_restore "ncm.configs.restore"
  @empty_yang_snapshot ~s({"schema":"serviceradar.gnmi_config_snapshot.v1","updates":[]})

  def list_profiles(scope) do
    with :ok <- Ncm.authorize(scope, @perm_view) do
      Profile |> Ash.Query.sort(name: :asc) |> Ash.read(scope: scope)
    end
  end

  def create_profile(scope, attrs) do
    with :ok <- Ncm.authorize(scope, @perm_script) do
      Profile |> Ash.Changeset.for_create(:create, attrs) |> Ash.create(scope: scope)
    end
  end

  def update_profile(scope, id, attrs) do
    with :ok <- Ncm.authorize(scope, @perm_script),
         {:ok, profile} <- Profile.get_by_id(id, scope: scope) do
      profile |> Ash.Changeset.for_update(:update, attrs) |> Ash.update(scope: scope)
    end
  end

  def list_revisions(scope, opts \\ []) do
    with :ok <- Ncm.authorize(scope, @perm_view),
         {:ok, sort_spec} <-
           resolve_revision_sort(Keyword.get(opts, :sort_by), Keyword.get(opts, :sort_dir)),
         {:ok, secrets_masked} <- normalize_optional_bool(Keyword.get(opts, :secrets_masked)) do
      device_uid = Keyword.get(opts, :device_uid)
      config_format = Ncm.non_blank(Keyword.get(opts, :config_format))
      transport_used = Ncm.non_blank(Keyword.get(opts, :transport_used))
      external_revision_id = Ncm.non_blank(Keyword.get(opts, :external_revision_id))

      query =
        Revision
        |> Ash.Query.select(Revision.summary_fields())
        |> Ash.Query.sort(sort_spec)
        |> Ash.Query.limit(Keyword.get(opts, :limit, 100))

      query =
        if is_binary(device_uid) and device_uid != "",
          do: Ash.Query.filter(query, device_uid == ^device_uid),
          else: query

      query =
        if config_format,
          do: Ash.Query.filter(query, config_format == ^config_format),
          else: query

      query = filter_transport(query, transport_used)

      query =
        if is_boolean(secrets_masked),
          do: Ash.Query.filter(query, secrets_masked == ^secrets_masked),
          else: query

      query =
        if external_revision_id,
          do: Ash.Query.filter(query, external_revision_id == ^external_revision_id),
          else: query

      Ash.read(query, scope: scope)
    end
  end

  defp resolve_revision_sort(sort_by, sort_dir) do
    with {:ok, field} <- normalize_revision_sort_field(sort_by),
         {:ok, dir} <- normalize_sort_dir(sort_dir) do
      case field do
        :retrieved_at -> {:ok, [retrieved_at: dir]}
        other -> {:ok, [{other, dir}, {:retrieved_at, :desc}]}
      end
    end
  end

  defp normalize_revision_sort_field(val) when val in [nil, "", :retrieved_at, "retrieved_at"], do: {:ok, :retrieved_at}
  defp normalize_revision_sort_field(val) when val in [:transport_used, "transport_used"], do: {:ok, :transport_used}
  defp normalize_revision_sort_field(val) when val in [:secrets_masked, "secrets_masked"], do: {:ok, :secrets_masked}

  defp normalize_revision_sort_field(val) when val in [:external_revision_id, "external_revision_id"],
    do: {:ok, :external_revision_id}

  defp normalize_revision_sort_field(other), do: {:error, {:invalid_sort_by, other}}

  defp normalize_sort_dir(val) when val in [nil, "", :desc, "desc"], do: {:ok, :desc}
  defp normalize_sort_dir(val) when val in [:asc, "asc"], do: {:ok, :asc}
  defp normalize_sort_dir(other), do: {:error, {:invalid_sort_dir, other}}

  defp normalize_optional_bool(val) when val in [nil, ""], do: {:ok, nil}
  defp normalize_optional_bool(val) when val in [true, "true"], do: {:ok, true}
  defp normalize_optional_bool(val) when val in [false, "false"], do: {:ok, false}
  defp normalize_optional_bool(other), do: {:error, {:invalid_secrets_masked, other}}

  def get_revision(scope, id) do
    with :ok <- Ncm.authorize(scope, @perm_view) do
      Revision.get_by_id(id, scope: scope)
    end
  end

  def list_captures(scope, opts \\ []) do
    with :ok <- Ncm.authorize(scope, @perm_view),
         {:ok, secrets_masked} <- normalize_optional_bool(Keyword.get(opts, :secrets_masked)) do
      device_uid = Keyword.get(opts, :device_uid)
      changed_only = Keyword.get(opts, :changed_only, false)
      config_format = Ncm.non_blank(Keyword.get(opts, :config_format))
      transport_used = Ncm.non_blank(Keyword.get(opts, :transport_used))
      external_revision_id = Ncm.non_blank(Keyword.get(opts, :external_revision_id))

      query =
        Capture
        |> Ash.Query.sort(captured_at: :desc, inserted_at: :desc, id: :desc)
        |> Ash.Query.limit(Keyword.get(opts, :limit, 100))

      query =
        if is_binary(device_uid) and device_uid != "",
          do: Ash.Query.filter(query, device_uid == ^device_uid),
          else: query

      query = if changed_only, do: Ash.Query.filter(query, changed == true), else: query

      query =
        if config_format,
          do: Ash.Query.filter(query, config_format == ^config_format),
          else: query

      query = filter_transport(query, transport_used)

      query =
        if is_boolean(secrets_masked),
          do: Ash.Query.filter(query, secrets_masked == ^secrets_masked),
          else: query

      query =
        if external_revision_id,
          do: Ash.Query.filter(query, external_revision_id == ^external_revision_id),
          else: query

      Ash.read(query, scope: scope)
    end
  end

  defp filter_transport(query, nil), do: query
  defp filter_transport(query, "unknown"), do: Ash.Query.filter(query, is_nil(transport_used))
  defp filter_transport(query, val), do: Ash.Query.filter(query, transport_used == ^val)

  def list_stanzas(scope, revision_id, opts \\ []) do
    with :ok <- Ncm.authorize(scope, @perm_view),
         {:ok, stanzas} <- Stanza.list_by_revision(revision_id, scope: scope) do
      config_format = Ncm.non_blank(Keyword.get(opts, :config_format))
      yang_path = Ncm.non_blank(Keyword.get(opts, :yang_path))

      filtered =
        stanzas
        |> filter_if(config_format, &(&1.config_format == config_format))
        |> filter_if(yang_path, fn s ->
          is_binary(s.yang_path) and String.starts_with?(s.yang_path, yang_path)
        end)

      {:ok, filtered}
    end
  end

  defp filter_if(rows, nil, _fun), do: rows
  defp filter_if(rows, _val, fun), do: Enum.filter(rows, fun)

  def diff_revisions(scope, from_id, to_id, opts \\ []) do
    rev_mod = resource_mod(:revision, Revision)

    with :ok <- Ncm.authorize(scope, @perm_view),
         {:ok, from_rev} <- rev_mod.get_by_id(from_id, scope: scope),
         {:ok, to_rev} <- rev_mod.get_by_id(to_id, scope: scope),
         mode = Keyword.get(opts, :mode, "unified"),
         semantic? =
           mode == "semantic" and from_rev.config_format in ["yang_json_ietf", "yang_json"] and
             to_rev.config_format in ["yang_json_ietf", "yang_json"],
         {:ok, from_body, to_body, stanza_yang_path} <-
           resolve_diff_bodies(scope, from_rev, to_rev, semantic?, opts) do
      context_lines = Keyword.get(opts, :context_lines, 3)

      if semantic? do
        with {:ok, semantic} <- Diff.diff_yang(from_body, to_body) do
          anchored = anchor_semantic_diff_paths(semantic, stanza_yang_path)
          {:ok, Map.put(anchored, "mode", "semantic")}
        end
      else
        Diff.diff_configs(from_body, to_body, context_lines: context_lines)
      end
    end
  end

  def preview_script(scope, id, variables \\ %{}) when is_map(variables) do
    script_mod = resource_mod(:script, Script)

    with :ok <- Ncm.authorize(scope, @perm_view),
         {:ok, %Script{} = script} <- script_mod.get_by_id(id, scope: scope),
         {:ok, cli_preview} <-
           if(script.execution_kind in ["cli_chasm", "dual"],
             do: render_redacted_cli(script.cli_template || "", script.variables || [], variables),
             else: {:ok, nil}
           ),
         {:ok, ops} <-
           if(script.execution_kind in ["gnmi_set", "dual"],
             do: compile_redacted_gnmi_ops(script, variables),
             else: {:ok, []}
           ) do
      {:ok,
       %{
         "script_id" => script.id,
         "name" => script.name,
         "execution_kind" => script.execution_kind,
         "cli_preview" => cli_preview,
         "gnmi_operations" => ops,
         "dry_run" => true
       }}
    end
  end

  def preview_diagnostic(scope, id, variables \\ %{}) when is_map(variables) do
    diag_mod = resource_mod(:diagnostic, Diagnostic)

    with :ok <- Ncm.authorize(scope, @perm_view),
         {:ok, %Diagnostic{} = diag} <- diag_mod.get_by_id(id, scope: scope),
         {:ok, cli_preview} <-
           if(diag.execution_kind in ["cli_chasm", "dual"],
             do: render_redacted_cli_diagnostic(diag, variables),
             else: {:ok, nil}
           ),
         {:ok, gnmi_preview} <-
           if(diag.execution_kind in ["gnmi_get", "dual"],
             do: compile_redacted_gnmi_diag(diag, variables),
             else: {:ok, nil}
           ) do
      {:ok,
       %{
         "diagnostic_id" => diag.id,
         "name" => diag.name,
         "execution_kind" => diag.execution_kind,
         "cli_preview" => cli_preview,
         "gnmi_get" => gnmi_preview,
         "dry_run" => true
       }}
    end
  end

  defp compile_redacted_gnmi_ops(script, variables) do
    case GnmiCompiler.compile_operations(
           script.gnmi_operations || [],
           script.variables || [],
           variables,
           redact_secrets?: true
         ) do
      {:ok, compiled} -> {:ok, compiled.operations}
      {:error, errs} -> {:error, errs}
    end
  end

  defp compile_redacted_gnmi_diag(diag, variables) do
    case GnmiCompiler.compile_diagnostic_paths(
           diag.gnmi_origin || "openconfig",
           diag.gnmi_paths || [],
           diag.variables || [],
           variables,
           redact_secrets?: true
         ) do
      {:ok, compiled} ->
        {:ok,
         %{
           "origin" => compiled.origin,
           "gnmi_data_type" => diag.gnmi_data_type || "CONFIG",
           "gnmi_encoding" => diag.gnmi_encoding || "json_ietf",
           "gnmi_paths" => compiled.paths
         }}

      {:error, errs} ->
        {:error, errs}
    end
  end

  defp render_redacted_cli_diagnostic(diag, supplied) do
    vendors = diag.vendor_syntaxes || ["cisco_ios"]

    with {:ok, rendered} <- render_redacted_cli(diag.cli_template || "", diag.variables || [], supplied),
         :ok <- validate_cli_diag_vendors(diag, vendors, supplied) do
      {:ok, rendered}
    end
  end

  defp validate_cli_diag_vendors(diag, vendors, supplied) do
    Enum.reduce_while(vendors, :ok, fn vendor, :ok ->
      case ChasmCompiler.compile_diagnostic(diag.cli_template || "", diag.variables || [], vendor, supplied) do
        {:ok, _} -> {:cont, :ok}
        {:error, errs} -> {:halt, {:error, errs}}
      end
    end)
  end

  defp render_redacted_cli(template, var_defs, supplied) do
    with :ok <- ChasmCompiler.validate_template_references(template, var_defs),
         {:ok, split} <- ChasmCompiler.validate_and_split_variables(var_defs, supplied) do
      redacted = Map.new(split.secret_variables, fn {k, _} -> {k, "[REDACTED]"} end)
      values = Map.merge(split.variables, redacted)

      rendered =
        Regex.replace(~r/\$([A-Za-z_][A-Za-z0-9_]*)/, template, fn _, name ->
          Map.get(values, name, "$" <> name)
        end)

      {:ok, rendered}
    end
  end

  def search_configs(scope, query, opts \\ []) do
    with :ok <- Ncm.authorize(scope, @perm_view),
         :ok <- validate_string_param(query, :invalid_search_query) do
      actor = Ncm.scope_actor(scope)

      Search.search(
        query,
        actor,
        Keyword.take(opts, [:target, :stanza_kind, :device_uid, :config_format, :transport_used, :yang_path, :limit])
      )
    end
  end

  def list_scripts(scope) do
    with :ok <- Ncm.authorize(scope, @perm_view) do
      Script |> Ash.Query.sort(name: :asc) |> Ash.read(scope: scope)
    end
  end

  def create_script(scope, attrs) when is_map(attrs) do
    rollback? =
      Map.get(attrs, :rollback_on_failure) == true or
        Map.get(attrs, "rollback_on_failure") == true

    with :ok <- Ncm.authorize(scope, @perm_script),
         :ok <- if(rollback?, do: Ncm.authorize(scope, @perm_restore), else: :ok) do
      attrs = Map.put(attrs, :created_by_actor_id, Ncm.actor_id(scope))
      Script |> Ash.Changeset.for_create(:create, attrs) |> Ash.create(scope: scope)
    end
  end

  def list_diagnostics(scope) do
    with :ok <- Ncm.authorize(scope, @perm_view) do
      Diagnostic |> Ash.Query.sort(name: :asc) |> Ash.read(scope: scope)
    end
  end

  def create_diagnostic(scope, attrs) do
    with :ok <- Ncm.authorize(scope, @perm_diag) do
      attrs = Map.put(attrs, :created_by_actor_id, Ncm.actor_id(scope))
      Diagnostic |> Ash.Changeset.for_create(:create, attrs) |> Ash.create(scope: scope)
    end
  end

  def list_compliance_packs(scope) do
    with :ok <- Ncm.authorize(scope, @perm_view) do
      Ash.read(CompliancePack, scope: scope)
    end
  end

  def create_compliance_pack(scope, attrs) do
    with :ok <- Ncm.authorize(scope, @perm_restore) do
      CompliancePack |> Ash.Changeset.for_create(:create, attrs) |> Ash.create(scope: scope)
    end
  end

  def list_compliance_results(scope, opts \\ []) do
    with :ok <- Ncm.authorize(scope, @perm_view) do
      device_uid = Keyword.get(opts, :device_uid)

      query =
        ComplianceResult
        |> Ash.Query.sort(evaluated_at: :desc)
        |> Ash.Query.limit(100)

      query =
        if is_binary(device_uid) and device_uid != "" do
          Ash.Query.filter(query, device_uid == ^device_uid)
        else
          query
        end

      Ash.read(query, scope: scope)
    end
  end

  defp resolve_diff_bodies(scope, from_rev, to_rev, semantic?, opts) do
    stanza_key = Ncm.non_blank(Keyword.get(opts, :stanza_key))
    stanza_kind = Ncm.non_blank(Keyword.get(opts, :stanza_kind))
    parent_key = Ncm.non_blank(Keyword.get(opts, :parent_stanza_key))
    empty_side = if semantic?, do: @empty_yang_snapshot, else: ""

    cond do
      is_nil(stanza_key) and is_nil(stanza_kind) and is_nil(parent_key) ->
        {:ok, from_rev.body, to_rev.body, nil}

      is_nil(stanza_key) or is_nil(stanza_kind) ->
        {:error, :stanza_identity_requires_kind_and_key}

      true ->
        identity = {stanza_kind, parent_key, stanza_key}

        with {:ok, from_res} <- stanza_body_for(scope, from_rev.id, identity),
             {:ok, to_res} <- stanza_body_for(scope, to_rev.id, identity) do
          case {from_res, to_res} do
            {:not_found, :not_found} ->
              {:error, :stanza_not_found}

            {:not_found, {:found, to_s}} ->
              {:ok, empty_side, to_s.body, to_s.yang_path}

            {{:found, from_s}, :not_found} ->
              {:ok, from_s.body, empty_side, from_s.yang_path}

            {{:found, from_s}, {:found, to_s}} ->
              {:ok, from_s.body, to_s.body, to_s.yang_path || from_s.yang_path}
          end
        end
    end
  end

  defp stanza_body_for(scope, revision_id, {kind, parent_key, stanza_key}) do
    stanza_mod = resource_mod(:stanza, Stanza)

    with {:ok, stanzas} <- stanza_mod.list_by_revision(revision_id, scope: scope) do
      match =
        Enum.find(stanzas, fn s ->
          s.stanza_kind == kind and
            Ncm.non_blank(s.parent_stanza_key) == parent_key and
            s.stanza_key == stanza_key
        end)

      {:ok, if(match, do: {:found, %{body: match.body, yang_path: match.yang_path}}, else: :not_found)}
    end
  end

  defp anchor_semantic_diff_paths(semantic, base_path) when is_map(semantic) and is_binary(base_path) do
    trimmed = String.trim(base_path)

    if trimmed == "" or trimmed == "/" do
      semantic
    else
      prefix = String.trim_trailing(trimmed, "/")

      Map.update(semantic, "entries", [], fn entries ->
        Enum.map(entries, fn entry ->
          path = Map.get(entry, "path") || ""

          anchored =
            cond do
              path == "" or path == "/" -> prefix
              String.starts_with?(path, prefix <> "/") or path == prefix -> path
              String.contains?(path, ":/") -> path
              true -> prefix <> "/" <> String.trim_leading(path, "/")
            end

          Map.put(entry, "path", anchored)
        end)
      end)
    end
  end

  defp anchor_semantic_diff_paths(semantic, _), do: semantic

  defp validate_string_param(v, _err) when is_binary(v), do: :ok
  defp validate_string_param(_, err), do: {:error, err}

  defp resource_mod(key, default) do
    :serviceradar_web_ng
    |> Application.get_env(:ncm_query_resources, %{})
    |> Map.get(key, default)
  end
end
