defmodule ServiceRadar.Inventory.Identity.SourceRetirementWorkerTest do
  @moduledoc false

  use ServiceRadar.DataCase, async: false

  import ExUnit.CaptureLog
  import ServiceRadar.TestSupport.SourceRetirementFixtures

  alias ServiceRadar.Inventory.DeviceCleanupSettings
  alias ServiceRadar.Inventory.Identity.PopulationGauges
  alias ServiceRadar.Inventory.Identity.SourceRetirement
  alias ServiceRadar.Inventory.Identity.SourceRetirementWorker
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport
  alias ServiceRadar.TestSupport.MetricContract

  @moduletag :integration

  @settings retirement_settings()

  @defaults %{
    source_retirement_enabled: true,
    source_retirement_absent_collections: 3,
    source_retirement_min_absence_hours: 24,
    source_retirement_max_fraction: 0.5,
    source_retirement_guard_override: false,
    source_retired_grace_days: 7,
    max_successions_per_run: 200
  }

  @source_population [:serviceradar, :inventory, :source_population]
  @identity_population [:serviceradar, :inventory, :identity_population]

  @doc false
  def forward_population(_event, measurements, metadata, {parent, source_instance}) do
    if metadata.source_instance == source_instance do
      send(parent, {:source_population, measurements, metadata})
    end
  end

  @doc false
  def forward_inventory(_event, measurements, metadata, parent) do
    if self() == parent, do: send(parent, {:identity_population, measurements, metadata})
  end

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup do
    {:ok, new_instance()}
  end

  describe "mass guard" do
    test "a pass over the fraction retires nothing, logs the counts and emits telemetry", ctx do
      {_a, absent} = mass_absence(ctx)
      attach_events(ctx)

      log =
        capture_log(fn ->
          assert {:error,
                  {:mass_retirement_refused, %{candidates: 3, live: 4, max_fraction: 0.5}}} =
                   retire(ctx, 100)
        end)

      assert log =~ "pass refused (mass_deletion)"
      assert log =~ "from 3 of 4 live records"

      assert_received {:source_retirement, :refused, %{candidates: 3, live_devices: 4},
                       %{reason: :mass_deletion, source: "armis"}}

      refute_received {:source_retirement, :retired, _measurements, _metadata}

      for record <- absent do
        assert held?(ctx, record)
        assert archived(record) == []
        assert %{absent_count: 3} = absence(ctx, record)
      end
    end

    test "the override admits one refused pass, which clears it", ctx do
      {_a, absent} = mass_absence(ctx)
      stored = settings!(ctx.actor)

      {:ok, _stored} =
        DeviceCleanupSettings.update_settings(
          stored,
          %{source_retirement_guard_override: true},
          actor: ctx.actor
        )

      overridden = %{@settings | source_retirement_guard_override: true}

      capture_log(fn ->
        assert {:ok, %{status: :completed, retired: 3, devices: 3}} =
                 retire(ctx, 100, overridden)
      end)

      for record <- absent, do: refute(held?(ctx, record))

      assert {:ok, %DeviceCleanupSettings{source_retirement_guard_override: false}} =
               DeviceCleanupSettings.get_settings(actor: ctx.actor)

      # The override is spent: a second instance's pass over the guard is refused, even under
      # the settings read before the override was cleared.
      other = new_instance(ctx.actor, 10)
      {_other_a, other_absent} = mass_absence(other)

      capture_log(fn ->
        assert {:error, {:mass_retirement_refused, %{candidates: 3, live: 4}}} =
                 retire(other, 100, overridden)
      end)

      for record <- other_absent, do: assert(held?(other, record))
    end
  end

  describe "queuing and the worker" do
    test "an exact activation queues one pass for its instance", ctx do
      a = armis_record(ctx, 1)

      collect(ctx, 1, [a])
      collect(ctx, 2, [a])

      assert [%Oban.Job{args: args, queue: "maintenance"}] = retirement_jobs(ctx)

      assert args == %{
               "partition" => "default",
               "source" => "armis",
               "source_instance" => ctx.inst
             }
    end

    test "a collection that is not exact queues none", ctx do
      a = armis_record(ctx, 1)

      collect(ctx, 1, [a], exact: false)

      assert retirement_jobs(ctx) == []
    end

    test "the worker runs a pass under the stored settings", ctx do
      {a, b} = sustained_absence(ctx)
      stored_settings!(ctx, %{})

      assert :ok = SourceRetirementWorker.perform(%Oban.Job{args: job_args(ctx)})

      refute held?(ctx, b)
      assert held?(ctx, a)
    end

    test "the worker retires nothing while retirement is disabled", ctx do
      {_a, b} = sustained_absence(ctx)
      stored_settings!(ctx, %{source_retirement_enabled: false})

      assert :ok = SourceRetirementWorker.perform(%Oban.Job{args: job_args(ctx)})

      assert held?(ctx, b)
    end

    test "the worker cancels a job without an instance" do
      assert {:cancel, :invalid_args} = SourceRetirementWorker.perform(%Oban.Job{args: %{}})
    end
  end

  describe "settings" do
    test "a settings row from before retirement and a new one read the same defaults", ctx do
      delete_settings_row()

      # A row that existed when the retirement columns were added reads their column defaults.
      Repo.query!("INSERT INTO platform.device_cleanup_settings (key) VALUES ('default')")
      assert Map.take(settings!(ctx.actor), Map.keys(@defaults)) == @defaults

      delete_settings_row()
      assert {:ok, created} = DeviceCleanupSettings.create_settings(%{}, actor: ctx.actor)
      assert Map.take(created, Map.keys(@defaults)) == @defaults
    end

    test "out-of-range retirement settings are refused", ctx do
      settings = settings!(ctx.actor)

      for changes <- [
            %{source_retirement_absent_collections: 1},
            %{source_retirement_min_absence_hours: 0},
            %{source_retirement_max_fraction: 0.0},
            %{source_retired_grace_days: 0},
            %{max_successions_per_run: -1}
          ] do
        assert {:error, _} =
                 DeviceCleanupSettings.update_settings(settings, changes, actor: ctx.actor),
               "accepted #{inspect(changes)}"
      end
    end
  end

  describe "population gauges" do
    test "a pass reports the instance's live records against the ids it last reported", ctx do
      sustained_absence(ctx)
      attach_population(ctx)
      instance = ctx.instance

      # b's id is held and not yet retired, while the latest collection reported only a's.
      assert {:ok, %{status: :completed, retired: 0}} = retire(ctx, 6)

      assert_received {:source_population,
                       %{live_records: 2, current_ids: 1, live_to_current: 2.0}, ^instance}

      # A disabled pass retires nothing and still reports.
      assert {:ok, %{status: :disabled}} =
               retire(ctx, 30, %{@settings | source_retirement_enabled: false})

      assert_received {:source_population,
                       %{live_records: 2, current_ids: 1, live_to_current: 2.0}, ^instance}

      # Read after the pass, so the record whose id it retired no longer counts.
      assert {:ok, %{retired: 1}} = retire(ctx, 30)

      assert_received {:source_population,
                       %{live_records: 1, current_ids: 1, live_to_current: 1.0} = measurements,
                       ^instance}

      MetricContract.assert_exported(@source_population, measurements, instance)
      refute_received {:source_population, _measurements, _metadata}
    end

    test "a pass limited to some devices reports nothing, since it reads only theirs", ctx do
      {a, b} = sustained_absence(ctx)
      attach_population(ctx)

      assert {:ok, %{retired: 1}} =
               SourceRetirement.run(ctx.instance,
                 settings: @settings,
                 now: DateTime.shift(ctx.t0, hour: 30),
                 actor: ctx.actor,
                 uids: [a.uid, b.uid]
               )

      refute_received {:source_population, _measurements, _metadata}
    end

    test "the inventory gauges count retired-only and marked records and released seed shells",
         ctx do
      before = PopulationGauges.inventory()

      sustained_absence(ctx)
      assert {:ok, %{retired: 1, marked: 1}} = retire(ctx, 30)

      # A sweep seed that released its address, and two records that are not one: a sweep seed
      # that keeps its address, and a record without an address that a sweep did not find.
      ctx
      |> create_device(10)
      |> put_column(:discovery_sources, ["sweep"])
      |> put_column(:ip, nil)

      ctx |> create_device(11) |> put_column(:discovery_sources, ["sweep"])

      ctx
      |> create_device(12)
      |> put_column(:discovery_sources, ["armis"])
      |> put_column(:ip, nil)

      counts = PopulationGauges.inventory()
      assert counts.retired_only_records == before.retired_only_records + 1
      assert counts.source_retired_records == before.source_retired_records + 1
      assert counts.released_seed_shells == before.released_seed_shells + 1

      attach_inventory(ctx)
      assert :ok = PopulationGauges.emit_inventory()
      assert_received {:identity_population, ^counts, metadata}
      MetricContract.assert_exported(@identity_population, counts, metadata)
    end
  end

  # Four records, three of them absent from collections 2-4: retiring them all is more than
  # half of the instance's live records.
  defp mass_absence(ctx) do
    [a | absent] = records = Enum.map(1..4, &armis_record(ctx, &1))

    collect(ctx, 1, records, hours: 0)
    for k <- 2..4, do: collect(ctx, k, [a], hours: k)

    {a, absent}
  end

  defp job_args(ctx),
    do: %{"partition" => "default", "source" => "armis", "source_instance" => ctx.inst}

  defp attach_population(ctx) do
    handler_id = "source-population-#{ctx.n}"

    :ok =
      :telemetry.attach(
        handler_id,
        @source_population,
        &__MODULE__.forward_population/4,
        {self(), ctx.inst}
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)
  end

  defp attach_inventory(ctx) do
    handler_id = "identity-population-#{ctx.n}"

    :ok =
      :telemetry.attach(handler_id, @identity_population, &__MODULE__.forward_inventory/4, self())

    on_exit(fn -> :telemetry.detach(handler_id) end)
  end

  defp settings!(actor) do
    case DeviceCleanupSettings.get_settings(actor: actor) do
      {:ok, %DeviceCleanupSettings{} = settings} -> settings
      _ -> DeviceCleanupSettings.create_settings!(%{}, actor: actor)
    end
  end

  defp delete_settings_row,
    do: Repo.query!("DELETE FROM platform.device_cleanup_settings WHERE key = 'default'")

  # The stored settings the worker reads: the module's N and T with `changes` on top.
  defp stored_settings!(ctx, changes) do
    {:ok, settings} =
      DeviceCleanupSettings.update_settings(
        settings!(ctx.actor),
        Map.merge(@settings, changes),
        actor: ctx.actor
      )

    settings
  end
end
