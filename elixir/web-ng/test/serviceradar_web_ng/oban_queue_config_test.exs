defmodule ServiceRadarWebNG.ObanQueueConfigTest do
  use ExUnit.Case, async: false

  alias ServiceRadarWebNG.Dashboards.PackageRetentionWorker
  alias ServiceRadarWebNG.Dashboards.ReportScannerWorker
  alias ServiceRadarWebNG.Jobs.CronScheduler
  alias ServiceRadarWebNG.Plugins.BlobRetentionWorker

  @moduletag :db_free

  @config_path Path.expand("../../config/config.exs", __DIR__)

  # Config deep-merges queue keywords, so a queue declared at compile time would
  # survive a runtime limit of 0 (which runtime.exs expresses by omission).
  test "the runtime queue list is the only source of web-ng Oban queues" do
    compile_config = Config.Reader.read!(@config_path, env: :prod, target: :host)
    runtime_queues = [default: 1, service_checks: 2]
    runtime_config = [serviceradar_core: [{Oban, [queues: runtime_queues]}]]
    merged_config = Config.Reader.merge(compile_config, runtime_config)

    assert Enum.sort(oban_queues(merged_config)) == Enum.sort(runtime_queues)
  end

  test "web release honors durable alert activation and drain settings" do
    names =
      ~w(SERVICERADAR_ALERT_EVALUATION_MODE SERVICERADAR_ALERT_EVALUATION_PENDING_COUNT SERVICERADAR_ALERT_EVALUATION_REPLAY_DAYS SERVICERADAR_ALERT_EVALUATION_RECEIPT_DAYS)

    previous = Map.new(names, &{&1, System.get_env(&1)})

    on_exit(fn ->
      Enum.each(previous, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)
    end)

    System.put_env("SERVICERADAR_ALERT_EVALUATION_PENDING_COUNT", "137")
    System.put_env("SERVICERADAR_ALERT_EVALUATION_REPLAY_DAYS", "8")
    System.put_env("SERVICERADAR_ALERT_EVALUATION_RECEIPT_DAYS", "9")
    runtime = Path.expand("../../config/runtime.exs", __DIR__)

    for mode <- ["active", "draining"] do
      System.put_env("SERVICERADAR_ALERT_EVALUATION_MODE", mode)
      config = Config.Reader.read!(runtime, env: :test, target: :host)
      core = Keyword.fetch!(config, :serviceradar_core)
      expected = if mode == "active", do: :active, else: :draining
      assert core[:alert_evaluation_mode] == expected
      assert core[:alert_evaluation_limits][:pending_count] == 137
      assert core[:alert_evaluation_replay_days] == 8
      assert core[:alert_evaluation_receipt_days] == 9
    end
  end

  describe "jobs that web-ng runs by a cron expression" do
    @names ~w(OBJECT_STORE_RETENTION_ENABLED OBJECT_STORE_RETENTION_CRON
              DASHBOARD_PACKAGE_RETENTION_ENABLED DASHBOARD_PACKAGE_RETENTION_CRON
              SERVICERADAR_DASHBOARD_REPORTS_ENABLED SERVICERADAR_DASHBOARD_REPORT_SCANNER_CRON)

    setup do
      previous = Map.new(@names, &{&1, System.get_env(&1)})
      keys = [:object_store_retention, :dashboard_package_retention, :dashboard_reports]
      previous_config = Map.new(keys, &{&1, Application.fetch_env(:serviceradar_web_ng, &1)})
      Enum.each(@names, &System.delete_env/1)

      on_exit(fn ->
        Enum.each(previous, fn
          {name, nil} -> System.delete_env(name)
          {name, value} -> System.put_env(name, value)
        end)

        Enum.each(previous_config, fn
          {key, :error} -> Application.delete_env(:serviceradar_web_ng, key)
          {key, {:ok, value}} -> Application.put_env(:serviceradar_web_ng, key, value)
        end)
      end)
    end

    test "the settings enable each job and set its time" do
      assert schedules(%{}) == %{
               ReportScannerWorker => "* * * * *",
               PackageRetentionWorker => "0 4 * * *",
               BlobRetentionWorker => nil
             }

      assert schedules(%{
               "SERVICERADAR_DASHBOARD_REPORTS_ENABLED" => "false",
               "DASHBOARD_PACKAGE_RETENTION_ENABLED" => "false",
               "DASHBOARD_PACKAGE_RETENTION_CRON" => "30 5 * * *",
               "OBJECT_STORE_RETENTION_ENABLED" => "true",
               "OBJECT_STORE_RETENTION_CRON" => "15 2 * * 0"
             }) == %{
               ReportScannerWorker => nil,
               PackageRetentionWorker => "30 5 * * *",
               BlobRetentionWorker => "15 2 * * 0"
             }
    end

    test "an unusable cron expression stops the start and names its setting" do
      for name <- Enum.filter(@names, &String.ends_with?(&1, "_CRON")), cron <- ["61 * * * *", "@reboot"] do
        assert_raise ArgumentError, ~r/#{name}=.*not a usable cron expression/, fn ->
          schedules(%{name => cron})
        end
      end
    end

    # Oban inserts cron jobs only on its leader.
    test "web-ng has no crontab, because it never leads" do
      System.put_env("OBJECT_STORE_RETENTION_ENABLED", "true")
      System.put_env("DASHBOARD_PACKAGE_RETENTION_ENABLED", "true")
      oban = runtime_config()[:serviceradar_core][Oban]

      assert oban[:peer] == false
      refute List.keymember?(oban[:plugins], Oban.Plugins.Cron, 0)
    end
  end

  defp schedules(env) do
    Enum.each(env, fn {name, value} -> System.put_env(name, value) end)
    web = runtime_config()[:serviceradar_web_ng]

    for key <- [:object_store_retention, :dashboard_package_retention, :dashboard_reports] do
      Application.put_env(:serviceradar_web_ng, key, web[key] || [])
    end

    Map.new(CronScheduler.workers(), &{&1, &1.schedule()})
  after
    Enum.each(env, fn {name, _value} -> System.delete_env(name) end)
  end

  # The job configuration of a release is the same in every environment but :test.
  defp runtime_config do
    Config.Reader.read!(Path.expand("../../config/runtime.exs", __DIR__), env: :dev, target: :host)
  end

  defp oban_queues(config) do
    config
    |> Keyword.fetch!(:serviceradar_core)
    |> Keyword.fetch!(Oban)
    |> Keyword.get(:queues, [])
  end
end
