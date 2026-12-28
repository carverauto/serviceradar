defmodule ServiceRadar.EventWriter.NulTextDbTest do
  @moduledoc """
  PostgreSQL refuses NUL in text, and a batch is one insert. A record that
  holds NUL is stored with U+FFFD in its place, beside the rest of its batch.
  Events are covered in `nul_text_admission_db_test.exs`.
  """

  use ServiceRadar.DataCase, async: true

  alias ServiceRadar.EventWriter.Processors.Logs
  alias ServiceRadar.Repo

  # Marks the rows of one test, and names its services.
  setup do
    {:ok, scope: "nul-text-#{System.unique_integer([:positive])}"}
  end

  test "logs", %{scope: scope} do
    messages =
      for {body, service, attributes} <- [
            {"a valid", "#{scope}-a", %{"note" => ["kept"]}},
            {"b before\0after", "#{scope}-b\0x", %{"no\0te" => ["be\0fore", 1]}},
            {"c valid", "#{scope}-c", %{"note" => ["kept"]}}
          ] do
        %{
          data:
            Jason.encode!(%{
              "timestamp" => DateTime.to_iso8601(DateTime.utc_now()),
              "severity_text" => "INFO",
              "body" => body,
              "service_name" => service,
              "scope_name" => scope,
              "attributes" => attributes
            }),
          metadata: %{subject: "logs.nul-text-test", received_at: DateTime.utc_now()}
        }
      end

    assert {:ok, 3} = Logs.process_batch(messages)

    %{rows: rows} =
      Repo.query!(
        "SELECT body, service_name, attributes FROM platform.logs WHERE scope_name = $1 ORDER BY body",
        [scope]
      )

    stored =
      for [body, service, attributes] <- rows do
        {body, service, attributes |> Jason.decode!() |> Map.delete("serviceradar.ingest")}
      end

    assert stored == [
             {"a valid", "#{scope}-a", %{"note" => ["kept"]}},
             {"b before\uFFFDafter", "#{scope}-b\uFFFDx", %{"no\uFFFDte" => ["be\uFFFDfore", 1]}},
             {"c valid", "#{scope}-c", %{"note" => ["kept"]}}
           ]
  end
end
