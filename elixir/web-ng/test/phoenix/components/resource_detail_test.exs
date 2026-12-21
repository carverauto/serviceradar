defmodule ServiceRadarWebNGWeb.Observability.ResourceDetailTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ServiceRadarSRQL.Native
  alias ServiceRadarWebNG.SRQL
  alias ServiceRadarWebNGWeb.Observability.ResourceDetail

  @moduletag :db_free
  @id "20000000-0000-4000-8000-000000000018"
  @guest "sr:30000000-0000-4000-8000-000000000001"
  @host "sr:30000000-0000-4000-8000-000000000002"
  @collector "sr:30000000-0000-4000-8000-000000000003"
  @checked "2025-03-03T15:25:00Z"
  @at "2025-03-03T15:20:00Z"
  @ctx %{"version" => 1, "checked_at" => @checked, "source_at" => @at, "resolution" => "ambiguous"}

  for {entity, time} <- [{"logs", " time:last_24h"}, {"events", " time:last_7d"}, {"alerts", ""}] do
    test "one scoped #{entity} detail read separates context from the source" do
      entity = unquote(entity)
      query = ~s(in:#{entity} id:"#{@id}"#{unquote(time)} limit:1)
      scope = %{permissions: MapSet.new(["devices.view", "observability.#{entity}.view"])}
      expected = query <> " context:resource"

      assert {:ok, %{"read_model" => %{"kind" => "resource_context", "entity" => ^entity}}} =
               expected |> Native.translate(nil, nil, nil, nil) |> SRQL.decode_translation()

      read = fn ^expected, %{scope: ^scope} ->
        send(self(), :read)
        {:ok, %{"results" => [%{"id" => @id, "resource_context" => @ctx}]}}
      end

      assert {{:ok, %{"results" => [record]}}, @ctx} = ResourceDetail.read(entity, query, scope, read)
      assert record == %{"id" => @id}
      assert_received :read
      refute_received :read
    end
  end

  test "a source-only reader cannot request or display the extension" do
    query = "in:events limit:1"
    scope = %{permissions: MapSet.new(["observability.events.view"])}
    read = fn ^query, %{scope: ^scope} -> {:ok, %{"results" => [%{"resource_context" => @ctx}]}} end
    assert {{:ok, %{"results" => [row]}}, nil} = ResourceDetail.read("events", query, scope, read)
    assert row == %{}
  end

  test "an older server receives the same source read, without retrying ordinary read failures" do
    scope = %{permissions: MapSet.new(~w(devices.view observability.logs.view))}

    read = fn
      "in:logs limit:1 context:resource", %{scope: ^scope} -> {:error, :unsupported_read_model}
      "in:logs limit:1", %{scope: ^scope} -> {:ok, %{"results" => [%{"id" => @id}]}}
    end

    assert {{:ok, %{"results" => [%{"id" => @id}]}}, nil} = ResourceDetail.read("logs", "in:logs limit:1", scope, read)

    denied = fn "in:logs limit:1 context:resource", _ -> {:error, :forbidden} end
    assert {{:error, :forbidden}, nil} = ResourceDetail.read("logs", "in:logs limit:1", scope, denied)
  end

  test "current placement and partial probe history stay distinct" do
    ctx =
      Map.merge(@ctx, %{
        "resolution" => "resolved",
        "basis" => "cluster_guest",
        "identity_observed_at" => "2025-03-03T15:24:00Z",
        "subject" => %{"uid" => @guest, "kind" => "vm", "available" => false, "observed_at" => @checked},
        "resident_host" => %{"uid" => @host},
        "collection_target" => %{"uid" => @collector},
        "evidence" => %{
          "transitions" => %{
            "coverage" => "partial",
            "from_exclusive" => @at,
            "through" => @checked,
            "items" => [
              %{
                "previous_state" => "unavailable",
                "state" => "available",
                "conflict" => true,
                "time" => "2025-03-03T15:22:00Z"
              }
            ]
          }
        }
      })

    html = render_panel(ctx)

    for {label, uid} <- [{"Current guest", @guest}, {"Current host", @host}, {"Collection target", @collector}] do
      assert html =~ ~r/#{label}<\/span>\s*<a[^>]+href="\/devices\/#{Regex.escape(URI.encode_www_form(uid))}"/
    end

    assert html =~ "Unavailable"
    assert html =~ "Partial results"
    assert html =~ "Conflicting reports"
    assert html =~ "resource-transitions-from"
    refute html =~ "Same-device alerts"
  end

  test "an unresolved event keeps originating alerts and the verified collection target, without a subject" do
    ctx =
      Map.merge(@ctx, %{
        "subject" => %{"uid" => @guest, "kind" => "vm"},
        "resident_host" => %{"uid" => @host},
        "collection_target" => %{"uid" => @collector},
        "source_links" => %{
          "alerts" => %{"coverage" => "complete", "items" => [%{"time" => @checked, "id" => @id}]}
        }
      })

    html = render_panel(ctx)
    assert html =~ "Conflicting matches"
    assert html =~ "Alerts originating from this event"
    assert html =~ "/alerts/#{@id}"

    assert html =~
             ~r/Collection target<\/span>\s*<a[^>]+href="\/devices\/#{Regex.escape(URI.encode_www_form(@collector))}"/

    assert [_] = Regex.scan(~r{href="/devices/}, html)
    refute html =~ "Current guest"
    refute html =~ "Current host"
    refute html =~ "Same-device alerts"
  end

  test "a family-level probe conflict is reported even when no listed item is flagged" do
    item = %{"previous_state" => "available", "state" => "unavailable", "conflict" => false, "time" => @at}

    family = fn reasons ->
      Map.merge(@ctx, %{
        "resolution" => "resolved",
        "subject" => %{"uid" => @guest, "kind" => "device"},
        "evidence" => %{
          "transitions" => %{"coverage" => "partial", "reasons" => reasons, "items" => [item, item]}
        }
      })
    end

    html = render_panel(family.(["conflict"]))
    assert html =~ "conflicting probe reports"
    refute html =~ "some records may be missing"
    refute html =~ "Conflicting reports"

    html = render_panel(family.(["candidate_limit", "conflict"]))
    assert html =~ "conflicting probe reports"
    assert html =~ "some records may be missing"

    html = render_panel(family.(["item_limit"]))
    refute html =~ "conflicting probe reports"
    assert html =~ "some records may be missing"
  end

  defp render_panel(context), do: render_component(&ResourceDetail.panel/1, context: context, timezone: "Etc/UTC")
end
