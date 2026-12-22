defmodule ServiceRadar.Camera.CameraRecordingRuleDbTest do
  @moduledoc """
  Recording rules as the database stores them: one name and one position each, a
  history of every change, and the same checks on an update as on a create.
  """

  use ServiceRadar.DataCase, async: true

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Camera.CameraRecordingRule
  alias ServiceRadar.TestSupport

  require Ash.Query

  @moduletag :integration

  @actor SystemActor.system(:camera_recording_rule_db_test)

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  test "names and positions are unique" do
    rule = create!()

    assert {:error, error} = create(%{name: rule.name})
    assert Exception.message(error) =~ "name"

    assert {:error, error} = create(%{priority: rule.priority})
    assert Exception.message(error) =~ "priority"
  end

  test "rules are shown only to those who may view recording settings" do
    rule = create!()

    for {permission, visible?} <- [
          {"settings.recording.view", true},
          {"settings.recording.manage", true},
          {"devices.cameras.view", false}
        ] do
      actor = %{id: Ash.UUID.generate(), role: :custom, permissions: MapSet.new([permission])}

      assert {:ok, rules} = CameraRecordingRule.list_in_order(actor: actor)
      assert Enum.any?(rules, &(&1.id == rule.id)) == visible?, permission
    end
  end

  test "an update is checked against the stored fields" do
    rule = create!(%{stream: :named, stream_name: "Main"})

    assert {:error, _} = CameraRecordingRule.update_rule(rule, %{stream_name: nil}, actor: @actor)

    assert {:error, _} =
             CameraRecordingRule.update_rule(rule, %{target_query: "in:cameras viewable:true"},
               actor: @actor
             )

    assert {:ok, excluded} =
             CameraRecordingRule.update_rule(rule, %{action: :do_not_record}, actor: @actor)

    assert %{stream: nil, stream_name: nil, storage: nil, retention_mode: nil} = excluded

    # The recording settings are gone, so recording again needs a stream.
    assert {:error, _} =
             CameraRecordingRule.update_rule(excluded, %{action: :record}, actor: @actor)
  end

  test "creating, changing and deleting a rule are kept in its history" do
    rule = create!()
    {:ok, rule} = CameraRecordingRule.update_rule(rule, %{enabled: false}, actor: @actor)
    :ok = CameraRecordingRule.destroy_rule(rule, actor: @actor)

    versions =
      CameraRecordingRule.Version
      |> Ash.Query.filter(version_source_id == ^rule.id)
      |> Ash.read!(actor: @actor)

    assert versions |> Enum.map(& &1.version_action_type) |> Enum.sort() ==
             [:create, :destroy, :update]
  end

  defp create!(attrs \\ %{}) do
    {:ok, rule} = create(attrs)
    rule
  end

  defp create(attrs) do
    n = System.unique_integer([:positive])

    %{
      name: "Rule #{n}",
      priority: rem(n, 2_000_000_000),
      target_query: "in:cameras vendor:axis",
      action: :record,
      stream: :highest
    }
    |> Map.merge(attrs)
    |> CameraRecordingRule.create_rule(actor: @actor)
  end
end
