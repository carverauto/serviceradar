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
  alias ServiceRadar.NetworkConfig.ChasmCompiler
  alias ServiceRadar.NetworkConfig.Downparser
  alias ServiceRadar.NetworkConfig.Ingest.Persistence
  alias ServiceRadar.NetworkConfig.InterfaceFact
  alias ServiceRadar.NetworkConfig.Projector
  alias ServiceRadar.NetworkConfig.Revision
  alias ServiceRadar.Repo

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
    evaluate_compliance? = Keyword.get(opts, :evaluate_compliance?, is_nil(parser))

    device_uid = required(attrs, :device_uid)
    kind = config_kind(attrs)
    vendor_hint = Map.get(attrs, :vendor_syntax) || Map.get(attrs, "vendor_syntax")
    body = Map.get(attrs, :body) || Map.get(attrs, "body") || ""
    return_id = Map.get(attrs, :return_id) || Map.get(attrs, "return_id")
    explicit_now = Map.get(attrs, :retrieved_at) || Map.get(attrs, "retrieved_at")

    with {:ok, parsed} <- parse_payload(body, vendor_hint, parser) do
      tx_result =
        Repo.transaction(fn ->
          Persistence.acquire_device_kind_lock!(device_uid, kind)
          now = explicit_now || DateTime.utc_now()

          run_tx(
            return_id,
            attrs,
            device_uid,
            kind,
            body,
            now,
            parsed,
            evaluate_compliance?,
            actor
          )
        end)

      case tx_result do
        {:ok, {:created, revision, capture_id}} ->
          with :ok <-
                 maybe_project(
                   kind,
                   projector,
                   device_uid,
                   revision,
                   parsed.facts,
                   capture_id,
                   actor
                 ) do
            {:ok, :created, revision, parsed.facts}
          end

        {:ok, {:reproject, reconciled, capture_id}} ->
          with :ok <-
                 maybe_project(
                   kind,
                   projector,
                   device_uid,
                   reconciled,
                   parsed.facts,
                   capture_id,
                   actor
                 ) do
            {:ok, :reprojected, reconciled, parsed.facts}
          end

        {:ok, {:unchanged, reconciled, capture_id}} ->
          with :ok <-
                 maybe_project(
                   kind,
                   projector,
                   device_uid,
                   reconciled,
                   parsed.facts,
                   capture_id,
                   actor
                 ) do
            {:ok, :unchanged, reconciled}
          end

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp maybe_project(:running, projector, device_uid, revision, facts, capture_id, actor) do
    case Repo.transaction(fn ->
           Persistence.acquire_device_kind_lock!(device_uid, :running)

           case Persistence.latest_capture(device_uid, :running, actor) do
             {:ok, %{id: ^capture_id}} ->
               case projector.(device_uid, revision, facts) do
                 :ok -> :ok
                 {:error, reason} -> Repo.rollback(reason)
               end

             {:ok, _other} ->
               :ok

             {:error, reason} ->
               Repo.rollback(reason)
           end
         end) do
      {:ok, :ok} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp maybe_project(
         _config_kind,
         _projector,
         _device_uid,
         _revision,
         _facts,
         _capture_id,
         _actor
       ), do: :ok

  @doc """
  What a resubmission of an already-recorded body should do.
  """
  @spec resume_action([term()], [term()]) :: :unchanged | :reproject
  def resume_action(stored_facts, parsed_facts)
  def resume_action([_ | _], _parsed), do: :unchanged
  def resume_action([], []), do: :unchanged
  def resume_action([], [_ | _]), do: :reproject

  defp run_tx(return_id, attrs, device_uid, kind, body, now, parsed, evaluate_compliance?, actor) do
    case Persistence.existing_capture_for_return(return_id, actor) do
      {:ok, capture, %Revision{} = existing} ->
        reconcile_replayed_capture_tx(
          capture,
          existing,
          body,
          parsed,
          now,
          evaluate_compliance?,
          actor
        )

      {:error, reason} ->
        Repo.rollback(reason)

      :none ->
        case Persistence.latest_revision(device_uid, kind, actor) do
          {:ok, latest} ->
            if unchanged?(latest && latest.content_hash, parsed.content_hash) do
              handle_unchanged_tx(
                latest,
                attrs,
                device_uid,
                kind,
                body,
                now,
                parsed,
                evaluate_compliance?,
                actor
              )
            else
              handle_changed_tx(
                latest,
                attrs,
                device_uid,
                kind,
                body,
                now,
                parsed,
                evaluate_compliance?,
                actor
              )
            end

          {:error, reason} ->
            Repo.rollback(reason)
        end
    end
  end

  defp reconcile_replayed_capture_tx(
         capture,
         existing,
         body,
         parsed,
         now,
         evaluate_compliance?,
         actor
       ) do
    with {:ok, reconciled, stanzas} <-
           Persistence.reconcile_stanzas(existing, body, parsed, now, actor),
         :ok <-
           Persistence.maybe_evaluate_compliance(
             evaluate_compliance?,
             reconciled,
             stanzas,
             now,
             actor
           ),
         {:ok, stored_facts} <- InterfaceFact.by_revision(reconciled.id, actor: actor),
         action = resume_action(stored_facts, parsed.facts),
         {:ok, final_rev} <-
           Persistence.persist_missing_facts(
             reconciled,
             stored_facts,
             parsed.facts,
             action,
             actor
           ) do
      {action, final_rev, capture.id}
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp handle_unchanged_tx(
         latest,
         attrs,
         device_uid,
         kind,
         body,
         now,
         parsed,
         evaluate_compliance?,
         actor
       ) do
    with {:ok, verified} <-
           Revision.touch_verified(latest, %{last_verified_at: now}, actor: actor),
         {:ok, reconciled, stanzas} <-
           Persistence.reconcile_stanzas(verified, body, parsed, now, actor),
         :ok <-
           Persistence.maybe_evaluate_compliance(
             evaluate_compliance?,
             reconciled,
             stanzas,
             now,
             actor
           ),
         {:ok, stored_facts} <- InterfaceFact.by_revision(reconciled.id, actor: actor),
         action = resume_action(stored_facts, parsed.facts),
         {:ok, final_rev} <-
           Persistence.persist_missing_facts(
             reconciled,
             stored_facts,
             parsed.facts,
             action,
             actor
           ),
         {:ok, capture} <-
           Persistence.record_capture(
             attrs,
             device_uid,
             kind,
             final_rev.id,
             final_rev.id,
             now,
             false,
             0,
             0,
             actor
           ) do
      {action, final_rev, capture.id}
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp handle_changed_tx(
         latest,
         attrs,
         device_uid,
         kind,
         body,
         now,
         parsed,
         evaluate_compliance?,
         actor
       ) do
    with {:ok, {lines_added, lines_removed}} <- Persistence.compute_diff_counts(latest, body),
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
         },
         {:ok, revision} <- Revision.create(create_attrs, actor: actor),
         {:ok, stored_facts} <- InterfaceFact.by_revision(revision.id, actor: actor),
         action = resume_action(stored_facts, parsed.facts),
         {:ok, revision} <-
           Persistence.persist_missing_facts(revision, stored_facts, parsed.facts, action, actor),
         {:ok, revision, stanzas} <-
           Persistence.reconcile_stanzas(revision, body, parsed, now, actor),
         :ok <-
           Persistence.maybe_evaluate_compliance(
             evaluate_compliance?,
             revision,
             stanzas,
             now,
             actor
           ),
         {:ok, capture} <-
           Persistence.record_capture(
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
           ) do
      {:created, revision, capture.id}
    else
      {:error, reason} -> Repo.rollback(reason)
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
           vendor_syntax:
             if(is_binary(vendor_hint) and String.trim(vendor_hint) != "",
               do: ChasmCompiler.normalize_vendor(vendor_hint),
               else: "unknown"
             ),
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
