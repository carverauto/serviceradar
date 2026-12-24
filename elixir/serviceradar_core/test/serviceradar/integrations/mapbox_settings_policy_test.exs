defmodule ServiceRadar.Integrations.MapboxSettingsPolicyTest do
  use ExUnit.Case, async: true

  alias Ash.Filter.Runtime
  alias ServiceRadar.Integrations.MapboxSettings

  @settings %MapboxSettings{id: "00000000-0000-0000-0000-000000000001"}

  test "settings.integrations.manage decides who may save, whatever the role" do
    for role <- [:viewer, :helpdesk] do
      manager = actor(role, ["settings.integrations.manage"])

      assert allowed?({MapboxSettings, :create}, manager)
      assert allowed?({@settings, :update}, manager)
    end

    for role <- [:operator, :admin] do
      without_permission = actor(role, ["observability.netflow.view"])

      refute allowed?({MapboxSettings, :create}, without_permission)
      refute allowed?({@settings, :update}, without_permission)
    end
  end

  test "viewers and holders of the permission may read, other helpdesk users may not" do
    assert reads_settings?(actor(:viewer, []))
    assert reads_settings?(actor(:helpdesk, ["settings.integrations.manage"]))
    refute reads_settings?(actor(:helpdesk, []))
  end

  defp actor(role, permissions),
    do: %{id: "user-1", role: role, permissions: MapSet.new(permissions)}

  defp allowed?(action, actor), do: Ash.can?(action, actor, maybe_is: false)

  # A refused read is filtered to nothing instead of forbidden, so `Ash.can?/3` is
  # true for everyone. The filter that the policy adds shows the decision.
  defp reads_settings?(actor) do
    {:ok, true, query} =
      Ash.can({MapboxSettings, :get_singleton}, actor, alter_source?: true, run_queries?: false)

    {:ok, visible} = Runtime.filter_matches(ServiceRadar.Integrations, [@settings], query.filter)
    visible == [@settings]
  end
end
