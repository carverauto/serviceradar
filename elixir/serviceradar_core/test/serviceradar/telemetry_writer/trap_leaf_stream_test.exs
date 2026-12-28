defmodule ServiceRadar.TelemetryWriter.TrapLeafStreamTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias ServiceRadar.TelemetryWriter.TrapLeafStream

  @site %{edge_site_id: "00000000-0000-4000-8000-000000000012", status: :connected, trapd?: true}
  @api "$JS.edge_00000000000040008000000000000012.API.STREAM."
  @info @api <> "INFO.SNMP_TRAPS"
  @create @api <> "CREATE.SNMP_TRAPS"

  test "a trap receiver on a connected leaf gets a single finite work queue" do
    request = fn
      @info, "" ->
        {:ok, %{"error" => %{"code" => 404}}}

      @create, body ->
        config = Jason.decode!(body)
        send(self(), {:created, config})
        {:ok, %{"config" => config}}
    end

    TrapLeafStream.ensure_queues(request, [@site, @site])

    assert_received {:created,
                     %{
                       "name" => "SNMP_TRAPS",
                       "subjects" => ["traps.snmp.v1.>"],
                       "num_replicas" => 1,
                       "storage" => "file",
                       "retention" => "workqueue",
                       "max_age" => 0,
                       "discard" => "new",
                       "max_bytes" => 268_435_456
                     }}

    refute_received {:created, _}
  end

  test "offline and unbound sites do not consume a reservation" do
    TrapLeafStream.ensure_queues(
      fn _, _ -> flunk("unexpected JetStream request") end,
      [%{@site | status: :disconnected}, %{@site | trapd?: false}, Map.delete(@site, :trapd?)]
    )
  end

  test "an existing reservation is not reset or claimed" do
    TrapLeafStream.ensure_queues(
      fn @info, "" ->
        send(self(), :checked)
        {:ok, %{"config" => %{"name" => "SNMP_TRAPS", "max_bytes" => 500_000_000}}}
      end,
      [@site]
    )

    assert_received :checked
  end

  test "a read error never becomes a create and a refused create is visible" do
    for request <- [
          fn @info, "" -> {:error, :timeout} end,
          fn
            @info, "" -> {:ok, %{"error" => %{"code" => 404}}}
            @create, _ -> {:ok, %{"error" => %{"code" => 500}}}
          end
        ] do
      assert capture_log(fn -> TrapLeafStream.ensure_queues(request, [@site]) end) =~
               "Failed to provision leaf trap queue"
    end
  end
end
