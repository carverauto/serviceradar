defmodule ServiceRadar.Inventory.AvailabilitySettingsPolicyTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Inventory
  alias ServiceRadar.Inventory.AvailabilitySettings

  @system SystemActor.system(:availability_settings_policy_test)
  @admin %{id: "admin-1", role: :admin}
  @operator %{id: "operator-1", role: :operator}
  @viewer %{id: "viewer-1", role: :viewer}

  test "AvailabilitySettings is registered in ServiceRadar.Inventory" do
    assert AvailabilitySettings in Ash.Domain.Info.resources(Inventory)
  end

  test "operator, admin, and system actors can update; viewer and nil actors cannot read or update" do
    record = %AvailabilitySettings{
      singleton: true,
      transition_events: false,
      updated_at: ~U[2026-01-01 00:00:00.000000Z]
    }

    for actor <- [@system, @admin, @operator] do
      assert Ash.can?({AvailabilitySettings, :get_singleton}, actor, maybe_is: false)
      assert Ash.can?({record, :update}, actor, maybe_is: false)
    end

    for actor <- [@viewer, nil] do
      refute Ash.can?({record, :update}, actor, maybe_is: false)
      assert {:ok, []} = Ash.read(AvailabilitySettings, actor: actor)

      assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Query.NotFound{}]}} =
               AvailabilitySettings.get_settings(actor: actor)
    end
  end
end
