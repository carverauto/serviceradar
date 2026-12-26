defmodule ServiceRadar.Inventory.Identity.Reassignments do
  @moduledoc """
  Bulk reassignment of device-linked records (identifiers, archived
  identifiers, service checks, alerts, agents, alias states, interfaces)
  to a canonical device during merges.
  """

  alias ServiceRadar.CompositeChecks.DeviceCompositeCheckResult
  alias ServiceRadar.DeclarativeChecks.DeclarativeCheckEdgeObservation
  alias ServiceRadar.DeclarativeChecks.DeclarativeCheckInstance
  alias ServiceRadar.Identity.DeviceAliasState
  alias ServiceRadar.Infrastructure.Agent
  alias ServiceRadar.Inventory.DeviceAgentAvailability
  alias ServiceRadar.Inventory.DeviceIdentifier
  alias ServiceRadar.Inventory.DeviceSourceObservation
  alias ServiceRadar.Inventory.Identity.AgentAnchor
  alias ServiceRadar.Inventory.Interface
  alias ServiceRadar.Monitoring.Alert
  alias ServiceRadar.Monitoring.ServiceCheck
  alias ServiceRadar.Repo

  require Ash.Query
  require Logger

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

  def reassign_interface_settings(_from_id, _to_id), do: :ok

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

  def reassign_anomaly_episodes(_from_id, _to_id), do: :ok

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
    base_query = Ash.Query.for_read(Agent, :read, %{}, actor: actor)
    query = Ash.Query.filter(base_query, device_uid == ^from_id)

    case Ash.read(query, actor: actor) do
      {:ok, []} ->
        :ok

      {:ok, agents} ->
        {to_move, blocked} =
          Enum.split_with(agents, fn agent ->
            not AgentAnchor.conflicts_with_anchor?(agent.uid, to_id, actor)
          end)

        Enum.each(blocked, fn agent ->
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
        end)

        reassign_records(to_move, %{device_uid: to_id}, actor: actor)

      {:error, _} = error ->
        error
    end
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
    with {:ok, from_rows} <- DeviceAliasState.list_by_device(from_id, actor: actor),
         {:ok, to_rows} <- DeviceAliasState.list_by_device(to_id, actor: actor) do
      held = Map.new(to_rows, &{{&1.alias_type, &1.alias_value}, &1})

      {colliding, moving} =
        Enum.split_with(from_rows, &Map.has_key?(held, {&1.alias_type, &1.alias_value}))

      with :ok <- fold_alias_rows(colliding, held, actor) do
        reassign_records(moving, %{device_id: to_id}, actor: actor, notify?: true)
      end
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
      if row.state in [:detected, :confirmed, :updated, :stale] do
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
