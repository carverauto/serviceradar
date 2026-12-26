defmodule ServiceRadar.Inventory.Identity.Reassignments do
  @moduledoc """
  Bulk reassignment of device-linked records to the canonical device during merges.
  """

  alias ServiceRadar.CompositeChecks.DeviceCompositeCheckResult
  alias ServiceRadar.DeclarativeChecks.DeclarativeCheckEdgeObservation
  alias ServiceRadar.DeclarativeChecks.DeclarativeCheckInstance
  alias ServiceRadar.Identity.DeviceAliasState
  alias ServiceRadar.Infrastructure.Agent
  alias ServiceRadar.Inventory.Availability
  alias ServiceRadar.Inventory.DeviceAgentAvailability
  alias ServiceRadar.Inventory.DeviceIdentifier
  alias ServiceRadar.Inventory.DeviceSourceObservation
  alias ServiceRadar.Inventory.Identity.AgentAnchor
  alias ServiceRadar.Inventory.Identity.EndpointInventoryMoves
  alias ServiceRadar.Inventory.Interface
  alias ServiceRadar.Monitoring.Alert
  alias ServiceRadar.Monitoring.ServiceCheck
  alias ServiceRadar.Notifications.RoutingWorker
  alias ServiceRadar.Repo

  require Ash.Query
  require Logger

  @typedoc "A table reassigned from a merged-away device to the survivor during merges."
  @type reassigned_table :: %{
          table: String.t(),
          columns: [String.t()],
          handler: {module(), atom(), non_neg_integer()}
        }

  @reassigned_tables [
    %{
      table: "platform.device_identifiers",
      columns: ["device_id"],
      handler: {__MODULE__, :reassign_device_identifiers, 3}
    },
    %{
      table: "platform.device_identifier_archive",
      columns: ["device_id"],
      handler: {__MODULE__, :reassign_archived_identifiers, 2}
    },
    %{
      table: "platform.device_source_observations",
      columns: ["device_id"],
      handler: {__MODULE__, :reassign_source_observations, 3}
    },
    %{
      table: "platform.service_checks",
      columns: ["device_uid"],
      handler: {__MODULE__, :reassign_service_checks, 3}
    },
    %{
      table: "platform.stateful_alert_rule_states",
      columns: ["group_key", "group_values"],
      handler: {__MODULE__, :reassign_stateful_alert_rule_states, 2}
    },
    %{
      table: "platform.alerts",
      columns: ["device_uid"],
      handler: {__MODULE__, :reassign_alerts, 3}
    },
    %{
      table: "platform.ocsf_agents",
      columns: ["device_uid"],
      handler: {__MODULE__, :reassign_agents, 3}
    },
    %{
      table: "platform.device_agent_availability",
      columns: ["device_uid"],
      handler: {__MODULE__, :reassign_availability, 3}
    },
    %{
      table: "platform.device_availability_evidence",
      columns: ["device_uid"],
      handler: {Availability, :move_evidence, 2}
    },
    %{
      table: "platform.device_composite_check_results",
      columns: ["device_uid"],
      handler: {__MODULE__, :reassign_composite_results, 3}
    },
    %{
      table: "platform.declarative_check_instances",
      columns: ["device_uid", "target_key"],
      handler: {__MODULE__, :reassign_declarative_check_results, 3}
    },
    %{
      table: "platform.declarative_check_edge_observations",
      columns: ["device_uid", "target_key"],
      handler: {__MODULE__, :reassign_declarative_check_results, 3}
    },
    %{
      table: "platform.device_alias_states",
      columns: ["device_id"],
      handler: {__MODULE__, :reassign_alias_states, 3}
    },
    %{
      table: "platform.discovered_interfaces",
      columns: ["device_id"],
      handler: {__MODULE__, :reassign_interfaces, 3}
    },
    %{
      table: "platform.interface_settings",
      columns: ["device_id"],
      handler: {__MODULE__, :reassign_interface_settings, 2}
    },
    %{
      table: "platform.anomaly_episodes",
      columns: ["device_uid"],
      handler: {__MODULE__, :reassign_anomaly_episodes, 2}
    },
    %{
      table: "platform.endpoint_inventory_scans",
      columns: ["device_uid"],
      handler: {EndpointInventoryMoves, :reconcile_endpoint_inventory_device_identity, 2}
    },
    %{
      table: "platform.endpoint_inventory_artifacts",
      columns: ["device_uid"],
      handler: {EndpointInventoryMoves, :reconcile_endpoint_inventory_device_identity, 2}
    },
    %{
      table: "platform.endpoint_inventory_packages",
      columns: ["device_uid"],
      handler: {EndpointInventoryMoves, :reconcile_endpoint_inventory_device_identity, 2}
    },
    %{
      table: "platform.virtualization_guests",
      columns: ["device_uid"],
      handler: {__MODULE__, :reassign_virtualization_and_awx_references, 2}
    },
    %{
      table: "platform.virtualization_hosts",
      columns: ["device_uid"],
      handler: {__MODULE__, :reassign_virtualization_and_awx_references, 2}
    },
    %{
      table: "platform.virtualization_network_interfaces",
      columns: ["device_uid"],
      handler: {__MODULE__, :reassign_virtualization_and_awx_references, 2}
    },
    %{
      table: "platform.virtualization_host_disks",
      columns: ["device_uid"],
      handler: {__MODULE__, :reassign_virtualization_and_awx_references, 2}
    },
    %{
      table: "platform.ansible_awx_host_memberships",
      columns: ["canonical_device_uid"],
      handler: {__MODULE__, :reassign_virtualization_and_awx_references, 2}
    }
  ]

  @doc """
  Declared inventory of tables reassigned during `MergeEngine.do_merge_devices/7`.
  """
  @spec reassigned_tables() :: [reassigned_table()]
  def reassigned_tables, do: @reassigned_tables

  def reassign_device_identifiers(from_id, to_id, actor) do
    bulk_reassign(
      DeviceIdentifier,
      :reassign_device,
      :device_id,
      from_id,
      %{device_id: to_id},
      actor
    )
  end

  @typedoc "An archived identifier row an archive move touched."
  @type archived_identifier :: %{
          id: integer(),
          type: String.t(),
          value: String.t(),
          partition: String.t()
        }

  @doc """
  Repoint the merged-away device's archived identifiers to the canonical device, as
  `reassign_device_identifiers/3` repoints its live ones, and return the rows moved.

  A retired source-authoritative identifier keeps deciding for the record that now carries
  the identity it was retired from (`SourceAuthorityGuard`); left on the tombstone, it would
  stop vetoing the survivor. An unmerge moves exactly the returned rows back.
  """
  @spec reassign_archived_identifiers(String.t(), String.t()) ::
          {:ok, [archived_identifier()]} | {:error, term()}
  def reassign_archived_identifiers(from_id, to_id) do
    case Repo.query(
           """
           UPDATE platform.device_identifier_archive
           SET device_id = $2
           WHERE device_id = $1
           RETURNING id, identifier_type, identifier_value, partition
           """,
           [from_id, to_id]
         ) do
      {:ok, %{rows: rows}} -> {:ok, archived_identifiers(rows)}
      {:error, _} = error -> error
    end
  end

  @doc """
  The archived identifier rows a `RETURNING id, identifier_type, identifier_value, partition`
  archive update touched, in a stable order.
  """
  @spec archived_identifiers([list()]) :: [archived_identifier()]
  def archived_identifiers(rows) do
    rows
    |> Enum.map(fn [id, type, value, partition] ->
      %{id: id, type: type, value: value, partition: partition}
    end)
    |> Enum.sort_by(&{&1.type, &1.value, &1.partition, &1.id})
  end

  def reassign_service_checks(from_id, to_id, actor) do
    bulk_reassign(
      ServiceCheck,
      :reassign_device,
      :device_uid,
      from_id,
      %{device_uid: to_id},
      actor
    )
  end

  def reassign_source_observations(from_id, to_id, actor) do
    bulk_reassign(
      DeviceSourceObservation,
      :reassign_device,
      :device_id,
      from_id,
      %{device_id: to_id},
      actor
    )
  end

  @doc """
  Repoint virtualization inventory rows and AWX host memberships from the
  merged-away device to the survivor.

  Called before `tombstone_merged_device/2` so that
  `trg_quarantine_awx_memberships_on_device_delete` does not quarantine
  approved AWX memberships that belonged to the merged device.
  """
  @spec reassign_virtualization_and_awx_references(String.t(), String.t()) ::
          :ok | {:error, term()}
  def reassign_virtualization_and_awx_references(from_id, to_id)
      when is_binary(from_id) and is_binary(to_id) and from_id != to_id do
    statements = [
      {"UPDATE platform.virtualization_guests SET device_uid = $2, updated_at = NOW() WHERE device_uid = $1",
       [from_id, to_id]},
      {"UPDATE platform.virtualization_hosts SET device_uid = $2, updated_at = NOW() WHERE device_uid = $1",
       [from_id, to_id]},
      {"UPDATE platform.virtualization_network_interfaces SET device_uid = $2, updated_at = NOW() WHERE device_uid = $1",
       [from_id, to_id]},
      {"UPDATE platform.virtualization_host_disks SET device_uid = $2, updated_at = NOW() WHERE device_uid = $1",
       [from_id, to_id]},
      {"UPDATE platform.ansible_awx_host_memberships SET canonical_device_uid = $2, updated_at = NOW() WHERE canonical_device_uid = $1",
       [from_id, to_id]}
    ]

    Enum.reduce_while(statements, :ok, fn {sql, params}, :ok ->
      case Repo.query(sql, params) do
        {:ok, _} -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  def reassign_virtualization_and_awx_references(_from_id, _to_id), do: :ok

  @doc """
  Repoint interface settings from the merged-away device to the survivor.

  Runs as SQL inside the merge transaction so `InterfaceSettings` save hooks
  (`SyncSnmpInterfaceConfig`, `ScheduleEgressProjection`, etc.) do not fire and
  non-colliding rows keep their `id` (preserving `interface_threshold_states`
  foreign keys). When both devices hold a row for the same `interface_uid`, the
  survivor's row is kept and the losing duplicate is deleted so workers do not
  keep evaluating thresholds against a tombstoned device.
  """
  @spec reassign_interface_settings(String.t(), String.t()) :: :ok | {:error, term()}
  def reassign_interface_settings(from_id, to_id)
      when is_binary(from_id) and is_binary(to_id) and from_id != to_id do
    statements = [
      {"""
       DELETE FROM platform.interface_settings AS src
       WHERE src.device_id = $1
         AND EXISTS (
           SELECT 1
           FROM platform.interface_settings AS dst
           WHERE dst.device_id = $2
             AND dst.interface_uid = src.interface_uid
         )
       """, [from_id, to_id]},
      {"""
       UPDATE platform.interface_settings
       SET device_id = $2, updated_at = (now() AT TIME ZONE 'utc')
       WHERE device_id = $1
       """, [from_id, to_id]}
    ]

    Enum.reduce_while(statements, :ok, fn {sql, params}, :ok ->
      case Repo.query(sql, params) do
        {:ok, _} -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  @doc """
  Repoint all anomaly episodes (open, cleared, and stale_closed) from the
  merged-away device to the survivor.

  `episode_uid` is the sole unique key, so updating `device_uid` in place is
  conflict-free and leaves `anomaly_transitions` intact.
  """
  @spec reassign_anomaly_episodes(String.t(), String.t()) :: :ok | {:error, term()}
  def reassign_anomaly_episodes(from_id, to_id)
      when is_binary(from_id) and is_binary(to_id) and from_id != to_id do
    case Repo.query(
           """
           UPDATE platform.anomaly_episodes
           SET device_uid = $2, updated_at = (now() AT TIME ZONE 'utc')
           WHERE device_uid = $1
           """,
           [from_id, to_id]
         ) do
      {:ok, _} -> :ok
      {:error, _} = error -> error
    end
  end

  @doc """
  Repoint stateful alert rule state snapshots from the merged-away device to
  the survivor.

  Rows are matched when `group_key` contains an exact `device_id=<from_id>`
  `|`-delimited segment or `group_values["device_id"]` equals `from_id`.
  Matching rows are locked in deterministic `id` order, returning early when
  none exist. Subsequent collision deletion and in-place updates are scoped to
  those locked `id`s while collision detection still inspects all existing rows
  so survivor snapshots are preserved. Any still-open alert referenced only by
  a deleted colliding snapshot is resolved and queued for `:resolve`
  notification routing in the same transaction. If enqueueing fails, the
  merge rolls back. External delivery happens asynchronously.
  """
  @spec reassign_stateful_alert_rule_states(String.t(), String.t()) :: :ok | {:error, term()}
  def reassign_stateful_alert_rule_states(from_id, to_id)
      when is_binary(from_id) and is_binary(to_id) and from_id != "" and to_id != "" and
             from_id != to_id do
    lock_sql = """
    SELECT id
    FROM platform.stateful_alert_rule_states
    WHERE 'device_id=' || $1 = ANY(string_to_array(group_key, '|'))
       OR (group_values ? 'device_id' AND group_values->>'device_id' = $1)
    ORDER BY id
    FOR UPDATE
    """

    case Repo.query(lock_sql, [from_id]) do
      {:ok, %{rows: []}} ->
        :ok

      {:ok, %{rows: rows}} ->
        locked_ids = Enum.map(rows, fn [id] -> id end)
        delete_and_update_stateful_alert_rule_states(from_id, to_id, locked_ids)

      {:error, _} = error ->
        error
    end
  end

  @doc """
  Repoint a bounded set of `platform.stateful_alert_rule_states` row IDs from
  `from_id` to `to_id`, reusing the collision-deletion and superseded alert
  retirement semantics of `reassign_stateful_alert_rule_states/2`.

  Returns `{:ok, affected_ids}` with the distinct UUID strings of locked source
  rows processed so callers handling dual-column redirects can deduplicate
  counts across passes.
  """
  @spec reassign_stateful_alert_rule_states_with_ids(String.t(), String.t(), [String.t()]) ::
          {:ok, [String.t()]} | {:error, term()}
  def reassign_stateful_alert_rule_states_with_ids(_from_id, _to_id, []), do: {:ok, []}

  def reassign_stateful_alert_rule_states_with_ids(from_id, to_id, ids)
      when is_binary(from_id) and is_binary(to_id) and from_id != "" and to_id != "" and
             from_id != to_id and is_list(ids) do
    lock_sql = """
    SELECT id
    FROM platform.stateful_alert_rule_states
    WHERE id = ANY($2::text[]::uuid[])
      AND (
        'device_id=' || $1 = ANY(string_to_array(group_key, '|'))
        OR (group_values ? 'device_id' AND group_values->>'device_id' = $1)
      )
    ORDER BY id
    FOR UPDATE
    """

    case Repo.query(lock_sql, [from_id, ids]) do
      {:ok, %{rows: []}} ->
        {:ok, []}

      {:ok, %{rows: rows}} ->
        locked_ids = Enum.map(rows, fn [id] -> id end)

        case delete_and_update_stateful_alert_rule_states(from_id, to_id, locked_ids) do
          :ok -> {:ok, Enum.map(locked_ids, &Ecto.UUID.cast!/1)}
          {:error, _} = error -> error
        end

      {:error, _} = error ->
        error
    end
  end

  defp delete_and_update_stateful_alert_rule_states(from_id, to_id, locked_ids) do
    delete_sql = """
    DELETE FROM platform.stateful_alert_rule_states AS src
    WHERE src.id = ANY($3::uuid[])
      AND 'device_id=' || $1 = ANY(string_to_array(src.group_key, '|'))
      AND EXISTS (
        SELECT 1
        FROM platform.stateful_alert_rule_states AS dst
        WHERE dst.rule_id = src.rule_id
          AND dst.id <> src.id
          AND dst.group_key = array_to_string(
            array_replace(
              string_to_array(src.group_key, '|'),
              'device_id=' || $1,
              'device_id=' || $2
            ),
            '|'
          )
      )
    RETURNING src.alert_id
    """

    update_sql = """
    UPDATE platform.stateful_alert_rule_states
    SET group_key = array_to_string(
          array_replace(
            string_to_array(group_key, '|'),
            'device_id=' || $1,
            'device_id=' || $2
          ),
          '|'
        ),
        group_values = CASE
          WHEN group_values ? 'device_id' AND group_values->>'device_id' = $1
            THEN jsonb_set(group_values, '{device_id}', to_jsonb($2::text), false)
          ELSE group_values
        END,
        updated_at = (now() AT TIME ZONE 'utc')
    WHERE id = ANY($3::uuid[])
    """

    with {:ok, %{rows: deleted_rows}} <- Repo.query(delete_sql, [from_id, to_id, locked_ids]),
         {:ok, _} <- Repo.query(update_sql, [from_id, to_id, locked_ids]) do
      deleted_rows
      |> Enum.map(fn [alert_id] -> alert_id end)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> retire_superseded_alerts()
    end
  end

  defp retire_superseded_alerts([]), do: :ok

  defp retire_superseded_alerts(alert_ids) do
    sql = """
    UPDATE platform.alerts AS a
    SET status = 'resolved',
        resolved_at = (now() AT TIME ZONE 'utc'),
        resolved_by = 'system',
        resolution_note = 'Superseded by survivor snapshot during device merge',
        updated_at = (now() AT TIME ZONE 'utc')
    WHERE a.id = ANY($1::uuid[])
      AND a.status IN ('pending', 'acknowledged', 'escalated')
      AND NOT EXISTS (
        SELECT 1
        FROM platform.stateful_alert_rule_states AS s
        WHERE s.alert_id = a.id
      )
    RETURNING a.id
    """

    case Repo.query(sql, [alert_ids]) do
      {:ok, %{rows: resolved_rows}} ->
        enqueue_resolved_alert_routing(resolved_rows)

      {:error, _} = error ->
        error
    end
  end

  defp enqueue_resolved_alert_routing(resolved_rows) do
    Enum.reduce_while(resolved_rows, :ok, fn [alert_id], :ok ->
      case RoutingWorker.enqueue(Ecto.UUID.cast!(alert_id), :resolve) do
        {:ok, _job} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, {:routing_enqueue_failed, reason}}}
      end
    end)
  end

  def reassign_alerts(from_id, to_id, actor) do
    bulk_reassign(Alert, :reassign_device, :device_uid, from_id, %{device_uid: to_id}, actor)
  end

  @doc """
  Repoint agent rows from a merged-away device onto the survivor — but never
  move an agent onto a survivor that contradicts its stable behavioral anchor
  (DIRE prevent-at-source).

  A merge that slipped past the alias/merge guards must not be allowed to weld
  an agent to a foreign host: if the survivor is reciprocally owned by a
  DIFFERENT agent while this agent has its own distinct anchor device, the move
  is refused (the agent is left on its anchored device) and
  `[:serviceradar, :identity_reconciler, :agent_link, :reassign_blocked]` is
  emitted. Default behavior is unchanged — agents without a conflicting anchor
  are reassigned exactly as before.
  """
  def reassign_agents(from_id, to_id, actor) do
    case do_reassign_agents(from_id, to_id, actor, nil) do
      {:ok, _counts} -> :ok
      {:error, _} = error -> error
    end
  end

  @doc """
  Repoint a bounded set of agent UIDs from `from_id` onto `to_id`, enforcing
  the same `AgentAnchor` guard as `reassign_agents/3`.
  """
  @spec reassign_agents_by_uids(String.t(), String.t(), [String.t()], term()) ::
          {:ok, %{moved: non_neg_integer(), blocked: non_neg_integer()}} | {:error, term()}
  def reassign_agents_by_uids(_from_id, _to_id, [], _actor), do: {:ok, %{moved: 0, blocked: 0}}

  def reassign_agents_by_uids(from_id, to_id, uids, actor) when is_list(uids) do
    do_reassign_agents(from_id, to_id, actor, uids)
  end

  defp do_reassign_agents(from_id, to_id, actor, uids) do
    base_query = Ash.Query.for_read(Agent, :read, %{}, actor: actor)

    case_result =
      case uids do
        nil ->
          Ash.Query.filter(base_query, device_uid == ^from_id)

        list ->
          Ash.Query.filter(base_query, device_uid == ^from_id and uid in ^list)
      end

    query = Ash.Query.sort(case_result, uid: :asc)

    case Ash.read(query, actor: actor) do
      {:ok, []} ->
        {:ok, %{moved: 0, blocked: 0}}

      {:ok, agents} ->
        reassign_agents_sequentially(agents, from_id, to_id, actor)

      {:error, _} = error ->
        error
    end
  end

  defp reassign_agents_sequentially(agents, from_id, to_id, actor) do
    agents
    |> Enum.sort_by(& &1.uid)
    |> Enum.reduce_while({:ok, %{moved: 0, blocked: 0}, MapSet.new()}, fn agent,
                                                                          {:ok, acc, transferred} ->
      if agent_conflicts_with_destination?(agent.uid, to_id, transferred, actor) do
        Logger.warning(
          "Reassignments: refusing to repoint agent #{agent.uid} onto #{to_id} " <>
            "during merge of #{from_id} -> #{to_id}: survivor conflicts with the " <>
            "agent's behavioral anchor"
        )

        :telemetry.execute(
          [:serviceradar, :identity_reconciler, :agent_link, :reassign_blocked],
          %{count: 1},
          %{agent_uid: agent.uid, from_device_id: from_id, to_device_id: to_id}
        )

        {:cont, {:ok, %{acc | blocked: acc.blocked + 1}, transferred}}
      else
        case reassign_records([agent], %{device_uid: to_id}, actor: actor) do
          :ok ->
            {:cont, {:ok, %{acc | moved: acc.moved + 1}, MapSet.put(transferred, agent.uid)}}

          {:error, _} = error ->
            {:halt, error}
        end
      end
    end)
    |> case do
      {:ok, counts, _transferred} -> {:ok, counts}
      {:error, _} = error -> error
    end
  end

  defp agent_conflicts_with_destination?(agent_uid, to_id, transferred, actor) do
    AgentAnchor.conflicts_with_anchor?(agent_uid, to_id, actor) or
      (Enum.any?(transferred, &(&1 != agent_uid)) and
         Enum.any?(AgentAnchor.anchored_device_uids(agent_uid, actor), &(&1 != to_id)))
  end

  @doc """
  Repoint per-agent availability rows to the canonical device. A row whose
  (device, agent) pair already exists on the survivor is dropped instead of
  violating the unique identity.
  """
  def reassign_availability(from_id, to_id, actor) do
    case DeviceAgentAvailability.list_by_device(from_id, actor: actor) do
      {:ok, rows} ->
        Enum.reduce_while(rows, :ok, fn row, :ok ->
          case DeviceAgentAvailability.get_by_device_agent(to_id, row.agent_id, actor: actor) do
            {:ok, %DeviceAgentAvailability{}} ->
              case Ash.destroy(row, actor: actor) do
                :ok -> {:cont, :ok}
                {:error, error} -> {:halt, {:error, error}}
              end

            _ ->
              row
              |> Ash.Changeset.for_update(:reassign_device, %{device_uid: to_id})
              |> Ash.update(actor: actor)
              |> case do
                {:ok, _} -> {:cont, :ok}
                {:error, error} -> {:halt, {:error, error}}
              end
          end
        end)

      {:error, error} ->
        {:error, error}
    end
  end

  @doc """
  Repoint composite check verdicts to the canonical device. A row whose
  (device, check) pair already exists on the survivor is dropped instead of
  violating the unique identity — the survivor's own verdict is the current one.

  Without this, every verdict strands on the losing UID after a merge and the
  device silently loses its compliance state.
  """
  def reassign_composite_results(from_id, to_id, actor) do
    case DeviceCompositeCheckResult.list_by_device(from_id, actor: actor) do
      {:ok, rows} ->
        Enum.reduce_while(rows, :ok, fn row, :ok ->
          case DeviceCompositeCheckResult.get_by_device_check(to_id, row.check_id, actor: actor) do
            {:ok, %DeviceCompositeCheckResult{}} ->
              case Ash.destroy(row, actor: actor) do
                :ok -> {:cont, :ok}
                {:error, error} -> {:halt, {:error, error}}
              end

            _ ->
              row
              |> Ash.Changeset.for_update(:reassign_device, %{device_uid: to_id})
              |> Ash.update(actor: actor)
              |> case do
                {:ok, _} -> {:cont, :ok}
                {:error, error} -> {:halt, {:error, error}}
              end
          end
        end)

      {:error, error} ->
        {:error, error}
    end
  end

  @doc """
  Repoint declarative check instances and edge observations to the canonical
  device during DIRE merges. Duplicates on `(check_id, target_key)` are dropped
  in favor of the surviving canonical device's current state.
  """
  def reassign_declarative_check_results(from_id, to_id, actor) do
    with :ok <- DeclarativeCheckInstance.reassign_device(from_id, to_id, actor: actor) do
      DeclarativeCheckEdgeObservation.reassign_device(from_id, to_id, actor: actor)
    end
  end

  # Alias rows are per device (AliasEvents), so both records of a merge can hold a row for the same
  # value, and moving the merged record's row onto the survivor would break the unique key and roll
  # the merge back. That row stays on the merged record, replaced by the survivor's, and an alias it
  # had confirmed confirms the survivor's row.
  def reassign_alias_states(from_id, to_id, actor) do
    case do_reassign_alias_states(from_id, to_id, actor, nil) do
      {:ok, _count} -> :ok
      {:error, _} = error -> error
    end
  end

  @active_alias_states [:detected, :confirmed, :updated, :stale]

  @doc """
  Returns the alias states considered active when folding or repairing
  `platform.device_alias_states` rows during device merges.
  """
  @spec active_alias_states() :: [atom()]
  def active_alias_states, do: @active_alias_states

  @doc """
  Repoint or fold a bounded set of active `platform.device_alias_states` row
  IDs from `from_id` onto `to_id`, matching `reassign_alias_states/3`.
  """
  @spec reassign_alias_states_by_ids(String.t(), String.t(), [String.t()], term()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def reassign_alias_states_by_ids(_from_id, _to_id, [], _actor), do: {:ok, 0}

  def reassign_alias_states_by_ids(from_id, to_id, ids, actor) when is_list(ids) do
    do_reassign_alias_states(from_id, to_id, actor, ids)
  end

  defp do_reassign_alias_states(from_id, to_id, actor, ids) do
    with {:ok, from_rows} <- load_source_alias_states(from_id, actor, ids),
         {:ok, to_rows} <- load_target_alias_states(to_id, actor, from_rows, ids) do
      held = Map.new(to_rows, &{{&1.alias_type, &1.alias_value}, &1})

      {colliding, moving} =
        Enum.split_with(from_rows, &Map.has_key?(held, {&1.alias_type, &1.alias_value}))

      with :ok <- fold_alias_rows(colliding, held, actor),
           :ok <- reassign_records(moving, %{device_id: to_id}, actor: actor, notify?: true) do
        {:ok, length(colliding) + length(moving)}
      end
    end
  end

  defp load_source_alias_states(from_id, actor, nil) do
    DeviceAliasState.list_by_device(from_id, actor: actor)
  end

  defp load_source_alias_states(from_id, actor, ids) do
    DeviceAliasState
    |> Ash.Query.for_read(:read, %{}, actor: actor)
    |> Ash.Query.filter(
      device_id == ^from_id and id in ^ids and
        state in ^@active_alias_states
    )
    |> Ash.read(actor: actor)
  end

  defp load_target_alias_states(to_id, actor, _from_rows, nil) do
    DeviceAliasState.list_by_device(to_id, actor: actor)
  end

  defp load_target_alias_states(_to_id, _actor, [], _ids), do: {:ok, []}

  defp load_target_alias_states(to_id, actor, from_rows, _ids) do
    keys =
      from_rows
      |> Enum.map(&{&1.alias_type, &1.alias_value})
      |> Enum.uniq()

    types = keys |> Enum.map(&elem(&1, 0)) |> Enum.uniq()
    values = keys |> Enum.map(&elem(&1, 1)) |> Enum.uniq()

    DeviceAliasState
    |> Ash.Query.for_read(:read, %{}, actor: actor)
    |> Ash.Query.filter(device_id == ^to_id and alias_type in ^types and alias_value in ^values)
    |> Ash.read(actor: actor)
    |> case do
      {:ok, rows} ->
        key_set = MapSet.new(keys)
        {:ok, Enum.filter(rows, &MapSet.member?(key_set, {&1.alias_type, &1.alias_value}))}

      {:error, _} = error ->
        error
    end
  end

  defp fold_alias_rows(rows, held, actor) do
    Enum.reduce_while(rows, :ok, fn row, :ok ->
      case fold_alias_row(row, Map.fetch!(held, {row.alias_type, row.alias_value}), actor) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp fold_alias_row(row, survivor, actor) do
    with :ok <- carry_confirmation(row, survivor, actor) do
      if row.state in @active_alias_states do
        row |> DeviceAliasState.replace_alias(survivor.id, actor: actor) |> to_ok()
      else
        :ok
      end
    end
  end

  defp carry_confirmation(%{state: state}, %{state: survivor_state} = survivor, actor)
       when state in [:confirmed, :updated] and survivor_state in [:detected, :stale] do
    case DeviceAliasState.confirm_from_sweep(survivor, actor: actor) do
      {:error, %Ash.Error.Invalid{}} -> :ok
      result -> to_ok(result)
    end
  end

  defp carry_confirmation(_row, _survivor, _actor), do: :ok

  defp to_ok({:ok, _}), do: :ok
  defp to_ok({:error, _} = error), do: error

  def reassign_interfaces(from_id, to_id, actor) do
    query =
      Interface
      |> Ash.Query.filter(device_id == ^from_id)
      |> Ash.Query.for_read(:read, %{}, actor: actor)

    case Ash.read(query, actor: actor) do
      {:ok, []} ->
        :ok

      {:ok, records} ->
        interface_uids = records |> Enum.map(& &1.interface_uid) |> Enum.uniq()

        with {:ok, existing_keys} <-
               fetch_existing_interface_keys(to_id, interface_uids, actor) do
          {to_update, to_delete} =
            Enum.split_with(records, fn record ->
              not existing_interface_key?(existing_keys, record)
            end)

          with :ok <- bulk_update_interfaces(to_update, to_id, actor) do
            bulk_delete_interfaces(to_delete, actor)
          end
        end

      {:error, _} = error ->
        error
    end
  end

  defp fetch_existing_interface_keys(_to_id, [], _actor), do: {:ok, []}

  defp fetch_existing_interface_keys(to_id, interface_uids, actor) do
    existing_query =
      Interface
      |> Ash.Query.filter(device_id == ^to_id and interface_uid in ^interface_uids)
      |> Ash.Query.for_read(:read, %{}, actor: actor)

    case Ash.read(existing_query, actor: actor) do
      {:ok, existing} ->
        existing
        |> Enum.map(& &1.interface_uid)
        |> then(&{:ok, &1})

      {:error, _} = error ->
        error
    end
  end

  defp bulk_update_interfaces([], _to_id, _actor), do: :ok

  defp bulk_update_interfaces(records, to_id, actor) do
    records
    |> Ash.bulk_update(:reassign_device, %{device_id: to_id}, actor: actor)
    |> normalize_bulk_result()
  end

  defp bulk_delete_interfaces([], _actor), do: :ok

  defp bulk_delete_interfaces(records, actor) do
    records
    |> Ash.bulk_destroy(:destroy, %{}, actor: actor)
    |> normalize_bulk_result()
  end

  defp bulk_reassign(resource, action, filter_field, filter_value, attrs, actor) do
    base_query = Ash.Query.for_read(resource, :read, %{}, actor: actor)

    query =
      case filter_field do
        :device_id -> Ash.Query.filter(base_query, device_id == ^filter_value)
        :device_uid -> Ash.Query.filter(base_query, device_uid == ^filter_value)
      end

    case Ash.read(query, actor: actor) do
      {:ok, []} ->
        :ok

      {:ok, records} ->
        records
        |> Ash.bulk_update(action, attrs, actor: actor)
        |> normalize_bulk_result()

      {:error, _} = error ->
        error
    end
  end

  # Bulk-reassign an already-loaded list of records (used by the anchor-aware
  # agent reassignment, which must filter records before updating).
  defp reassign_records([], _attrs, _opts), do: :ok

  defp reassign_records(records, attrs, opts) do
    records
    |> Ash.bulk_update(:reassign_device, attrs, opts)
    |> normalize_bulk_result()
  end

  defp normalize_bulk_result(result) do
    case result do
      %Ash.BulkResult{status: :success} -> :ok
      %Ash.BulkResult{} = bulk_result -> {:error, bulk_result}
    end
  end

  defp existing_interface_key?(existing_keys, record) when is_list(existing_keys) do
    Enum.member?(existing_keys, record.interface_uid)
  end
end
