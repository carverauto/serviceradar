defmodule ServiceRadar.Jobs.AlertsRetentionWorkerDbTest do
  use ServiceRadar.DataCase, async: true

  alias ServiceRadar.Jobs.AlertsRetentionWorker
  alias ServiceRadar.Repo

  # The sandbox rolls back these rows and whatever the cleanup deletes.
  test "an ended alert is kept for the retention time after its end, and an open one always" do
    %{retention_days: days} = AlertsRetentionWorker.config()
    long_ago = days_ago(days + 7)
    expired = days_ago(days + 1)

    long_outage =
      insert_alert(%{status: "resolved", triggered_at: long_ago, resolved_at: days_ago(0)})

    resolved_before =
      insert_alert(%{status: "resolved", triggered_at: long_ago, resolved_at: expired})

    resolved_without_time = insert_alert(%{status: "resolved", triggered_at: expired})
    suppressed = insert_alert(%{status: "suppressed", triggered_at: expired})

    open =
      for status <- ~w(pending acknowledged escalated),
          do: insert_alert(%{status: status, triggered_at: long_ago})

    assert :ok = AlertsRetentionWorker.perform(%Oban.Job{})

    assert remaining([long_outage | open]) == Enum.sort([long_outage | open])
    assert remaining([resolved_before, resolved_without_time, suppressed]) == []
  end

  defp days_ago(days), do: :second |> DateTime.utc_now() |> DateTime.shift(day: -days)

  defp insert_alert(fields) do
    id = Ecto.UUID.generate()
    row = Map.merge(%{id: Ecto.UUID.dump!(id), title: "Synthetic alert"}, fields)

    {1, _} = Repo.insert_all("alerts", [row], prefix: "platform")
    id
  end

  defp remaining(ids) do
    %{rows: rows} =
      Repo.query!("SELECT id::text FROM platform.alerts WHERE id::text = ANY($1) ORDER BY 1", [
        ids
      ])

    List.flatten(rows)
  end
end
