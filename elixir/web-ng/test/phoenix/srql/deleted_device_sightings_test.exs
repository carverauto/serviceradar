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

  @aliases ~w(deleted_device_sightings deleted_device_sighting deleted_sightings)

  test "every alias needs devices.view, exactly as in:devices does" do
    viewer = %Scope{permissions: MapSet.new(["devices.view"])}
    everything_else = %Scope{permissions: MapSet.delete(MapSet.new(RBACCatalog.permission_keys()), "devices.view")}

    for name <- ["devices" | @aliases] do
      assert :ok = EntityAccess.authorize("in:#{name} limit:1", viewer)
      # Holds every permission a device group grant can confer, and more: a grant gives no view
      # of devices, so it gives none of their sightings.
      assert {:error, :forbidden} = EntityAccess.authorize("in:#{name} limit:1", everything_else)
      assert {:error, :forbidden} = EntityAccess.authorize("in:#{name} limit:1", nil)
    end
  end

  test "every alias opens the same catalog entry" do
    for name <- @aliases do
      assert Catalog.entity(name).id == "deleted_device_sightings"
    end

    assert "deleted_device_sightings" |> Builder.default_state(50) |> Builder.build() ==
             "in:deleted_device_sightings sort:last_seen_at:desc limit:50"
  end

  test "the engine accepts every filter and group field the catalog offers" do
    entity = Catalog.entity("deleted_device_sightings")

    for field <- entity.filter_fields do
      assert {:ok, _} = translate("#{field}:#{sample(entity, field)}")
    end

    for field <- entity.stats_fields do
      assert {:ok, _} = translate("stats:count() as total by #{field}")
    end
  end

  test "sightings are read from CNPG with or without the telemetry warehouse" do
    for name <- @aliases do
      assert Readers.dataset_for_entity(name) == nil
    end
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
