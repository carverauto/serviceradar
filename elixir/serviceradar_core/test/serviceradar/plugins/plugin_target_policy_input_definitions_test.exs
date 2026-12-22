defmodule ServiceRadar.Plugins.PluginTargetPolicyInputDefinitionsTest do
  @moduledoc """
  A plugin target policy may select agents, devices and interfaces only, and
  each input's query must select the entity it declares. Camera selections are
  for camera recording rules, so a policy that would read cameras is refused
  when it is saved.

  The changesets are built, not submitted: the validation runs while the
  changeset is built, so no database is involved.
  """

  use ExUnit.Case, async: true

  alias Ash.Changeset
  alias ServiceRadar.Plugins.PluginTargetPolicy

  test "create and update refuse an input that would read cameras" do
    for {entity, query, message} <- [
          {"cameras", "in:cameras vendor:axis", "unsupported input entity: cameras"},
          {"interfaces", "in:cameras vendor:axis", "must target interfaces"}
        ] do
      definitions = [%{"name" => "targets", "entity" => entity, "query" => query}]

      create =
        Changeset.for_create(PluginTargetPolicy, :create, %{
          name: "policy01",
          plugin_package_id: Ash.UUID.generate(),
          update_policy: :pinned,
          input_definitions: definitions
        })

      update = Changeset.for_update(stored_policy(), :update, %{input_definitions: definitions})

      for changeset <- [create, update] do
        refute changeset.valid?
        assert input_definitions_error(changeset) =~ message
      end
    end
  end

  test "an input whose query selects the entity it declares is accepted" do
    changeset =
      Changeset.for_update(stored_policy(), :update, %{
        input_definitions: [
          %{"name" => "ifs", "entity" => "interfaces", "query" => "in:interfaces if_name:eth0"}
        ]
      })

    assert changeset.valid?, inspect(changeset.errors)
  end

  defp stored_policy do
    %PluginTargetPolicy{
      id: Ash.UUID.generate(),
      name: "policy01",
      plugin_package_id: Ash.UUID.generate(),
      input_definitions: [%{"name" => "targets", "entity" => "devices", "query" => "in:devices"}],
      params_template: %{},
      interval_seconds: 60,
      timeout_seconds: 10,
      chunk_size: 100,
      max_targets: 10_000,
      enabled: true,
      update_policy: :pinned,
      update_policy_source: :operator,
      last_reconcile_summary: %{}
    }
  end

  defp input_definitions_error(changeset) do
    changeset.errors
    |> Enum.filter(&(Map.get(&1, :field) == :input_definitions))
    |> Enum.map_join("; ", &Exception.message/1)
  end
end
