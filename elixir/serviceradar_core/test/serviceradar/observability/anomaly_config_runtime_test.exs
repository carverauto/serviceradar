defmodule ServiceRadar.Observability.AnomalyConfigRuntimeTest do
  use ExUnit.Case, async: false

  alias ServiceRadar.Observability.AnomalyConfigRuntime
  alias ServiceRadar.Observability.AnomalyDetectionConfig
  alias ServiceRadar.Observability.CapacityForecastConfig

  setup do
    AnomalyConfigRuntime.clear_cache_for_test()

    task_sup = ServiceRadar.Reload.TaskSupervisor

    case Process.whereis(task_sup) do
      nil ->
        start_supervised!({Task.Supervisor, name: task_sup})

      _pid ->
        :ok
    end

    on_exit(fn ->
      AnomalyConfigRuntime.clear_cache_for_test()
    end)
  end

  test "converts anomaly settings into runtime series config" do
    settings = %AnomalyDetectionConfig{
      n_sigma: 4.5,
      window_size: 600,
      window_duration_seconds: 1_200,
      confirm_slots: 7,
      min_samples: 45,
      metric_class_overrides: %{
        "interface" => %{"n_sigma" => 5.5},
        "memory" => %{"window_size" => 120, "window_duration_seconds" => 300}
      }
    }

    config = AnomalyConfigRuntime.anomaly_series_config_from_settings(settings)

    assert config.metric_class_defaults["default"]["n_sigma"] == 4.5
    refute Map.has_key?(config.metric_class_defaults, "cpu")
    assert config.metric_class_defaults["interface"]["n_sigma"] == 5.5
    assert config.metric_class_defaults["interface"]["window_size"] == 600
    assert config.metric_class_defaults["memory"]["window_size"] == 120
    refute Map.has_key?(config.metric_class_defaults["default"], "window_duration_seconds")
    refute Map.has_key?(config.metric_class_defaults["memory"], "window_duration_seconds")
    refute Map.has_key?(config.metric_class_defaults, "mem")
  end

  test "converts anomaly settings into seasonal disposition worker options" do
    settings = %AnomalyDetectionConfig{
      n_sigma: 4.5,
      window_size: 600,
      confirm_slots: 7,
      min_samples: 45,
      metric_class_overrides: %{"interface" => %{"seasonal_n_sigma" => 5.5}}
    }

    opts = AnomalyConfigRuntime.seasonal_disposition_opts_from_settings(settings)

    assert opts[:seasonal_n_sigma] == 4.5
    assert opts[:min_bucket_samples] == 45
    assert opts[:confirm_slots] == 7
    assert opts[:seasonal_metric_class_overrides]["interface"]["seasonal_n_sigma"] == 5.5
  end

  test "converts forecast settings into worker options" do
    settings = %CapacityForecastConfig{
      forecast_horizon_seconds: 15_552_000,
      warning_horizon_seconds: 1_209_600,
      warning_threshold_percent: 75.0,
      model: :seasonal_linear,
      minimum_history_points: 96,
      metric_class_overrides: %{"disk" => %{"minimum_history_points" => 120}}
    }

    opts = AnomalyConfigRuntime.capacity_forecasting_opts_from_settings(settings)

    assert opts[:horizon_seconds] == 15_552_000
    assert opts[:warning_horizon_seconds] == 1_209_600
    assert opts[:warning_threshold_percent] == 75.0
    assert opts[:forecast_model] == "seasonal_linear"
    assert opts[:min_points] == 96
    assert opts[:capacity_metric_class_overrides]["disk"]["minimum_history_points"] == 120
  end

  test "forecast source opt-ins are forwarded only when operators selected sources" do
    settings = %CapacityForecastConfig{
      forecast_horizon_seconds: 15_552_000,
      warning_horizon_seconds: 1_209_600,
      warning_threshold_percent: 75.0,
      model: :linear,
      minimum_history_points: 96,
      metric_class_overrides: %{},
      default_source_opt_ins: ["cpu_usage", "interface_rate"]
    }

    opts = AnomalyConfigRuntime.capacity_forecasting_opts_from_settings(settings)

    assert opts[:default_source_opt_ins] == ["cpu_usage", "interface_rate"]

    # An untouched Settings list must not mask env opt-ins: the worker merges
    # DB-derived opts over its env config, so the key is omitted when empty.
    for empty <- [[], nil] do
      opts =
        AnomalyConfigRuntime.capacity_forecasting_opts_from_settings(%{
          settings
          | default_source_opt_ins: empty
        })

      refute Keyword.has_key?(opts, :default_source_opt_ins)
    end
  end

  test "linear forecast model is forwarded to the worker" do
    settings = %CapacityForecastConfig{
      forecast_horizon_seconds: 15_552_000,
      warning_horizon_seconds: 1_209_600,
      warning_threshold_percent: 75.0,
      model: :linear,
      minimum_history_points: 96,
      metric_class_overrides: %{}
    }

    opts = AnomalyConfigRuntime.capacity_forecasting_opts_from_settings(settings)

    assert opts[:forecast_model] == "linear"
  end

  test "refresh hot-swaps cached settings without restarting callers" do
    {:ok, settings} =
      Agent.start_link(fn ->
        %{
          anomaly: %AnomalyDetectionConfig{
            n_sigma: 3.0,
            window_size: 300,
            confirm_slots: 5,
            min_samples: 30,
            metric_class_overrides: %{}
          },
          forecast: %CapacityForecastConfig{
            forecast_horizon_seconds: 7_776_000,
            warning_horizon_seconds: 2_592_000,
            warning_threshold_percent: 80.0,
            model: :linear,
            minimum_history_points: 72,
            metric_class_overrides: %{}
          }
        }
      end)

    name = :"#{__MODULE__}.Runtime"

    start_supervised!(
      {AnomalyConfigRuntime,
       name: name,
       refresh_interval_ms: 60_000,
       anomaly_fetcher: fn _actor -> {:ok, Agent.get(settings, & &1.anomaly)} end,
       forecast_fetcher: fn _actor -> {:ok, Agent.get(settings, & &1.forecast)} end}
    )

    assert AnomalyConfigRuntime.anomaly_series_config().metric_class_defaults["default"][
             "n_sigma"
           ] == 3.0

    assert AnomalyConfigRuntime.capacity_forecasting_opts()[:warning_threshold_percent] == 80.0

    Agent.update(settings, fn state ->
      %{
        state
        | anomaly: %{state.anomaly | n_sigma: 6.0},
          forecast: %{state.forecast | warning_threshold_percent: 70.0}
      }
    end)

    assert {:ok, _cache} = AnomalyConfigRuntime.refresh(name)

    assert AnomalyConfigRuntime.anomaly_series_config().metric_class_defaults["default"][
             "n_sigma"
           ] == 6.0

    assert AnomalyConfigRuntime.capacity_forecasting_opts()[:warning_threshold_percent] == 70.0
  end

  test "anomaly config readers never wait on a slow reload" do
    test_pid = self()

    initial_settings = %AnomalyDetectionConfig{
      n_sigma: 3.0,
      window_size: 300,
      confirm_slots: 5,
      min_samples: 30,
      metric_class_overrides: %{}
    }

    updated_settings = %AnomalyDetectionConfig{
      n_sigma: 7.5,
      window_size: 500,
      confirm_slots: 10,
      min_samples: 50,
      metric_class_overrides: %{}
    }

    # The reload stays in flight until the test releases it, so a reader that
    # waited on it could not finish at all.
    release = make_ref()

    slow_anomaly_fetcher = fn _actor ->
      test_ref = Process.monitor(test_pid)
      send(test_pid, {:fetch_started, self()})

      receive do
        ^release -> {:ok, updated_settings}
        {:DOWN, ^test_ref, :process, _pid, _reason} -> exit(:shutdown)
      end
    end

    name = :"#{__MODULE__}.SlowReloadRuntime"

    start_supervised!(
      {AnomalyConfigRuntime,
       name: name,
       refresh_interval_ms: 60_000,
       anomaly_fetcher: fn _actor -> {:ok, initial_settings} end,
       forecast_fetcher: fn _actor -> {:ok, nil} end}
    )

    assert AnomalyConfigRuntime.anomaly_series_config().metric_class_defaults["default"][
             "n_sigma"
           ] == 3.0

    # Hot-swap the fetcher to the slow one and trigger refresh in a background task
    :sys.replace_state(Process.whereis(name), fn state ->
      %{state | anomaly_fetcher: slow_anomaly_fetcher}
    end)

    refresh_task = Task.async(fn -> AnomalyConfigRuntime.refresh(name) end)

    assert_receive {:fetch_started, fetcher}, 1_000

    # While the reload is held in flight, readers still answer from the
    # previous snapshot.
    reader =
      Task.async(fn ->
        {
          AnomalyConfigRuntime.anomaly_series_config().metric_class_defaults["default"][
            "n_sigma"
          ],
          is_list(AnomalyConfigRuntime.capacity_forecasting_opts()),
          is_list(AnomalyConfigRuntime.seasonal_disposition_opts())
        }
      end)

    assert {:ok, {3.0, true, true}} = Task.yield(reader, 5_000) || Task.shutdown(reader)

    # Once the slow reload completes, the updated configuration is visible
    send(fetcher, release)
    assert {:ok, _cache} = Task.await(refresh_task, 2_000)

    assert AnomalyConfigRuntime.anomaly_series_config().metric_class_defaults["default"][
             "n_sigma"
           ] == 7.5
  end

  test "when reload raises, server stays up, readers keep previous snapshot, and callers get error reply" do
    test_pid = self()

    initial_settings = %AnomalyDetectionConfig{
      n_sigma: 3.0,
      window_size: 300,
      confirm_slots: 5,
      min_samples: 30,
      metric_class_overrides: %{}
    }

    exploding_anomaly_fetcher = fn _actor ->
      send(test_pid, :fetch_called)
      raise RuntimeError, "reload exploded"
    end

    name = :"#{__MODULE__}.CrashRecoveryRuntime"

    start_supervised!(
      {AnomalyConfigRuntime,
       name: name,
       refresh_interval_ms: 60_000,
       anomaly_fetcher: fn _actor -> {:ok, initial_settings} end,
       forecast_fetcher: fn _actor -> {:ok, nil} end}
    )

    assert AnomalyConfigRuntime.anomaly_series_config().metric_class_defaults["default"][
             "n_sigma"
           ] == 3.0

    :sys.replace_state(Process.whereis(name), fn state ->
      %{state | anomaly_fetcher: exploding_anomaly_fetcher}
    end)

    refresh_task = Task.async(fn -> AnomalyConfigRuntime.refresh(name) end)

    assert_receive :fetch_called, 1_000

    assert {:error, reason} = Task.await(refresh_task, 2_000)
    assert inspect(reason) =~ "reload exploded"

    assert Process.alive?(Process.whereis(name))

    assert AnomalyConfigRuntime.anomaly_series_config().metric_class_defaults["default"][
             "n_sigma"
           ] == 3.0
  end

  test "refresh with a dead task supervisor replies error and keeps the server alive" do
    name = :"#{__MODULE__}.DeadSupervisorRuntime"

    start_supervised!(
      {AnomalyConfigRuntime,
       name: name,
       refresh_interval_ms: 60_000,
       task_supervisor: :anomaly_runtime_dead_supervisor_xyz,
       anomaly_fetcher: fn _actor -> {:ok, nil} end,
       forecast_fetcher: fn _actor -> {:ok, nil} end}
    )

    assert {:error, _reason} = AnomalyConfigRuntime.refresh(name)
    assert Process.alive?(Process.whereis(name))
    assert {:error, _reason} = AnomalyConfigRuntime.refresh(name)
    assert Process.alive?(Process.whereis(name))
  end

  test "init with an exiting or throwing fetcher still boots with empty defaults" do
    for {suffix, fetcher} <- [
          {"Exit", fn _actor -> exit(:db_connection_lost) end},
          {"Throw", fn _actor -> throw(:fetcher_threw) end}
        ] do
      name = :"#{__MODULE__}.InitHardeningRuntime#{suffix}"

      start_supervised!(
        {AnomalyConfigRuntime,
         name: name,
         refresh_interval_ms: 60_000,
         anomaly_fetcher: fetcher,
         forecast_fetcher: fn _actor -> {:ok, nil} end},
        id: name
      )

      assert Process.alive?(Process.whereis(name)),
             "server failed to boot when fetcher #{suffix}"

      assert AnomalyConfigRuntime.anomaly_series_config() == %{}
    end
  end
end
