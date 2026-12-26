defmodule ServiceRadar.TelemetryWriter.StateOwners.EdgeLedgerOwner.SlotLedger do
  @moduledoc """
  Batched `platform.edge_delivery_slots` + `platform.event_ledger` claims for
  `EdgeLedgerOwner`, with the same replay-versus-conflict semantics as the
  per-record edge-record processor:

    * a slot already bound to the same `record_sha256` is a replay; a different
      digest on the same slot is `{:conflict, {:delivery_slot_conflict, ...}}`;
    * a ledger row already bound to the same `semantic_envelope_sha256` is a
      replay; a different digest under the same event id is
      `{:conflict, {:event_id_conflict, ...}}`.

  Entries must carry `scope`, `spool_id`, and `event_id` as canonical UUID
  strings, `agent_id` as a binary, `sequence >= 1`, and `digest` as the raw
  32-byte SHA-256.
  """

  @slot_sql """
  INSERT INTO platform.edge_delivery_slots
    (network_scope_id, authenticated_agent_id, spool_id, sequence, record_sha256, event_id,
     semantic_envelope_sha256)
  SELECT s, a, sp, seq, d, e, d
  FROM unnest($1::uuid[], $2::bytea[], $3::uuid[], $4::bigint[], $5::uuid[], $6::bytea[])
    AS t(s, a, sp, seq, e, d)
  ON CONFLICT (network_scope_id, authenticated_agent_id, spool_id, sequence) DO UPDATE
    SET record_sha256 = platform.edge_delivery_slots.record_sha256
  WHERE platform.edge_delivery_slots.record_sha256 = EXCLUDED.record_sha256
  RETURNING network_scope_id, authenticated_agent_id, spool_id, sequence
  """

  @ledger_sql """
  INSERT INTO platform.event_ledger
    (network_scope_id, event_id, semantic_envelope_sha256, record_sha256, admission)
  SELECT s, e, d, d, 'live'
  FROM unnest($1::uuid[], $2::uuid[], $3::bytea[]) AS t(s, e, d)
  ON CONFLICT (network_scope_id, event_id) DO UPDATE
    SET semantic_envelope_sha256 = platform.event_ledger.semantic_envelope_sha256
  WHERE platform.event_ledger.semantic_envelope_sha256 = EXCLUDED.semantic_envelope_sha256
  RETURNING network_scope_id, event_id, (xmax = 0) AS fresh_insert
  """

  @doc """
  Claims slots and ledger rows for `entries` and returns outcomes keyed by
  `{scope, event_id}`: `:inserted`, `:replay`, or `{:conflict, reason}`.
  """
  @spec claim(module(), [map()]) ::
          {:ok, %{{String.t(), String.t()} => term()}} | {:error, term()}
  def claim(_repo, []), do: {:ok, %{}}

  def claim(repo, entries) do
    {unique, in_batch} = dedupe(entries)

    with {:ok, slot_conflicts} <- claim_slots(repo, unique),
         {:ok, ledger} <-
           claim_ledger(repo, Enum.reject(unique, &slot_conflicted?(&1, slot_conflicts))) do
      outcomes =
        Map.new(unique, fn entry ->
          {ledger_key(entry), outcome(entry, slot_conflicts, ledger)}
        end)

      {:ok, Map.merge(in_batch, outcomes, fn _key, dup, _first -> dup end)}
    end
  end

  defp dedupe(entries) do
    {unique, in_batch, _seen} =
      Enum.reduce(entries, {[], %{}, %{}}, fn entry, {unique, in_batch, seen} ->
        key = ledger_key(entry)

        case Map.fetch(seen, key) do
          :error ->
            {[entry | unique], in_batch, Map.put(seen, key, entry.digest)}

          {:ok, digest} when digest == entry.digest ->
            {unique, in_batch, seen}

          {:ok, _other} ->
            {unique, Map.put(in_batch, key, {:conflict, {:event_id_conflict, :in_batch}}), seen}
        end
      end)

    {unique |> Enum.reverse() |> Enum.uniq_by(&slot_key/1), in_batch}
  end

  defp claim_slots(repo, entries) do
    params = [
      Enum.map(entries, &dump(&1.scope)),
      Enum.map(entries, & &1.agent_id),
      Enum.map(entries, &dump(&1.spool_id)),
      Enum.map(entries, & &1.sequence),
      Enum.map(entries, &dump(&1.event_id)),
      Enum.map(entries, & &1.digest)
    ]

    with {:ok, %{rows: rows}} <- repo.query(@slot_sql, params) do
      claimed =
        MapSet.new(rows, fn [scope, agent, spool, seq] ->
          {Ecto.UUID.load!(scope), agent, Ecto.UUID.load!(spool), seq}
        end)

      {:ok,
       entries |> Enum.reject(&MapSet.member?(claimed, slot_key(&1))) |> MapSet.new(&slot_key/1)}
    end
  end

  defp claim_ledger(_repo, []), do: {:ok, %{}}

  defp claim_ledger(repo, entries) do
    params = [
      Enum.map(entries, &dump(&1.scope)),
      Enum.map(entries, &dump(&1.event_id)),
      Enum.map(entries, & &1.digest)
    ]

    with {:ok, %{rows: rows}} <- repo.query(@ledger_sql, params) do
      {:ok,
       Map.new(rows, fn [scope, event_id, fresh?] ->
         {{Ecto.UUID.load!(scope), Ecto.UUID.load!(event_id)},
          if(fresh?, do: :inserted, else: :replay)}
       end)}
    end
  end

  defp outcome(entry, slot_conflicts, ledger) do
    if slot_conflicted?(entry, slot_conflicts) do
      {:conflict,
       {:delivery_slot_conflict, %{spool_id: entry.spool_id, sequence: entry.sequence}}}
    else
      Map.get(ledger, ledger_key(entry), {:conflict, {:event_id_conflict, entry.event_id}})
    end
  end

  defp slot_conflicted?(entry, slot_conflicts),
    do: MapSet.member?(slot_conflicts, slot_key(entry))

  @doc "Ledger identity of an entry: `{scope, event_id}`."
  @spec ledger_key(map()) :: {String.t(), String.t()}
  def ledger_key(entry), do: {entry.scope, entry.event_id}

  defp slot_key(entry), do: {entry.scope, entry.agent_id, entry.spool_id, entry.sequence}

  defp dump(uuid), do: Ecto.UUID.dump!(uuid)
end
