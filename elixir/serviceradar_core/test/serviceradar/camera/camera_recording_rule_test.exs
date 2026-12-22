defmodule ServiceRadar.Camera.CameraRecordingRuleTest do
  use ExUnit.Case, async: true

  alias Ash.Changeset
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Camera.CameraRecordingRule

  @actor SystemActor.system(:camera_recording_rule_test)
  @recording_fields [
    :stream,
    :stream_name,
    :storage,
    :visual_index,
    :retention_mode,
    :retention_days
  ]

  test "a recording rule needs a stream and takes the installation's settings for the rest" do
    assert %{valid?: true} = changeset = create(%{action: :record, stream: :highest})

    assert Changeset.get_attribute(changeset, :enabled) == true

    assert recording_fields(changeset) == [
             :highest,
             nil,
             :installation,
             false,
             :installation,
             nil
           ]

    assert error_fields(create(%{action: :record})) == [:stream]
    assert error_fields(create(%{action: :record, stream: :named})) == [:stream_name]

    assert error_fields(create(%{action: :record, stream: :lowest, retention_mode: :limited})) ==
             [:retention_days]

    for days <- [0, 3_651] do
      attrs = %{action: :record, stream: :lowest, retention_mode: :limited, retention_days: days}
      assert :retention_days in error_fields(create(attrs))
    end
  end

  test "fields that do not apply are cleared" do
    all = %{
      stream: :named,
      stream_name: "Main",
      storage: :local_only,
      visual_index: true,
      retention_mode: :limited,
      retention_days: 30
    }

    kept = create(Map.put(all, :action, :record))
    assert recording_fields(kept) == [:named, "Main", :local_only, true, :limited, 30]

    unnamed =
      create(Map.merge(all, %{action: :record, stream: :highest, retention_mode: :unlimited}))

    assert recording_fields(unnamed) == [:highest, nil, :local_only, true, :unlimited, nil]

    excluded = create(Map.put(all, :action, :do_not_record))
    assert excluded.valid?
    assert Enum.all?(recording_fields(excluded), &is_nil/1)
  end

  test "a query that a rule may not use is refused" do
    for query <- ["in:cameras availability:available", "in:devices", ""] do
      assert :target_query in error_fields(create(%{action: :do_not_record, target_query: query}))
    end
  end

  test "changing a rule needs recording management and the view of every camera" do
    manage = "settings.recording.manage"
    cameras = "devices.cameras.view"
    rule = %CameraRecordingRule{id: Ash.UUID.generate()}

    for {permissions, allowed?} <- [
          {[manage, cameras], true},
          {[manage], false},
          {["settings.recording.view", cameras], false}
        ] do
      actor = %{id: Ash.UUID.generate(), role: :custom, permissions: MapSet.new(permissions)}

      for action <- [{CameraRecordingRule, :create}, {rule, :update}, {rule, :destroy}] do
        assert Ash.can?(action, actor, run_queries?: false) == allowed?,
               inspect({permissions, action})
      end
    end
  end

  defp create(attrs) do
    defaults = %{name: "Doors", priority: 1, target_query: "in:cameras vendor:axis"}
    Changeset.for_create(CameraRecordingRule, :create, Map.merge(defaults, attrs), actor: @actor)
  end

  defp recording_fields(changeset) do
    Enum.map(@recording_fields, &Changeset.get_attribute(changeset, &1))
  end

  defp error_fields(changeset), do: Enum.map(changeset.errors, & &1.field)
end
