defmodule ServiceRadar.TelemetryWriter.StateOwnerContractTest do
  use ExUnit.Case, async: false

  alias ServiceRadar.TelemetryWriter.StateOwners.IdempotencyCache

  @moduletag :db_free

  test "seasonal RPC distinguishes authoritative actions from missing windows and failed reads" do
    body = Jason.encode!(["cpu_seasonal", "series", 1_700_000_000_000_000_000])

    for {result, action} <- [
          {{:ok, %{status: nil, disposition: "normal"}}, "suppress"},
          {{:ok, %{status: nil, disposition: "breach"}}, "escalate"},
          {{:ok, nil}, "pass"},
          {{:error, :unavailable}, "error"}
        ] do
      assert ServiceRadar.TelemetryWriter.SeasonalLookup.answer(body, fn
               "cpu_seasonal", "series", time ->
                 assert DateTime.to_unix(time) == 1_700_000_000
                 result
             end) == action
    end
  end

  test "cache refresh retains the newest keys and evicts one oldest key per insert" do
    table = :writer_eviction_test
    start_supervised!({IdempotencyCache, name: table, table: table, prune_interval_ms: 0})
    opts = [table: table, now_ms: 1, ttl_ms: 100, max_entries: 3]
    for key <- ~w(a b c a d), do: IdempotencyCache.record(:logs, key, opts)
    refute IdempotencyCache.seen?(:logs, "b", opts)
    for key <- ~w(c a d), do: assert(IdempotencyCache.seen?(:logs, key, opts))
    IdempotencyCache.record(:logs, "e", Keyword.put(opts, :now_ms, 102))
    assert :ets.info(table, :size) == 3
    assert IdempotencyCache.prune(table, 102) == 2
    assert IdempotencyCache.seen?(:logs, "e", Keyword.put(opts, :now_ms, 102))
  end
end
