defmodule ServiceRadarWebNG.SRQL.DeletedDeviceSightingsTest do
  @moduledoc """
  Who may run `in:deleted_device_sightings`, and what the catalog offers for it.
  """
  use ExUnit.Case, async: true

  alias ServiceRadar.Analytics.StarRocks.Readers
  alias ServiceRadar.Identity.RBAC.Catalog, as: RBACCatalog
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.SRQL.EntityAccess
  alias ServiceRadarWebNG.SRQL.Native
  alias ServiceRadarWebNGWeb.SRQL.Builder
  alias ServiceRadarWebNGWeb.SRQL.Catalog

  @moduletag :db_free

  test "needs devices.view, exactly as in:devices does" do
    viewer = %Scope{permissions: MapSet.new(["devices.view"])}
    everything_else = %Scope{permissions: MapSet.delete(MapSet.new(RBACCatalog.permission_keys()), "devices.view")}

    for name <- ["devices", "deleted_device_sightings"] do
      assert :ok = EntityAccess.authorize("in:#{name} limit:1", viewer)
      # Holds every permission a device group grant can confer, and more: a grant gives no view
      # of devices, so it gives none of their sightings.
      assert {:error, :forbidden} = EntityAccess.authorize("in:#{name} limit:1", everything_else)
      assert {:error, :forbidden} = EntityAccess.authorize("in:#{name} limit:1", nil)
    end
  end

  test "the builder starts from the most recent sighting" do
    assert "deleted_device_sightings" |> Builder.default_state(50) |> Builder.build() ==
             "in:deleted_device_sightings sort:last_seen_at:desc limit:50"
  end

  test "the engine accepts every filter the catalog offers" do
    entity = Catalog.entity("deleted_device_sightings")

    for field <- entity.filter_fields do
      assert {:ok, _} = translate("#{field}:#{sample(entity, field)}")
    end
  end

  test "the builder writes repeated equality on a single-valued field as a query the engine accepts" do
    values = %{
      "acknowledged" => ["true", "false"],
      "seen_count" => ["1", "2"],
      "first_seen_at" => ["2026-01-02T03:04:05Z", "2026-02-03T04:05:06Z"],
      "last_seen_at" => ["2026-01-02T03:04:05Z", "2026-02-03T04:05:06Z"],
      "acknowledged_at" => ["2026-01-02T03:04:05Z", "2026-02-03T04:05:06Z"]
    }

    for {field, pair} <- values, op <- ["equals", "not_equals"] do
      query =
        "deleted_device_sightings"
        |> Builder.default_state(5)
        |> Map.put("filters", Enum.map(pair, &%{"field" => field, "op" => op, "value" => &1}))
        |> Builder.build()

      assert {:ok, _} = Native.translate(query, 5, nil, nil, nil), "#{field} #{op}: #{query}"
    end
  end

  test "sightings are read from CNPG with or without the telemetry warehouse" do
    assert Readers.dataset_for_entity("deleted_device_sightings") == nil
  end

  defp translate(rest), do: Native.translate("in:deleted_device_sightings #{rest}", 5, nil, nil, nil)

  defp sample(entity, field) do
    cond do
      field in entity.boolean_fields -> "false"
      field in entity.numeric_fields -> "3"
      field in entity.timestamp_fields -> ">2026-01-02T03:04:05Z"
      field == "mac" -> "02:00:5e:00:53:0a"
      true -> "sample"
    end
  end
end
