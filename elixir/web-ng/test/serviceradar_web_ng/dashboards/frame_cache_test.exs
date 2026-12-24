defmodule ServiceRadarWebNG.Dashboards.FrameCacheTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNG.Dashboards.FrameCache

  @moduletag :db_free
  @cache __MODULE__

  test "requests for a frame that is being read wait for that read" do
    start_supervised!({FrameCache, name: @cache})
    first = reader("rows")
    assert_receive {:loading, ^first}

    others = for _ <- 1..3, do: reader("other rows")
    await_waiting(3)
    send(first, :go)

    for pid <- [first | others], do: assert_receive({:result, ^pid, "rows"})
    refute_received {:loading, _pid}
  end

  test "when the reader dies, those who waited read for themselves" do
    start_supervised!({FrameCache, name: @cache})
    first = reader("rows")
    assert_receive {:loading, ^first}
    second = reader("own rows")
    await_waiting(1)

    Process.exit(first, :kill)
    assert_receive {:loading, ^second}
    send(second, :go)
    assert_receive {:result, ^second, "own rows"}
  end

  test "a result is forgotten" do
    start_supervised!({FrameCache, name: @cache, keep_ms: 1})
    assert FrameCache.fetch(:key, fn -> "old" end, @cache) == "old"

    assert Enum.any?(1..400, fn _attempt ->
             Process.sleep(5)
             FrameCache.fetch(:key, fn -> "new" end, @cache) == "new"
           end)
  end

  defp reader(result) do
    test = self()

    spawn(fn ->
      load = fn ->
        send(test, {:loading, self()})
        receive do: (:go -> result)
      end

      send(test, {:result, self(), FrameCache.fetch(:key, load, @cache)})
    end)
  end

  defp await_waiting(count) do
    %{readers: %{key: %{waiting: waiting}}} = :sys.get_state(@cache)
    if length(waiting) < count, do: await_waiting(count)
  end
end
