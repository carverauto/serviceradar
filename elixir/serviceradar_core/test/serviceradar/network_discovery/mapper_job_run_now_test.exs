defmodule ServiceRadar.NetworkDiscovery.MapperJobRunNowTest do
  use ServiceRadar.DataCase, async: false

  alias Ash.Error.Changes.InvalidChanges
  alias Ash.Error.Invalid
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Infrastructure.Agent
  alias ServiceRadar.NetworkDiscovery.MapperJob
  alias ServiceRadar.NetworkDiscovery.MapperScheduleWorker
  alias ServiceRadar.NetworkDiscovery.MapperSeed
  alias ServiceRadar.TestSupport

  @moduletag :integration

  @no_online_mapper_message "No online mapper-capable agent is available for this discovery job. Connect one in the selected partition or assign an online mapper agent, then try again."
  @assigned_mapper_offline_message "The assigned mapper agent is offline. Reconnect it or assign an online mapper agent, then try again."

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  test "run_now reports an actionable validation error when no mapper agent is online" do
    actor = SystemActor.system(:mapper_job_run_now_test)
    unique = System.unique_integer([:positive])

    assert {:ok, job} =
             MapperJob
             |> Ash.Changeset.for_create(
               :create,
               %{name: "Unassigned offline mapper #{unique}", enabled: false},
               actor: actor
             )
             |> Ash.create()

    assert_invalid_assignment(job, actor, @no_online_mapper_message)
  end

  test "run_now reports an actionable validation error when its assigned agent is offline" do
    actor = SystemActor.system(:mapper_job_run_now_test)
    unique = System.unique_integer([:positive])
    agent_id = "offline-mapper-agent-#{unique}"

    assert {:ok, _agent} =
             Agent
             |> Ash.Changeset.for_create(
               :register,
               %{uid: agent_id, metadata: %{"partition_id" => "default"}},
               actor: actor
             )
             |> Ash.create()

    assert {:ok, job} =
             MapperJob
             |> Ash.Changeset.for_create(
               :create,
               %{
                 name: "Assigned offline mapper #{unique}",
                 agent_id: agent_id,
                 enabled: false
               },
               actor: actor
             )
             |> Ash.create()

    assert_invalid_assignment(job, actor, @assigned_mapper_offline_message)
  end

  @tag :mapper_seeds
  test "reconciling on restart keeps one durable timer for the current interval" do
    actor = SystemActor.system(:test)
    suffix = Ash.UUID.generate()

    attrs = %{
      name: "Example schedule #{suffix}",
      interval: "15m",
      options: %{"seed_query" => ~s(in:agents host:"unused-#{suffix}.example.com")}
    }

    job = Ash.create!(MapperJob, attrs, action: :create, actor: actor)

    manual =
      Ash.create!(MapperJob, %{name: "Example manual #{suffix}"}, action: :create, actor: actor)

    disabled =
      Ash.create!(
        MapperJob,
        Map.merge(attrs, %{name: "Example disabled #{suffix}", enabled: false}),
        action: :create,
        actor: actor
      )

    tick = %Oban.Job{args: %{}}
    assert :ok = MapperScheduleWorker.perform(tick)
    assert :ok = MapperScheduleWorker.perform(tick)
    assert [first] = timers(job)
    assert first.args == %{"job_id" => job.id, "interval" => "15m"}
    assert timers(manual) == []
    assert timers(disabled) == []

    Ash.update!(job, %{interval: "45m"}, action: :update, actor: actor)
    assert :ok = MapperScheduleWorker.perform(tick)
    assert :ok = MapperScheduleWorker.perform(tick)
    assert Enum.sort(Enum.map(timers(job), & &1.args["interval"])) == ["15m", "45m"]
    assert :ok = MapperScheduleWorker.perform(first)
    assert is_nil(Ash.get!(MapperJob, job.id, actor: actor).last_run_at)
  end

  defp due_timer(job, age_seconds) do
    created = DateTime.shift(DateTime.utc_now(), second: -age_seconds)

    %Oban.Job{
      args: %{"job_id" => job.id, "interval" => job.interval},
      inserted_at: created,
      scheduled_at: created
    }
  end

  defp assert_next_run(timer, seconds) do
    assert {:snooze, delay} = MapperScheduleWorker.perform(timer)
    assert delay in (seconds - 15)..seconds
  end

  defp timers(job) do
    [repo: ServiceRadar.Repo, prefix: "platform", worker: MapperScheduleWorker]
    |> Oban.Testing.all_enqueued()
    |> Enum.filter(&(&1.args["job_id"] == job.id))
  end

  @tag :mapper_seeds
  test "an empty query never falls back to the stored job and stale timers retire on edit or disable" do
    actor = SystemActor.system(:test)
    suffix = Ash.UUID.generate()

    attrs = %{
      name: "Schedule #{suffix}",
      partition: "example-#{suffix}",
      interval: "1m30s",
      options: %{"seed_query" => ~s(in:devices hostname:"unused-#{suffix}.example.com")}
    }

    job = Ash.create!(MapperJob, attrs, action: :create, actor: actor)

    assert {:error, %Invalid{errors: errors}} =
             Ash.update(job, %{}, action: :run_now, actor: actor)

    assert Enum.any?(errors, fn
             %InvalidChanges{fields: [:options], message: message} ->
               message =~ "No eligible seed targets"

             _ ->
               false
           end)

    due = due_timer(job, 0)
    assert_next_run(due, 90)
    failed = Ash.get!(MapperJob, job.id, actor: actor)
    assert failed.last_run_status == :error
    assert failed.last_run_error =~ "No eligible seed targets"
    assert is_nil(failed.last_run_interface_count)
    assert is_nil(failed.last_run_at)
    assert_next_run(due, 90)
    assert_next_run(due_timer(job, 200), 70)

    changed = Ash.update!(job, %{interval: "30m"}, action: :update, actor: actor)
    assert :ok = MapperScheduleWorker.perform(due)
    disabled = Ash.update!(changed, %{enabled: false}, action: :update, actor: actor)
    new_due = due_timer(changed, 0)
    assert :ok = MapperScheduleWorker.perform(new_due)

    Ash.create!(MapperSeed, %{mapper_job_id: job.id, seed: "192.0.2.19"},
      action: :create,
      actor: actor
    )

    restored =
      Ash.update!(disabled, %{enabled: true, options: %{}}, action: :update, actor: actor)

    assert :ok = MapperScheduleWorker.perform(new_due)
    assert :ok = Ash.destroy(restored, actor: actor)
    assert :ok = MapperScheduleWorker.perform(new_due)
  end

  @tag :mapper_seeds
  test "Run now and the timer refuse a list the collector cannot report back" do
    actor = SystemActor.system(:test)
    suffix = Ash.UUID.generate()

    job =
      Ash.create!(
        MapperJob,
        %{
          name: "Oversized #{suffix}",
          partition: "example-#{suffix}",
          interval: "15m",
          options: %{"seed_query" => ~s(in:devices hostname:"unused-#{suffix}.example.com")}
        },
        action: :create,
        actor: actor
      )

    for n <- 1..40 do
      seed = "host#{n}." <> String.duplicate("a", 1_700)
      Ash.create!(MapperSeed, %{mapper_job_id: job.id, seed: seed}, action: :create, actor: actor)
    end

    assert {:error, %Invalid{errors: errors}} =
             Ash.update(job, %{}, action: :run_now, actor: actor)

    assert Enum.any?(errors, &(&1.message =~ "size limit"))
    assert_next_run(due_timer(job, 0), 900)
    assert Ash.get!(MapperJob, job.id, actor: actor).last_run_error =~ "size limit"
  end

  defp assert_invalid_assignment(job, actor, expected_message) do
    assert {:error, %Invalid{errors: errors}} =
             job
             |> Ash.Changeset.for_update(:run_now, %{}, actor: actor)
             |> Ash.update()

    assert Enum.any?(errors, fn
             %InvalidChanges{fields: [:agent_id], message: ^expected_message} -> true
             _other -> false
           end)
  end
end
