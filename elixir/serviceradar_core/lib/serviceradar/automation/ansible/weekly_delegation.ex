defmodule ServiceRadar.Automation.Ansible.WeeklyDelegation do
  @moduledoc """
  A bounded, owner-only weekly delegation. A claim commits before dispatch.
  Crashes leave the row claimed (manual reconciliation, never automatic retry).
  An expired or changed review must be replaced, never silently refreshed.
  """
  alias ServiceRadar.Automation.Ansible.SecureChildLauncher
  alias ServiceRadar.Automation.Ansible.SecureLaunchResolver
  alias ServiceRadar.Automation.Ansible.SecureLaunchService
  alias ServiceRadar.Identity.CurrentUserAuthority
  alias ServiceRadar.Repo

  require Logger

  @max_targets ServiceRadar.Automation.Ansible.AwxLaunchContract.max_hosts()
  @permissions ~w(devices.view ansible.runs.launch ansible.schedules.manage)
  @days ~w(Mon Tue Wed Thu Fri Sat Sun)
  @table "platform.ansible_weekly_delegations"

  def agents(actor, ids) when is_list(ids) and length(ids) in 1..@max_targets do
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
      JOIN subtree s ON s.id = m.device_group_id ORDER BY m.device_uid LIMIT #{@max_targets + 1}
      """

      case Repo.query!(sql, [uuid]).rows do
        [] -> {:error, :devices_required}
        rows when length(rows) > @max_targets -> {:error, :too_many_devices}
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
      {:ok, owner, reviewed_plan(resolution, owner.id, id, weekly)}
    else
      {:ok, _} -> {:error, :unsupported_weekly_template}
      error -> error
    end
  end

  defp resolve(_, _), do: {:error, :invalid_schedule}

  def reviewed_plan(resolution, owner_id, group_id, weekly) do
    plan =
      Map.merge(resolution, %{
        owner_id: owner_id,
        group_id: Ecto.UUID.cast!(group_id),
        weekly: weekly
      })

    digest =
      :sha256
      |> :crypto.hash(:erlang.term_to_binary(plan, [:deterministic]))
      |> Base.encode16(case: :lower)

    Map.put(plan, :confirmation, digest)
  end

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

  @utc_now "(clock_timestamp() AT TIME ZONE 'utc')"
  @eligible """
  d.state='claimed' AND d.expires_at>#{@utc_now}
  AND d.next_at<=#{@utc_now} AND d.next_at>#{@utc_now}-interval '15 minutes'
  AND (d.operation_id IS NULL OR EXISTS (
    SELECT 1 FROM platform.ansible_automation_operations o
    WHERE o.id=d.operation_id AND o.state='succeeded'))
  """

  def tick(opts \\ []) do
    Enum.reduce_while(1..50, :ok, fn _, _ ->
      case claim() do
        [] ->
          {:halt, :ok}

        [row] ->
          fire(row, opts)
          {:cont, :ok}
      end
    end)
  rescue
    _ ->
      Logger.error(
        "Weekly Ansible evaluation failed. Reconcile any claimed delegation before replacing it."
      )
  end

  defp claim do
    sql = """
    UPDATE #{@table} SET state='claimed'
    WHERE id=(SELECT id FROM #{@table} WHERE state='armed' AND next_at<=#{@utc_now}
              ORDER BY next_at, id LIMIT 1 FOR UPDATE SKIP LOCKED)
    RETURNING id::text, owner_id::text, group_id::text, playbook_id::text, weekly, confirmation
    """

    Repo.query!(sql, []).rows
  end

  defp fire([id, owner, group, playbook, weekly, digest], opts) do
    uuid = Ecto.UUID.dump!(id)
    actor = %{id: owner}
    params = %{"group_id" => group, "playbook_id" => playbook, "weekly" => weekly}
    resolve = Keyword.get(opts, :resolve, &resolve/2)
    launch = Keyword.get(opts, :launch, &SecureChildLauncher.launch/2)

    with :ok <- eligible(uuid),
         {:ok, user, %{confirmation: ^digest} = plan} <- resolve.(actor, params) do
      guard = fn state ->
        with :ok <- exact_review(plan, state.binding, state.memberships),
             {:ok, _, ^plan} <- resolve.(actor, params) do
          eligible(uuid)
        else
          _ -> {:error, :delegation_changed}
        end
      end

      launch.(
        %{
          actor: user,
          membership_ids: plan.membership_ids,
          playbook_id: plan.playbook_id,
          job_template_id: plan.job_template_id,
          mode: :run,
          inputs: %{},
          request_source: "weekly:" <> id
        },
        delegation_guard: guard
      )
    end

    Repo.query!("UPDATE #{@table} SET state='paused' WHERE id=$1 AND state='claimed'", [uuid])
  end

  defp eligible(uuid) do
    case Repo.query!("SELECT 1 FROM #{@table} d WHERE d.id=$1 AND #{@eligible}", [uuid]) do
      %{rows: [[1]]} -> :ok
      _ -> {:error, :delegation_changed}
    end
  end

  defp exact_review(plan, binding, memberships) do
    if SecureLaunchResolver.target_review(binding, memberships) == plan.target_review,
      do: :ok,
      else: {:error, :delegation_changed}
  end

  def record_operation(%{request_source: "weekly:" <> id} = operation, targets) do
    devices = targets |> Enum.map(& &1.canonical_device_uid) |> Enum.sort()
    ids = Enum.map([id, operation.id, operation.initiator_principal_id], &Ecto.UUID.dump!/1)

    locks = """
    SELECT bool_and(pg_try_advisory_xact_lock(hashtextextended(d.playbook_id::text || ':' || uid, 0)))
    FROM #{@table} d CROSS JOIN unnest($2::text[]) AS device(uid)
    WHERE d.id=$1
    """

    sql = """
    UPDATE #{@table} d SET state='armed', operation_id=$2, next_at=next_at+interval '168 hours'
    WHERE d.id=$1 AND d.owner_id=$3 AND #{@eligible}
      AND NOT EXISTS (
        SELECT 1 FROM #{@table} other
        LEFT JOIN platform.ansible_automation_operations o ON o.id=other.operation_id
        WHERE other.id<>d.id AND other.playbook_id=d.playbook_id
          AND other.operation_id IS NOT NULL
          AND ((o.id IS NULL AND other.group_id=d.group_id)
            OR (o.state NOT IN ('succeeded','failed','canceled') AND EXISTS (
              SELECT 1 FROM platform.ansible_automation_executions e
              JOIN platform.ansible_automation_execution_targets t ON t.execution_id=e.id
              WHERE e.operation_id=o.id AND t.canonical_device_uid=ANY($4::text[])))))
    """

    with %{rows: [[true]]} <- Repo.query!(locks, [hd(ids), devices]),
         %{num_rows: 1} <- Repo.query!(sql, ids ++ [devices]) do
      :ok
    else
      _ -> {:error, :delegation_changed}
    end
  end

  def record_operation(_operation, _targets), do: :ok

  def dispatch_deadline(%{request_source: "weekly:" <> id} = operation, deadline) do
    sql = """
    SELECT LEAST(expires_at, next_at - interval '168 hours' + interval '15 minutes')
    FROM #{@table}
    WHERE id=$1 AND operation_id=$2 AND owner_id=$3 AND state='armed'
      AND next_at - interval '168 hours' <= #{@utc_now}
    FOR UPDATE
    """

    ids = Enum.map([id, operation.id, operation.initiator_principal_id], &Ecto.UUID.dump!/1)

    with {:ok, %{rows: [[cutoff]]}} <- Repo.query(sql, ids),
         limit = DateTime.from_naive!(cutoff, "Etc/UTC"),
         true <- DateTime.before?(DateTime.utc_now(), limit) do
      {:ok, Enum.min([deadline, limit], DateTime)}
    else
      {:error, _} = error -> error
      _ -> {:error, :delegation_changed}
    end
  end

  def dispatch_deadline(_operation, deadline), do: {:ok, deadline}

  def authorize_dispatch(id, operation_id, owner, binding, memberships, opts \\ []) do
    sql = """
    SELECT group_id::text, playbook_id::text, weekly, confirmation FROM #{@table}
    WHERE id=$1 AND operation_id=$2 AND owner_id=$3 AND state='armed'
      AND expires_at>#{@utc_now} AND next_at<=#{@utc_now}+interval '168 hours'
      AND next_at>#{@utc_now}+interval '168 hours'-interval '15 minutes'
    """

    ids = Enum.map([id, operation_id, owner], &Ecto.UUID.dump!/1)
    resolve = Keyword.get(opts, :resolve, &resolve/2)

    with %{rows: [[group, playbook, weekly, digest]]} = row <- Repo.query!(sql, ids),
         params = %{"group_id" => group, "playbook_id" => playbook, "weekly" => weekly},
         {:ok, _, %{confirmation: ^digest} = plan} <- resolve.(%{id: owner}, params),
         :ok <- exact_review(plan, binding, memberships),
         %{rows: rows} when rows == row.rows <- Repo.query!(sql, ids) do
      :ok
    else
      _ -> {:error, :delegation_changed}
    end
  end

  def pause_denied(%{request_source: "weekly:" <> id, id: operation_id}) do
    Repo.query!(
      "UPDATE #{@table} SET state='paused' WHERE id=$1 AND operation_id=$2 AND state='armed'",
      [Ecto.UUID.dump!(id), Ecto.UUID.dump!(operation_id)]
    )

    :ok
  end

  def pause_denied(_operation), do: :ok
end
