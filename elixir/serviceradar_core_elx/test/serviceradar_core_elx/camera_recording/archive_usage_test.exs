defmodule ServiceRadarCoreElx.CameraRecording.ArchiveUsageTest do
  use ExUnit.Case, async: true

  alias ServiceRadarCoreElx.CameraRecording.ArchiveUsage

  @binding "00000000-0000-4000-8000-000000000031"
  @other_binding "00000000-0000-4000-8000-000000000032"
  @start ~U[2026-12-01 00:00:00.000000Z]

  setup do
    parent = self()
    bucket = start_supervised!({Agent, fn -> %{pinned: {:ok, 0}, now: @start} end})

    server =
      start_supervised!(
        {ArchiveUsage,
         name: nil,
         clock: fn -> Agent.get(bucket, & &1.now) end,
         read_fn: fn binding_id ->
           send(parent, {:searched, binding_id})
           Agent.get(bucket, & &1.pinned)
         end}
      )

    %{bucket: bucket, server: server}
  end

  test "uploads share one search for 60 seconds", ctx do
    finds(ctx, {:ok, 100})

    1..50
    |> Task.async_stream(fn _ -> ArchiveUsage.pinned_bytes(@binding, ctx.server) end)
    |> Enum.each(fn result -> assert result == {:ok, {:ok, 100}} end)

    assert searches() == 1

    finds(ctx, {:ok, 200})
    at(ctx, 59)
    assert {:ok, 100} = ArchiveUsage.pinned_bytes(@binding, ctx.server)
    assert searches() == 0

    at(ctx, 60)
    assert {:ok, 200} = ArchiveUsage.pinned_bytes(@binding, ctx.server)
    assert searches() == 1
  end

  test "another binding is searched for itself, and errors are returned and not remembered", ctx do
    finds(ctx, {:ok, 100})
    assert {:ok, 100} = ArchiveUsage.pinned_bytes(@binding, ctx.server)
    finds(ctx, {:ok, 7})
    assert {:ok, 7} = ArchiveUsage.pinned_bytes(@other_binding, ctx.server)

    at(ctx, 60)
    finds(ctx, {:error, :example_outage})
    assert {:error, :example_outage} = ArchiveUsage.pinned_bytes(@binding, ctx.server)

    finds(ctx, {:ok, 5})
    assert {:ok, 5} = ArchiveUsage.pinned_bytes(@binding, ctx.server)
    assert searches() == 4
  end

  defp finds(ctx, result), do: Agent.update(ctx.bucket, &%{&1 | pinned: result})
  defp at(ctx, seconds), do: Agent.update(ctx.bucket, &%{&1 | now: DateTime.shift(@start, second: seconds)})

  defp searches(count \\ 0) do
    receive do
      {:searched, _binding_id} -> searches(count + 1)
    after
      0 -> count
    end
  end
end
