defmodule ServiceRadar.Observability.StatefulEvaluationLedgerPruneDbTest do
  use ServiceRadar.DataCase, async: true

  alias ServiceRadar.Observability.StatefulEvaluationLedger
  alias ServiceRadar.Repo

  test "prunes rows older than retention in bounded batches while preserving recent rows" do
    now = DateTime.truncate(DateTime.utc_now(), :second)
    old_1 = insert_ledger_row(DateTime.shift(now, day: -5))
    old_2 = insert_ledger_row(DateTime.shift(now, day: -4))
    old_3 = insert_ledger_row(DateTime.shift(now, day: -4, second: 10))
    recent = insert_ledger_row(DateTime.shift(now, day: -1))

    # Bounded by batch_size=1, max_batches=2: deletes the two oldest expired rows first.
    assert :ok = StatefulEvaluationLedger.prune(now, batch_size: 1, max_batches: 2)
    assert remaining([old_1, old_2, old_3, recent]) == Enum.sort([old_3, recent])

    # Next pass clears the remaining expired row and preserves the recent row.
    assert :ok = StatefulEvaluationLedger.prune(now, batch_size: 2, max_batches: 2)
    assert remaining([old_1, old_2, old_3, recent]) == [recent]
  end

  defp insert_ledger_row(%DateTime{} = evaluated_at) do
    id = Ecto.UUID.generate()

    {1, _} =
      Repo.insert_all(
        "stateful_evaluation_ledger",
        [%{event_id: Ecto.UUID.dump!(id), evaluated_at: DateTime.to_naive(evaluated_at)}],
        prefix: "platform"
      )

    id
  end

  defp remaining(ids) do
    %{rows: rows} =
      Repo.query!(
        "SELECT event_id::text FROM platform.stateful_evaluation_ledger WHERE event_id::text = ANY($1) ORDER BY 1",
        [ids]
      )

    List.flatten(rows)
  end
end
