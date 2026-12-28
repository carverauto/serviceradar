defmodule ServiceRadar.Observability.ZenRuleSeederTest do
  use ServiceRadar.DataCase, async: false

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Observability.ZenRule
  alias ServiceRadar.Observability.ZenRuleSeeder
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport

  require Ash.Query

  @moduletag :integration

  @stale_expression "'stale severity'"

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup do
    {:ok, actor: SystemActor.system(:test)}
  end

  test "seed_all refreshes the default syslog rule when the compiled definition is stale", %{
    actor: actor
  } do
    assert :ok = ZenRuleSeeder.seed_all()
    rule = fetch_syslog_rule!(actor)
    stale_compiled = replace_severity_expression(rule.compiled_jdm, @stale_expression)

    Repo.query!(
      """
      UPDATE platform.zen_rules
      SET compiled_jdm = ($1::text)::jsonb,
          jdm_definition = NULL
      WHERE id = $2::uuid
      """,
      [Jason.encode!(stale_compiled), Ecto.UUID.dump!(rule.id)]
    )

    assert severity_expression(fetch_syslog_rule!(actor).compiled_jdm) == @stale_expression

    assert :ok = ZenRuleSeeder.seed_all()

    refreshed = fetch_syslog_rule!(actor)
    assert is_nil(refreshed.jdm_definition)
    assert severity_expression(refreshed.compiled_jdm) == bundled_syslog_severity_expression()
  end

  test "seed_all preserves user-authored syslog rule overrides", %{actor: actor} do
    assert :ok = ZenRuleSeeder.seed_all()
    rule = fetch_syslog_rule!(actor)
    custom_jdm = replace_severity_expression(rule.compiled_jdm, "'custom override'")

    assert {:ok, _updated} =
             rule
             |> Ash.Changeset.for_update(
               :update,
               %{jdm_definition: custom_jdm},
               actor: actor,
               context: %{skip_zen_sync: true}
             )
             |> Ash.update()

    assert :ok = ZenRuleSeeder.seed_all()

    refreshed = fetch_syslog_rule!(actor)
    assert refreshed.jdm_definition == custom_jdm
    assert severity_expression(refreshed.compiled_jdm) == "'custom override'"
  end

  defp fetch_syslog_rule!(actor) do
    query =
      ZenRule
      |> Ash.Query.for_read(:read, %{}, actor: actor)
      |> Ash.Query.filter(name == "syslog_severity" and subject == "logs.syslog")

    assert {:ok, [rule]} = Ash.read(query, actor: actor)
    rule
  end

  defp bundled_syslog_severity_expression do
    {:ok, compiled} = ServiceRadar.Observability.ZenRuleTemplates.compile(:syslog_severity, %{})
    severity_expression(compiled)
  end

  defp severity_expression(compiled_jdm) do
    compiled_jdm
    |> Map.fetch!("nodes")
    |> Enum.find(&(&1["id"] == "setSyslogSeverity"))
    |> Map.fetch!("content")
    |> Map.fetch!("expressions")
    |> Enum.find(&(&1["key"] == "severity_text"))
    |> Map.fetch!("value")
  end

  defp replace_severity_expression(compiled_jdm, expression) do
    update_in(compiled_jdm["nodes"], fn nodes ->
      Enum.map(nodes, fn
        %{"id" => "setSyslogSeverity", "content" => %{"expressions" => expressions} = content} =
            node ->
          updated_expressions =
            Enum.map(expressions, fn
              %{"key" => "severity_text"} = expr -> Map.put(expr, "value", expression)
              expr -> expr
            end)

          Map.put(node, "content", Map.put(content, "expressions", updated_expressions))

        node ->
          node
      end)
    end)
  end
end
