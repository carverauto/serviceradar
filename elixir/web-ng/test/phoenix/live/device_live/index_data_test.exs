defmodule ServiceRadarWebNGWeb.DeviceLive.IndexDataTest do
  use ExUnit.Case, async: false

  alias ServiceRadarWebNGWeb.DeviceLive.IndexData

  @moduletag :db_free
  @table :index_data_test_stubs
  @scope %{permissions: MapSet.new(["observability.metrics.view"])}
  @devices [%{"uid" => "sr:host-alpha"}]

  setup do
    :ets.new(@table, [:named_table, :public, :set])
    previous = Application.get_env(:serviceradar_web_ng, :srql_module)
    Application.put_env(:serviceradar_web_ng, :srql_module, __MODULE__)

    on_exit(fn ->
      if previous do
        Application.put_env(:serviceradar_web_ng, :srql_module, previous)
      else
        Application.delete_env(:serviceradar_web_ng, :srql_module)
      end
    end)
  end

  test "build_device_enrichments runs metric presence and total count concurrently" do
    barrier =
      spawn_link(fn ->
        pids =
          for _ <- 1..3 do
            receive do
              {:arrived, pid} -> pid
            after
              500 -> exit(:barrier_timeout)
            end
          end

        Enum.each(pids, &send(&1, :go))
      end)

    :ets.insert(
      @table,
      {:handler,
       fn query ->
         send(barrier, {:arrived, self()})

         receive do
           :go -> :ok
         after
           500 -> raise "enrichments did not execute concurrently"
         end

         cond do
           query =~ "in:snmp_metrics" ->
             {:ok, %{"results" => [%{"series" => "sr:host-alpha", "value" => 2}]}}

           query =~ "in:timeseries_metrics" ->
             {:ok, %{"results" => [%{"series" => "sr:host-alpha", "value" => 4}]}}

           query =~ "in:devices" and query =~ ~s|stats:"count() as total"| ->
             {:ok, %{"results" => [%{"total" => 42}]}}
         end
       end}
    )

    enrichments = IndexData.build_device_enrichments(@scope, "in:devices", @devices)

    assert enrichments.snmp_presence == %{"sr:host-alpha" => true}
    assert enrichments.sysmon_presence == %{"sr:host-alpha" => true}
    assert enrichments.total_device_count == 42
    assert enrichments.sysmon_profiles_by_device == %{}
    assert enrichments.composite_verdicts_by_device == %{}
    assert enrichments.availability_by_device == %{}
    assert enrichments.agent_device_uids == MapSet.new()
  end

  def query(query, _opts) do
    [{:handler, handler}] = :ets.lookup(@table, :handler)
    handler.(query)
  end
end
