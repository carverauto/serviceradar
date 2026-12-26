defmodule ServiceRadar.Inventory.Identity.AgentIdentifierPartition do
  @moduledoc """
  Reconciles an agent's `:agent_id` identifier rows onto its target device.

  An agent carries exactly one `:agent_id` identifier, registered on its device
  in that device's partition. When duplicate rows exist (for example one in
  `default` and one in the device's real partition, or a legacy NULL
  partition), the row stored in the device's exact partition is kept, surplus
  rows are retired to `platform.device_identifier_archive` with reason
  `duplicate_agent_id_partition`, and the keeper is repointed and its
  partition normalized. All of it runs in one transaction with the rows locked
  `FOR UPDATE`, so the normalization can never collide with a surplus row on
  the unique key. Every live device that loses or gains the identifier has its
  identity revision bumped in the same transaction.

  An identifier held by a device an operator deleted is never moved or
  archived: while any such row exists, nothing changes and the rows are
  returned as `protected`, so the deleted identity is not copied elsewhere.
  """

  require Ash.Query

  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceIdentifier
  alias ServiceRadar.Inventory.Identity.SourceRetirement
  alias ServiceRadar.Repo

  @archive_reason "duplicate_agent_id_partition"

  @type row :: %{id: integer(), device_id: String.t() | nil, partition: String.t() | nil}
  @type changes :: %{
          partition: String.t(),
          registered: [integer()],
          archived: [row()],
          moved: [row()],
          partition_fixed: [row()],
          protected: [row()]
        }

  @doc "The archive reason recorded for retired duplicate rows."
  @spec archive_reason() :: String.t()
  def archive_reason, do: @archive_reason

  @doc "The stored partition of `device_uid`, including tombstoned devices."
  @spec device_partition(String.t(), term()) :: {:ok, String.t()} | {:error, term()}
  def device_partition(device_uid, actor) do
    case Device.get_by_uid(device_uid, true, actor: actor) do
      {:ok, %Device{partition: partition}} -> {:ok, partition}
      {:error, _} = error -> error
    end
  end

  @doc """
  Splits `rows` into the keeper and the surplus. The keeper is the row stored
  in exactly `target_partition`, preferring one already on `target_uid`, then
  the lowest id.
  """
  @spec select_keeper([row()], String.t(), String.t()) :: {row() | nil, [row()]}
  def select_keeper([], _target_uid, _target_partition), do: {nil, []}

  def select_keeper(rows, target_uid, target_partition) do
    [keeper | surplus] =
      Enum.sort_by(rows, fn row ->
        {
          if(row.partition == target_partition, do: 0, else: 1),
          if(row.device_id == target_uid, do: 0, else: 1),
          row.id
        }
      end)

    {keeper, surplus}
  end

  @doc """
  Makes `agent_uid` carry exactly one `:agent_id` identifier, on `target_uid`
  in that device's partition. Registers one with `source` when none exists.
  """
  @spec reconcile(String.t(), String.t(), String.t(), term()) ::
          {:ok, changes()} | {:error, term()}
  def reconcile(agent_uid, target_uid, source, actor) do
    with {:ok, partition} <- device_partition(target_uid, actor) do
      Repo.transaction(fn ->
        rows = lock_rows(agent_uid)

        changes =
          case Enum.filter(rows, & &1.protected?) do
            [] -> reconcile_unprotected(rows, agent_uid, target_uid, partition, source, actor)
            protected -> changes(partition, protected: protected)
          end

        bump_identity_revisions(changed_devices(changes, target_uid))
        changes
      end)
    end
  end

  defp reconcile_unprotected(rows, agent_uid, target_uid, partition, source, actor) do
    case select_keeper(rows, target_uid, partition) do
      {nil, []} -> register(agent_uid, target_uid, partition, source, actor)
      {keeper, surplus} -> reconcile_rows(keeper, surplus, target_uid, partition, actor)
    end
  end

  defp register(agent_uid, target_uid, partition, source, actor) do
    DeviceIdentifier
    |> Ash.Changeset.for_create(:upsert, %{
      device_id: target_uid,
      identifier_type: :agent_id,
      identifier_value: agent_uid,
      partition: partition,
      confidence: :strong,
      source: source
    })
    |> Ash.create(actor: actor)
    |> case do
      {:ok, identifier} -> changes(partition, registered: [identifier.id])
      {:error, error} -> Repo.rollback(error)
    end
  end

  defp reconcile_rows(keeper, surplus, target_uid, partition, actor) do
    now = DateTime.utc_now()

    Enum.each(surplus, fn row ->
      SourceRetirement.archive_identifiers(row.device_id, [row.id], now, @archive_reason)
    end)

    moved =
      if keeper.device_id == target_uid do
        []
      else
        DeviceIdentifier
        |> Ash.Query.filter(id == ^keeper.id)
        |> Ash.read_one!(actor: actor)
        |> Ash.Changeset.for_update(:reassign_device, %{device_id: target_uid})
        |> Ash.update(actor: actor)
        |> case do
          {:ok, _} -> [keeper]
          {:error, error} -> Repo.rollback(error)
        end
      end

    partition_fixed =
      if keeper.partition == partition do
        []
      else
        Repo.query!(
          "UPDATE platform.device_identifiers SET partition = $1, last_seen = $2 WHERE id = $3",
          [partition, now, keeper.id]
        )

        [keeper]
      end

    changes(partition, archived: surplus, moved: moved, partition_fixed: partition_fixed)
  end

  defp changed_devices(changes, target_uid) do
    gained? = changes.registered != [] or changes.moved != [] or changes.partition_fixed != []
    losers = Enum.map(changes.archived ++ changes.moved, & &1.device_id)

    if gained?, do: [target_uid | losers], else: losers
  end

  defp bump_identity_revisions([]), do: :ok

  defp bump_identity_revisions(device_ids) do
    Repo.query!(
      """
      UPDATE platform.ocsf_devices
      SET identity_revision = identity_revision + 1
      WHERE uid = ANY($1) AND deleted_at IS NULL
      """,
      [device_ids |> Enum.reject(&is_nil/1) |> Enum.uniq()]
    )

    :ok
  end

  defp changes(partition, fields) do
    Map.merge(
      %{
        partition: partition,
        registered: [],
        archived: [],
        moved: [],
        partition_fixed: [],
        protected: []
      },
      Map.new(fields)
    )
  end

  defp lock_rows(agent_uid) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT di.id, di.device_id, di.partition,
               COALESCE(d.deleted_at IS NOT NULL AND d.deleted_reason = ANY($2), false)
        FROM platform.device_identifiers di
        LEFT JOIN platform.ocsf_devices d ON d.uid = di.device_id
        WHERE di.identifier_type = 'agent_id' AND di.identifier_value = $1
        ORDER BY di.id ASC
        FOR UPDATE OF di
        """,
        [agent_uid, Device.operator_delete_reasons()]
      )

    Enum.map(rows, fn [id, device_id, partition, protected?] ->
      %{id: id, device_id: device_id, partition: partition, protected?: protected?}
    end)
  end
end
