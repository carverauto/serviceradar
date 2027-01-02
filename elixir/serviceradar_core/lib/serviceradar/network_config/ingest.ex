defmodule ServiceRadar.NetworkConfig.Ingest do
  @moduledoc """
  Persist a verbatim configuration revision,
  append chronological capture history (`platform.network_config_captures`),
  decompose immutable stanzas (`platform.network_config_stanzas`), parse
  interface facts, evaluate compliance policy packs, and project Prefix /
  Interface updates.

  Drift comparisons use the device, configuration kind, format and scope.
  CLI header normalization and YANG canonicalization affect hashing only.

  After persistence, ingest attempts a separate `IrProjector` projection
  when a CUE worker is available. A missing active pack or a projection
  error leaves the backup intact.
  Stored `body` text stays 100% verbatim and unaltered so rollbacks never break
  AAA/SNMP/BGP/TACACS/local secrets. On rollback (`A -> B -> A`), revision `A`
  is reused without overwriting its original `retrieved_at` while a new capture
  records `previous_revision_id: B`, `changed: true`, and exact diff line counts.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.NetworkConfig.ChasmCompiler
  alias ServiceRadar.NetworkConfig.CueEvalPool
  alias ServiceRadar.NetworkConfig.Downparser
  alias ServiceRadar.NetworkConfig.Ingest.Persistence
  alias ServiceRadar.NetworkConfig.InterfaceFact
  alias ServiceRadar.NetworkConfig.IrProjector
  alias ServiceRadar.NetworkConfig.Projector
  alias ServiceRadar.NetworkConfig.Revision
  alias ServiceRadar.Repo

  require Logger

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
    evaluate_ir? = Keyword.get(opts, :evaluate_ir?, is_nil(parser))
    ir_projector = Keyword.get(opts, :ir_projector)

    device_uid = required(attrs, :device_uid)
    kind = config_kind(attrs)
    vendor_hint = Map.get(attrs, :vendor_syntax) || Map.get(attrs, "vendor_syntax")
    cfg_format = config_format(attrs)
    transport_used = transport_used(attrs)
    secrets_masked = secrets_masked(attrs)
    external_revision_id = external_revision_id(attrs)
    yang_models = yang_models(attrs)
    scope_paths = scope_paths(attrs)
    body = Map.get(attrs, :body) || Map.get(attrs, "body") || ""
    return_id = Map.get(attrs, :return_id) || Map.get(attrs, "return_id")
    explicit_now = Map.get(attrs, :retrieved_at) || Map.get(attrs, "retrieved_at")

    includes_implicit_defaults? =
      Map.get(attrs, :includes_implicit_defaults) == true or
        Map.get(attrs, "includes_implicit_defaults") == true

    with {:ok, parsed} <- parse_payload(body, cfg_format, vendor_hint, parser) do
      parsed =
        parsed
        |> Map.put(:config_format, cfg_format)
        |> Map.put(:transport_used, transport_used)
        |> Map.put(:secrets_masked, secrets_masked)
        |> Map.put(:external_revision_id, external_revision_id)
        |> Map.put(:yang_models, yang_models)
        |> Map.put(:scope_paths, scope_paths)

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
            includes_implicit_defaults?,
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
            :ok = maybe_project_ir(evaluate_ir?, ir_projector, revision, actor)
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
            :ok = maybe_project_ir(evaluate_ir?, ir_projector, reconciled, actor)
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
            :ok = maybe_project_ir(evaluate_ir?, ir_projector, reconciled, actor)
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

  defp maybe_project(_kind, _projector, _device_uid, _revision, _facts, _capture_id, _actor),
    do: :ok

  defp maybe_project_ir(false, _ir_projector, _revision, _actor), do: :ok

  defp maybe_project_ir(true, custom_projector, revision, actor)
       when is_function(custom_projector, 2) do
    run_ir_projector(custom_projector, revision, actor)
  end

  defp maybe_project_ir(true, nil, revision, actor) do
    if CueEvalPool.available?() do
      run_ir_projector(&IrProjector.project_revision/2, revision, actor)
    else
      :ok
    end
  end

  defp run_ir_projector(projector_fn, revision, actor) do
    case projector_fn.(revision, actor: actor) do
      {:ok, _} ->
        :ok

      {:ok, _, _} ->
        :ok

      {:error, reason} ->
        Logger.warning("NCM CUE IR projection skipped on ingest",
          device_uid: revision.device_uid,
          reason: inspect(reason)
        )

        :ok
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

  defp run_tx(
         return_id,
         attrs,
         device_uid,
         kind,
         body,
         now,
         parsed,
         evaluate_compliance?,
         includes_implicit_defaults?,
         actor
       ) do
    case Persistence.existing_capture_for_return(return_id, actor) do
      {:ok, capture, %Revision{} = existing} ->
        reconcile_replayed_capture_tx(
          capture,
          existing,
          body,
          parsed,
          evaluate_compliance?,
          includes_implicit_defaults?,
          actor
        )

      {:error, reason} ->
        Repo.rollback(reason)

      :none ->
        case Persistence.latest_comparable_revision(
               device_uid,
               kind,
               parsed.config_format,
               parsed.scope_paths,
               actor
             ) do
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
                includes_implicit_defaults?,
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
                includes_implicit_defaults?,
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
         evaluate_compliance?,
         includes_implicit_defaults?,
         actor
       ) do
    verified_at = existing.last_verified_at || capture.captured_at

    with {:ok, upgraded} <-
           Persistence.maybe_upgrade_implicit_defaults(
             existing,
             includes_implicit_defaults?,
             verified_at,
             actor
           ),
         {:ok, upgraded} <-
           Persistence.maybe_reconcile_vendor_syntax(upgraded, parsed, verified_at, actor),
         {:ok, reconciled, stanzas} <-
           Persistence.reconcile_stanzas(upgraded, body, parsed, verified_at, actor),
         :ok <-
           Persistence.maybe_evaluate_compliance(
             evaluate_compliance?,
             reconciled,
             stanzas,
             capture.captured_at,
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
         includes_implicit_defaults?,
         actor
       ) do
    with {:ok, verified} <-
           Persistence.touch_or_upgrade_verified(latest, includes_implicit_defaults?, now, actor),
         {:ok, verified} <- Persistence.maybe_mark_secrets_masked(verified, parsed, actor),
         {:ok, verified} <-
           Persistence.maybe_reconcile_vendor_syntax(verified, parsed, now, actor),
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
             parsed,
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
         includes_implicit_defaults?,
         actor
       ) do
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
      config_format: Map.get(parsed, :config_format, "cli_text"),
      transport_used: Map.get(parsed, :transport_used),
      secrets_masked: Map.get(parsed, :secrets_masked, false),
      external_revision_id: Map.get(parsed, :external_revision_id),
      yang_models: Map.get(parsed, :yang_models, []),
      scope_paths: Map.get(parsed, :scope_paths, []),
      stanza_count: length(parsed.stanzas),
      includes_implicit_defaults: includes_implicit_defaults?
    }

    with {:ok, revision} <- Revision.create(create_attrs, actor: actor),
         {:ok, revision} <- Persistence.maybe_mark_secrets_masked(revision, parsed, actor),
         {:ok, revision} <-
           Persistence.maybe_upgrade_implicit_defaults(
             revision,
             includes_implicit_defaults?,
             now,
             actor
           ),
         {:ok, revision} <-
           Persistence.maybe_reconcile_vendor_syntax(revision, parsed, now, actor),
         {:ok, {lines_added, lines_removed}} <-
           Persistence.compute_diff_counts(latest, revision.body),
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
             parsed,
             actor
           ) do
      {:created, revision, capture.id}
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp parse_payload(body, cfg_format, vendor_hint, nil) do
    result =
      if cfg_format in ["yang_json_ietf", "yang_json", "yang_xml"] do
        Downparser.parse_v3(body, cfg_format, vendor_hint)
      else
        Downparser.parse_v2(body, vendor_hint)
      end

    case result do
      {:ok, out} ->
        {:ok,
         %{
           content_hash: out.content_hash,
           vendor_syntax: Persistence.resolve_vendor_syntax(out.vendor_syntax, vendor_hint),
           parser_version: out.parser_version,
           facts: out.interface_facts,
           stanzas: out.stanzas
         }}

      {:error, reason} ->
        {:error, {:parse_failed, reason}}
    end
  end

  defp parse_payload(body, _cfg_format, vendor_hint, parser) when is_function(parser, 1) do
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
      kind when kind in [:scoped_gnmi, "scoped_gnmi"] -> :scoped_gnmi
      other -> other
    end
  end

  defp config_format(attrs) do
    case Map.get(attrs, :config_format) || Map.get(attrs, "config_format") || "cli_text" do
      fmt when fmt in ["cli_text", "yang_json_ietf", "yang_json", "yang_xml"] -> fmt
      _ -> "cli_text"
    end
  end

  defp transport_used(attrs) do
    case Map.get(attrs, :transport_used) || Map.get(attrs, "transport_used") do
      t when t in ["ssh", "telnet", "gnmi", "external_ncm"] -> t
      _ -> nil
    end
  end

  defp secrets_masked(attrs) do
    case Map.fetch(attrs, :secrets_masked) do
      {:ok, val} when is_boolean(val) -> val
      _ -> Map.get(attrs, "secrets_masked") == true
    end
  end

  defp external_revision_id(attrs) do
    case Map.get(attrs, :external_revision_id) || Map.get(attrs, "external_revision_id") do
      val when is_binary(val) ->
        case String.trim(val) do
          "" -> nil
          trimmed -> trimmed
        end

      _ ->
        nil
    end
  end

  defp yang_models(attrs) do
    case Map.get(attrs, :yang_models) || Map.get(attrs, "yang_models") do
      list when is_list(list) -> list
      _ -> []
    end
  end

  defdelegate canonical_scope_paths(list), to: Persistence

  defp scope_paths(attrs) do
    Persistence.canonical_scope_paths(
      Map.get(attrs, :scope_paths) || Map.get(attrs, "scope_paths")
    )
  end

  defp required(attrs, key) do
    case Map.get(attrs, key, Map.get(attrs, Atom.to_string(key))) do
      value when is_binary(value) and value != "" -> value
      _ -> raise ArgumentError, "network config ingest is missing #{inspect(key)}"
    end
  end
end
