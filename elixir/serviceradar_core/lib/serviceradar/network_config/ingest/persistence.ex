defmodule ServiceRadar.NetworkConfig.Ingest.Persistence do
  @moduledoc """
  Database locking, revision/capture lookups, stanza & interface-fact
  reconciliation, compliance evaluation, and diff-count helpers used inside
  `ServiceRadar.NetworkConfig.Ingest` transactions.
  """

  alias Ash.Error.Query.NotFound
  alias ServiceRadar.NetworkConfig.Capture
  alias ServiceRadar.NetworkConfig.Compliance
  alias ServiceRadar.NetworkConfig.Diff
  alias ServiceRadar.NetworkConfig.Downparser
  alias ServiceRadar.NetworkConfig.InterfaceFact
  alias ServiceRadar.NetworkConfig.Revision
  alias ServiceRadar.NetworkConfig.Stanza
  alias ServiceRadar.Repo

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

  @spec latest_revision(String.t(), atom(), map()) :: {:ok, Revision.t() | nil} | {:error, term()}
  def latest_revision(device_uid, kind, actor) do
    case Revision.latest_for_device_and_kind(device_uid, kind, actor: actor) do
      {:ok, [%Revision{} = revision | _]} -> {:ok, revision}
      {:ok, []} -> {:ok, nil}
      {:ok, %Revision{} = revision} -> {:ok, revision}
      {:ok, nil} -> {:ok, nil}
      {:error, reason} -> {:error, reason}
    end
  end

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
         %Revision{body: body, vendor_syntax: vendor},
         _incoming,
         parsed
       ) do
    if parsed.stanzas == [] do
      {:ok, parsed}
    else
      hint = if is_binary(vendor) and vendor != "unknown", do: vendor

      case Downparser.parse_v2(body, hint) do
        {:ok, out} ->
          {:ok,
           %{
             stanzas: out.stanzas,
             vendor_syntax: out.vendor_syntax,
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

  @spec maybe_evaluate_compliance(boolean(), Revision.t(), [map()], DateTime.t(), map()) ::
          :ok | {:error, term()}
  def maybe_evaluate_compliance(false, _revision, _stanzas, _now, _actor), do: :ok

  def maybe_evaluate_compliance(true, revision, stanzas, now, actor) do
    case Compliance.evaluate_revision(revision, stanzas, actor: actor, evaluated_at: now) do
      {:ok, _results} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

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
