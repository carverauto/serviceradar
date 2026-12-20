defmodule ServiceRadarWebNG.SRQL.ResourceEvidenceTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.SRQL
  alias ServiceRadarWebNG.SRQL.ResourceContext.Evidence

  @moduletag :db_free
  @uid "sr:27d78db6-da33-4449-ba92-33975d538cdc"
  @host "sr:7cfd06b6-5f96-4d79-a5d8-db52fa364572"
  @id "bc892523-410e-413b-bc2d-5e62839e9a12"
  @originating_alert "1f0c6a52-3b7d-4e81-9a46-c05d2be7f318"
  @other_alert "e2d94b07-85ac-4c1f-b6e3-7a1890fd5c24"
  @at "2025-01-05T12:10:00.000000123Z"
  @end_time "2025-01-05T12:11:00Z"
  @permissions ~w(devices.view observability.events.view observability.alerts.view)

  defp context(time), do: %{"subject" => %{"uid" => @uid}, "resident_host" => %{"uid" => @host}, "source_at" => time}

  defp page(responses, permissions \\ @permissions) do
    parent = self()

    %{
      entity: "events",
      scope: %Scope{permissions: MapSet.new(permissions)},
      checked: ~U[2025-01-05 12:11:00Z],
      deadline: System.monotonic_time(:millisecond) + 2000,
      query: fn query, opts ->
        send(parent, {:read, query, opts})

        case Map.fetch!(responses, hd(String.split(query))) do
          :failed -> {:error, :failed}
          {rows, cursor} -> {:ok, %{"results" => rows, "pagination" => %{"next_cursor" => cursor}}}
        end
      end
    }
  end

  defp probe(time, state) do
    %{
      "device_uid" => @uid,
      "changed_at" => time,
      "authority_class" => "active_probe",
      "from_state" => "unknown",
      "to_state" => state,
      "conflict" => false
    }
  end

  test "one translated batch per family, exact guest, exclusive nanoseconds and inclusive check time" do
    later = "2025-01-05T12:10:00.000000124Z"
    assert Evidence.timestamp("2025-01-05T13:10:00.000000123+01:00") == @at

    probes = [
      probe(@at, "available"),
      probe(later, "unavailable"),
      probe(@end_time, "available"),
      probe("2025-01-05T12:11:00.000000001Z", "unknown"),
      Map.put(probe(later, "available"), "device_uid", @host)
    ]

    alert = %{"device_uid" => @uid, "triggered_at" => later, "id" => @other_alert}
    episode = %{"device_uid" => @uid, "last_seen_at" => later, "episode_uid" => "Episode-Text-016"}

    request =
      page(%{
        "in:device_availability_history" => {probes, nil},
        "in:alerts" => {[Map.merge(alert, %{"id" => @originating_alert, "event_id" => @id}), alert], nil},
        "in:anomaly_episodes" => {[episode], nil}
      })

    [first, second] = Evidence.attach([context(@at), context(later)], [%{"id" => @id}, %{}], request)

    assert %{
             "transitions" => %{
               "coverage" => "complete",
               "from_exclusive" => @at,
               "through" => @end_time,
               "items" => [
                 %{"time" => @end_time},
                 %{"time" => ^later, "state" => "unavailable", "previous_state" => "unknown", "conflict" => false}
               ]
             },
             "alerts" => %{
               "items" => [
                 %{"id" => @other_alert, "relationship" => "same_device", "correlation" => "current_identity"}
               ]
             },
             "anomaly_episodes" => %{"items" => [%{"id" => "Episode-Text-016"}]}
           } = first["evidence"]

    assert [%{"time" => @end_time}] = second["evidence"]["transitions"]["items"]
    assert second["evidence"]["alerts"]["items"] == []

    for _ <- 1..3 do
      assert_received {:read, query, %{limit: 200}}
      assert query =~ "device_uid:(#{@uid})"
      refute query =~ @host

      assert {:ok, translation} =
               query |> ServiceRadarSRQL.Native.translate(nil, nil, nil, nil) |> SRQL.decode_translation()

      assert translation["sql"] =~ "device_uid"

      if String.starts_with?(query, "in:device_availability_history") do
        assert translation["sql"] =~ ~s("to_state" DESC)

        assert {:ok, warehouse} =
                 query |> ServiceRadarSRQL.Native.translate(nil, nil, nil, "starrocks") |> SRQL.decode_translation()

        assert warehouse["sql"] =~ "`to_state` DESC"
      end
    end

    refute_received {:read, _, _}
  end

  test "warehouse UTC text keeps its precision for source and transition times" do
    source = Evidence.timestamp("2025-01-05 12:10:01.000007")
    assert source == "2025-01-05T12:10:01.000007Z"
    assert Evidence.timestamp("2025-01-05 12:10:02") == "2025-01-05T12:10:02Z"
    assert Evidence.timestamp("2025-01-05 12:10:02.123456789") == "2025-01-05T12:10:02.123456789Z"
    assert Evidence.timestamp("2025-02-30 12:10:02") == nil

    probes = [
      Map.put(probe("2025-01-05 12:10:01.000008", "unavailable"), "conflict", 0),
      Map.put(probe("2025-01-05 12:10:01.000007", "available"), "conflict", 0)
    ]

    request = %{page(%{"in:device_availability_history" => {probes, nil}}, ["devices.view"]) | entity: "logs"}
    [result] = Evidence.attach([context(source)], [%{}], request)

    assert %{
             "coverage" => "complete",
             "from_exclusive" => "2025-01-05T12:10:01.000007Z",
             "items" => [%{"time" => "2025-01-05T12:10:01.000008Z", "state" => "unavailable", "conflict" => false}]
           } = result["evidence"]["transitions"]
  end

  test "a transition without a recognized previous state is not complete evidence" do
    for previous <- [nil, "degraded"] do
      malformed = Map.put(probe("2025-01-05T12:10:07Z", "available"), "from_state", previous)

      request = %{page(%{"in:device_availability_history" => {[malformed], nil}}, ["devices.view"]) | entity: "logs"}
      [result] = Evidence.attach([context(@at)], [%{}], request)

      assert %{"coverage" => "unavailable", "reasons" => ["reader_error"], "items" => []} =
               result["evidence"]["transitions"]
    end
  end

  test "an unusable episode key affects only the windows that contain it" do
    valid = %{"device_uid" => @uid, "last_seen_at" => @end_time, "episode_uid" => "example-episode"}

    for uid <- [nil, " ", String.duplicate("e", 513)] do
      invalid = %{valid | "last_seen_at" => "2025-01-05T12:10:07Z", "episode_uid" => uid}

      request =
        page(%{
          "in:device_availability_history" => {[], nil},
          "in:alerts" => {[], nil},
          "in:anomaly_episodes" => {[valid, invalid], nil}
        })

      [containing, later] = Evidence.attach([context(@at), context("2025-01-05T12:10:34Z")], [%{}, %{}], request)

      assert %{"coverage" => "unavailable", "reasons" => ["reader_error"], "items" => []} =
               containing["evidence"]["anomaly_episodes"]

      assert %{"coverage" => "complete", "items" => [%{"id" => "example-episode"}]} =
               later["evidence"]["anomaly_episodes"]
    end
  end

  test "equal-time conflicts and reader caps survive another family failing" do
    probes = [
      probe(@end_time, "available"),
      probe(@end_time, "unavailable"),
      probe("2025-01-05T12:10:34Z", "available"),
      probe("2025-01-05T12:10:07Z", "unknown")
    ]

    request =
      page(%{
        "in:device_availability_history" => {probes, "next"},
        "in:alerts" => :failed,
        "in:anomaly_episodes" => {[], nil}
      })

    [result] = Evidence.attach([context(@at)], [%{}], request)

    assert %{
             "transitions" => %{
               "coverage" => "partial",
               "reasons" => ["candidate_limit", "item_limit", "conflict"],
               "items" => [_, _, _]
             },
             "alerts" => %{"coverage" => "unavailable", "reasons" => ["reader_error"]},
             "anomaly_episodes" => %{"coverage" => "complete", "items" => []}
           } = result["evidence"]
  end

  test "invalid windows and expired deadlines avoid reads and denied families are absent" do
    request = %{page(%{}, ["devices.view"]) | deadline: System.monotonic_time(:millisecond) - 1, entity: "logs"}

    results =
      Evidence.attach([context(nil), context("2025-01-06T00:00:00Z"), context(@at)], List.duplicate(%{}, 3), request)

    for {result, reason} <- Enum.zip(results, ~w(missing_time future_time deadline)) do
      assert Map.keys(result["evidence"]) == ["transitions"]
      assert %{"coverage" => "unavailable", "reasons" => [^reason]} = result["evidence"]["transitions"]
    end

    refute_received {:read, _, _}
  end
end
