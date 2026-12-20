defmodule ServiceRadarWebNG.SRQL.ResourceContext.OriginatingAlertsTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.SRQL.EntityAccess
  alias ServiceRadarWebNG.SRQL.ResourceContext.OriginatingAlerts

  @moduletag :db_free
  @event "f8613850-7a22-4513-b16d-99a4f109b982"
  @other "5893450d-0566-4b22-a40a-2f65f7bd2798"
  @at "2025-04-15T09:16:12.000021Z"
  @permissions ~w(devices.view observability.events.view observability.alerts.view)

  defp scope(grants \\ @permissions), do: %Scope{permissions: MapSet.new(grants)}
  defp deadline, do: System.monotonic_time(:millisecond) + 2000
  defp page(rows, cursor \\ nil), do: {:ok, %{"results" => rows, "pagination" => %{"next_cursor" => cursor}}}

  defp alert(id, device) do
    %{"event_id" => @event, "id" => id, "device_uid" => device, "triggered_at" => @at, "description" => "private"}
  end

  test "every projection requires both permissions, including aliases and optional scope callers" do
    for {entity, permission} <- [
          {"logs", "observability.logs.view"},
          {"events", "observability.events.view"},
          {"activity", "observability.events.view"},
          {"alert", "observability.alerts.view"},
          {"alerts", "observability.alerts.view"}
        ] do
      query = "in:#{entity} CONTEXT:resource"
      assert :ok = EntityAccess.authorize(query, scope([permission, "devices.view"]))
      assert {:error, :forbidden} = EntityAccess.authorize(query, scope([permission]))
      assert {:error, :forbidden} = EntityAccess.authorize(query, scope(["devices.view"]))
      assert {:error, :forbidden} = EntityAccess.authorize(query, nil, optional_scope: true)
    end

    assert :ok = EntityAccess.authorize(~s(in:logs body:"value context:resource"), scope(["observability.logs.view"]))
  end

  test "one authorized exact query includes simultaneous originating alerts without requiring a device match" do
    parent = self()
    scope = scope()
    ids = Enum.sort([Ecto.UUID.generate(), Ecto.UUID.generate()], :desc)
    rows = [alert(hd(ids), nil), alert(List.last(ids), "sr:" <> Ecto.UUID.generate())]
    events = [%{"id" => @event, "time" => @at}, %{"id" => @other}, %{"id" => @event}]

    links =
      OriginatingAlerts.fetch(events, scope, deadline(), fn query, opts ->
        send(parent, {:lookup, query, opts})
        page(rows)
      end)

    assert_received {:lookup, query, %{scope: ^scope, limit: 200}}
    refute_received {:lookup, _, _}
    assert query == "in:alerts event_id:(#{@event},#{@other}) sort:triggered_at:desc,id:desc limit:200"
    assert links[@other] == %{"coverage" => "complete", "items" => [], "reasons" => []}

    assert links[@event]["items"] ==
             Enum.map(ids, &%{"entity" => "alerts", "id" => &1, "time" => @at, "relationship" => "originating_event"})
  end

  test "revocation, invalid identifiers and expired deadlines make no read" do
    parent = self()
    query = fn _, _ -> send(parent, :lookup) end
    events = [%{"id" => @event}]

    for permission <- @permissions do
      assert %{} == OriginatingAlerts.fetch(events, scope(List.delete(@permissions, permission)), deadline(), query)
    end

    assert %{} == OriginatingAlerts.fetch([%{"id" => "invalid"}], scope(), deadline(), query)

    assert %{@event => %{"reasons" => ["deadline"]}} =
             OriginatingAlerts.fetch(events, scope(), deadline() - 3000, query)

    refute_received :lookup
  end

  test "truncation affects empty groups and reader failures never prove absence" do
    events = [%{"id" => @event}, %{"id" => @other}]
    rows = Enum.map(1..4, fn _ -> alert(Ecto.UUID.generate(), nil) end)
    links = OriginatingAlerts.fetch(events, scope(), deadline(), fn _, _ -> page(rows, "more") end)
    assert %{"coverage" => "partial", "items" => [], "reasons" => ["candidate_limit"]} = links[@other]
    assert length(links[@event]["items"]) == 3
    assert "item_limit" in links[@event]["reasons"]

    for response <- [{:error, :offline}, page([%{}])] do
      unavailable = OriginatingAlerts.fetch(events, scope(), deadline(), fn _, _ -> response end)
      assert %{"coverage" => "unavailable", "items" => []} = unavailable[@event]
    end
  end
end
