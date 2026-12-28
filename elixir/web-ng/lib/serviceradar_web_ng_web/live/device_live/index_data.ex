defmodule ServiceRadarWebNGWeb.DeviceLive.IndexData do
  @moduledoc false

  alias ServiceRadarWebNGWeb.DeviceLive.IndexData.Availability
  alias ServiceRadarWebNGWeb.DeviceLive.IndexData.Composite
  alias ServiceRadarWebNGWeb.DeviceLive.IndexData.Query
  alias ServiceRadarWebNGWeb.DeviceLive.IndexData.Stats
  alias ServiceRadarWebNGWeb.DeviceLive.IndexData.Telemetry

  def build_icmp_enrichments(scope, devices) do
    {icmp_sparklines, icmp_error} = Telemetry.icmp_sparklines(scope, devices)

    %{icmp_sparklines: icmp_sparklines, icmp_error: icmp_error}
  end

  def build_device_enrichments(scope, query, devices) do
    %{
      metric_presence: {snmp_presence, sysmon_presence},
      availability_by_device: availability_by_device,
      agent_device_uids: agent_device_uids,
      composite_verdicts_by_device: composite_verdicts_by_device,
      total_device_count: total_device_count
    } =
      run_parallel(
        metric_presence: fn -> Telemetry.metric_presence(scope, devices) end,
        availability_by_device: fn -> Availability.merged_availability(devices, scope) end,
        agent_device_uids: fn -> Availability.agent_device_uids(devices, scope) end,
        composite_verdicts_by_device: fn -> Composite.verdicts_by_device(scope, query, devices) end,
        total_device_count: fn -> Query.get_total_matching_count(scope, query) end
      )

    %{
      availability_by_device: availability_by_device,
      snmp_presence: snmp_presence,
      sysmon_presence: sysmon_presence,
      sysmon_profiles_by_device: load_sysmon_profiles_for_devices(scope, devices),
      agent_device_uids: agent_device_uids,
      composite_verdicts_by_device: composite_verdicts_by_device,
      total_device_count: total_device_count
    }
  end

  defp run_parallel(tasks) do
    named_tasks =
      Enum.map(tasks, fn {key, fun} ->
        {key,
         Task.async(fn ->
           try do
             {:ok, fun.()}
           catch
             kind, reason -> {:error, kind, reason, __STACKTRACE__}
           end
         end)}
      end)

    results =
      named_tasks
      |> Enum.map(fn {_key, task} -> task end)
      |> Task.await_many(:infinity)

    named_tasks
    |> Enum.zip(results)
    |> Map.new(fn
      {{key, _task}, {:ok, value}} -> {key, value}
      {_entry, {:error, kind, reason, stacktrace}} -> :erlang.raise(kind, reason, stacktrace)
    end)
  end

  defdelegate load_availability_source_agent_options(scope),
    to: Availability,
    as: :availability_source_agent_options

  defdelegate load_device_stats(srql_module, scope), to: Stats
  defdelegate default_device_stats(), to: Stats
  defdelegate get_total_matching_count(scope, query), to: Query
  defdelegate include_inactive_inventory_params(params), to: Query
  defdelegate parse_page_param(params), to: Query
  defdelegate get_all_matching_uids(scope, query), to: Query

  # Sysmon profile helpers
  # Note: Profile-per-device tracking removed - profiles now target devices via SRQL queries.
  # This function returns an empty map for profiles_by_device.
  def load_sysmon_profiles_for_devices(_scope, _devices) do
    %{}
  rescue
    _ -> %{}
  end
end
