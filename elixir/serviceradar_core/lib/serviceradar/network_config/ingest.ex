defmodule ServiceRadar.NetworkConfig.Ingest do
  @moduledoc """
  Persist a verbatim config revision scoped by `(device_uid, config_kind)`,
  append chronological capture history (`platform.network_config_captures`),
  decompose immutable stanzas (`platform.network_config_stanzas`), parse
  interface facts, evaluate compliance policy packs, and project Prefix /
  Interface updates.

  Volatile headers are normalized solely when computing `content_hash`.
  Stored `body` text stays 100% verbatim and unaltered so rollbacks never break
  AAA/SNMP/BGP/TACACS/local secrets. On rollback (`A -> B -> A`), revision `A`
  is reused without overwriting its original `retrieved_at` while a new capture
  records `previous_revision_id: B`, `changed: true`, and exact diff line counts.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.NetworkConfig.Capture
  alias ServiceRadar.NetworkConfig.Compliance
  alias ServiceRadar.NetworkConfig.Diff
  alias ServiceRadar.NetworkConfig.Downparser
  alias ServiceRadar.NetworkConfig.InterfaceFact
  alias ServiceRadar.NetworkConfig.Projector
  alias ServiceRadar.NetworkConfig.Revision
  alias ServiceRadar.NetworkConfig.Stanza

  @type submit_result ::
          {:ok, :unchanged, Revision.t()}
          | {:ok, :reprojected, Revision.t(), [map()]}
          | {:ok, :created, Revision.t(), [map()]}
          | {:error, term()}

  @spec content_hash(String.t()) :: String.t()
  def content_hash(body) when is_binary(body) do
    :sha256
    |> :crypto.hash(body)
    |> Base.encode16(case: :lower)
  end

  @spec unchanged?(String.t() | nil, String.t()) :: boolean()
  def unchanged?(latest_hash, hash) when is_binary(hash) do
    is_binary(latest_hash) and latest_hash == hash
  end

  @spec submit(map(), keyword()) :: submit_result()
  def submit(attrs, opts \\ []) when is_map(attrs) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:network_config_ingest))
    parser = Keyword.get(opts, :parser)
    projector = Keyword.get(opts, :projector, &Projector.project/3)
    record_capture? = Keyword.get(opts, :record_capture?, true)
    evaluate_compliance? = Keyword.get(opts, :evaluate_compliance?, is_nil(parser))

    device_uid = required(attrs, :device_uid)
    kind = config_kind(attrs)
    vendor_hint = Map.get(attrs, :vendor_syntax) || Map.get(attrs, "vendor_syntax")
    body = Map.get(attrs, :body) || Map.get(attrs, "body") || ""
    return_id = Map.get(attrs, :return_id) || Map.get(attrs, "return_id")
    now = Map.get(attrs, :retrieved_at) || Map.get(attrs, "retrieved_at") || DateTime.utc_now()

    case existing_capture_for_return(return_id, actor) do
      {:ok, %Revision{} = existing} ->
        {:ok, :unchanged, existing}

      {:error, reason} ->
        {:error, reason}

      :none ->
        with {:ok, parsed} <- parse_payload(body, vendor_hint, parser),
             {:ok, latest} <- latest_revision(device_uid, kind, actor) do
          if unchanged?(latest && latest.content_hash, parsed.content_hash) do
            handle_unchanged(
              latest,
              attrs,
              device_uid,
              kind,
              now,
              parsed,
              record_capture?,
              evaluate_compliance?,
              projector,
              actor
            )
          else
            handle_changed(
              latest,
              attrs,
              device_uid,
              kind,
              body,
              now,
              parsed,
              record_capture?,
              evaluate_compliance?,
              projector,
              actor
            )
          end
        end
    end
  end

  @doc """
  What a resubmission of an already-recorded body should do.
  """
  @spec resume_action([term()], [term()]) :: :unchanged | :reproject
  def resume_action(stored_facts, parsed_facts)
  def resume_action([_ | _], _parsed), do: :unchanged
  def resume_action([], []), do: :unchanged
  def resume_action([], [_ | _]), do: :reproject

  defp existing_capture_for_return(return_id, actor)
       when is_binary(return_id) and return_id != "" do
    case Capture.get_by_return_id(return_id, actor: actor) do
      {:ok, %Capture{revision_id: rev_id}} ->
        Revision.get_by_id(rev_id, actor: actor)

      {:error, %Ash.Error.Query.NotFound{}} ->
        :none

      {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Query.NotFound{}]}} ->
        :none

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp existing_capture_for_return(_, _actor), do: :none

  defp handle_unchanged(
         latest,
         attrs,
         device_uid,
         kind,
         now,
         parsed,
         record_capture?,
         evaluate_compliance?,
         projector,
         actor
       ) do
    with {:ok, verified} <- Revision.touch_verified(latest, %{last_verified_at: now}, actor: actor),
         {:ok, reconciled} <- reconcile_stanzas(verified, parsed, now, actor),
         :ok <-
           maybe_record_capture(
             record_capture?,
             attrs,
             device_uid,
             kind,
             reconciled.id,
             reconciled.id,
             now,
             false,
             0,
             0,
             actor
           ),
         :ok <- maybe_evaluate_compliance(evaluate_compliance?, reconciled, parsed.stanzas, now, actor) do
      resume(reconciled, device_uid, parsed.facts, projector, actor)
    end
  end

  defp handle_changed(
         latest,
         attrs,
         device_uid,
         kind,
         body,
         now,
         parsed,
         record_capture?,
         evaluate_compliance?,
         projector,
         actor
       ) do
    with {:ok, {lines_added, lines_removed}} <- compute_diff_counts(latest, body) do
      create_attrs = %{
        device_uid: device_uid,
        source: required(attrs, :source),
        config_kind: kind,
        retrieved_at: now,
        last_verified_at: now,
        content_hash: parsed.content_hash,
        body: body,
        parser_version: parsed.parser_version,
        vendor_syntax: parsed.vendor_syntax,
        stanza_count: length(parsed.stanzas)
      }

      with {:ok, revision} <- Revision.create(create_attrs, actor: actor),
           :ok <- persist_facts(revision, parsed.facts, actor),
           :ok <- persist_missing_stanzas(revision, parsed.stanzas, actor),
           :ok <-
             maybe_record_capture(
               record_capture?,
               attrs,
               device_uid,
               kind,
               revision.id,
               latest && latest.id,
               now,
               true,
               lines_added,
               lines_removed,
               actor
             ),
           :ok <- maybe_evaluate_compliance(evaluate_compliance?, revision, parsed.stanzas, now, actor),
           :ok <- projector.(device_uid, revision, parsed.facts) do
        {:ok, :created, revision, parsed.facts}
      end
    end
  end

  defp parse_payload(body, vendor_hint, nil) do
    case Downparser.parse_v2(body, vendor_hint) do
      {:ok, out} ->
        {:ok,
         %{
           content_hash: out.content_hash,
           vendor_syntax: out.vendor_syntax,
           parser_version: out.parser_version,
           facts: out.interface_facts,
           stanzas: out.stanzas
         }}

      {:error, reason} ->
        {:error, {:parse_failed, reason}}
    end
  end

  defp parse_payload(body, vendor_hint, parser) when is_function(parser, 1) do
    case parser.(body) do
      {:ok, facts} when is_list(facts) ->
        {:ok,
         %{
           content_hash: content_hash(body),
           vendor_syntax: vendor_hint || "unknown",
           parser_version: Downparser.parser_version(),
           facts: facts,
           stanzas: []
         }}

      {:error, reason} ->
        {:error, {:parse_failed, reason}}

      other ->
        {:error, {:parse_failed, other}}
    end
  end

  defp reconcile_stanzas(%Revision{} = revision, %{stanzas: []}, _now, _actor), do: {:ok, revision}

  defp reconcile_stanzas(%Revision{} = revision, parsed, now, actor) do
    with {:ok, stored_stanzas} <- Stanza.list_by_revision(revision.id, actor: actor) do
      if stored_stanzas == [] do
        with :ok <- persist_stanzas(revision, parsed.stanzas, actor),
             {:ok, updated} <-
               Revision.reconcile_v2(
                 revision,
                 %{
                   last_verified_at: now,
                   stanza_count: length(parsed.stanzas),
                   vendor_syntax: parsed.vendor_syntax,
                   parser_version: parsed.parser_version
                 },
                 actor: actor
               ) do
          {:ok, updated}
        end
      else
        {:ok, revision}
      end
    end
  end

  defp persist_missing_stanzas(_revision, [], _actor), do: :ok

  defp persist_missing_stanzas(revision, stanzas, actor) do
    with {:ok, stored} <- Stanza.list_by_revision(revision.id, actor: actor) do
      if stored == [] do
        persist_stanzas(revision, stanzas, actor)
      else
        :ok
      end
    end
  end

  defp resume(%Revision{} = revision, device_uid, parsed_facts, projector, actor) do
    with {:ok, stored} <- InterfaceFact.by_revision(revision.id, actor: actor) do
      case resume_action(stored, parsed_facts) do
        :unchanged ->
          {:ok, :unchanged, revision}

        :reproject ->
          with :ok <- persist_facts(revision, parsed_facts, actor),
               :ok <- projector.(device_uid, revision, parsed_facts) do
            {:ok, :reprojected, revision, parsed_facts}
          end
      end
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
        facts: stanza.facts || %{}
      }

      case Stanza.create(attrs, actor: actor) do
        {:ok, _} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp maybe_evaluate_compliance(false, _revision, _stanzas, _now, _actor), do: :ok

  defp maybe_evaluate_compliance(true, revision, stanzas, now, actor) do
    case Compliance.evaluate_revision(revision, stanzas, actor: actor, evaluated_at: now) do
      {:ok, _results} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp maybe_record_capture(false, _, _, _, _, _, _, _, _, _, _), do: :ok

  defp maybe_record_capture(
         true,
         attrs,
         device_uid,
         kind,
         rev_id,
         prev_rev_id,
         now,
         changed,
         lines_added,
         lines_removed,
         actor
       ) do
    case Capture.create(
           %{
             device_uid: device_uid,
             config_kind: kind,
             source: required(attrs, :source),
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
         ) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp latest_revision(device_uid, kind, actor) do
    case Revision.latest_for_device_and_kind(device_uid, kind, actor: actor) do
      {:ok, [%Revision{} = revision | _]} -> {:ok, revision}
      {:ok, []} -> {:ok, nil}
      {:ok, %Revision{} = revision} -> {:ok, revision}
      {:ok, nil} -> {:ok, nil}
      {:error, reason} -> {:error, reason}
    end
  end

  defp compute_diff_counts(nil, body), do: {:ok, {count_lines(body), 0}}

  defp compute_diff_counts(%Revision{body: from_body}, to_body) do
    case Diff.diff_configs(from_body, to_body, context_lines: 0) do
      {:ok, %{"lines_added" => a, "lines_removed" => r}} -> {:ok, {a, r}}
      {:error, reason} -> {:error, {:diff_failed, reason}}
    end
  end

  defp count_lines(""), do: 0

  defp count_lines(text) do
    lines = String.split(text, "\n")
    if String.ends_with?(text, "\n"), do: max(length(lines) - 1, 0), else: length(lines)
  end

  defp config_kind(attrs) do
    case Map.get(attrs, :config_kind) || Map.get(attrs, "config_kind") || :running do
      kind when kind in [:running, "running"] -> :running
      kind when kind in [:startup, "startup"] -> :startup
      other -> other
    end
  end

  defp required(attrs, key) do
    case Map.get(attrs, key, Map.get(attrs, Atom.to_string(key))) do
      value when is_binary(value) and value != "" -> value
      _ -> raise ArgumentError, "network config ingest is missing #{inspect(key)}"
    end
  end
end
