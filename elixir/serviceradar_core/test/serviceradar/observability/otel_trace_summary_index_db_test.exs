defmodule ServiceRadar.Observability.OtelTraceSummaryIndexDbTest do
  @moduledoc """
  The trace summary JSON:API index against the CNPG summary table, which has
  no `day` column: an ordinary page reads the real schema with the trace id
  as the id, and `day`, a StarRocks-only attribute, cannot be filtered or
  sorted on. The sandbox transaction rolls the seeded row back.
  """

  use ServiceRadar.DataCase, async: true

  alias Ash.Error.Invalid
  alias Ecto.Adapters.SQL
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Observability.OtelTraceSummary
  alias ServiceRadar.Repo

  require Ash.Query

  @moduletag :integration

  @trace "5eed0000000000000000000000000001"

  setup do
    SQL.query!(
      Repo,
      "INSERT INTO platform.otel_trace_summaries (trace_id, \"timestamp\", span_count, error_count) " <>
        "VALUES ($1, $2, 3, 0)",
      [@trace, ~U[2026-01-03 02:00:00.000000Z]]
    )

    {:ok, actor: SystemActor.system(:otel_trace_summary_index_db_test)}
  end

  defp index(actor) do
    OtelTraceSummary
    |> Ash.Query.for_read(:api_index, %{}, actor: actor)
    |> Ash.Query.filter(trace_id == ^@trace)
  end

  test "an ordinary page reads the CNPG table and serves the trace id as the id", %{
    actor: actor
  } do
    assert {:ok, %Ash.Page.Offset{results: [row]} = page} =
             Ash.read(index(actor), actor: actor, page: [limit: 10])

    assert row.trace_id == @trace
    assert row.span_count == 3
    assert row.day == nil

    body =
      %AshJsonApi.Request{
        url: "http://example.test/api/v2",
        includes_keyword: [],
        fields: %{},
        route: %{},
        domain: ServiceRadar.Observability,
        all_domains: [ServiceRadar.Observability],
        resource: OtelTraceSummary
      }
      |> AshJsonApi.Serializer.serialize_many(page, [], %{})
      |> Jason.decode!()

    assert [%{"id" => @trace, "attributes" => attributes}] = body["data"]
    assert attributes["span_count"] == 3
    assert Map.get(attributes, "day") == nil
  end

  test "day can be neither filtered nor sorted on", %{actor: actor} do
    filtered = Ash.Query.filter(index(actor), day == ^~U[2026-01-03 00:00:00Z])

    assert {:error, %Invalid{errors: filter_errors}} =
             Ash.read(filtered, actor: actor, page: [limit: 10])

    assert Enum.any?(
             filter_errors,
             &match?(%Ash.Error.Query.InvalidFilterReference{field: :day}, &1)
           )

    sorted = Ash.Query.sort(index(actor), day: :desc)

    assert {:error, %Invalid{errors: sort_errors}} =
             Ash.read(sorted, actor: actor, page: [limit: 10])

    assert Enum.any?(sort_errors, &match?(%Ash.Error.Query.UnsortableField{field: :day}, &1))
  end
end
