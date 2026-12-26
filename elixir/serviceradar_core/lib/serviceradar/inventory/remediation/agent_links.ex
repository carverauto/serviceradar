defmodule ServiceRadar.Inventory.Remediation.AgentLinks do
  @moduledoc """
  Step `agent-links` (OpenSpec refactor-device-identity-reconciliation 4.3).

  Repairs the worker-agent chimera and related agent->device mislinks. The
  EXPECTED mapping is derived at runtime from `ocsf_agents` ground truth
  (`agent uid -> host -> ip`), never from hardcoded device ids, so the step
  is correct even after the live state drifts.

  For every in-scope agent (default: `connected`):

  1. Decide whether its `device_uid` is right: an agent on an operator-deleted
     device is skipped (`:operator_deleted`) so remediation does not undo the
     deletion; otherwise the device must be live and exclusively carry the
     agent's `agent_id` (column or `:agent_id` identifier row). Hostname is
     never ownership evidence. When several agents share one device, only the
     single agent it carries by `agent_id` keeps it; when it carries none or
     several, every sharing agent relocates.
  2. Mislinked agents are repointed at a per-host device found by `agent_id`
     only (never hostname): a live device exclusively carrying `agent.uid`
     (adopt), the most recent non-retained, non-merged tombstoned device
     exclusively carrying `agent.uid` (restore), else a freshly created device.
     Explicit reconstruction from agent ground truth is preferred over blind
     `IdentityReconciler.unmerge_device/2` because the chimera's audit trail
     resurrects merged-away ids wholesale.
  3. Every relocation writes a `merge_audit` row (reason `"unmerge"`, source
     `"dire_remediation"`) — this both documents the split and arms the
     per-pair merge cooldown against an immediate re-collapse.
  4. The `agent_id` device identifier is kept in the target device's own
     partition, repointed (audited `:reassign_device`), or registered in that
     partition onto the agent's device — this also fixes identifiers stranded
     on unrelated devices (the k8s-agent-on-FAKER pathology) even when the
     device link itself was correct. When the same `agent_id` already exists in
     multiple partitions, the row in the target device's partition is kept and
     surplus rows are retired to `platform.device_identifier_archive` with
     `archive_reason = "duplicate_agent_id_partition"`.
  5. The denormalized `ocsf_devices.agent_id` ownership is made one-to-one:
     the target row carries the agent id and every other live row is cleared.
  6. Active `device_alias_states` rows that claim the agent's IP for a
     DIFFERENT device are marked stale (poisoned alias cleanup).
  7. Devices whose `ip` equals the corruption literal (default `"agent"`)
     get `ip = NULL`.
  """

  import Ecto.Query

  alias ServiceRadar.Identity.DeviceAliasState
  alias ServiceRadar.Infrastructure.Agent
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceIdentifier
  alias ServiceRadar.Inventory.Identity.SourceRetirement
  alias ServiceRadar.Inventory.MergeAudit
  alias ServiceRadar.Inventory.Remediation.Decisions
  alias ServiceRadar.Inventory.Remediation.Manifest
  alias ServiceRadar.Inventory.Sync.AttributeStrength
  alias ServiceRadar.Repo

  require Ash.Query
  require Logger

  @step "agent-links"
  @default_statuses [:connected]
  @active_alias_states [:detected, :confirmed, :updated]
  @duplicate_partition_archive_reason "duplicate_agent_id_partition"
  # A real host carries identity for one machine. Beyond this many MAC
  # identifiers the row is a faker/merge chimera, not a single host.
  @max_plausible_host_macs 32

  @doc false
  def run(mode, opts, manifest, actor) do
    agents = scoped_agents(opts, actor)
    plans = build_plans(agents, actor)
    ip_literal = Keyword.get(opts, :ip_literal, "agent")
    ip_literal_uids = devices_with_ip_literal(ip_literal)

    report = %{
      agents_checked: length(agents),
      plans: Enum.map(plans, &describe_plan/1),
      keep: count_actions(plans, :keep),
      adopt: count_actions(plans, :adopt),
      restore: count_actions(plans, :restore),
      create: count_actions(plans, :create),
      skipped: count_actions(plans, :skip),
      identifier_moves: Enum.sum(Enum.map(plans, &length(&1.identifier_move_ids))),
      identifier_archives: Enum.sum(Enum.map(plans, &length(&1.identifier_archive_ids))),
      identifier_partition_fixes: Enum.count(plans, & &1.fix_identifier_partition?),
      identifier_registrations: Enum.count(plans, & &1.register_identifier?),
      stale_device_agent_links: Enum.sum(Enum.map(plans, &length(&1.stale_device_agent_uids))),
      target_agent_link_assignments: Enum.count(plans, & &1.assign_target_agent?),
      alias_states_to_stale: Enum.sum(Enum.map(plans, &length(&1.alias_ids))),
      ip_literal_devices: ip_literal_uids
    }

    case mode do
      :dry_run ->
        report

      :execute ->
        stats =
          Enum.reduce(plans, %{errors: 0}, fn plan, stats ->
            apply_plan(plan, manifest, actor, stats)
          end)

        fixed = fix_ip_literal(ip_literal, manifest)

        report
        |> Map.merge(stats)
        |> Map.put(:ip_literal_fixed, fixed)
    end
  end

  # -- planning (read-only) ----------------------------------------------------

  defp scoped_agents(opts, actor) do
    statuses = Keyword.get(opts, :agent_statuses, @default_statuses)
    uids = Keyword.get(opts, :agent_uids, [])

    Agent
    |> Ash.Query.filter(status in ^statuses)
    |> read_all!(actor)
    |> then(fn agents ->
      if uids == [], do: agents, else: Enum.filter(agents, &(&1.uid in uids))
    end)
    |> Enum.sort_by(& &1.uid)
  end

  defp build_plans(agents, actor) do
    devices =
      agents
      |> Enum.map(& &1.device_uid)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> Map.new(fn uid -> {uid, fetch_device(uid, actor)} end)

    sharing = Enum.group_by(agents, & &1.device_uid)

    {plans, _claimed} =
      Enum.reduce(agents, {[], MapSet.new()}, fn agent, {plans, claimed} ->
        plan = plan_agent(agent, devices, sharing, claimed, actor)
        claimed = if plan.target_uid, do: MapSet.put(claimed, plan.target_uid), else: claimed
        {[plan | plans], claimed}
      end)

    Enum.reverse(plans)
  end

  defp plan_agent(agent, devices, sharing, claimed, actor) do
    expected = Decisions.expected_hostname(agent)
    device = devices[agent.device_uid]

    base = %{
      agent_uid: agent.uid,
      agent: agent,
      old_device_uid: agent.device_uid,
      expected_hostname: expected,
      target_uid: nil,
      target_device: nil,
      create_attrs: nil,
      action: :skip,
      skip_reason: nil,
      identifier_move_ids: [],
      identifier_archive_ids: [],
      fix_identifier_partition?: false,
      register_identifier?: false,
      stale_device_agent_uids: [],
      assign_target_agent?: false,
      alias_ids: []
    }

    cond do
      is_nil(expected) ->
        %{base | skip_reason: :no_expected_hostname}

      # The agent stays on the device an operator deleted; a new one would undo the deletion.
      Device.operator_deleted?(device) ->
        %{base | skip_reason: :operator_deleted}

      keeps_current_device?(agent, device, sharing) ->
        finalize_plan(%{base | action: :keep, target_uid: device.uid}, actor)

      true ->
        base
        |> relocate(agent, claimed, actor)
        |> finalize_plan(actor)
    end
  end

  # Golden path: the agent keeps its current device only when that device is
  # live, not a faker/merge chimera, exclusively carries this agent's agent_id
  # (column or identifier row), and — if shared — has this agent as sole owner.
  # Hostnames are never ownership evidence.
  defp keeps_current_device?(agent, device, sharing) do
    not is_nil(device) and is_nil(Map.get(device, :deleted_at)) and
      not chimera_device?(device) and
      Decisions.device_carries_agent_id?(device, agent.uid) and
      rightful_owner_of_shared?(agent, device, sharing)
  end

  # A real host carries identity for exactly one machine. Multiple distinct
  # armis_device_ids — or an implausible MAC cardinality — means the row is a
  # faker/merge chimera (e.g. the agent welded onto a 60-MAC faker device). An
  # agent must never keep such a row; it relocates to a clean one.
  defp chimera_device?(device) do
    identifiers = device_identifiers(device)

    distinct_armis =
      identifiers
      |> Enum.filter(&(&1.identifier_type == :armis_device_id))
      |> Enum.map(& &1.identifier_value)
      |> Enum.uniq()
      |> length()

    mac_count = Enum.count(identifiers, &(&1.identifier_type == :mac))

    distinct_armis > 1 or mac_count > @max_plausible_host_macs
  end

  defp device_identifiers(device) do
    case Map.get(device, :identifiers) do
      list when is_list(list) -> list
      _ -> []
    end
  end

  defp rightful_owner_of_shared?(agent, device, sharing) do
    case Map.get(sharing, agent.device_uid, [agent]) do
      [_single] ->
        true

      shared ->
        owner = Decisions.choose_device_owner(shared, device)
        owner != nil and owner.uid == agent.uid
    end
  end

  # A retained or merged tombstone is never a restore target, and hostnames are
  # never relocation or restore evidence. The agent gets a fresh device instead.
  defp relocate(plan, agent, claimed, actor) do
    candidates = relocation_candidates(agent, claimed, actor)

    live = Enum.filter(candidates, &is_nil(&1.deleted_at))

    tombstoned =
      Enum.reject(candidates, fn device ->
        is_nil(device.deleted_at) or Device.retained_tombstone?(device) or
          device.deleted_reason == "merged"
      end)

    cond do
      (adopt = most_recent(live)) != nil ->
        %{plan | action: :adopt, target_uid: adopt.uid, target_device: adopt}

      (restore = most_recent(tombstoned)) != nil ->
        %{plan | action: :restore, target_uid: restore.uid, target_device: restore}

      true ->
        %{plan | action: :create, create_attrs: create_attrs(agent)}
    end
  end

  # Candidate per-host devices for an agent: devices carrying its agent_id
  # (column or :agent_id identifier row) only — never hostname. Excludes the
  # current device, devices already claimed by another agent's plan, chimeras,
  # and any device carrying another agent's id or ambiguous multiple agent ids.
  defp relocation_candidates(agent, claimed, actor) do
    by_agent_id =
      Device
      |> Ash.Query.for_read(:read, %{include_deleted: true})
      |> Ash.Query.filter(agent_id == ^agent.uid)
      |> read_all!(actor)

    identifier_device_ids =
      DeviceIdentifier
      |> Ash.Query.filter(identifier_type == :agent_id and identifier_value == ^agent.uid)
      |> read_all!(actor)
      |> Enum.map(& &1.device_id)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    by_identifier =
      case identifier_device_ids do
        [] ->
          []

        uids ->
          Device
          |> Ash.Query.for_read(:read, %{include_deleted: true})
          |> Ash.Query.filter(uid in ^uids)
          |> read_all!(actor)
      end

    (by_agent_id ++ by_identifier)
    |> Enum.uniq_by(& &1.uid)
    |> load_identifiers(actor)
    |> Enum.filter(fn device ->
      device.uid != agent.device_uid and
        not MapSet.member?(claimed, device.uid) and
        not chimera_device?(device) and
        Decisions.device_exclusively_carries_agent_id?(device, agent.uid)
    end)
  end

  defp load_identifiers([], _actor), do: []
  defp load_identifiers(devices, actor), do: Ash.load!(devices, [:identifiers], actor: actor)

  defp restore_attrs(plan, row) do
    agent = plan.agent
    hostname = agent.host || agent.name

    Map.merge(
      %{
        hostname: hostname,
        name: hostname,
        attribute_provenance: restore_provenance(hostname),
        agent_id: agent.uid,
        last_seen_time: DateTime.utc_now(),
        discovery_sources: ["agent"],
        metadata:
          Map.merge(row.metadata || %{}, %{"created_by" => "dire_remediation", "step" => @step})
      },
      agent_ip_attrs(agent, row.uid, row.partition)
    )
  end

  defp restore_provenance(hostname) when is_binary(hostname) and hostname != "",
    do: %{"name" => AttributeStrength.tag("name", :agent_check_in, "agent")}

  defp restore_provenance(_hostname), do: %{}

  defp create_attrs(agent) do
    %{
      uid: "sr:" <> Ecto.UUID.generate(),
      hostname: agent.host || agent.name,
      agent_id: agent.uid,
      discovery_sources: ["agent"],
      metadata: %{"created_by" => "dire_remediation", "step" => @step}
    }
  end

  # The agent's address goes to its device only while no other live device in
  # the device's own partition holds it; active addresses are unique per partition.
  defp agent_ip_attrs(agent, device_uid, partition) do
    if Decisions.valid_ip?(agent.ip) and not live_ip_holder?(agent.ip, device_uid, partition),
      do: %{ip: agent.ip},
      else: %{}
  end

  defp live_ip_holder?(ip, device_uid, partition) do
    Repo.exists?(
      from(device in Device,
        where:
          device.ip == ^ip and device.partition == ^partition and is_nil(device.deleted_at) and
            device.uid != ^device_uid
      )
    )
  end

  # Identifier and alias work applies to every non-skipped plan (a correct
  # device link can still have a stranded agent_id identifier or poisoned
  # alias rows elsewhere).
  defp finalize_plan(plan, actor) do
    target_uid = plan.target_uid || (plan.create_attrs && plan.create_attrs.uid)

    identifiers =
      DeviceIdentifier
      |> Ash.Query.filter(identifier_type == :agent_id and identifier_value == ^plan.agent_uid)
      |> read_all!(actor)

    target_partition =
      if plan.action == :create do
        normalize_partition(plan.create_attrs && Map.get(plan.create_attrs, :partition))
      else
        device_partition(target_uid, actor)
      end

    {keeper, surplus} = select_identifier_keeper(identifiers, target_uid, target_partition)
    moves = if keeper && keeper.device_id != target_uid, do: [keeper], else: []

    fix_partition? =
      keeper != nil and normalize_partition(keeper.partition) != target_partition

    alias_ids =
      if Decisions.valid_ip?(plan.agent.ip) do
        agent_ip = String.trim(plan.agent.ip)

        DeviceAliasState
        |> Ash.Query.filter(
          alias_value == ^agent_ip and
            state in ^@active_alias_states and
            device_id != ^target_uid
        )
        |> read_all!(actor)
      else
        []
      end

    {assign_target_agent?, stale_device_agent_uids} =
      device_agent_link_repairs(plan.agent_uid, target_uid, plan.action)

    %{
      plan
      | target_uid: target_uid,
        identifier_move_ids: moves,
        identifier_archive_ids: surplus,
        fix_identifier_partition?: fix_partition?,
        register_identifier?: is_nil(keeper),
        stale_device_agent_uids: stale_device_agent_uids,
        assign_target_agent?: assign_target_agent?,
        alias_ids: alias_ids
    }
  end

  defp device_agent_link_repairs(_agent_uid, nil, _action), do: {false, []}

  defp device_agent_link_repairs(agent_uid, target_uid, action) do
    %{rows: rows} =
      query!(
        """
        SELECT uid, agent_id
        FROM platform.ocsf_devices
        WHERE deleted_at IS NULL
          AND (uid = $1 OR agent_id = $2)
        """,
        [target_uid, agent_uid]
      )

    target_agent_id =
      Enum.find_value(rows, fn
        [^target_uid, agent_id] -> agent_id
        _ -> nil
      end)

    stale_uids =
      Enum.flat_map(rows, fn
        [uid, ^agent_uid] when uid != target_uid -> [uid]
        _ -> []
      end)

    assign_target? = action != :create and target_agent_id != agent_uid

    {assign_target?, stale_uids}
  end

  defp most_recent([]), do: nil

  defp most_recent(devices) do
    Enum.max_by(devices, fn device ->
      case device.last_seen_time do
        %DateTime{} = dt -> DateTime.to_unix(dt, :microsecond)
        _ -> 0
      end
    end)
  end

  defp count_actions(plans, action), do: Enum.count(plans, &(&1.action == action))

  defp describe_plan(plan) do
    %{
      agent_uid: plan.agent_uid,
      action: plan.action,
      skip_reason: plan.skip_reason,
      expected_hostname: plan.expected_hostname,
      old_device_uid: plan.old_device_uid,
      target_device_uid: plan.target_uid,
      identifier_moves: Enum.map(plan.identifier_move_ids, & &1.device_id),
      identifier_archives: Enum.map(plan.identifier_archive_ids, & &1.id),
      fix_identifier_partition: plan.fix_identifier_partition?,
      register_identifier: plan.register_identifier?,
      stale_device_agent_links: plan.stale_device_agent_uids,
      assign_target_agent: plan.assign_target_agent?,
      alias_states_to_stale: Enum.map(plan.alias_ids, &"#{&1.alias_type}:#{&1.alias_value}")
    }
  end

  # -- execution ----------------------------------------------------------------

  defp apply_plan(%{action: :skip}, _manifest, _actor, stats), do: stats

  defp apply_plan(plan, manifest, actor, stats) do
    with {:ok, target_uid} <- ensure_target_device(plan, manifest, actor),
         :ok <- repoint_agent(plan, target_uid, manifest, actor),
         :ok <- repair_device_agent_links(plan, target_uid, manifest),
         :ok <- record_relocation_audit(plan, target_uid, actor),
         :ok <- repair_identifiers(plan, target_uid, manifest, actor),
         :ok <- stale_aliases(plan, manifest, actor) do
      stats
    else
      {:error, error} ->
        Logger.warning(
          "AgentLinks: remediation failed for agent #{plan.agent_uid}: #{inspect(error)}"
        )

        Map.update!(stats, :errors, &(&1 + 1))
    end
  end

  defp ensure_target_device(%{action: :keep, target_uid: uid}, _manifest, _actor), do: {:ok, uid}

  defp ensure_target_device(%{action: :adopt, target_uid: uid}, _manifest, _actor), do: {:ok, uid}

  # Atomic updates build their query from the primary read, which filters
  # tombstoned rows — restore must go through an include_deleted query.
  defp ensure_target_device(%{action: :restore} = plan, manifest, actor) do
    bulk_restore(plan, manifest, actor)
  end

  defp ensure_target_device(%{action: :create} = plan, manifest, actor) do
    partition = Map.get(plan.create_attrs, :partition, "default")

    attrs =
      Map.merge(plan.create_attrs, agent_ip_attrs(plan.agent, plan.create_attrs.uid, partition))

    case Device
         |> Ash.Changeset.for_create(:create, attrs)
         |> Ash.create(actor: actor) do
      {:ok, device} ->
        Manifest.record(manifest, @step, :create_device, "platform.ocsf_devices", [device.uid], %{
          agent_uid: plan.agent_uid
        })

        {:ok, device.uid}

      {:error, _} = error ->
        error
    end
  end

  defp bulk_restore(plan, manifest, actor) do
    result =
      Repo.transaction(fn ->
        case locked_restore_target(plan.target_device.uid) do
          nil ->
            Repo.rollback(:missing_restore_target)

          row ->
            {action, attrs} =
              if is_nil(row.identity_purged_at),
                do: {:restore, %{}},
                else: {:gateway_restore, restore_attrs(plan, row)}

            case restore_target(plan, actor, action, attrs) do
              %Ash.BulkResult{status: :success} -> plan.target_device.uid
              %Ash.BulkResult{errors: errors} -> Repo.rollback(errors)
              other -> Repo.rollback(other)
            end
        end
      end)

    case result do
      {:ok, uid} ->
        Manifest.record(
          manifest,
          @step,
          :restore_device,
          "platform.ocsf_devices",
          [uid],
          %{agent_uid: plan.agent_uid}
        )

        {:ok, uid}

      {:error, error} ->
        {:error, error}
    end
  end

  defp locked_restore_target(uid) do
    Repo.one(
      from(device in Device,
        where: device.uid == ^uid,
        lock: "FOR NO KEY UPDATE",
        select: %{
          uid: device.uid,
          identity_purged_at: device.identity_purged_at,
          metadata: device.metadata,
          partition: device.partition
        }
      )
    )
  end

  defp restore_target(plan, actor, action, attrs) do
    Device
    |> Ash.Query.for_read(:by_uid, %{uid: plan.target_device.uid, include_deleted: true})
    |> Ash.bulk_update(action, attrs,
      actor: actor,
      return_errors?: true,
      strategy: [:atomic, :stream]
    )
  end

  defp repoint_agent(%{old_device_uid: uid}, uid, _manifest, _actor), do: :ok

  defp repoint_agent(plan, target_uid, manifest, actor) do
    case plan.agent
         |> Ash.Changeset.for_update(:reassign_device, %{device_uid: target_uid})
         |> Ash.update(actor: actor) do
      {:ok, _} ->
        # A repoint changes identity composition on BOTH sides: the old device
        # stops naming the machine this agent runs on, the target starts naming
        # it. The no-op clause above (old == target) deliberately bumps neither.
        bump_device_revision(plan.old_device_uid, actor)
        bump_device_revision(target_uid, actor)

        Manifest.record(
          manifest,
          @step,
          :reassign_agent_device,
          "platform.ocsf_agents",
          [plan.agent_uid],
          %{from: plan.old_device_uid, to: target_uid}
        )

        :ok

      {:error, _} = error ->
        error
    end
  end

  # ocsf_devices.agent_id IS agent identity in this codebase -- AliasGuard reads it
  # as one when deciding whether a merge is blocked by distinct agent identity -- so
  # gaining or losing it is a transition.
  #
  # nil covers a never-linked agent. A uid that no longer resolves to a live device
  # is skipped rather than chased through an include_deleted read: :soft_delete
  # already carries a bump, so a tombstone's fence has moved and there is nothing
  # here to correct. Best-effort, like the rest of this repair step.
  defp bump_device_revision(nil, _actor), do: :ok

  defp bump_device_revision(device_uid, actor) when is_binary(device_uid) do
    case Device.get_by_uid(device_uid, false, actor: actor) do
      {:ok, %Device{} = device} ->
        case Device.bump_identity_revision(device, actor: actor) do
          {:ok, _} ->
            :ok

          {:error, error} ->
            Logger.warning(
              "Failed to bump identity revision for #{device_uid}: #{inspect(error)}"
            )

            :ok
        end

      _ ->
        :ok
    end
  end

  defp repair_device_agent_links(plan, target_uid, manifest) do
    with :ok <- clear_stale_device_agent_links(plan.agent_uid, target_uid, manifest) do
      ensure_target_device_agent_link(plan.agent_uid, target_uid, manifest)
    end
  end

  defp clear_stale_device_agent_links(agent_uid, target_uid, manifest) do
    %{rows: rows} =
      query!(
        """
        UPDATE platform.ocsf_devices
        SET agent_id = NULL,
            modified_time = now(),
            identity_revision = identity_revision + 1
        WHERE deleted_at IS NULL
          AND agent_id = $1
          AND uid <> $2
        RETURNING uid
        """,
        [agent_uid, target_uid]
      )

    uids = List.flatten(rows)

    if uids != [] do
      Manifest.record(
        manifest,
        @step,
        :clear_stale_device_agent_links,
        "platform.ocsf_devices",
        uids,
        %{agent_uid: agent_uid, target: target_uid}
      )
    end

    :ok
  end

  defp ensure_target_device_agent_link(agent_uid, target_uid, manifest) do
    %{rows: rows} =
      query!(
        """
        UPDATE platform.ocsf_devices
        SET agent_id = $1,
            modified_time = now(),
            identity_revision = identity_revision + 1
        WHERE deleted_at IS NULL
          AND uid = $2
          AND agent_id IS DISTINCT FROM $1
        RETURNING uid
        """,
        [agent_uid, target_uid]
      )

    uids = List.flatten(rows)

    if uids != [] do
      Manifest.record(
        manifest,
        @step,
        :assign_target_device_agent_link,
        "platform.ocsf_devices",
        uids,
        %{agent_uid: agent_uid}
      )
    end

    :ok
  end

  # Reason "unmerge" + a fresh audit row arms the per-pair merge cooldown so
  # the alias-merge war cannot immediately re-collapse the split pair.
  defp record_relocation_audit(%{action: action}, _target, _actor) when action == :keep, do: :ok

  defp record_relocation_audit(plan, target_uid, actor) do
    if is_binary(plan.old_device_uid) and plan.old_device_uid != target_uid do
      case MergeAudit.record(
             %{
               from_device_id: plan.old_device_uid,
               to_device_id: target_uid,
               reason: "unmerge",
               source: "dire_remediation",
               details: %{
                 step: @step,
                 agent_uid: plan.agent_uid,
                 action: to_string(plan.action),
                 expected_hostname: plan.expected_hostname
               }
             },
             actor: actor
           ) do
        {:ok, _} -> :ok
        {:error, _} = error -> error
      end
    else
      :ok
    end
  end

  defp repair_identifiers(plan, target_uid, manifest, actor) do
    target_partition = device_partition(target_uid, actor)
    now = DateTime.utc_now()

    result =
      Repo.transaction(fn ->
        rows = lock_agent_identifier_rows(plan.agent_uid)

        case select_identifier_keeper(rows, target_uid, target_partition) do
          {nil, []} ->
            case upsert_agent_identifier(target_uid, plan.agent_uid, target_partition, actor) do
              {:ok, identifier} ->
                %{registered: [identifier.id], archived: [], moved: [], partition_fixed: []}

              {:error, error} ->
                Repo.rollback(error)
            end

          {keeper, surplus} ->
            archived =
              Enum.map(surplus, fn row ->
                _ =
                  SourceRetirement.archive_identifiers(
                    row.device_id,
                    [row.id],
                    now,
                    @duplicate_partition_archive_reason
                  )

                row.id
              end)

            moved =
              if keeper.device_id == target_uid do
                []
              else
                case DeviceIdentifier
                     |> Ash.Query.filter(id == ^keeper.id)
                     |> Ash.read_one!(actor: actor)
                     |> Ash.Changeset.for_update(:reassign_device, %{device_id: target_uid})
                     |> Ash.update(actor: actor) do
                  {:ok, _} -> [keeper.id]
                  {:error, error} -> Repo.rollback(error)
                end
              end

            partition_fixed =
              if normalize_partition(keeper.partition) == target_partition do
                []
              else
                query!(
                  "UPDATE platform.device_identifiers SET partition = $1, last_seen = $2 WHERE id = $3",
                  [target_partition, now, keeper.id]
                )

                [keeper.id]
              end

            %{
              registered: [],
              archived: archived,
              moved: moved,
              partition_fixed: partition_fixed
            }
        end
      end)

    case result do
      {:ok, changes} ->
        record_identifier_changes(changes, plan.agent_uid, target_uid, target_partition, manifest)
        :ok

      {:error, _} = error ->
        error
    end
  end

  defp upsert_agent_identifier(target_uid, agent_uid, partition, actor) do
    DeviceIdentifier
    |> Ash.Changeset.for_create(:upsert, %{
      device_id: target_uid,
      identifier_type: :agent_id,
      identifier_value: agent_uid,
      partition: partition,
      confidence: :strong,
      source: "dire_remediation"
    })
    |> Ash.create(actor: actor)
  end

  defp record_identifier_changes(changes, agent_uid, target_uid, target_partition, manifest) do
    if changes.archived != [] do
      Manifest.record(
        manifest,
        @step,
        :archive_duplicate_agent_identifier,
        "platform.device_identifier_archive",
        changes.archived,
        %{
          agent_uid: agent_uid,
          to: target_uid,
          partition: target_partition,
          archive_reason: @duplicate_partition_archive_reason
        }
      )
    end

    if changes.moved != [] do
      Manifest.record(
        manifest,
        @step,
        :reassign_agent_identifier,
        "platform.device_identifiers",
        changes.moved,
        %{agent_uid: agent_uid, to: target_uid}
      )
    end

    if changes.partition_fixed != [] do
      Manifest.record(
        manifest,
        @step,
        :normalize_agent_identifier_partition,
        "platform.device_identifiers",
        changes.partition_fixed,
        %{agent_uid: agent_uid, to: target_uid, partition: target_partition}
      )
    end

    if changes.registered != [] do
      Manifest.record(
        manifest,
        @step,
        :register_agent_identifier,
        "platform.device_identifiers",
        changes.registered,
        %{agent_uid: agent_uid, partition: target_partition}
      )
    end
  end

  defp lock_agent_identifier_rows(agent_uid) do
    %{rows: rows} =
      query!(
        """
        SELECT id, device_id, partition
        FROM platform.device_identifiers
        WHERE identifier_type = 'agent_id' AND identifier_value = $1
        ORDER BY id ASC
        FOR UPDATE
        """,
        [agent_uid]
      )

    Enum.map(rows, fn [id, device_id, partition] ->
      %{id: id, device_id: device_id, partition: partition}
    end)
  end

  defp select_identifier_keeper([], _target_uid, _target_partition), do: {nil, []}

  defp select_identifier_keeper(rows, target_uid, target_partition) do
    [keeper | surplus] =
      Enum.sort_by(rows, fn row ->
        {
          if(normalize_partition(row.partition) == target_partition, do: 0, else: 1),
          if(row.device_id == target_uid, do: 0, else: 1),
          row.id
        }
      end)

    {keeper, surplus}
  end

  defp device_partition(device_uid, actor) do
    case Device.get_by_uid(device_uid, true, actor: actor) do
      {:ok, %Device{partition: partition}} -> normalize_partition(partition)
      _ -> "default"
    end
  end

  defp normalize_partition(partition) when is_binary(partition) do
    case String.trim(partition) do
      "" -> "default"
      trimmed -> trimmed
    end
  end

  defp normalize_partition(_), do: "default"

  defp stale_aliases(plan, manifest, actor) do
    staled =
      Enum.reduce_while(plan.alias_ids, [], fn alias_state, acc ->
        case DeviceAliasState.mark_stale(alias_state, actor: actor) do
          {:ok, _} -> {:cont, [to_string(alias_state.id) | acc]}
          {:error, error} -> {:halt, {:error, error}}
        end
      end)

    with ids when is_list(ids) <- staled do
      if ids != [] do
        Manifest.record(
          manifest,
          @step,
          :mark_alias_stale,
          "platform.device_alias_states",
          Enum.reverse(ids),
          %{agent_uid: plan.agent_uid}
        )
      end

      :ok
    end
  end

  # -- ip literal fix -----------------------------------------------------------

  defp devices_with_ip_literal(ip_literal) when is_binary(ip_literal) and ip_literal != "" do
    %{rows: rows} =
      query!("SELECT uid FROM platform.ocsf_devices WHERE ip = $1", [ip_literal])

    List.flatten(rows)
  end

  defp devices_with_ip_literal(_), do: []

  defp fix_ip_literal(ip_literal, manifest) when is_binary(ip_literal) and ip_literal != "" do
    %{rows: rows} =
      query!(
        "UPDATE platform.ocsf_devices SET ip = NULL, modified_time = now() " <>
          "WHERE ip = $1 RETURNING uid",
        [ip_literal]
      )

    uids = List.flatten(rows)

    Manifest.record(manifest, @step, :clear_ip_literal, "platform.ocsf_devices", uids, %{
      ip_literal: ip_literal
    })

    length(uids)
  end

  defp fix_ip_literal(_, _), do: 0

  # Device and Agent primary reads paginate by default (250 rows); drain
  # every page so carrier and agent reads are never silently truncated.
  defp read_all!(query, actor) do
    case Ash.read!(query, actor: actor) do
      %Ash.Page.Keyset{} = page -> drain_page(page, [])
      %Ash.Page.Offset{} = page -> drain_page(page, [])
      results when is_list(results) -> results
    end
  end

  defp drain_page(%{results: results, more?: true} = page, acc) do
    next = Ash.page!(page, :next)
    drain_page(next, Enum.reverse(results, acc))
  end

  defp drain_page(%{results: results}, acc) do
    results |> Enum.reverse(acc) |> Enum.reverse()
  end

  defp fetch_device(uid, actor) do
    case Device.get_by_uid(uid, true, actor: actor) do
      {:ok, %Device{} = device} ->
        case Ash.load(device, [:identifiers], actor: actor) do
          {:ok, loaded} -> loaded
          _ -> device
        end

      _ ->
        nil
    end
  end

  defp query!(sql, params), do: Ecto.Adapters.SQL.query!(Repo, sql, params)
end
