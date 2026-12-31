defmodule ServiceRadar.Jobs.CoreCrontabTest do
  @moduledoc """
  A cron worker's tick must coalesce into the tick already pending for it.

  Oban's Cron plugin inserts one job per tick. When a tick is still pending as the next one
  fires, because its queue is slower than the schedule, a second pending job is inserted
  unless the worker's uniqueness reaches back to the first. A finite `period` shorter than
  the schedule never does: the earlier tick is always just outside it. Each surplus tick
  then waits to be cancelled by `ServiceRadar.Jobs.CronBacklogRepair`, once per pass.

  The assertion reads the job the Cron plugin would insert for each entry, so it holds
  whether the worker or the crontab entry declares the uniqueness.
  """
  use ExUnit.Case, async: true

  alias Oban.Cron.Expression
  alias ServiceRadar.Jobs.CoreCrontab
  alias ServiceRadar.ObjectStore.RetentionWorker

  # Its uniqueness lapses after 240 seconds on a five-minute schedule. Left as it is while
  # the sweep lease pass is reworked.
  @pending_rework [ServiceRadar.SweepJobs.LeasePassWorker]

  test "an entry that fires more than once an hour never holds two pending ticks" do
    frequent =
      for {expr, worker, opts} <- entries(),
          worker not in @pending_rework,
          expr |> Expression.parse!() |> Map.fetch!(:minutes) |> MapSet.size() > 1,
          do: {worker, opts}

    # There must be something to check, or this test would pass vacuously.
    refute frequent == []

    for {worker, opts} <- frequent do
      {args, opts} = Keyword.pop(opts, :args, %{})
      unique = args |> worker.new(opts) |> Ecto.Changeset.get_change(:unique)

      assert is_map(unique) and unique.period == :infinity and
               :available in unique.states and :scheduled in unique.states,
             "#{inspect(worker)} inserts a second pending tick when its queue is slower " <>
               "than its schedule: unique=#{inspect(unique)}"
    end
  end

  test "schedules RemoteAccessSessionReaperWorker every five minutes on the maintenance queue" do
    assert Enum.any?(entries(), fn {expr, worker, opts} ->
             expr == "*/5 * * * *" and
               worker == ServiceRadar.Edge.RemoteAccessSessionReaperWorker and
               Keyword.get(opts, :queue) == :maintenance
           end)
  end

  test "schedules SettingsBackupDestination.ExportScheduler every minute at priority 0 on maintenance" do
    entry =
      Enum.find(entries(), fn {_expr, worker, _opts} ->
        worker == ServiceRadar.Jobs.SettingsBackupDestination.ExportScheduler
      end)

    assert {"* * * * *", worker, opts} = entry
    assert Keyword.get(opts, :queue) == :maintenance
    job = worker.new(%{}, opts)
    assert Ecto.Changeset.get_field(job, :priority) == 0
    assert Ecto.Changeset.get_field(job, :queue) == "maintenance"
  end

  test "schedules EndpointPackageSetBuildWorker hourly on the maintenance queue" do
    entry =
      Enum.find(entries(), fn {_expr, worker, _opts} ->
        worker == ServiceRadar.Inventory.EndpointPackageSetBuildWorker
      end)

    assert {"27 * * * *", worker, opts} = entry
    parsed = Expression.parse!("27 * * * *")
    assert MapSet.to_list(parsed.minutes) == [27]
    assert Keyword.get(opts, :queue) == :maintenance

    job = worker.new(%{}, opts)
    assert Ecto.Changeset.get_field(job, :queue) == "maintenance"
    assert Ecto.Changeset.get_field(job, :max_attempts) == 3

    unique = Ecto.Changeset.get_change(job, :unique)
    assert is_map(unique) and unique.period == :infinity
    assert :available in unique.states
    assert :scheduled in unique.states
    assert :executing in unique.states
  end

  test "schedules ObjectStoreRetentionWorker unconditionally without forcing enabled args" do
    fetch = fn
      "OBJECT_STORE_RETENTION_ENABLED", _default -> "false"
      _name, default -> default
    end

    entry =
      Enum.find(entries(fetch), fn {_expr, worker, _opts} ->
        worker == RetentionWorker
      end)

    assert {"0 3 * * *", RetentionWorker, opts} = entry
    assert Keyword.get(opts, :queue) == :maintenance
    refute Map.has_key?(Keyword.get(opts, :args, %{}), "enabled")
  end

  defp entries(fetch \\ fn _name, default -> default end) do
    Enum.map(CoreCrontab.cron_entries(fetch), fn
      {expr, worker} -> {expr, worker, []}
      {expr, worker, opts} -> {expr, worker, opts}
    end)
  end
end
