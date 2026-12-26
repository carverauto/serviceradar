defmodule ServiceRadar.Automation.Ansible.WeeklyDelegation do
  @moduledoc """
  A bounded, owner-only weekly delegation. A claim commits before dispatch.
  Crashes leave the row claimed (manual reconciliation, never automatic retry).
  An expired or changed review must be replaced, never silently refreshed.
  """
  alias ServiceRadar.Automation.Ansible.SecureChildLauncher
  alias ServiceRadar.Automation.Ansible.SecureLaunchService
  alias ServiceRadar.Identity.CurrentUserAuthority
  alias ServiceRadar.Repo

  require Logger

  @permissions ~w(devices.view ansible.runs.launch ansible.schedules.manage)
  @days ~w(Mon Tue Wed Thu Fri Sat Sun)
  @table "platform.ansible_weekly_delegations"

  def agents(actor, ids) when is_list(ids) and length(ids) in 1..500 do
    with {:ok, _} <- CurrentUserAuthority.authorize(actor, ~w(devices.view ansible.runs.launch)),
         true <- Enum.all?(ids, &(is_binary(&1) and byte_size(&1) in 1..1024)) do
      sql = """
      SELECT DISTINCT a.device_uid FROM platform.ocsf_agents a
      JOIN platform.ocsf_devices d ON d.uid=a.device_uid AND d.agent_id=a.uid
      WHERE a.uid=ANY($1::text[]) AND a.superseded_by IS NULL AND d.deleted_at IS NULL
      ORDER BY a.device_uid
      """

      case Repo.query!(sql, [ids]).rows do
        rows when length(rows) == length(ids) -> {:ok, %{device_uids: List.flatten(rows)}}
        _ -> {:error, :agent_device_link_required}
      end
    else
      _ -> {:error, :forbidden}
    end
  end

  def agents(_, _), do: {:error, :invalid_agents}

  def group(actor, id) do
    with {:ok, _} <- CurrentUserAuthority.authorize(actor, ~w(devices.view ansible.runs.launch)),
         {:ok, uuid} <- Ecto.UUID.dump(id) do
      sql = """
      WITH RECURSIVE subtree(id) AS (
        SELECT id FROM platform.device_groups WHERE id = $1
        UNION
        SELECT g.id FROM platform.device_groups g JOIN subtree s ON g.parent_id = s.id
      )
      SELECT DISTINCT m.device_uid FROM platform.device_group_memberships m
      JOIN subtree s ON s.id = m.device_group_id ORDER BY m.device_uid LIMIT 501
      """

      case Repo.query!(sql, [uuid]).rows do
        [] -> {:error, :devices_required}
        rows when length(rows) > 500 -> {:error, :too_many_devices}
        rows -> {:ok, %{device_uids: List.flatten(rows)}}
      end
    else
      _ -> {:error, :forbidden}
    end
  end

  def next_slot(weekly, now) when is_binary(weekly) do
    case Regex.run(~r/\A(Mon|Tue|Wed|Thu|Fri|Sat|Sun)@([01]\d|2[0-3]):([0-5]\d)\z/, weekly,
           capture: :all_but_first
         ) do
      [day, hour, minute] ->
        days = Integer.mod(Enum.find_index(@days, &(&1 == day)) + 1 - Date.day_of_week(now), 7)
        time = Time.new!(String.to_integer(hour), String.to_integer(minute), 0)
        candidate = DateTime.new!(Date.add(DateTime.to_date(now), days), time, "Etc/UTC")

        {:ok,
         if(DateTime.after?(candidate, now),
           do: candidate,
           else: DateTime.shift(candidate, week: 1)
         )}

      _ ->
        {:error, :invalid_weekly_time}
    end
  end

  def next_slot(_, _), do: {:error, :invalid_weekly_time}

  def prepare(actor, params) do
    with {:ok, slot} <- next_slot(params["weekly"], DateTime.utc_now()),
         {:ok, _, plan} <- resolve(actor, params),
         true <- DateTime.before?(slot, plan.approval_expires_at) do
      {:ok, Map.put(plan, :next_at, slot)}
    else
      false -> {:error, :approval_expires_before_first_run}
      error -> error
    end
  end

  defp resolve(actor, %{"group_id" => id, "playbook_id" => playbook, "weekly" => weekly}) do
    with {:ok, %{user: owner}} <- CurrentUserAuthority.authorize(actor, @permissions),
         {:ok, %{device_uids: uids}} <- group(owner, id),
         {:ok, %{variables: [], run_mode_supported: true, callback_actions: []} = resolution} <-
           SecureLaunchService.prepare(owner, uids, playbook) do
      plan = Map.merge(resolution, %{owner_id: owner.id, group_id: id, weekly: weekly})

      digest =
        :sha256
        |> :crypto.hash(:erlang.term_to_binary(plan, [:deterministic]))
        |> Base.encode16(case: :lower)

      {:ok, owner, Map.put(plan, :confirmation, digest)}
    else
      {:ok, _} -> {:error, :unsupported_weekly_template}
      error -> error
    end
  end

  defp resolve(_, _), do: {:error, :invalid_schedule}

  def create(actor, params) do
    with {:ok, plan} <- prepare(actor, params),
         true <- plan.confirmation == params["confirmation"] do
      id = Ecto.UUID.generate()
      now = DateTime.utc_now()
      expires = Enum.min([plan.approval_expires_at, DateTime.shift(now, day: 90)], DateTime)

      sql = """
      INSERT INTO #{@table} (id, owner_id, group_id, playbook_id, weekly, confirmation, state, next_at, expires_at, inserted_at)
      VALUES ($1,$2,$3,$4,$5,$6,'armed',$7,$8,$9) ON CONFLICT DO NOTHING
      """

      ids = Enum.map([id, plan.owner_id, plan.group_id, plan.playbook_id], &Ecto.UUID.dump!/1)

      case Repo.query!(sql, ids ++ [plan.weekly, plan.confirmation, plan.next_at, expires, now]) do
        %{num_rows: 1} -> {:ok, %{id: id, next_at: plan.next_at, expires_at: expires}}
        _ -> {:error, :already_scheduled}
      end
    else
      false -> {:error, :review_changed}
      error -> error
    end
  end

  def list(actor) do
    sql = """
    SELECT id::text, group_id::text, playbook_id::text, weekly, state, next_at, expires_at, operation_id::text
    FROM #{@table} WHERE owner_id=$1 ORDER BY inserted_at DESC
    """

    result = Repo.query!(sql, [Ecto.UUID.dump!(actor.id)])
    {:ok, %{schedules: Enum.map(result.rows, &Map.new(Enum.zip(result.columns, &1)))}}
  end

  def revoke(actor, id) do
    with {:ok, uuid} <- Ecto.UUID.dump(id),
         %{num_rows: 1} <-
           Repo.query!("UPDATE #{@table} SET state='revoked' WHERE id=$1 AND owner_id=$2", [
             uuid,
             Ecto.UUID.dump!(actor.id)
           ]) do
      {:ok, %{id: id, state: "revoked"}}
    else
      _ -> {:error, :not_found}
    end
  end

  def tick do
    sql = """
    UPDATE #{@table} SET state='claimed'
    WHERE id=(SELECT id FROM #{@table} WHERE state='armed' AND next_at<=now()
              ORDER BY next_at LIMIT 1 FOR UPDATE SKIP LOCKED)
    RETURNING id::text, owner_id::text, group_id::text, playbook_id::text, weekly, confirmation
    """

    case Repo.query!(sql, []).rows do
      [] ->
        :ok

      [[id, owner, group, playbook, weekly, digest]] ->
        fire(
          id,
          %{id: owner},
          %{"group_id" => group, "playbook_id" => playbook, "weekly" => weekly},
          digest
        )
    end
  rescue
    _ ->
      Logger.error(
        "Weekly Ansible evaluation failed. Reconcile any claimed delegation before replacing it."
      )
  end

  defp fire(id, actor, params, digest) do
    uuid = Ecto.UUID.dump!(id)

    with {:ok, owner, %{confirmation: ^digest} = plan} <- resolve(actor, params),
         {:ok, slot} <- next_slot(plan.weekly, DateTime.utc_now()),
         {:ok, %{operation: %{id: operation}}} <-
           SecureChildLauncher.launch(
             %{
               actor: owner,
               membership_ids: plan.membership_ids,
               playbook_id: plan.playbook_id,
               job_template_id: plan.job_template_id,
               mode: :run,
               inputs: %{},
               request_source: "weekly:" <> id
             },
             delegation_guard: fn state -> guard_claim(uuid, actor, params, plan, state) end
           ) do
      Repo.query!(
        "UPDATE #{@table} SET state=CASE WHEN state='claimed' THEN 'armed' ELSE state END, next_at=$2, operation_id=$3 WHERE id=$1",
        [uuid, slot, Ecto.UUID.dump!(operation)]
      )
    else
      _ ->
        Repo.query!("UPDATE #{@table} SET state='paused' WHERE id=$1 AND state='claimed'", [uuid])
    end
  end

  defp guard_claim(uuid, actor, params, plan, state) do
    sql = """
    SELECT 1 FROM #{@table} d LEFT JOIN platform.ansible_automation_operations o ON o.id=d.operation_id
    WHERE d.id=$1 AND d.state='claimed' AND d.expires_at>now() AND d.next_at>now()-interval '15 minutes'
      AND (d.operation_id IS NULL OR o.state='succeeded')
    """

    with true <-
           state.binding.id == plan.binding_id and
             state.binding.binding_version == plan.binding_version,
         true <- Enum.sort(state.scope.device_uids) == Enum.sort(plan.device_uids),
         {:ok, _, ^plan} <- resolve(actor, params),
         %{rows: [[1]]} <- Repo.query!(sql, [uuid]) do
      :ok
    else
      _ -> {:error, :delegation_changed}
    end
  end
end
