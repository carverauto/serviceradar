defmodule ServiceRadar.Camera.CameraRecordingRuleDbTest do
  @moduledoc """
  Recording rules as the database stores them: one name and one position each, a
  history of every change, the same checks on an update as on a create, and the
  cameras a query picks.
  """

  use ServiceRadar.DataCase, async: true

  import ServiceRadar.Test.CameraLifecycleFixtures, only: [create_device!: 1, unique: 0]

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Camera.CameraRecordingRule
  alias ServiceRadar.Camera.Source
  alias ServiceRadar.Plugins.SRQLInputResolver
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

  test "a rule can pick only radars, or leave them out and keep sources without a kind" do
    uid = "sr:camera-kind-#{unique()}"
    create_device!(uid)

    [radar, camera, unreported] =
      for kind <- [:radar, :camera, nil], do: source!(uid, kind).id

    for {filter, picked} <- [
          {"sensor_kind:radar", [radar]},
          {"!sensor_kind:radar", [camera, unreported]},
          {"sensor_kind:camera", [camera, unreported]}
        ] do
      rule = create!(%{target_query: ~s(in:cameras device_uid:"#{uid}" #{filter})})
      assert Enum.sort(cameras_of(rule)) == Enum.sort(picked), filter
    end
  end

  # Sources are upserted here because only discovery reports a kind.
  defp source!(device_uid, kind) do
    Source.upsert_source!(
      %{
        device_uid: device_uid,
        vendor: "synthetic-nvr",
        vendor_camera_id: "cam-#{unique()}",
        display_name: "Yard",
        sensor_kind: kind
      },
      actor: @actor
    )
  end

  # As the rules read their cameras: every page of the stored query.
  defp cameras_of(rule) do
    input = %{name: rule.name, entity: "cameras", query: rule.target_query}
    assert {:ok, [%{rows: rows}]} = SRQLInputResolver.resolve([input], camera_selection: true)
    Enum.map(rows, & &1["id"])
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
