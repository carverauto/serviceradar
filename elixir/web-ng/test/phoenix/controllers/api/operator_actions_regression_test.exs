defmodule ServiceRadarWebNGWeb.Api.OperatorActionsRegressionTest do
  @moduledoc """
  Regression tests for P0 Batch 1 operator action boundary bugs.
  """

  use ExUnit.Case, async: true

  alias ServiceRadarWebNG.AlertActions
  alias ServiceRadarWebNG.Inventory.EndpointInventoryRunner
  alias ServiceRadarWebNG.Northbound.ActionForm
  alias ServiceRadarWebNGWeb.Api.RequireJsonObjectBody
  alias ServiceRadarWebNGWeb.OpenAPI.MobileAlertSpec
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

  test "ActionForm.validate_api_input accepts only values of the schema type, without form coercions" do
    action = %{
      input_schema: %{
        "type" => "object",
        "required" => ["reason"],
        "properties" => %{
          "count" => %{"type" => "integer"},
          "ratio" => %{"type" => "number"},
          "reason" => %{"type" => "string"},
          "tags" => %{"type" => "array"},
          "options" => %{"type" => "object"},
          "force" => %{"type" => "boolean"}
        }
      }
    }

    valid = %{
      "count" => 3,
      "ratio" => 0.5,
      "reason" => "",
      "tags" => ["a"],
      "options" => %{"k" => "v"},
      "force" => false
    }

    assert {:ok, ^valid} = ActionForm.validate_api_input(action, valid)

    for {input, error} <- [
          {%{"force" => "false"}, {:invalid_boolean, "force"}},
          {%{"force" => "on"}, {:invalid_boolean, "force"}},
          {%{"force" => 1}, {:invalid_boolean, "force"}},
          {%{"count" => "3"}, {:invalid_integer, "count"}},
          {%{"count" => 3.0}, {:invalid_integer, "count"}},
          {%{"ratio" => "0.5"}, {:invalid_number, "ratio"}},
          {%{"reason" => 5}, {:invalid_string, "reason"}},
          {%{"reason" => ["not", "a", "string"]}, {:invalid_string, "reason"}},
          {%{"tags" => ~s(["a"])}, {:invalid_json_type, "tags"}},
          {%{"options" => ~s({"k":"v"})}, {:invalid_json_type, "options"}},
          {%{"count" => nil}, {:invalid_integer, "count"}},
          {%{"extra" => "x"}, {:unknown_input, "extra"}}
        ] do
      assert {:error, ^error} = ActionForm.validate_api_input(action, Map.merge(%{"reason" => "r"}, input))
    end

    assert {:error, {:missing_required_input, "reason"}} = ActionForm.validate_api_input(action, %{})
    assert {:error, {:missing_required_input, "reason"}} = ActionForm.validate_api_input(action, %{"reason" => nil})
  end

  test "ActionForm.parse_input keeps form coercions for the LiveView" do
    action = %{input_schema: %{"properties" => %{"force" => %{"type" => "boolean"}, "count" => %{"type" => "integer"}}}}

    assert {:ok, %{"force" => true, "count" => 3}} =
             ActionForm.parse_input(action, %{"input" => %{"force" => "on", "count" => "3"}})
  end

  test "RequireJsonObjectBody rejects an empty or non-object JSON body and passes an object" do
    parse = fn body ->
      :post
      |> Plug.Test.conn("/", body)
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> Plug.Parsers.call(
        Plug.Parsers.init(
          parsers: [:json],
          json_decoder: Jason,
          body_reader: {ServiceRadarWebNGWeb.Api.RawBodyReader, :read_body, []}
        )
      )
      |> RequireJsonObjectBody.call([])
    end

    for body <- ["", ~s([{"name":"curl"}]), ~s("curl"), "7", "null"] do
      conn = parse.(body)
      assert conn.halted
      assert conn.status == 400
      assert %{"error" => "invalid_request"} = Jason.decode!(conn.resp_body)
    end

    for body <- ["{}", ~s({"name":"curl"})] do
      conn = parse.(body)
      refute conn.halted
      assert RequireJsonObjectBody.json_body(conn) == Jason.decode!(body)
    end

    charset_conn =
      :post
      |> Plug.Test.conn("/", ~s({"name":"curl"}))
      |> Plug.Conn.put_req_header("content-type", "application/json; charset=utf-8")
      |> Plug.Parsers.call(Plug.Parsers.init(parsers: [:json], json_decoder: Jason))
      |> RequireJsonObjectBody.call([])

    refute charset_conn.halted
    assert RequireJsonObjectBody.json_body(charset_conn) == %{"name" => "curl"}

    # Missing content-type or form/multipart bodies are rejected before dispatch
    for conn <- [
          Plug.Test.conn(:post, "/", "{}"),
          :post
          |> Plug.Test.conn("/", ~s({"name":"curl"}))
          |> Plug.Conn.put_req_header("content-type", "application/problem+json")
          |> Plug.Parsers.call(Plug.Parsers.init(parsers: [:json], json_decoder: Jason)),
          :post
          |> Plug.Test.conn("/", "name=curl")
          |> Plug.Conn.put_req_header("content-type", "application/x-www-form-urlencoded")
          |> Plug.Parsers.call(Plug.Parsers.init(parsers: [:urlencoded])),
          :post
          |> Plug.Test.conn("/", %{"name" => "curl"})
          |> Plug.Conn.put_req_header("content-type", "multipart/form-data; boundary=xyz")
        ] do
      rejected = RequireJsonObjectBody.call(conn, [])
      assert rejected.halted
      assert rejected.status == 415
    end
  end

  test "MobileMtrBulkRunRequest exposes tcp_port and max_hops" do
    props = MobileDiagnosticsSpec.schemas()["MobileMtrBulkRunRequest"].properties
    assert Map.has_key?(props, :tcp_port)
    assert Map.has_key?(props, :max_hops)
  end

  test "ActionForm.validate_api_input enforces declared enum membership including credential rules" do
    rule_id = "00000000-0000-4000-8000-000000000202"

    action = %{
      input_schema: %{
        "type" => "object",
        "required" => ["mode"],
        "properties" => %{
          "mode" => %{"type" => "string", "enum" => ["immediate", "scheduled"]},
          "credential_rule_id" => %{"type" => "string", "enum" => [rule_id]}
        }
      }
    }

    assert {:ok, %{"mode" => "immediate", "credential_rule_id" => ^rule_id}} =
             ActionForm.validate_api_input(action, %{
               "mode" => "immediate",
               "credential_rule_id" => rule_id
             })

    assert {:error, {:invalid_enum, "mode"}} =
             ActionForm.validate_api_input(action, %{"mode" => "defered"})

    assert {:error, {:invalid_enum, "credential_rule_id"}} =
             ActionForm.validate_api_input(action, %{
               "mode" => "immediate",
               "credential_rule_id" => "00000000-0000-4000-8000-000000000999"
             })
  end

  test "OpenAPI specs document strict Northbound descriptor_id and canonical 36-char UUIDs" do
    schemas = OperatorActionsSpec.schemas()
    nb = schemas["NorthboundActionLaunchRequest"]
    assert nb["required"] == ["descriptor_id", "device_uids"]
    refute Map.has_key?(nb["properties"], "action_id")
    assert nb["properties"]["descriptor_id"]["minLength"] == 36
    assert nb["properties"]["descriptor_id"]["maxLength"] == 36

    assert get_in(schemas, ["AlertBulkActionRequest", "properties", "alert_ids", "items", "minLength"]) == 36
    assert get_in(schemas, ["AlertBulkActionRequest", "properties", "alert_ids", "items", "maxLength"]) == 36
    assert get_in(schemas, ["NetperfPolicyCreateRequest", "properties", "profile_id", "minLength"]) == 36
    assert get_in(schemas, ["NetperfPolicyCreateRequest", "properties", "responder_ids", "items", "minLength"]) == 36

    mobile_bulk = MobileAlertSpec.schemas()["MobileAlertBulkRequest"]
    assert mobile_bulk.properties[:alert_ids].items.minLength == 36
    assert mobile_bulk.properties[:alert_ids].items.maxLength == 36
    assert Map.has_key?(mobile_bulk.properties, :note)

    unsnooze_schema = schemas["AlertBulkUnsnoozeRequest"]
    refute Map.has_key?(unsnooze_schema["properties"], "note")

    mobile_unsnooze = MobileAlertSpec.schemas()["MobileAlertBulkUnsnoozeRequest"]
    refute Map.has_key?(mobile_unsnooze.properties, :note)
  end
end
