defmodule ServiceRadarWebNGWeb.Api.OperatorActionsRegressionTest do
  @moduledoc """
  Regression tests for P0 Batch 1 operator action boundary bugs.
  """

  use ExUnit.Case, async: true

  alias ServiceRadarWebNG.AlertActions
  alias ServiceRadarWebNG.Inventory.EndpointInventoryRunner
  alias ServiceRadarWebNG.Northbound.ActionForm
  alias ServiceRadarWebNGWeb.OpenAPI.MobileDiagnosticsSpec
  alias ServiceRadarWebNGWeb.OpenAPI.OperatorActionsSpec

  @moduletag :db_free

  test "AlertActions.snooze_seconds accepts integer custom_minutes matching AlertBulkSnoozeRequest schema" do
    schema = Map.fetch!(OperatorActionsSpec.schemas(), "AlertBulkSnoozeRequest")
    variants = get_in(schema, ["properties", "custom_minutes", "oneOf"])
    assert Enum.sort(Enum.map(variants, & &1["type"])) == ["integer", "string"]

    assert {:ok, 900} =
             AlertActions.snooze_seconds(%{"duration" => "custom", "custom_minutes" => "15"})

    assert {:ok, 900} =
             AlertActions.snooze_seconds(%{"duration" => "custom", "custom_minutes" => 15})

    assert :error =
             AlertActions.snooze_seconds(%{"duration" => "custom", "custom_minutes" => -5})

    assert :error =
             AlertActions.snooze_seconds(%{"duration" => "custom", "custom_minutes" => 10_081})
  end

  test "EndpointInventoryRunner.asked_agents returns validation error instead of Protocol.UndefinedError on map agent_ids" do
    assert {:error, :missing_agent_ids} =
             EndpointInventoryRunner.asked_agents(%{
               "hosts" => "selected",
               "agent_ids" => %{"unexpected" => "map"}
             })

    assert {:error, :missing_agent_ids} =
             EndpointInventoryRunner.asked_agents(%{"agent_ids" => %{"unexpected" => "map"}})

    assert {:error, :missing_agent_ids} =
             EndpointInventoryRunner.asked_agents(%{"agent_ids" => [123]})
  end

  test "ActionForm.parse_input rejects non-scalar JSON values for scalar fields without crashing" do
    action = %{
      input_schema: %{
        "type" => "object",
        "properties" => %{
          "count" => %{"type" => "integer"},
          "reason" => %{"type" => "string"},
          "tags" => %{"type" => "array"},
          "force" => %{"type" => "boolean"}
        }
      }
    }

    assert {:error, {:invalid_integer, "count"}} =
             ActionForm.parse_input(action, %{"input" => %{"count" => %{"nested" => 1}}})

    assert {:error, {:invalid_string, "reason"}} =
             ActionForm.parse_input(action, %{"input" => %{"reason" => ["not", "a", "string"]}})

    assert {:error, {:invalid_boolean, "force"}} =
             ActionForm.parse_input(action, %{"input" => %{"force" => %{"nested" => true}}})

    assert {:ok, %{"force" => false}} = ActionForm.parse_input(action, %{"input" => %{"force" => "false"}})

    assert {:error, {:invalid_json_type, "tags"}} =
             ActionForm.parse_input(action, %{"input" => %{"tags" => %{"not" => "an array"}}})
  end

  test "MobileMtrBulkRunRequest exposes tcp_port and max_hops" do
    props = MobileDiagnosticsSpec.schemas()["MobileMtrBulkRunRequest"].properties
    assert Map.has_key?(props, :tcp_port)
    assert Map.has_key?(props, :max_hops)
  end
end
