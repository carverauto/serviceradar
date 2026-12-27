defmodule ServiceRadar.Automation.Ansible.WeeklyDelegation do
  @moduledoc """
  A bounded, owner-only weekly delegation. A claim commits before dispatch.
  Crashes leave the row claimed (manual reconciliation, never automatic retry).
  An expired or changed review must be replaced, never silently refreshed.
  """
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Automation.Ansible.LaunchTargets
  alias ServiceRadar.Automation.Ansible.SecureChildLauncher
  alias ServiceRadar.Automation.Ansible.SecureLaunchResolver
  alias ServiceRadar.Automation.Ansible.SecureLaunchService
  alias ServiceRadar.Automation.Ansible.WeeklySchedule
  alias ServiceRadar.Identity.CurrentUserAuthority
  alias ServiceRadar.Infrastructure.Agent
  alias ServiceRadar.Inventory.DeviceGroupMembership
  alias ServiceRadar.Repo

  require Ash.Query
  require Logger

  @max_targets ServiceRadar.Automation.Ansible.AwxLaunchContract.max_hosts()
  @permissions ~w(devices.view ansible.runs.launch ansible.schedules.manage)
  @days ~w(Mon Tue Wed Thu Fri Sat Sun)
  @actor SystemActor.system(:ansible_weekly_delegation)

  def agents(actor, ids) when is_list(ids) and length(ids) in 1..@max_targets do
    with {:ok, _} <- CurrentUserAuthority.authorize(actor, ~w(devices.view ansible.runs.launch)),
         true <- Enum.all?(ids, &(is_binary(&1) and byte_size(&1) in 1..1024)) do
      uids =
        Agent
        |> Ash.Query.filter(
          uid in ^ids and is_nil(superseded_by) and is_nil(device.deleted_at) and
            is_nil(device.source_retired_at) and device.agent_id == uid
        )
        |> Ash.Query.select([:device_uid])
        |> Ash.read!(actor: @actor, page: false)
        |> Enum.map(& &1.device_uid)
        |> Enum.uniq()
        |> Enum.sort()

      if length(uids) == length(ids),
        do: {:ok, %{device_uids: uids}},
        else: {:error, :agent_device_link_required}
    else
      _ -> {:error, :forbidden}
    end
  end

  def agents(_, _), do: {:error, :invalid_agents}

  def group(actor, id) do
    with {:ok, _} <- CurrentUserAuthority.authorize(actor, ~w(devices.view ansible.runs.launch)),
         {:ok, uuid} <- Ecto.UUID.dump(id) do
      DeviceGroupMembership
      |> Ash.Query.filter(
        fragment(
          """
          ? IN (WITH RECURSIVE subtree(id) AS (
            SELECT id FROM platform.device_groups WHERE id = ?::uuid
            UNION SELECT g.id FROM platform.device_groups g JOIN subtree s ON g.parent_id = s.id
          ) SELECT id FROM subtree)
          """,
          device_group_id,
          ^uuid
        )
      )
      |> Ash.Query.select([:device_uid])
      |> Ash.Query.distinct(:device_uid)
      |> Ash.Query.sort(:device_uid)
      |> Ash.Query.limit(@max_targets + 1)
      |> Ash.read!(actor: @actor)
      |> case do
        [] ->
          {:error, :devices_required}

        rows when length(rows) > @max_targets ->
          {:error, :too_many_devices}

        rows ->
          uids = Enum.map(rows, & &1.device_uid)
          with :ok <- LaunchTargets.ensure_live(uids), do: {:ok, %{device_uids: uids}}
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
      expires =
        Enum.min(
          [plan.approval_expires_at, DateTime.shift(DateTime.utc_now(), day: 90)],
          DateTime
        )

      attrs =
        plan
        |> Map.take([:owner_id, :group_id, :playbook_id, :weekly, :confirmation, :next_at])
        |> Map.put(:expires_at, expires)

      case Ash.create(WeeklySchedule, attrs, action: :arm, actor: @actor) do
        {:ok, row} -> {:ok, Map.take(row, [:id, :next_at, :expires_at])}
        {:error, %Ash.Error.Invalid{}} -> {:error, :already_scheduled}
        {:error, _} = error -> error
      end
    else
      false -> {:error, :review_changed}
      error -> error
    end
  end

  def list(actor) do
    fields = [:id, :group_id, :playbook_id, :weekly, :state, :next_at, :expires_at, :operation_id]

    query =
      WeeklySchedule
      |> Ash.Query.filter(owner_id == ^actor.id)
      |> Ash.Query.sort(inserted_at: :desc)
      |> Ash.Query.select(fields)

    with {:ok, rows} <- Ash.read(query, actor: actor) do
      {:ok, %{schedules: Enum.map(rows, &Map.take(&1, fields))}}
    end
  end

  def revoke(actor, id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         query = Ash.Query.filter(WeeklySchedule, id == ^id and owner_id == ^actor.id),
         {:ok, %WeeklySchedule{} = row} <- Ash.read_one(query, actor: actor),
         {:ok, _} <- Ash.update(row, %{}, action: :revoke, actor: actor) do
      {:ok, %{id: id, state: "revoked"}}
    else
      _ -> {:error, :not_found}
    end
  end

  def tick(opts \\ []) do
    Enum.reduce_while(1..50, :ok, fn _, _ ->
      case claim() do
        nil ->
          {:halt, :ok}

        row ->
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
    {:ok, claimed} =
      Repo.transaction(fn ->
        WeeklySchedule
        |> Ash.Query.filter(
          state == "armed" and next_at <= fragment("clock_timestamp() AT TIME ZONE 'utc'")
        )
        |> Ash.Query.sort([:next_at, :id])
        |> Ash.Query.limit(1)
        |> Ash.Query.lock("FOR UPDATE SKIP LOCKED")
        |> Ash.read_one!(actor: @actor)
        |> case do
          nil -> nil
          row -> Ash.update!(row, %{}, action: :claim, actor: @actor)
        end
      end)

    claimed
  end

  defp params(row) do
    %{"group_id" => row.group_id, "playbook_id" => row.playbook_id, "weekly" => row.weekly}
  end

  defp fire(%WeeklySchedule{id: id, confirmation: digest} = row, opts) do
    actor = %{id: row.owner_id}
    params = params(row)
    resolve = Keyword.get(opts, :resolve, &resolve/2)
    launch = Keyword.get(opts, :launch, &SecureChildLauncher.launch/2)

    with :ok <- eligible(id),
         {:ok, user, %{confirmation: ^digest} = plan} <- resolve.(actor, params) do
      guard = fn state ->
        with :ok <- exact_review(plan, state.binding, state.memberships),
             {:ok, _, ^plan} <- resolve.(actor, params) do
          eligible(id)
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

    WeeklySchedule
    |> Ash.Query.filter(id == ^id and state == "claimed")
    |> pause()
  end

  defp eligible(id) do
    query =
      Ash.Query.filter(
        WeeklySchedule,
        id == ^id and state == "claimed" and
          expires_at > fragment("clock_timestamp() AT TIME ZONE 'utc'") and
          next_at <= fragment("clock_timestamp() AT TIME ZONE 'utc'") and
          next_at > fragment("(clock_timestamp() AT TIME ZONE 'utc') - interval '15 minutes'") and
          (is_nil(operation_id) or exists(operation, state == :succeeded))
      )

    if Ash.exists?(query, actor: @actor), do: :ok, else: {:error, :delegation_changed}
  end

  defp exact_review(plan, binding, memberships) do
    if SecureLaunchResolver.target_review(binding, memberships) == plan.target_review,
      do: :ok,
      else: {:error, :delegation_changed}
  end

  def record_operation(%{request_source: "weekly:" <> id} = operation, targets) do
    devices = targets |> Enum.map(& &1.canonical_device_uid) |> Enum.sort()

    query =
      WeeklySchedule
      |> Ash.Query.filter(
        id == ^id and owner_id == ^operation.initiator_principal_id and state == "claimed"
      )
      |> Ash.Query.lock(:for_update)

    with {:ok, %WeeklySchedule{} = row} <- Ash.read_one(query, actor: @actor),
         true <- reserve_devices?(row, devices),
         :ok <- eligible(id),
         attrs = %{operation_id: operation.id, next_at: DateTime.shift(row.next_at, week: 1)},
         {:ok, _} <- Ash.update(row, attrs, action: :reserve, actor: @actor) do
      :ok
    else
      _ -> {:error, :delegation_changed}
    end
  end

  def record_operation(_operation, _targets), do: :ok

  defp reserve_devices?(row, devices) do
    locks =
      Ash.Query.filter(
        WeeklySchedule,
        id == ^row.id and
          fragment(
            "(SELECT bool_and(pg_try_advisory_xact_lock(hashtextextended(?::text || ':' || uid, 0))) FROM unnest(?::text[]) AS device(uid))",
            playbook_id,
            ^devices
          )
      )

    conflicts =
      Ash.Query.filter(
        WeeklySchedule,
        id != ^row.id and playbook_id == ^row.playbook_id and not is_nil(operation_id) and
          ((group_id == ^row.group_id and not exists(operation, true)) or
             exists(
               operation,
               state not in [:succeeded, :failed, :canceled] and
                 exists(executions.targets, canonical_device_uid in ^devices)
             ))
      )

    Ash.exists?(locks, actor: @actor) and not Ash.exists?(conflicts, actor: @actor)
  end

  defp armed(id, operation_id, owner) do
    Ash.Query.filter(
      WeeklySchedule,
      id == ^id and operation_id == ^operation_id and owner_id == ^owner and state == "armed" and
        expires_at > fragment("clock_timestamp() AT TIME ZONE 'utc'") and
        next_at <= fragment("(clock_timestamp() AT TIME ZONE 'utc') + interval '168 hours'") and
        next_at >
          fragment(
            "(clock_timestamp() AT TIME ZONE 'utc') + interval '168 hours' - interval '15 minutes'"
          )
    )
  end

  defp cutoff(row) do
    slot = DateTime.shift(row.next_at, week: -1)
    limit = Enum.min([row.expires_at, DateTime.shift(slot, minute: 15)], DateTime)
    now = DateTime.utc_now()

    if not DateTime.before?(now, slot) and DateTime.before?(now, limit),
      do: {:ok, limit},
      else: {:error, :delegation_changed}
  end

  def dispatch_deadline(%{request_source: "weekly:" <> id} = operation, deadline) do
    query =
      id |> armed(operation.id, operation.initiator_principal_id) |> Ash.Query.lock(:for_update)

    with {:ok, %WeeklySchedule{} = row} <- Ash.read_one(query, actor: @actor),
         {:ok, limit} <- cutoff(row) do
      {:ok, Enum.min([deadline, limit], DateTime)}
    else
      _ -> {:error, :delegation_changed}
    end
  end

  def dispatch_deadline(_operation, deadline), do: {:ok, deadline}

  def authorize_dispatch(id, operation_id, owner, binding, memberships, opts \\ []) do
    query = armed(id, operation_id, owner)
    resolve = Keyword.get(opts, :resolve, &resolve/2)

    with {:ok, %WeeklySchedule{confirmation: digest} = row} <- Ash.read_one(query, actor: @actor),
         {:ok, _, %{confirmation: ^digest} = plan} <- resolve.(%{id: owner}, params(row)),
         :ok <- exact_review(plan, binding, memberships),
         {:ok, %WeeklySchedule{} = current} <- Ash.read_one(query, actor: @actor),
         true <- current.confirmation == digest and params(current) == params(row) do
      :ok
    else
      _ -> {:error, :delegation_changed}
    end
  end

  def pause_denied(%{request_source: "weekly:" <> id, id: operation_id}) do
    WeeklySchedule
    |> Ash.Query.filter(id == ^id and operation_id == ^operation_id and state == "armed")
    |> pause()
  end

  def pause_denied(_operation), do: :ok

  defp pause(query) do
    Ash.bulk_update!(query, :pause, %{}, actor: @actor, strategy: :atomic)
    :ok
  end
end
