defmodule ServiceRadarWebNGWeb.Api.AnsibleAutomationControllerTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Plug.Conn

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.AnsibleAutomation
  alias ServiceRadarWebNGWeb.Api.AnsibleAutomationController, as: Controller

  @moduletag :db_free

  defmodule Automation do
    @moduledoc false
    def launch(_, _) do
      send(self(), :launched)
      {:ok, %{operation: %{id: Ecto.UUID.generate()}}}
    end

    def prepare(scope, params) do
      send(self(), {:prepare, scope.user.id, params})
      {:ok, %{variables: [], targets: []}}
    end

    def release_membership(scope, id, params) do
      send(self(), {:release_membership, scope.user.id, id, params})
      {:error, {:membership_link_ambiguous, ["sr:synthetic-device-a", "sr:synthetic-device-b"]}}
    end

    def prepare_maintenance(scope, params) do
      send(self(), {:prepare_maintenance, scope.user.id, params})
      {:ok, %{review_digest: "synthetic-digest", sites: []}}
    end

    def approve_maintenance(scope, params) do
      send(self(), {:approve_maintenance, scope.user.id, params})
      {:error, :binding_review_changed}
    end

    def request_cancel(_, _), do: {:error, :cancellation_not_implemented}
    def get_operation(_, id), do: {:ok, %{operation: %{id: id, state: :running}}}
  end

  setup do
    previous = Application.get_env(:serviceradar_web_ng, :ansible_automation)
    Application.put_env(:serviceradar_web_ng, :ansible_automation, Automation)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:serviceradar_web_ng, :ansible_automation, previous),
        else: Application.delete_env(:serviceradar_web_ng, :ansible_automation)
    end)

    scope = %Scope{
      user: %{id: "00000000-0000-4000-8000-000000000451"},
      permissions: MapSet.new(["ansible.runs.launch", "ansible.runs.view", "ansible.runs.cancel"])
    }

    %{conn: assign(build_conn(), :current_scope, scope), scope: scope}
  end

  test "controller preserves the authenticated initiating human", c do
    params = %{
      "device_uids" => ["sr:synthetic-device"],
      "playbook_id" => "00000000-0000-4000-8000-000000000452"
    }

    conn = call(c.conn, :prepare, params)
    assert json_response(conn, 200) == %{"targets" => [], "variables" => []}
    assert_receive {:prepare, id, ^params}
    assert id == c.scope.user.id
  end

  test "launch requires bundle read access before dispatch", c do
    launch_only = %{c.scope | permissions: MapSet.new(["ansible.runs.launch"])}
    conn = c.conn |> assign(:current_scope, launch_only) |> call(:create, %{})
    assert json_response(conn, 403)["error"] == "forbidden"
    refute_received :launched
    assert json_response(call(c.conn, :create, %{}), 202)["operation"]["id"]
    assert_received :launched
  end

  test "OAuth clients cannot silently launch as their human owner", c do
    conn = c.conn |> assign(:oauth_client_id, "synthetic-client") |> call(:prepare, %{})
    assert json_response(conn, 403)["error"] == "human_principal_required"
    refute_receive {:prepare, _, _}
  end

  test "missing permissions are denied before canonical dispatch", c do
    conn =
      c.conn
      |> assign(:current_scope, %{c.scope | permissions: MapSet.new()})
      |> call(:prepare, %{})

    assert json_response(conn, 403)["error"] == "forbidden"
    refute_receive {:prepare, _, _}
  end

  test "cancellation truthfully reports the unimplemented durable workflow", c do
    conn = call(c.conn, :cancel, %{"id" => "00000000-0000-4000-8000-000000000453"})
    assert json_response(conn, 501)["error"] == "cancellation_not_implemented"
  end

  test "canonical request boundary rejects body-selected authority and raw launch controls", c do
    for key <-
          ~w(principal_id actor_id awx_job_id limit extra_vars credentials reviewed_launch_snapshot) do
      assert {:error, :unreviewed_request_fields} =
               AnsibleAutomation.prepare(c.scope, %{key => "forged"})

      assert {:error, :unreviewed_request_fields} =
               AnsibleAutomation.launch(c.scope, %{key => "forged"})
    end
  end

  test "quarantine release is a human ansible.controllers.manage action that reports ambiguous matches", c do
    manage = %{c.scope | permissions: MapSet.new(["ansible.controllers.manage"])}
    conn = assign(c.conn, :current_scope, manage)
    id = "00000000-0000-4000-8000-000000000454"

    refused = conn |> assign(:oauth_client_id, "synthetic-client") |> call(:release_membership, %{"id" => id})
    assert json_response(refused, 403)["error"] == "human_principal_required"

    forbidden = call(c.conn, :release_membership, %{"id" => id})
    assert json_response(forbidden, 403)["error"] == "forbidden"
    refute_receive {:release_membership, _, _, _}

    ambiguous = call(conn, :release_membership, %{"id" => id, "controller_id" => "synthetic"})

    assert json_response(ambiguous, 422) == %{
             "error" => "membership_link_ambiguous",
             "matching_device_uids" => ["sr:synthetic-device-a", "sr:synthetic-device-b"]
           }

    assert_receive {:release_membership, user_id, ^id, %{"controller_id" => "synthetic"}}
    assert user_id == c.scope.user.id
  end

  test "maintenance review is a human ansible.controllers.manage action through the shared service",
       c do
    manage = %{c.scope | permissions: MapSet.new(["ansible.controllers.manage"])}
    conn = assign(c.conn, :current_scope, manage)
    ids = ["00000000-0000-4000-8000-000000000455"]

    for action <- [:prepare_maintenance, :approve_maintenance] do
      refused =
        conn
        |> assign(:oauth_client_id, "synthetic-client")
        |> call(action, %{"playbook_ids" => ids})

      assert json_response(refused, 403)["error"] == "human_principal_required"

      forbidden = call(c.conn, action, %{"playbook_ids" => ids})
      assert json_response(forbidden, 403)["error"] == "forbidden"
    end

    refute_receive {:prepare_maintenance, _, _}
    refute_receive {:approve_maintenance, _, _}

    prepared = call(conn, :prepare_maintenance, %{"playbook_ids" => ids})
    assert json_response(prepared, 200) == %{"review_digest" => "synthetic-digest", "sites" => []}
    assert_receive {:prepare_maintenance, user_id, %{"playbook_ids" => ^ids}}
    assert user_id == c.scope.user.id

    params = %{"playbook_ids" => ids, "expected_review_digest" => "synthetic-digest"}
    changed = call(conn, :approve_maintenance, params)
    assert json_response(changed, 422)["error"] == "binding_review_changed"
    assert_receive {:approve_maintenance, ^user_id, ^params}
  end

  test "maintenance review accepts only playbook IDs and the review digest", c do
    for {fun, params} <- [
          {:prepare_maintenance, %{"playbook_ids" => [], "inventory_id" => 8}},
          {:approve_maintenance, %{"playbook_ids" => [], "expected_review_digest" => "d", "approval_ttl_seconds" => 60}}
        ] do
      assert {:error, :unreviewed_request_fields} =
               apply(AnsibleAutomation, fun, [c.scope, params])
    end
  end

  test "group resolution and schedule writes require additional authority", c do
    for action <- [:agent_targets, :group, :weekly_prepare, :weekly_create, :weekly_revoke] do
      assert json_response(call(c.conn, action, %{}), 403)["error"] == "forbidden"
      client = assign(c.conn, :oauth_client_id, "synthetic-client")
      assert json_response(call(client, action, %{}), 403)["error"] == "human_principal_required"
    end
  end

  defp call(conn, action, params), do: Controller.call(%{conn | params: params}, Controller.init(action))
end
