defmodule ServiceRadarWebNGWeb.Api.NorthboundActionControllerTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Automation.Northbound.ActionInvocation
  alias ServiceRadar.Identity.ApiToken

  @moduletag :web_ng_shared_fixture_db

  defmodule CatalogStub do
    @moduledoc false
    def list_device_actions(_scope, _opts) do
      if Application.get_env(:serviceradar_web_ng, :northbound_api_catalog_error) do
        {:error, :catalog_read_failed}
      else
        {:ok, actions()}
      end
    end

    defp actions do
      [
        %{
          id: "northbound:00000000-0000-4000-8000-000000000101",
          descriptor_id: "00000000-0000-4000-8000-000000000101",
          label: "Sync Device",
          description: "Sync device state",
          provider_type: "webhook",
          provider_name: "Example Provider",
          scope: "device",
          input_schema: %{
            "type" => "object",
            "required" => ["reason"],
            "properties" => %{
              "reason" => %{"type" => "string"},
              "mode" => %{"type" => "string", "enum" => ["graceful", "force"]}
            }
          },
          safety_classification: "mutating",
          requires_confirmation: false,
          timeout_seconds: 30,
          metadata: %{}
        }
      ]
    end
  end

  defmodule InvocationServiceStub do
    @moduledoc false
    def create_and_dispatch(attrs, opts) do
      if pid = Application.get_env(:serviceradar_web_ng, :northbound_api_test_pid) do
        send(pid, {:northbound_launch, attrs, opts})
      end

      {:ok,
       %ActionInvocation{
         id: "00000000-0000-4000-8000-000000000999",
         descriptor_id: attrs.descriptor_id,
         action_id: "sync_device",
         state: :dispatching
       }}
    end
  end

  setup do
    prev_cat = Application.get_env(:serviceradar_web_ng, :northbound_catalog_module)
    prev_inv = Application.get_env(:serviceradar_web_ng, :northbound_invocation_service_module)
    Application.put_env(:serviceradar_web_ng, :northbound_catalog_module, CatalogStub)
    Application.put_env(:serviceradar_web_ng, :northbound_invocation_service_module, InvocationServiceStub)
    Application.put_env(:serviceradar_web_ng, :northbound_api_test_pid, self())

    on_exit(fn ->
      restore_env(:northbound_catalog_module, prev_cat)
      restore_env(:northbound_invocation_service_module, prev_inv)
      Application.delete_env(:serviceradar_web_ng, :northbound_api_test_pid)
      Application.delete_env(:serviceradar_web_ng, :northbound_api_catalog_error)
    end)

    :ok
  end

  test "unauthenticated requests and static API keys are rejected" do
    prev_api_auth = Application.get_env(:serviceradar_web_ng, :api_auth)
    Application.put_env(:serviceradar_web_ng, :api_auth, api_keys: ["static-nb-key"])
    on_exit(fn -> restore_env(:api_auth, prev_api_auth) end)

    assert json_response(get(build_conn(), ~p"/api/v1/northbound-actions"), 401)

    assert build_conn()
           |> put_req_header("x-api-key", "static-nb-key")
           |> post(~p"/api/v1/northbound-actions/launch", %{})
           |> json_response(401)
  end

  test "viewer can list northbound actions but cannot launch them" do
    viewer = viewer_user_fixture()
    conn = build_conn() |> log_in_api_user(viewer) |> put_req_header("content-type", "application/json")

    list_resp = conn |> get(~p"/api/v1/northbound-actions") |> json_response(200)
    assert [%{"descriptor_id" => "00000000-0000-4000-8000-000000000101"}] = list_resp["data"]

    denied =
      conn
      |> post(~p"/api/v1/northbound-actions/launch", %{
        "descriptor_id" => "00000000-0000-4000-8000-000000000101",
        "device_uids" => ["sr:dev-1"],
        "input" => %{"reason" => "maintenance"}
      })
      |> json_response(403)

    assert denied["error"] == "forbidden"
  end

  test "catalog read failure is reported as unavailable rather than an empty catalog" do
    Application.put_env(:serviceradar_web_ng, :northbound_api_catalog_error, true)
    operator = operator_user_fixture()
    conn = build_conn() |> log_in_api_user(operator) |> put_req_header("content-type", "application/json")

    assert %{"error" => "catalog_unavailable"} =
             conn |> get(~p"/api/v1/northbound-actions") |> json_response(503)

    assert %{"error" => "catalog_unavailable"} =
             conn
             |> post(~p"/api/v1/northbound-actions/launch", %{
               "descriptor_id" => "00000000-0000-4000-8000-000000000101",
               "device_uids" => ["sr:dev-1"],
               "input" => %{"reason" => "maintenance"}
             })
             |> json_response(503)

    refute_received {:northbound_launch, _, _}
  end

  test "read-only API key can list actions but cannot launch" do
    operator = operator_user_fixture()
    {_rec, read_key} = api_key(operator, "read")

    assert build_conn()
           |> put_req_header("x-api-key", read_key)
           |> get(~p"/api/v1/northbound-actions")
           |> json_response(200)

    denied =
      build_conn()
      |> put_req_header("x-api-key", read_key)
      |> post(~p"/api/v1/northbound-actions/launch", %{
        "descriptor_id" => "00000000-0000-4000-8000-000000000101",
        "device_uids" => ["sr:dev-1"],
        "input" => %{"reason" => "maintenance"}
      })
      |> json_response(403)

    assert denied["error"] == "insufficient_scope"
  end

  test "operator validates schema inputs and launches northbound action" do
    operator = operator_user_fixture()
    base_conn = log_in_api_user(build_conn(), operator)
    conn = put_req_header(base_conn, "content-type", "application/json")

    for ct <- ["application/x-www-form-urlencoded", "multipart/form-data; boundary=xyz"] do
      resp =
        base_conn
        |> put_req_header("content-type", ct)
        |> post(~p"/api/v1/northbound-actions/launch", %{
          "descriptor_id" => "00000000-0000-4000-8000-000000000101",
          "device_uids" => ["sr:dev-1"],
          "input" => %{"reason" => "maintenance"}
        })

      assert resp.status in 400..499
    end

    refute_received {:northbound_launch, _, _}

    # Missing required field `reason`
    invalid =
      conn
      |> post(~p"/api/v1/northbound-actions/launch", %{
        "descriptor_id" => "00000000-0000-4000-8000-000000000101",
        "device_uids" => ["sr:dev-1"],
        "input" => %{}
      })
      |> json_response(422)

    assert invalid["error"] == "validation_error"

    for {body, code} <- [
          {%{"device_uids" => ["sr:dev-1", %{"x" => 1}]}, "invalid_device_uids"},
          {%{"device_uids" => ["sr:dev-1"], "stop_on_error" => %{}}, "invalid_stop_on_error"},
          {%{"device_uids" => ["sr:dev-1"], "stop_on_erorr" => true}, "unknown_fields"},
          {%{"device_uids" => ["sr:dev-1"], "input" => "reason"}, "invalid_input"},
          {%{"device_uids" => ["sr:dev-1"], "descriptor_id" => %{}}, "invalid_action"},
          {%{"device_uids" => ["sr:dev-1"], "descriptor_id" => 7}, "invalid_action"},
          {%{"device_uids" => ["sr:dev-1"], "descriptor_id" => "northbound:00000000-0000-4000-8000-000000000101"},
           "invalid_action"},
          {%{"device_uids" => ["sr:dev-1"], "descriptor_id" => "00000000000040008000000000000101"}, "invalid_action"}
        ] do
      body =
        Map.merge(
          %{"descriptor_id" => "00000000-0000-4000-8000-000000000101", "input" => %{"reason" => "maintenance"}},
          body
        )

      assert conn
             |> post(~p"/api/v1/northbound-actions/launch", body)
             |> json_response(400)
             |> Map.get("error") == code
    end

    assert conn
           |> post(~p"/api/v1/northbound-actions/launch", %{
             "action_id" => "northbound:00000000-0000-4000-8000-000000000101",
             "device_uids" => ["sr:dev-1"],
             "input" => %{"reason" => "maintenance"}
           })
           |> json_response(400)
           |> Map.get("error") == "unknown_fields"

    assert conn
           |> post(~p"/api/v1/northbound-actions/launch", %{
             "device_uids" => ["sr:dev-1"],
             "input" => %{"reason" => "maintenance"}
           })
           |> json_response(400)
           |> Map.get("error") == "action_required"

    # Query params do not satisfy body inputs; non-object JSON rejected
    assert conn
           |> post(
             ~p"/api/v1/northbound-actions/launch?descriptor_id=00000000-0000-4000-8000-000000000101&device_uids[]=sr:dev-1",
             %{}
           )
           |> json_response(400)
           |> Map.get("error") == "targets_required"

    assert conn
           |> put_req_header("content-type", "application/json")
           |> post(~p"/api/v1/northbound-actions/launch", ~s(["sr:dev-1"]))
           |> json_response(400)
           |> Map.get("error") == "invalid_request"

    for input <- [
          %{"reason" => 5},
          %{"reason" => nil},
          %{"reason" => "maintenance", "extra" => "x"},
          %{"reason" => "maintenance", "mode" => "defered"}
        ] do
      assert conn
             |> post(~p"/api/v1/northbound-actions/launch", %{
               "descriptor_id" => "00000000-0000-4000-8000-000000000101",
               "device_uids" => ["sr:dev-1"],
               "input" => input
             })
             |> json_response(422)
             |> Map.get("error") == "validation_error"
    end

    refute_received {:northbound_launch, _, _}

    launched =
      conn
      |> post(~p"/api/v1/northbound-actions/launch", %{
        "descriptor_id" => "00000000-0000-4000-8000-000000000101",
        "device_uids" => ["sr:dev-1", "sr:dev-2"],
        "input" => %{"reason" => "maintenance", "mode" => "graceful"}
      })
      |> json_response(202)

    assert launched["data"]["applied"] == 2

    assert [%{"id" => "00000000-0000-4000-8000-000000000999", "state" => "dispatching"}] =
             launched["data"]["invocations"]

    assert_received {:northbound_launch, attrs, opts}
    assert attrs.descriptor_id == "00000000-0000-4000-8000-000000000101"
    assert attrs.input_values == %{"reason" => "maintenance", "mode" => "graceful"}
    assert opts[:actor].id == operator.id
  end

  defp api_key(user, scope) do
    token =
      "sr_nb_#{System.unique_integer([:positive])}_" <> Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)

    record =
      ApiToken
      |> Ash.Changeset.for_create(:create, %{name: "NB Key", user_id: user.id, scope: scope, token: token},
        actor: SystemActor.system(:northbound_api_test)
      )
      |> Ash.create!(actor: SystemActor.system(:northbound_api_test))

    {record, token}
  end

  defp restore_env(key, nil), do: Application.delete_env(:serviceradar_web_ng, key)
  defp restore_env(key, val), do: Application.put_env(:serviceradar_web_ng, key, val)
end
