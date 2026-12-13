defmodule ServiceRadarCoreElx.CameraRecording.ArchiveUsageTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Camera.ArchiveCapacity
  alias ServiceRadarCoreElx.CameraRecording.ArchiveUsage

  @binding "00000000-0000-4000-8000-000000000031"
  @other_binding "00000000-0000-4000-8000-000000000032"
  @start ~U[2026-12-01 00:00:00.000000Z]
  @budget %{
    limit_bytes: 1_000,
    high_water_bytes: 900,
    low_water_bytes: 800,
    high_water_percent: 90,
    low_water_percent: 80,
    policy: :stop_archiving,
    settings_revision: "default"
  }

  setup do
    parent = self()
    bucket = start_supervised!({Agent, fn -> %{usage: {:ok, usage(0)}, now: @start} end})

    server =
      start_supervised!(
        {ArchiveUsage,
         name: nil,
         clock: fn -> Agent.get(bucket, & &1.now) end,
         usage_fn: fn binding_id, _now ->
           send(parent, {:queried, binding_id})
           Agent.get(bucket, & &1.usage)
         end}
      )

    %{bucket: bucket, server: server}
  end

  test "many uploads waiting on a full archive share one query for 60 seconds", ctx do
    holds(ctx, usage(1_000))

    1..50
    |> Task.async_stream(fn _ -> held?(ctx, 10) end)
    |> Enum.each(fn result -> assert result == {:ok, true} end)

    assert queries() == 1

    holds(ctx, usage(0))
    at(ctx, 59)
    assert held?(ctx, 10)
    assert queries() == 0

    at(ctx, 60)
    refute held?(ctx, 10)
    assert queries() == 1
  end

  test "held footage at high water also holds uploads from memory", ctx do
    holds(ctx, usage(900, 900))

    assert held?(ctx, 10)
    assert held?(ctx, 10)
    assert queries() == 1
  end

  test "every upload between high water and the limit reads the bucket again", ctx do
    holds(ctx, usage(900))
    refute held?(ctx, 10)
    refute held?(ctx, 10)
    assert queries() == 2

    holds(ctx, usage(995))
    assert held?(ctx, 10)
    assert queries() == 1
  end

  test "uploads admitted from memory cannot pass high water without a new query", ctx do
    holds(ctx, usage(850))
    for _ <- 1..4, do: refute(held?(ctx, 10))
    assert queries() == 1

    holds(ctx, usage(995))
    assert held?(ctx, 10)
    assert queries() == 1
  end

  test "another binding is read for itself, and errors are returned and not remembered", ctx do
    holds(ctx, usage(1_000))
    assert held?(ctx, 10)
    assert {:ok, _usage} = ArchiveUsage.read(@other_binding, @budget, 10, ctx.server)
    assert_received {:queried, @binding}
    assert_received {:queried, @other_binding}

    at(ctx, 60)
    Agent.update(ctx.bucket, &%{&1 | usage: {:error, :example_outage}})
    assert {:error, :example_outage} = ArchiveUsage.read(@binding, @budget, 10, ctx.server)

    holds(ctx, usage(0))
    refute held?(ctx, 10)
    assert queries() == 2
  end

  defp held?(ctx, bytes) do
    {:ok, usage} = ArchiveUsage.read(@binding, @budget, bytes, ctx.server)
    ArchiveCapacity.paused?(@budget, usage, bytes)
  end

  defp usage(stored, pinned \\ 0), do: %{stored_bytes: stored, pinned_bytes: pinned}
  defp holds(ctx, usage), do: Agent.update(ctx.bucket, &%{&1 | usage: {:ok, usage}})
  defp at(ctx, seconds), do: Agent.update(ctx.bucket, &%{&1 | now: DateTime.shift(@start, second: seconds)})

  defp queries(count \\ 0) do
    receive do
      {:queried, _binding_id} -> queries(count + 1)
    after
      0 -> count
    end
  end
end
