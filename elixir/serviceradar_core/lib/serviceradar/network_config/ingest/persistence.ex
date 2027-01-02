defmodule ServiceRadar.NetworkConfig.Ingest.Persistence do
  @moduledoc """
  Database locking, revision/capture lookups, stanza & interface-fact
  reconciliation, compliance evaluation, and diff-count helpers used inside
  `ServiceRadar.NetworkConfig.Ingest` transactions.
  """

  alias Ash.Error.Query.NotFound
  alias ServiceRadar.NetworkConfig.Capture
  alias ServiceRadar.NetworkConfig.Compliance
  alias ServiceRadar.NetworkConfig.CuePack
  alias ServiceRadar.NetworkConfig.Diff
  alias ServiceRadar.NetworkConfig.Downparser
  alias ServiceRadar.NetworkConfig.GnmiPath
  alias ServiceRadar.NetworkConfig.InterfaceFact
  alias ServiceRadar.NetworkConfig.Revision
  alias ServiceRadar.NetworkConfig.Stanza
  alias ServiceRadar.Repo

  @spec resolve_vendor_syntax(String.t() | nil, String.t() | nil) :: String.t()
  def resolve_vendor_syntax(detected, vendor_hint) do
    norm_hint =
      if is_binary(vendor_hint),
        do: vendor_hint |> String.trim() |> String.downcase()

    cond do
      is_binary(detected) and detected != "" and detected != "unknown" ->
        detected

      is_binary(norm_hint) and CuePack.valid_vendor_syntax?(norm_hint) ->
        norm_hint

      is_binary(detected) and detected != "" ->
        detected

      true ->
        "unknown"
    end
  end

  @spec acquire_device_kind_lock!(String.t(), atom() | String.t()) :: :ok
  def acquire_device_kind_lock!(device_uid, kind) do
    lock_key = "ncm_ingest:#{device_uid}:#{kind}"
    Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [lock_key])
    :ok
  end

  @spec existing_capture_for_return(String.t() | nil, map()) ::
          {:ok, Capture.t(), Revision.t()} | :none | {:error, term()}
  def existing_capture_for_return(return_id, actor)
      when is_binary(return_id) and return_id != "" do
    case Capture.get_by_return_id(return_id, actor: actor) do
      {:ok, %Capture{revision_id: rev_id} = capture} ->
        with {:ok, %Revision{} = revision} <- Revision.get_by_id(rev_id, actor: actor) do
          {:ok, capture, revision}
        end

      {:error, %NotFound{}} ->
        :none

      {:error, %Ash.Error.Invalid{errors: [%NotFound{}]}} ->
        :none

      {:error, reason} ->
        {:error, reason}
    end
  end

  def existing_capture_for_return(_, _actor), do: :none

  @spec latest_capture(String.t(), atom(), map()) :: {:ok, Capture.t() | nil} | {:error, term()}
  def latest_capture(device_uid, kind, actor) do
    case Capture.latest_for_device_and_kind(device_uid, kind, actor: actor) do
      {:ok, [%Capture{} = capture | _]} -> {:ok, capture}
      {:ok, []} -> {:ok, nil}
      {:ok, %Capture{} = capture} -> {:ok, capture}
      {:ok, nil} -> {:ok, nil}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec canonical_scope_paths(term()) :: [map()]
  def canonical_scope_paths(list) when is_list(list) do
    list
    |> Enum.flat_map(&normalize_scope_entry/1)
    |> Enum.uniq()
    |> Enum.sort_by(&{&1["origin"], &1["path"]})
  end

  def canonical_scope_paths(_), do: []

  defp normalize_scope_entry(entry) when is_map(entry) do
    raw_path = Map.get(entry, "path") || Map.get(entry, :path)

    if is_binary(raw_path) and String.trim(raw_path) != "" do
      origin = GnmiPath.fetch_origin(entry, "origin", "")
      [%{"origin" => origin, "path" => canonicalize_scope_path(raw_path)}]
    else
      []
    end
  end

  defp normalize_scope_entry(entry) when is_binary(entry) do
    trimmed = String.trim(entry)

    if trimmed == "" do
      []
    else
      {origin, raw_path} =
        case String.split(trimmed, ":/", parts: 2) do
          [o, rest] when o != "" -> {o, "/" <> rest}
          _ -> {"", trimmed}
        end

      [%{"origin" => origin, "path" => canonicalize_scope_path(raw_path)}]
    end
  end

  defp normalize_scope_entry(_), do: []

  defp canonicalize_scope_path(path) do
    case GnmiPath.canonical_path(path) do
      {:ok, canonical} -> canonical
      _ -> String.trim(path)
    end
  end

  @spec latest_comparable_revision(String.t(), atom(), String.t(), [map()], map()) ::
          {:ok, Revision.t() | nil} | {:error, term()}
  def latest_comparable_revision(device_uid, kind, cfg_format, canonical_scopes, actor) do
    kind_str = Atom.to_string(kind)

    with {:ok, rev_id} <-
           latest_comparable_revision_id(device_uid, kind_str, cfg_format, canonical_scopes) do
      case rev_id do
        nil -> {:ok, nil}
        id -> Revision.get_by_id(id, actor: actor)
      end
    end
  end

  defp latest_comparable_revision_id(device_uid, kind_str, cfg_format, []) do
    capture_sql = """
    SELECT r.id::text
    FROM platform.network_config_captures c
    INNER JOIN platform.network_config_revisions r ON r.id = c.revision_id
    WHERE c.device_uid = $1
      AND c.config_kind = $2
      AND r.config_format = $3
      AND r.scope_paths = '[]'::jsonb
    ORDER BY c.captured_at DESC, c.inserted_at DESC, c.id DESC
    LIMIT 1
    """

    fallback_sql = """
    SELECT r.id::text
    FROM platform.network_config_revisions r
    WHERE r.device_uid = $1
      AND r.config_kind = $2
      AND r.config_format = $3
      AND r.scope_paths = '[]'::jsonb
    ORDER BY r.retrieved_at DESC, r.inserted_at DESC
    LIMIT 1
    """

    query_first_id(capture_sql, fallback_sql, [device_uid, kind_str, cfg_format])
  end

  defp latest_comparable_revision_id(device_uid, kind_str, cfg_format, scopes) do
    scopes_json = Jason.encode!(scopes)
    len = length(scopes)

    capture_sql = """
    SELECT r.id::text
    FROM platform.network_config_captures c
    INNER JOIN platform.network_config_revisions r ON r.id = c.revision_id
    WHERE c.device_uid = $1
      AND c.config_kind = $2
      AND r.config_format = $3
      AND r.scope_paths @> $4::jsonb
      AND $4::jsonb @> r.scope_paths
      AND jsonb_array_length(r.scope_paths) = $5
    ORDER BY c.captured_at DESC, c.inserted_at DESC, c.id DESC
    LIMIT 1
    """

    fallback_sql = """
    SELECT r.id::text
    FROM platform.network_config_revisions r
    WHERE r.device_uid = $1
      AND r.config_kind = $2
      AND r.config_format = $3
      AND r.scope_paths @> $4::jsonb
      AND $4::jsonb @> r.scope_paths
      AND jsonb_array_length(r.scope_paths) = $5
    ORDER BY r.retrieved_at DESC, r.inserted_at DESC
    LIMIT 1
    """

    query_first_id(capture_sql, fallback_sql, [device_uid, kind_str, cfg_format, scopes_json, len])
  end

  defp query_first_id(capture_sql, fallback_sql, params) do
    case Repo.query(capture_sql, params) do
      {:ok, %{rows: [[id]]}} when is_binary(id) ->
        {:ok, id}

      {:ok, %{rows: []}} ->
        case Repo.query(fallback_sql, params) do
          {:ok, %{rows: [[id]]}} when is_binary(id) -> {:ok, id}
          {:ok, %{rows: []}} -> {:ok, nil}
          {:error, reason} -> {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec maybe_reconcile_vendor_syntax(Revision.t(), map(), DateTime.t(), map()) ::
          {:ok, Revision.t()} | {:error, term()}
  def maybe_reconcile_vendor_syntax(
        %Revision{vendor_syntax: existing_vendor} = revision,
        %{vendor_syntax: incoming_vendor} = parsed,
        verified_at,
        actor
      )
      when (is_nil(existing_vendor) or existing_vendor in ["", "unknown"]) and
             is_binary(incoming_vendor) and
             incoming_vendor != "" and incoming_vendor != "unknown" do
    if CuePack.valid_vendor_syntax?(incoming_vendor) do
      Revision.reconcile_v2(
        revision,
        %{
          last_verified_at: verified_at,
          stanza_count: revision.stanza_count,
          vendor_syntax: incoming_vendor,
          parser_version: Map.get(parsed, :parser_version) || revision.parser_version
        },
        actor: actor
      )
    else
      {:ok, revision}
    end
  end

  def maybe_reconcile_vendor_syntax(revision, _parsed, _verified_at, _actor), do: {:ok, revision}

  @spec reconcile_stanzas(Revision.t(), String.t(), map(), DateTime.t(), map()) ::
          {:ok, Revision.t(), [Stanza.t()]} | {:error, term()}
  def reconcile_stanzas(%Revision{} = revision, incoming_body, parsed, now, actor) do
    with {:ok, stored_stanzas} <- Stanza.list_by_revision(revision.id, actor: actor) do
      cond do
        stored_stanzas != [] and revision.stanza_count == length(stored_stanzas) ->
          {:ok, revision, stored_stanzas}

        parsed.stanzas == [] and stored_stanzas == [] ->
          {:ok, revision, []}

        true ->
          with {:ok, source} <- canonical_stanzas_for_revision(revision, incoming_body, parsed) do
            persist_and_reload_stanzas(revision, stored_stanzas, source, now, actor)
          end
      end
    end
  end

  defp canonical_stanzas_for_revision(%Revision{body: body}, incoming_body, parsed)
       when body == incoming_body do
    {:ok, parsed}
  end

  defp canonical_stanzas_for_revision(
         %Revision{body: body, vendor_syntax: vendor, config_format: cfg_format},
         _incoming,
         parsed
       ) do
    if parsed.stanzas == [] do
      {:ok, parsed}
    else
      hint = if is_binary(vendor) and vendor != "unknown", do: vendor

      parse_res =
        if cfg_format in ["yang_json_ietf", "yang_json", "yang_xml"] do
          Downparser.parse_v3(body, cfg_format, hint)
        else
          Downparser.parse_v2(body, hint)
        end

      case parse_res do
        {:ok, out} ->
          {:ok,
           %{
             stanzas: out.stanzas,
             vendor_syntax: resolve_vendor_syntax(out.vendor_syntax, hint),
             parser_version: out.parser_version
           }}

        {:error, reason} ->
          {:error, {:parse_failed, reason}}
      end
    end
  end

  defp persist_and_reload_stanzas(revision, stored_stanzas, source, now, actor) do
    existing_keys =
      MapSet.new(stored_stanzas, fn s ->
        {s.stanza_kind, s.parent_stanza_key || "", s.stanza_key}
      end)

    missing =
      Enum.reject(source.stanzas, fn s ->
        key = {s.stanza_kind, s.parent_stanza_key || "", s.stanza_key}
        MapSet.member?(existing_keys, key)
      end)

    if missing != [] or revision.stanza_count != length(source.stanzas) do
      with :ok <- persist_stanzas(revision, missing, actor),
           {:ok, updated_rev} <-
             Revision.reconcile_v2(
               revision,
               %{
                 last_verified_at: now,
                 stanza_count: length(source.stanzas),
                 vendor_syntax: source.vendor_syntax,
                 parser_version: source.parser_version
               },
               actor: actor
             ),
           {:ok, final_stanzas} <- Stanza.list_by_revision(updated_rev.id, actor: actor) do
        {:ok, updated_rev, final_stanzas}
      end
    else
      {:ok, revision, stored_stanzas}
    end
  end

  @spec persist_missing_facts(Revision.t(), [term()], [map()], :unchanged | :reproject, map()) ::
          {:ok, Revision.t()} | {:error, term()}
  def persist_missing_facts(revision, _stored_facts, parsed_facts, :reproject, actor) do
    with :ok <- persist_facts(revision, parsed_facts, actor), do: {:ok, revision}
  end

  def persist_missing_facts(revision, _stored_facts, _parsed_facts, :unchanged, _actor) do
    {:ok, revision}
  end

  @spec maybe_mark_secrets_masked(Revision.t(), map(), map()) ::
          {:ok, Revision.t()} | {:error, term()}
  def maybe_mark_secrets_masked(%Revision{secrets_masked: true} = revision, _parsed, _actor),
    do: {:ok, revision}

  def maybe_mark_secrets_masked(%Revision{} = revision, %{secrets_masked: true}, actor) do
    Revision.mark_secrets_masked(revision, %{}, actor: actor)
  end

  def maybe_mark_secrets_masked(%Revision{} = revision, _parsed, _actor), do: {:ok, revision}

  @spec maybe_evaluate_compliance(boolean(), Revision.t(), [map()], DateTime.t(), map()) ::
          :ok | {:error, term()}
  def maybe_evaluate_compliance(false, _revision, _stanzas, _now, _actor), do: :ok

  def maybe_evaluate_compliance(true, revision, stanzas, now, actor) do
    case Compliance.evaluate_revision(revision, stanzas, actor: actor, evaluated_at: now) do
      {:ok, _results} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @spec touch_or_upgrade_verified(Revision.t(), boolean(), DateTime.t(), map()) ::
          {:ok, Revision.t()} | {:error, term()}
  def touch_or_upgrade_verified(
        %Revision{includes_implicit_defaults: false} = rev,
        true,
        now,
        actor
      ) do
    Revision.upgrade_implicit_defaults(
      rev,
      %{includes_implicit_defaults: true, last_verified_at: now},
      actor: actor
    )
  end

  def touch_or_upgrade_verified(rev, _incoming_defaults?, now, actor) do
    Revision.touch_verified(rev, %{last_verified_at: now}, actor: actor)
  end

  @spec maybe_upgrade_implicit_defaults(Revision.t(), boolean(), DateTime.t(), map()) ::
          {:ok, Revision.t()} | {:error, term()}
  def maybe_upgrade_implicit_defaults(
        %Revision{includes_implicit_defaults: false} = rev,
        true,
        verified_at,
        actor
      ) do
    Revision.upgrade_implicit_defaults(
      rev,
      %{includes_implicit_defaults: true, last_verified_at: verified_at},
      actor: actor
    )
  end

  def maybe_upgrade_implicit_defaults(rev, _incoming_defaults?, _verified_at, _actor),
    do: {:ok, rev}

  @spec record_capture(
          map(),
          String.t(),
          atom(),
          String.t(),
          String.t() | nil,
          DateTime.t(),
          boolean(),
          non_neg_integer(),
          non_neg_integer(),
          map(),
          map()
        ) :: {:ok, Capture.t()} | {:error, term()}
  def record_capture(
        attrs,
        device_uid,
        kind,
        rev_id,
        prev_rev_id,
        now,
        changed,
        lines_added,
        lines_removed,
        parsed,
        actor
      ) do
    source =
      case Map.get(attrs, :source, Map.get(attrs, "source")) do
        value when is_binary(value) and value != "" -> value
        _ -> raise ArgumentError, "network config ingest is missing :source"
      end

    Capture.create(
      %{
        device_uid: device_uid,
        config_kind: kind,
        source: source,
        transport_used: Map.get(parsed, :transport_used),
        config_format: Map.get(parsed, :config_format, "cli_text"),
        secrets_masked: Map.get(parsed, :secrets_masked, false),
        external_revision_id: Map.get(parsed, :external_revision_id),
        revision_id: rev_id,
        previous_revision_id: prev_rev_id,
        captured_at: now,
        changed: changed,
        lines_added: lines_added,
        lines_removed: lines_removed,
        return_id: Map.get(attrs, :return_id) || Map.get(attrs, "return_id"),
        execution_target_id:
          Map.get(attrs, :execution_target_id) || Map.get(attrs, "execution_target_id"),
        metadata: Map.get(attrs, :metadata) || Map.get(attrs, "metadata") || %{}
      },
      actor: actor
    )
  end

  @spec compute_diff_counts(Revision.t() | nil, String.t()) ::
          {:ok, {non_neg_integer(), non_neg_integer()}} | {:error, term()}
  def compute_diff_counts(nil, body), do: {:ok, {count_lines(body), 0}}

  def compute_diff_counts(%Revision{body: from_body}, to_body) do
    case Diff.diff_configs(from_body, to_body, context_lines: 0) do
      {:ok, %{"lines_added" => a, "lines_removed" => r}} -> {:ok, {a, r}}
      {:error, reason} -> {:error, {:diff_failed, reason}}
    end
  end

  defp persist_facts(revision, facts, actor) do
    Enum.reduce_while(facts, :ok, fn fact, :ok ->
      attrs = %{
        revision_id: revision.id,
        device_uid: revision.device_uid,
        if_name: fact.if_name,
        ipv4_prefix: fact.ipv4_prefix,
        ipv6_prefix: fact.ipv6_prefix,
        vlan: fact.vlan,
        description: fact.description,
        shutdown: fact.shutdown || false,
        vrf: fact.vrf
      }

      case InterfaceFact.create(attrs, actor: actor) do
        {:ok, _} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp persist_stanzas(revision, stanzas, actor) do
    Enum.reduce_while(stanzas, :ok, fn stanza, :ok ->
      attrs = %{
        revision_id: revision.id,
        device_uid: revision.device_uid,
        stanza_kind: stanza.stanza_kind,
        stanza_key: stanza.stanza_key,
        parent_stanza_key: stanza.parent_stanza_key,
        ordinal: stanza.ordinal,
        line_start: stanza.line_start,
        line_end: stanza.line_end,
        body_hash: stanza.body_hash,
        body: stanza.body,
        yang_path: Map.get(stanza, :yang_path),
        config_format:
          Map.get(stanza, :config_format) || Map.get(revision, :config_format) || "cli_text",
        facts: stanza.facts || %{}
      }

      case Stanza.create(attrs, actor: actor) do
        {:ok, _} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp count_lines(""), do: 0

  defp count_lines(text) do
    lines = String.split(text, "\n")
    if String.ends_with?(text, "\n"), do: max(length(lines) - 1, 0), else: length(lines)
  end
end
