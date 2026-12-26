defmodule ServiceRadar.Inventory.OperatorDeletionAddressPollTest do
  @moduledoc """
  An address-only mapper poll at the address of deleted devices: with no live device there,
  the most recently deleted holder decides, by primary address or confirmed alias. An
  operator's deletion blocks the poll; a later automatic deletion follows the existing rules.
  """
  use ServiceRadar.DataCase, async: true

  import ServiceRadar.TestSupport.OperatorDeletionFixtures

  alias ServiceRadar.Identity.DeviceAliasState
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.NetworkDiscovery.MapperResultsIngestor
  alias ServiceRadar.TestSupport

  @moduletag :integration

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup do
    {:ok, operator_deletion_context(:operator_deletion_address_poll_test)}
  end

  test "a poll after an operator deletion and a later expiry brings the expired device back",
       ctx do
    deleted = address_seed!(ctx)
    delete!(ctx, deleted, "ui_delete", :deleted)
    expired = sync_device!(ctx)
    expire!(ctx, expired)
    before = row(deleted.uid)

    assert :ok = MapperResultsIngestor.ingest_interfaces(address_payload(ctx.ip), %{})

    assert live_uids(ctx) == [expired.uid]
    assert row(deleted.uid) == before
  end

  test "a poll after an expiry and a later operator deletion of an alias holder brings nothing back",
       ctx do
    expired = address_seed!(ctx)
    expire!(ctx, expired)
    deleted = alias_holder!(ctx)
    delete!(ctx, deleted, "ui_delete", :deleted)
    before = {row(expired.uid), row(deleted.uid)}

    assert :ok = MapperResultsIngestor.ingest_interfaces(address_payload(ctx.ip), %{})

    assert {row(expired.uid), row(deleted.uid)} == before
    assert live_uids(ctx) == []
  end

  test "a poll after an operator deletion and a later expiry of an alias holder brings the alias holder back",
       ctx do
    deleted = address_seed!(ctx)
    delete!(ctx, deleted, "ui_delete", :deleted)
    expired = alias_holder!(ctx)
    expire!(ctx, expired)
    before = row(deleted.uid)

    assert :ok = MapperResultsIngestor.ingest_interfaces(address_payload(ctx.ip), %{})

    assert {:ok, %Device{deleted_at: nil}} =
             Device.get_by_uid(expired.uid, false, actor: ctx.actor)

    assert live_uids(ctx) -- [expired.uid] == []
    assert row(deleted.uid) == before
  end

  # A device at another address that holds ctx.ip as a confirmed alias.
  defp alias_holder!(ctx) do
    device =
      Device
      |> Ash.Changeset.for_create(:create, %{
        uid: "sr:" <> Ecto.UUID.generate(),
        ip: TestSupport.unique_device_ip(),
        partition: "default",
        hostname: "alias-" <> ctx.hostname
      })
      |> Ash.create!(actor: ctx.actor)

    {:ok, detected} =
      DeviceAliasState.create_detected(
        %{
          device_id: device.uid,
          partition: "default",
          alias_type: :ip,
          alias_value: ctx.ip,
          metadata: %{}
        },
        actor: ctx.actor
      )

    assert {:ok, %DeviceAliasState{state: :confirmed}} =
             DeviceAliasState.record_sighting(detected, %{confirm_threshold: 1}, actor: ctx.actor)

    device
  end
end
