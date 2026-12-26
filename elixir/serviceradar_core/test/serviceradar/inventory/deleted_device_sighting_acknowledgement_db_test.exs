defmodule ServiceRadar.Inventory.DeletedDeviceSightingAcknowledgementDbTest do
  @moduledoc """
  "Keep deleted" (change `keep-operator-deletions`, D5): what the default view hides, what
  brings a sighting back, and who may read or acknowledge one.
  """
  use ServiceRadar.DataCase, async: true

  alias Ash.Error.Forbidden
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Inventory.DeletedDeviceSighting
  alias ServiceRadar.Inventory.DeletedDeviceSightings
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.TestSupport

  require Ash.Query

  @moduletag :integration

  @mac "00:00:5E:00:53:01"

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup do
    system = SystemActor.system(:deleted_device_sighting_acknowledgement_db_test)

    device =
      Device
      |> Ash.Changeset.for_create(
        :create,
        %{
          uid: "sr:" <> Ash.UUID.generate(),
          ip: TestSupport.unique_device_ip(),
          hostname: "kept-deleted.example.com"
        },
        actor: system
      )
      |> Ash.create!()

    {:ok, _} = Device.soft_delete(device, "ui_delete", "operator-1", actor: system)

    {:ok,
     device: device,
     operator: user(["devices.view", "devices.update"]),
     viewer: user(["devices.view"])}
  end

  test "an acknowledged sighting stays hidden on a repeat and names its operator", ctx do
    see(ctx, "group-1")
    acknowledge_all!(ctx)

    see(ctx, "group-1")

    assert view(ctx) == []
    assert [sighting] = all(ctx)
    assert {sighting.acknowledged, sighting.seen_count} == {true, 2}
    assert sighting.acknowledged_by == ctx.operator.email
    assert %DateTime{} = sighting.acknowledged_at
    assert sighting.acknowledged_hostname == "kept-deleted.example.com"
    assert sighting.acknowledged_mac == "00005E005301"
  end

  test "a new observer appears while the acknowledged one stays hidden", ctx do
    see(ctx, "group-1")
    acknowledge_all!(ctx)

    see(ctx, "group-2")

    assert [%{observer_ref: "group-2"}] = view(ctx)
  end

  test "a changed hostname or MAC brings the sighting back", ctx do
    for change <- [%{hostname: "someone-else.example.com"}, %{mac: "00:00:5E:00:53:02"}] do
      see(ctx, "group-1")
      acknowledge_all!(ctx)
      assert view(ctx) == []

      see(ctx, "group-1", change)
      assert [%{acknowledged: false}] = view(ctx)
    end

    # One batch from the same observer, with the acknowledged hostname and then a new one.
    see(ctx, "group-1")
    acknowledge_all!(ctx)

    batch =
      for hostname <- ["kept-deleted.example.com", "batched.example.com"] do
        %{
          device_uid: ctx.device.uid,
          observer_ref: "group-1",
          address: ctx.device.ip,
          hostname: hostname,
          mac: @mac
        }
      end

    assert :ok = DeletedDeviceSightings.record(:sweep, batch)
    assert [%{acknowledged: false, hostname: "batched.example.com"}] = view(ctx)
  end

  test "a report without a hostname or MAC is not a change", ctx do
    see(ctx, "group-1")
    acknowledge_all!(ctx)

    see(ctx, "group-1", %{hostname: nil, mac: nil})

    assert view(ctx) == []
  end

  test "the view lists the newest sighting first and filters by observer", ctx do
    for ref <- ["group-1", "group-2", "group-1"], do: see(ctx, ref)

    assert ["group-1", "group-2"] = Enum.map(view(ctx), & &1.observer_ref)

    assert [%{observer_ref: "group-2"}] =
             view(ctx, %{observer_kind: :sweep, observer_ref: "group-2"})

    assert view(ctx, %{observer_kind: :agent}) == []
  end

  test "reading needs devices.view and acknowledging needs devices.update", ctx do
    see(ctx, "group-1")
    assert [sighting] = view(ctx)

    assert {:error, %Forbidden{}} =
             DeletedDeviceSighting.acknowledge(sighting, actor: ctx.viewer)

    assert {:ok, []} =
             DeletedDeviceSighting
             |> Ash.Query.filter(not acknowledged)
             |> Ash.read(actor: user([]))

    assert [%{acknowledged: false}] = view(ctx)
  end

  defp see(ctx, ref, reported \\ %{}) do
    sighting =
      Map.merge(
        %{
          device_uid: ctx.device.uid,
          observer_ref: ref,
          address: ctx.device.ip,
          hostname: "kept-deleted.example.com",
          mac: @mac
        },
        reported
      )

    assert :ok = DeletedDeviceSightings.record(:sweep, [sighting])
  end

  defp acknowledge_all!(ctx) do
    for sighting <- view(ctx) do
      assert {:ok, _} = DeletedDeviceSighting.acknowledge(sighting, actor: ctx.operator)
    end
  end

  defp view(ctx, args \\ %{}) do
    device_uid = ctx.device.uid

    {:ok, sightings} =
      DeletedDeviceSighting
      |> Ash.Query.filter(device_uid == ^device_uid and not acknowledged)
      |> Ash.Query.filter(^Map.to_list(args))
      |> Ash.Query.sort(last_seen_at: :desc, id: :asc)
      |> Ash.read(actor: ctx.viewer)

    sightings
  end

  defp all(ctx) do
    DeletedDeviceSighting
    |> Ash.read!(actor: ctx.viewer)
    |> Enum.filter(&(&1.device_uid == ctx.device.uid))
  end

  defp user(permissions) do
    %{
      id: Ash.UUID.generate(),
      email: "operator@example.com",
      role: :custom,
      permissions: MapSet.new(permissions)
    }
  end
end
