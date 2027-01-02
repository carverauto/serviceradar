defmodule ServiceRadar.TelemetryWriter.StateOwners.EdgeLedgerOwner do
  @moduledoc """
  Core state owner for `STATE_FAMILY_EDGE_RECORD_LEDGER` (Task 6.4).

  Commits **many** `serviceradar.writer.v1.EdgeRecordLedgerInput` delivery slot
  and `platform.event_ledger` rows in **one** batched CNPG transaction,
  replacing the legacy 1-record-per-transaction bottleneck while preserving the
  exact edge-record owner protocol:

    * **Bulk telemetry contracts** (`metrics.batch`, `telemetry.batch` telemetry
      parts, `otlp.relay`, `netprobe.flow_attribution`, `mtr.scheduled_trace`,
      `addon.record`) already had their rows stored in one pass by
      `rust/telemetry-writer`, so this owner commits only their delivery slot
      and `event_ledger` rows.
    * **State-bearing contracts** (`edge.recovery_control`, `sweep.observation`,
      `sweep.unleased_results`, `plugin_results.batch`, `mapper.*`,
      `netprobe.discovery.batch`, `sync.page.batch`,
      `workload_identity.snapshot`, `k8s.public_endpoints.snapshot`,
      `endpoint_inventory.scan`, `bumblebee.scan`) run their projector inside
      the same transaction alongside slot + ledger.
    * **Never `+TERM` an edge record**: refusals on DLQ-eligible contracts are
      routed to the edge dead-letter stream (copying original payload/headers
      plus `Sr-Edge-Dlq-*` metadata). Recovery control
      (`serviceradar.edge.recovery_control`) has no DLQ route; its refusals are
      retained rather than dead-lettered.
  """

  alias ServiceRadar.TelemetryWriter.StateOwners.EdgeLedgerOwner.DefaultAdapters
  alias ServiceRadar.TelemetryWriter.StateOwners.EdgeLedgerOwner.SlotLedger

  @bulk_only_contracts MapSet.new([
                         "serviceradar.metrics.batch",
                         "serviceradar.telemetry.batch",
                         "serviceradar.otlp.relay",
                         "serviceradar.netprobe.flow_attribution",
                         "serviceradar.mtr.scheduled_trace",
                         "serviceradar.addon.record"
                       ])

  @state_bearing_contracts MapSet.new([
                             "serviceradar.edge.recovery_control",
                             "serviceradar.sweep.observation",
                             "serviceradar.sweep.unleased_results",
                             "serviceradar.plugin_results.batch",
                             "serviceradar.mapper.devices.batch",
                             "serviceradar.mapper.interfaces.batch",
                             "serviceradar.mapper.topology.batch",
                             "serviceradar.mapper.l2_inventory.snapshot",
                             "serviceradar.mapper.routing.snapshot",
                             "serviceradar.netprobe.discovery.batch",
                             "serviceradar.sync.page.batch",
                             "serviceradar.workload_identity.snapshot",
                             "serviceradar.k8s.public_endpoints.snapshot",
                             "serviceradar.endpoint_inventory.scan",
                             "serviceradar.bumblebee.scan"
                           ])

  @recovery_contract "serviceradar.edge.recovery_control"

  @dlq_prefix "Sr-Edge-Dlq-"
  @dlq_version "1"

  @type classification :: :bulk_only | :state_bearing | :unknown

  @doc "Returns the set of bulk telemetry contracts that commit slot + ledger only."
  @spec bulk_only_contracts() :: MapSet.t(String.t())
  def bulk_only_contracts, do: @bulk_only_contracts

  @doc "Returns the set of state-bearing contracts whose projector runs inside the transaction."
  @spec state_bearing_contracts() :: MapSet.t(String.t())
  def state_bearing_contracts, do: @state_bearing_contracts

  @doc """
  Normalizes a contract identifier (`"id"`, `"id/v1"`, or `{"id", 1}`) and
  classifies it as `:bulk_only`, `:state_bearing`, or `:unknown`.
  """
  @spec classify_contract(String.t() | {String.t(), pos_integer()} | nil) ::
          {classification(), String.t() | nil}
  def classify_contract(contract) do
    normalized = normalize_contract(contract)

    cond do
      is_nil(normalized) ->
        {:unknown, nil}

      MapSet.member?(@bulk_only_contracts, normalized) ->
        {:bulk_only, normalized}

      MapSet.member?(@state_bearing_contracts, normalized) ->
        {:state_bearing, normalized}

      true ->
        {:unknown, normalized}
    end
  end

  @doc "Returns `false` for recovery control deliveries, `true` for all other contracts."
  @spec dlq_eligible?(String.t() | {String.t(), pos_integer()} | nil) :: boolean()
  def dlq_eligible?(contract), do: normalize_contract(contract) != @recovery_contract

  @doc """
  Applies a single `EdgeRecordLedgerInput` through `apply_batch/2`.

  A record that is refused and retained (recovery control, or a DLQ delivery
  that failed) returns `{:error, {:edge_record_retained, reason}}` so the
  delivery is redelivered rather than acknowledged.
  """
  @spec apply(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def apply(input, opts \\ []) when is_map(input) do
    if get_field(input, :decoded_contract_type) == "late_admission" do
      ingest_late(input, opts)
    else
      apply_one(input, opts)
    end
  end

  defp ingest_late(input, opts) do
    subject = get_in(opts, [:envelope, :source_subject])
    headers = get_field(input, :headers) || []
    repo = Keyword.get(opts, :repo, ServiceRadar.Repo)

    route =
      case subject do
        "telemetry.edge-record-audit.v1." <> _ -> :audit
        "telemetry.edge-record.v1." <> _ -> :primary
        _ -> nil
      end

    with true <- route in [:primary, :audit],
         bytes when is_binary(bytes) <- get_field(input, :decoded_payload),
         {:ok, outcome} when outcome in [:inserted, :replay] <-
           ServiceRadar.EventWriter.Processors.EdgeRecord.ingest(bytes, headers, repo,
             publication: route
           ) do
      {:ok, %{status: outcome}}
    else
      {:error, _} = error -> error
      _ -> {:error, :late_admission_not_committed}
    end
  end

  defp apply_one(input, opts) do
    case apply_batch([input], opts) do
      {:ok, %{retained: [{_input, reason} | _]}} -> {:error, {:edge_record_retained, reason}}
      other -> other
    end
  end

  @doc """
  Commits a batch of `EdgeRecordLedgerInput` maps in ONE CNPG transaction.

  A refusal inside the transaction (slot/ledger digest conflict or projector
  refusal) rolls the whole transaction back; the batch is then re-committed
  without the refused records. Publication and cleanup follow a successful commit.

  ## Options

    * `:repo` - repo module (default `ServiceRadar.Repo`).
    * `:slot_ledger_batch_fn` - `fn entries -> {:ok, outcomes} | {:error, reason} end`
      where `outcomes` maps `{scope, event_id}` to `:inserted | :replay | {:conflict, term()}`
      (default `EdgeLedgerOwner.SlotLedger.claim/2`).
    * `:project_fn` - `fn entry, ledger_outcome -> :ok | {:settled, term()} | {:refused, term()} | {:error, term()} end`
      invoked for state-bearing inserts and retryable replays (defaults to `DefaultAdapters.project/3`,
      dispatching via `ServiceRadar.Edge.ContractCatalog`).
    * `:dlq_fn` - `fn dlq_envelope -> :ok | {:error, term()} end` invoked for
      refused DLQ-eligible records (defaults to `DefaultAdapters.publish_dlq/1`,
      publishing to `telemetry.edge-record-dlq.v1.*`).
  """
  @spec apply_batch([map()], keyword()) :: {:ok, map()} | {:error, term()}
  def apply_batch(inputs, opts \\ [])

  def apply_batch(inputs, opts) when is_list(inputs) do
    repo = Keyword.get(opts, :repo, ServiceRadar.Repo)

    slot_ledger_batch_fn =
      Keyword.get(opts, :slot_ledger_batch_fn, fn entries -> SlotLedger.claim(repo, entries) end)

    project_fn =
      Keyword.get(opts, :project_fn, fn entry, outcome ->
        DefaultAdapters.project(entry, outcome, repo)
      end)

    dlq_fn = Keyword.get(opts, :dlq_fn, &DefaultAdapters.publish_dlq/1)

    {accepted, rejected} = partition_inputs(inputs)
    test_hook = Application.get_env(:serviceradar_core, :edge_record_ingest_test_hook)

    case commit_until_clean(repo, accepted, slot_ledger_batch_fn, project_fn, [], test_hook) do
      {:ok, summary, tx_refused} ->
        refused = rejected ++ tx_refused
        {dlq_routed, retained} = route_refusals(refused, dlq_fn)

        {:ok,
         Map.merge(Map.delete(summary, :deferred), %{
           refused: refused,
           retained: retained ++ summary.deferred,
           dlq_routed: dlq_routed,
           disposition: :no_term
         })}

      {:error, reason} ->
        {:error, {:edge_ledger_batch_failed, reason}}
    end
  end

  defp commit_until_clean(_repo, [], _slot_fn, _project_fn, refused, _test_hook) do
    {:ok, empty_summary(0), refused}
  end

  defp commit_until_clean(repo, entries, slot_fn, project_fn, refused, test_hook) do
    result =
      try do
        ServiceRadar.Ash.NotificationQueue.with_queue(fn ->
          repo.transaction(fn ->
            case run_batched_commit(entries, slot_fn, project_fn, test_hook) do
              {:ok, %{refused: []} = summary} ->
                run_observed_hooks(test_hook, :before_commit, summary.observed)
                summary

              {:ok, %{refused: new_refused}} ->
                repo.rollback({:refused, new_refused})

              {:error, reason} ->
                repo.rollback(reason)
            end
          end)
        end)
      rescue
        e -> {:error, {:test_hook_error, e}}
      end

    case result do
      {:ok, summary} ->
        summary = DefaultAdapters.complete(summary)

        try do
          run_observed_hooks(test_hook, :transaction_result, summary.observed)
          {:ok, Map.drop(summary, [:callbacks, :refused, :observed]), refused ++ summary.refused}
        rescue
          e -> {:error, {:test_hook_error, e}}
        end

      {:error, {:refused, new_refused}} ->
        run_refused_hooks(repo, test_hook, new_refused)
        refused_raw = MapSet.new(new_refused, fn {raw, _reason} -> raw end)
        remaining = Enum.reject(entries, &MapSet.member?(refused_raw, &1.raw))

        commit_until_clean(
          repo,
          remaining,
          slot_fn,
          project_fn,
          refused ++ new_refused,
          test_hook
        )

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp empty_summary(tx_count) do
    %{
      committed: 0,
      bulk_only: 0,
      projected: 0,
      replayed: 0,
      transaction_count: tx_count,
      deferred: []
    }
  end

  @doc """
  Builds a DLQ envelope preserving original headers and adding `Sr-Edge-Dlq-*` metadata.
  Never signals `+TERM`.
  """
  @spec build_dlq_envelope(map(), term()) :: map()
  def build_dlq_envelope(input, reason) do
    raw_headers =
      Enum.flat_map(get_field(input, :headers) || [], fn {key, value} ->
        case String.downcase(key) do
          "nats-msg-id" -> [{@dlq_prefix <> "Source-Msg-Id", value}]
          "nats-" <> _ -> []
          "sr-edge-dlq-" <> _ -> []
          _ -> [{key, value}]
        end
      end)

    contract = get_field(input, :contract) || "unknown"
    event_id = get_field(input, :event_id)
    agent_id = get_field(input, :agent_id)

    dlq_headers =
      [
        {@dlq_prefix <> "Version", @dlq_version},
        {@dlq_prefix <> "Contract", to_string(contract)},
        {@dlq_prefix <> "Reason", reason_class(reason)},
        {@dlq_prefix <> "Reason-Detail", reason_detail(reason)}
      ]
      |> maybe_add_header(@dlq_prefix <> "Source-Subject", get_field(input, :source_subject))
      |> maybe_add_header(@dlq_prefix <> "Source-Stream", get_field(input, :source_stream))
      |> maybe_add_header(@dlq_prefix <> "Source-Sequence", get_field(input, :source_sequence))
      |> maybe_add_header(@dlq_prefix <> "Event-Id", event_id)
      |> maybe_add_header(@dlq_prefix <> "Agent-Id", agent_id)

    %{
      contract: normalize_contract(contract),
      event_id: event_id,
      reason: reason,
      payload: get_field(input, :decoded_payload),
      headers: List.wrap(raw_headers) ++ dlq_headers,
      disposition: :dlq
    }
  end

  defp partition_inputs(inputs) do
    inputs
    |> Enum.reduce({[], []}, fn input, {accepted, rejected} ->
      case normalize_input(input) do
        {:ok, normalized} ->
          {[normalized | accepted], rejected}

        {:error, reason} ->
          {accepted, [{input, reason} | rejected]}
      end
    end)
    |> then(fn {a, r} -> {Enum.reverse(a), Enum.reverse(r)} end)
  end

  defp normalize_input(input) when is_map(input) do
    with {:ok, scope} <- required_uuid(input, :scope),
         {:ok, agent_id} <- required_string(input, :agent_id),
         {:ok, spool_id} <- required_uuid(input, :spool_id),
         {:ok, sequence} <- required_sequence(input),
         {:ok, event_id} <- required_uuid(input, :event_id),
         {:ok, digest} <- required_digest(input, :digest),
         {:ok, semantic_digest} <- required_digest(input, :semantic_envelope_sha256),
         {class, contract} when class in [:bulk_only, :state_bearing] <-
           classify_contract(get_field(input, :contract)) do
      {:ok,
       %{
         scope: scope,
         agent_id: agent_id,
         spool_id: spool_id,
         sequence: sequence,
         event_id: event_id,
         digest: digest,
         record_sha256: digest,
         semantic_envelope_sha256: semantic_digest,
         contract: contract,
         classification:
           case get_field(input, :decoded_contract_type) do
             "audit" -> :bulk_only
             "serviceradar.telemetry.batch" -> :state_bearing
             _ -> class
           end,
         decoded_payload: get_field(input, :decoded_payload),
         decoded_contract_type: get_field(input, :decoded_contract_type),
         headers: List.wrap(get_field(input, :headers)),
         raw: input
       }}
    else
      {:unknown, contract} -> {:error, {:unknown_contract, contract}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp normalize_input(_), do: {:error, :invalid_edge_ledger_input}

  defp run_batched_commit(entries, slot_ledger_batch_fn, project_fn, test_hook) do
    case slot_ledger_batch_fn.(entries) do
      {:ok, outcomes} ->
        Enum.reduce_while(
          entries,
          {:ok, Map.merge(empty_summary(1), %{refused: [], callbacks: [], observed: []})},
          fn entry, {:ok, acc} ->
            outcome =
              Map.get(
                outcomes,
                SlotLedger.ledger_key(entry),
                {:conflict, {:delivery_slot_conflict, :in_batch}}
              )

            case apply_entry_outcome(entry, outcome, project_fn, acc, test_hook) do
              {:ok, acc} -> {:cont, {:ok, acc}}
              {:error, _} = error -> {:halt, error}
            end
          end
        )

      {:error, reason} ->
        {:error, {:slot_ledger_batch_error, reason}}
    end
  end

  defp apply_entry_outcome(entry, {:conflict, reason}, _project_fn, acc, _test_hook) do
    {:ok, %{acc | refused: [{entry.raw, {:slot_or_ledger_conflict, reason}} | acc.refused]}}
  end

  defp apply_entry_outcome(
         %{classification: :state_bearing, contract: contract} = entry,
         :replay,
         project_fn,
         acc,
         test_hook
       )
       when contract not in [
              "serviceradar.sweep.observation",
              "serviceradar.sweep.unleased_results"
            ] do
    project_entry(entry, :replay, project_fn, %{acc | replayed: acc.replayed + 1}, test_hook)
  end

  defp apply_entry_outcome(entry, :replay, _project_fn, acc, test_hook) do
    {:ok,
     record_observed(
       %{acc | committed: acc.committed + 1, replayed: acc.replayed + 1},
       entry,
       :replay,
       test_hook
     )}
  end

  defp apply_entry_outcome(
         %{classification: :bulk_only} = entry,
         :inserted,
         _project_fn,
         acc,
         test_hook
       ) do
    {:ok,
     record_observed(
       %{acc | committed: acc.committed + 1, bulk_only: acc.bulk_only + 1},
       entry,
       :inserted,
       test_hook
     )}
  end

  defp apply_entry_outcome(
         %{classification: :state_bearing} = entry,
         :inserted,
         project_fn,
         acc,
         test_hook
       ) do
    project_entry(entry, :inserted, project_fn, acc, test_hook)
  end

  defp project_entry(entry, outcome, project_fn, acc, test_hook) do
    case project_fn.(entry, outcome) do
      {:after_commit, callback} ->
        {:ok,
         record_observed(
           %{
             acc
             | committed: acc.committed + 1,
               projected: acc.projected + 1,
               callbacks: [{entry.raw, callback} | acc.callbacks]
           },
           entry,
           outcome,
           test_hook
         )}

      {:defer, reason} ->
        {:ok,
         %{acc | committed: acc.committed + 1, deferred: [{entry.raw, reason} | acc.deferred]}}

      :ok ->
        {:ok,
         record_observed(
           %{acc | committed: acc.committed + 1, projected: acc.projected + 1},
           entry,
           outcome,
           test_hook
         )}

      {:settled, _reason} ->
        {:ok,
         record_observed(
           %{acc | committed: acc.committed + 1, projected: acc.projected + 1},
           entry,
           outcome,
           test_hook
         )}

      {:refused, reason} ->
        {:ok, %{acc | refused: [{entry.raw, reason} | acc.refused]}}

      {:error, reason} ->
        {:error, {:projector_error, entry.event_id, reason}}
    end
  end

  defp record_observed(acc, _entry, _outcome, nil), do: acc

  defp record_observed(acc, entry, outcome, hook) when is_function(hook, 3) do
    %{acc | observed: [{entry, outcome} | acc.observed]}
  end

  defp run_observed_hooks(nil, _point, _observed), do: :ok

  defp run_observed_hooks(hook, point, observed) when is_function(hook, 3) do
    Enum.each(Enum.reverse(observed), fn {entry, outcome} ->
      hook.(point, Ecto.UUID.dump!(entry.event_id), {:ok, outcome})
    end)
  end

  defp run_refused_hooks(_repo, nil, _new_refused), do: :ok

  defp run_refused_hooks(repo, hook, new_refused) when is_function(hook, 3) do
    Enum.each(new_refused, fn {raw, reason} ->
      with {:ok, event_id_str} <- required_uuid(raw, :event_id),
           {:ok, event_id_bin} <- Ecto.UUID.dump(event_id_str) do
        hook.(:transaction_result, event_id_bin, {:error, hook_refusal_reason(repo, raw, reason)})
      else
        _ -> :ok
      end
    end)
  end

  defp hook_refusal_reason(
         repo,
         raw,
         {:slot_or_ledger_conflict,
          {:delivery_slot_conflict, %{spool_id: spool_id, sequence: seq}}}
       ) do
    with {:ok, scope} <- required_uuid(raw, :scope),
         {:ok, agent_id} <- required_string(raw, :agent_id),
         {:ok, %{rows: [[existing_sha]]}} <-
           repo.query(
             "SELECT record_sha256 FROM platform.edge_delivery_slots WHERE network_scope_id = $1::uuid AND authenticated_agent_id = $2::bytea AND spool_id = $3::uuid AND sequence = $4::bigint",
             [Ecto.UUID.dump!(scope), agent_id, Ecto.UUID.dump!(spool_id), seq]
           ) do
      {:delivery_slot_conflict, %{record_sha256: existing_sha}}
    else
      _ -> {:delivery_slot_conflict, %{spool_id: spool_id, sequence: seq}}
    end
  end

  defp hook_refusal_reason(_repo, _raw, reason), do: reason

  defp route_refusals(refusals, dlq_fn) do
    refusals
    |> Enum.reduce({[], []}, fn {input, reason}, {dlq_acc, retained_acc} ->
      if dlq_eligible?(get_field(input, :contract)) do
        envelope = build_dlq_envelope(input, reason)

        case deliver_dlq(dlq_fn, envelope) do
          :ok -> {[envelope | dlq_acc], retained_acc}
          {:error, _dlq_err} -> {dlq_acc, [{input, {:dlq_failed, reason}} | retained_acc]}
        end
      else
        {dlq_acc, [{input, {:recovery_retained, reason}} | retained_acc]}
      end
    end)
    |> then(fn {d, r} -> {Enum.reverse(d), Enum.reverse(r)} end)
  end

  defp deliver_dlq(dlq_fn, envelope) when is_function(dlq_fn, 1), do: dlq_fn.(envelope)
  defp deliver_dlq(_dlq_fn, _envelope), do: {:error, :dlq_not_configured}

  defp normalize_contract({id, _version}) when is_binary(id), do: normalize_contract(id)

  defp normalize_contract(contract) when is_binary(contract) do
    contract
    |> String.trim()
    |> String.split("/", parts: 2)
    |> List.first()
    |> case do
      "" -> nil
      value -> value
    end
  end

  defp normalize_contract(_), do: nil

  defp required_string(map, key) do
    case get_field(map, key) do
      value when is_binary(value) ->
        case String.trim(value) do
          "" -> {:error, {:missing_required_field, key}}
          trimmed -> {:ok, trimmed}
        end

      _ ->
        {:error, {:missing_required_field, key}}
    end
  end

  defp required_uuid(map, key) do
    with {:ok, value} <- required_string(map, key) do
      case Ecto.UUID.cast(value) do
        {:ok, uuid} -> {:ok, uuid}
        :error -> {:error, {:invalid_uuid, key}}
      end
    end
  end

  defp required_digest(map, field) do
    with {:ok, value} <- required_string(map, field) do
      case Base.decode16(value, case: :mixed) do
        {:ok, <<_::binary-size(32)>> = raw} -> {:ok, raw}
        _ -> {:error, {:invalid_digest, field}}
      end
    end
  end

  defp required_sequence(map) do
    case get_field(map, :sequence) do
      seq when is_integer(seq) and seq >= 1 -> {:ok, seq}
      _ -> {:error, {:missing_required_field, :sequence}}
    end
  end

  defp get_field(map, key) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> Map.get(map, Atom.to_string(key))
    end
  end

  defp get_field(_, _), do: nil

  defp reason_class({tag, _}) when is_atom(tag), do: Atom.to_string(tag)
  defp reason_class(tag) when is_atom(tag), do: Atom.to_string(tag)
  defp reason_class(_), do: "refused"

  defp reason_detail(reason) do
    text = inspect(reason, limit: 8, printable_limit: 256)
    binary_part(text, 0, min(256, byte_size(text)))
  end

  defp maybe_add_header(headers, _key, nil), do: headers
  defp maybe_add_header(headers, _key, ""), do: headers
  defp maybe_add_header(headers, key, value), do: headers ++ [{key, to_string(value)}]
end
