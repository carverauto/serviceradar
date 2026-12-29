defmodule ServiceRadarWebNG.TestSupport.DeviceTabRuntimeHelpers do
  @moduledoc false

  import ExUnit.Assertions

  @device_uid "sr:host-alpha"

  def device_uid, do: @device_uid

  # LiveView cancels through a different process. Wait for the query to
  # register our monitor before a cancellation can race it and yield :noproc.
  def monitor_query!(task) do
    ref = Process.monitor(task)
    assert {:monitored_by, watchers} = Process.info(task, :monitored_by)
    assert self() in watchers
    ref
  end

  def query(query, %{scope: %{test_pid: test_pid, loader: :availability}}) do
    send(test_pid, {:availability_query, self(), query})

    receive do
      :finish -> {:ok, %{"results" => []}}
    after
      5_000 -> raise "availability query was not released"
    end
  end

  def query(query, %{scope: %{test_pid: test_pid}}) do
    send(test_pid, {:interface_query, self(), query})

    receive do
      :finish -> {:ok, %{"results" => []}}
    after
      5_000 -> raise "favorited interface query was not released"
    end
  end

  def collect_availability_queries(count) do
    for _ <- 1..count do
      assert_receive {:availability_query, task, query}
      {task, query}
    end
  end

  # `converged?` false keeps the timeline on probe history; true selects the merged
  # availability history.
  def availability_socket(converged? \\ false) do
    Phoenix.Component.assign(metrics_socket(),
      current_scope: %{test_pid: self(), loader: :availability},
      availability: %{uptime_pct: 75.0},
      availability_request_ref: nil,
      availability_request_source: {@device_uid, nil},
      availability_converged?: converged?
    )
  end

  def metrics_socket(metrics \\ nil) do
    Phoenix.Component.assign(
      %Phoenix.LiveView.Socket{transport_pid: self(), assigns: %{__changed__: %{}}},
      current_scope: %{test_pid: self()},
      device_uid: @device_uid,
      favorited_interfaces: MapSet.new(["ifindex:19"]),
      metrics_enabled_interfaces: MapSet.new(["ifindex:19"]),
      network_interfaces: [
        %{"interface_uid" => "ifindex:19", "if_index" => 19, "metrics_selected" => ["ifHCInOctets"]}
      ],
      interface_metrics: metrics,
      interface_metrics_loading: false,
      interface_metrics_request_ref: nil
    )
  end
end
