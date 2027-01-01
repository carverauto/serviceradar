defmodule ServiceRadarWebNG.Ncm.Queries do
  @moduledoc """
  Read/authoring operations for NCM profiles, revisions, captures, stanzas,
  diffs, BM25/tsvector search, scripts, diagnostics, and compliance packs/verdicts.
  """

  alias ServiceRadar.NetworkConfig.Capture
  alias ServiceRadar.NetworkConfig.CompliancePack
  alias ServiceRadar.NetworkConfig.ComplianceResult
  alias ServiceRadar.NetworkConfig.Diagnostic
  alias ServiceRadar.NetworkConfig.Diff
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
    with :ok <- Ncm.authorize(scope, @perm_view) do
      device_uid = Keyword.get(opts, :device_uid)

      query =
        Revision
        |> Ash.Query.select(Revision.summary_fields())
        |> Ash.Query.sort(retrieved_at: :desc)
        |> Ash.Query.limit(Keyword.get(opts, :limit, 100))

      query =
        if is_binary(device_uid) and device_uid != "" do
          Ash.Query.filter(query, device_uid == ^device_uid)
        else
          query
        end

      Ash.read(query, scope: scope)
    end
  end

  def get_revision(scope, id) do
    with :ok <- Ncm.authorize(scope, @perm_view) do
      Revision.get_by_id(id, scope: scope)
    end
  end

  def list_captures(scope, opts \\ []) do
    with :ok <- Ncm.authorize(scope, @perm_view) do
      device_uid = Keyword.get(opts, :device_uid)
      changed_only = Keyword.get(opts, :changed_only, false)

      query =
        Capture
        |> Ash.Query.sort(captured_at: :desc, inserted_at: :desc, id: :desc)
        |> Ash.Query.limit(Keyword.get(opts, :limit, 100))

      query =
        if is_binary(device_uid) and device_uid != "" do
          Ash.Query.filter(query, device_uid == ^device_uid)
        else
          query
        end

      query = if changed_only, do: Ash.Query.filter(query, changed == true), else: query
      Ash.read(query, scope: scope)
    end
  end

  def list_stanzas(scope, revision_id) do
    with :ok <- Ncm.authorize(scope, @perm_view) do
      Stanza.list_by_revision(revision_id, scope: scope)
    end
  end

  def diff_revisions(scope, from_id, to_id, opts \\ []) do
    with :ok <- Ncm.authorize(scope, @perm_view),
         {:ok, from_rev} <- Revision.get_by_id(from_id, scope: scope),
         {:ok, to_rev} <- Revision.get_by_id(to_id, scope: scope),
         {:ok, from_body, to_body} <- resolve_diff_bodies(scope, from_rev, to_rev, opts) do
      context_lines = Keyword.get(opts, :context_lines, 3)
      Diff.diff_configs(from_body, to_body, context_lines: context_lines)
    end
  end

  def search_configs(scope, query, opts \\ []) do
    with :ok <- Ncm.authorize(scope, @perm_view),
         :ok <- validate_string_param(query, :invalid_search_query) do
      actor = Ncm.scope_actor(scope)
      Search.search(query, actor, Keyword.take(opts, [:target, :stanza_kind, :device_uid, :limit]))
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

  defp resolve_diff_bodies(scope, from_rev, to_rev, opts) do
    stanza_key = Ncm.non_blank(Keyword.get(opts, :stanza_key))
    stanza_kind = Ncm.non_blank(Keyword.get(opts, :stanza_kind))
    parent_key = Ncm.non_blank(Keyword.get(opts, :parent_stanza_key))

    cond do
      is_nil(stanza_key) and is_nil(stanza_kind) and is_nil(parent_key) ->
        {:ok, from_rev.body, to_rev.body}

      is_nil(stanza_key) or is_nil(stanza_kind) ->
        {:error, :stanza_identity_requires_kind_and_key}

      true ->
        identity = {stanza_kind, parent_key, stanza_key}

        with {:ok, from_res} <- stanza_body_for(scope, from_rev.id, identity),
             {:ok, to_res} <- stanza_body_for(scope, to_rev.id, identity) do
          case {from_res, to_res} do
            {:not_found, :not_found} -> {:error, :stanza_not_found}
            {:not_found, {:found, to_body}} -> {:ok, "", to_body}
            {{:found, from_body}, :not_found} -> {:ok, from_body, ""}
            {{:found, from_body}, {:found, to_body}} -> {:ok, from_body, to_body}
          end
        end
    end
  end

  defp stanza_body_for(scope, revision_id, {kind, parent_key, stanza_key}) do
    with {:ok, stanzas} <- Stanza.list_by_revision(revision_id, scope: scope) do
      match =
        Enum.find(stanzas, fn s ->
          s.stanza_kind == kind and
            Ncm.non_blank(s.parent_stanza_key) == parent_key and
            s.stanza_key == stanza_key
        end)

      {:ok, if(match, do: {:found, match.body}, else: :not_found)}
    end
  end

  defp validate_string_param(v, _err) when is_binary(v), do: :ok
  defp validate_string_param(_, err), do: {:error, err}
end
