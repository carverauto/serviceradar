defmodule ServiceRadarWebNGWeb.Api.AuthLockoutControllerTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  import Ecto.Query

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.RBAC
  alias ServiceRadar.Identity.RoleProfile
  alias ServiceRadar.Identity.User
  alias ServiceRadar.Security.AuthLockout
  alias ServiceRadar.Security.Events
  alias ServiceRadar.Security.Lockouts
  alias ServiceRadar.Security.SecurityEvent
  alias ServiceRadarWebNG.Repo

  @moduletag :web_ng_shared_fixture_db

  setup do
    previous = Application.get_env(:serviceradar_web_ng, :api_auth, [])
    Application.put_env(:serviceradar_web_ng, :api_auth, Keyword.put(previous, :api_keys, ["static-lockout-key"]))
    on_exit(fn -> Application.put_env(:serviceradar_web_ng, :api_auth, previous) end)
    :ok
  end

  test "static API key is rejected" do
    assert build_conn()
           |> put_req_header("x-api-key", "static-lockout-key")
           |> get(~p"/api/admin/auth/lockouts")
           |> json_response(401)
  end

  test "operator with settings.audit.view can list lockouts but cannot unlock" do
    operator = operator_user_fixture()
    viewer = viewer_user_fixture()
    lockout = create_lockout!("locked-op@example.com")

    conn = log_in_api_user(build_conn(), operator)
    resp = conn |> get(~p"/api/admin/auth/lockouts?status=active") |> json_response(200)
    assert Enum.any?(resp["lockouts"], &(&1["id"] == lockout.id and &1["status"] == "active"))

    assert conn
           |> post(~p"/api/admin/auth/lockouts/#{lockout.id}/unlock", %{})
           |> json_response(403)

    assert build_conn()
           |> log_in_api_user(viewer)
           |> get(~p"/api/admin/auth/lockouts")
           |> json_response(403)
  end

  test "a second unlock of the same loaded lockout loses and keeps the first clearing actor" do
    lockout = create_lockout!("locked-race@example.com")

    assert {:ok, first} = Lockouts.unlock(lockout, "first-admin", "first_reason")
    assert {:error, :not_active} = Lockouts.unlock(lockout, "second-admin", "second_reason")

    stored = Ash.get!(AuthLockout, lockout.id, actor: SystemActor.system(:auth_lockout_controller_test))
    assert stored.cleared_by == "first-admin"
    assert stored.clear_reason == "first_reason"
    assert stored.cleared_at == first.cleared_at
  end

  test "admin with settings.audit.manage unlocks a lockout and emits :lockout_cleared" do
    admin = admin_user_fixture()
    lockout = create_lockout!("locked-admin@example.com")

    conn = log_in_api_user(build_conn(), admin)

    unlocked =
      conn
      |> post(~p"/api/admin/auth/lockouts/#{lockout.id}/unlock", %{"reason" => "verified_owner"})
      |> json_response(200)

    assert unlocked["id"] == lockout.id
    assert unlocked["status"] == "cleared"
    assert unlocked["cleared_by"] == admin.id
    assert unlocked["clear_reason"] == "verified_owner"

    assert conn
           |> post(~p"/api/admin/auth/lockouts/#{lockout.id}/unlock", %{})
           |> json_response(409)
           |> Access.get("error") == "already_cleared"

    Events.flush()

    events = Ash.read!(SecurityEvent, actor: SystemActor.system(:auth_lockout_controller_test))
    assert Enum.any?(events, &(&1.kind == :lockout_cleared and &1.actor_id == lockout.actor_id))

    # Status filtering happens before the limit: the newest row overall is a
    # cleared lockout, so limit=1 must still return the newest active one.
    older_active = create_lockout!("older-active@example.com")
    newer_to_clear = create_lockout!("newer-cleared@example.com")
    {:ok, _cleared} = ServiceRadar.Security.Lockouts.unlock(newer_to_clear, admin.id, "clear")

    now = DateTime.truncate(DateTime.utc_now(), :second)
    set_locked_at!(older_active, DateTime.add(now, 1, :day))
    set_locked_at!(newer_to_clear, DateTime.add(now, 2, :day))

    active_only = conn |> get(~p"/api/admin/auth/lockouts?status=active&limit=1") |> json_response(200)
    assert [%{"id" => returned_id, "status" => "active"}] = active_only["lockouts"]
    assert returned_id == older_active.id

    assert conn |> get("/api/admin/auth/lockouts?status=") |> json_response(400) |> Access.get("error") ==
             "invalid_status"

    assert conn |> get("/api/admin/auth/lockouts?limit=") |> json_response(400) |> Access.get("error") ==
             "invalid_limit"
  end

  defp set_locked_at!(lockout, locked_at) do
    {1, _} =
      Repo.update_all(
        from(l in "auth_lockouts", prefix: "platform", where: l.id == type(^lockout.id, :binary_id)),
        set: [locked_at: locked_at]
      )
  end

  test "an expired lockout cannot be unlocked" do
    admin = admin_user_fixture()
    lockout = create_lockout!("expired-lockout@example.com")

    {1, _} =
      Repo.update_all(
        from(l in "auth_lockouts", prefix: "platform", where: l.id == type(^lockout.id, :binary_id)),
        set: [expires_at: DateTime.add(DateTime.truncate(DateTime.utc_now(), :second), -60, :second)]
      )

    assert build_conn()
           |> log_in_api_user(admin)
           |> post(~p"/api/admin/auth/lockouts/#{lockout.id}/unlock", %{})
           |> json_response(409)
           |> Access.get("error") == "already_expired"

    assert is_nil(Ash.get!(AuthLockout, lockout.id, actor: SystemActor.system(:auth_lockout_controller_test)).cleared_at)
  end

  test "settings.audit.manage alone authorizes an unlock" do
    manager = manage_only_user(["settings.audit.manage"])
    lockout = create_lockout!("manage-only-unlock@example.com")

    unlocked =
      build_conn()
      |> log_in_api_user(manager)
      |> post(~p"/api/admin/auth/lockouts/#{lockout.id}/unlock", %{})
      |> json_response(200)

    assert unlocked["status"] == "cleared"
  end

  defp manage_only_user(permissions) do
    system = SystemActor.system(:auth_lockout_controller_test)

    profile =
      RoleProfile
      |> Ash.Changeset.for_create(
        :create,
        %{name: "lockout-manage-#{System.unique_integer([:positive])}", permissions: permissions},
        actor: system,
        context: %{privilege_boundary_owned: true}
      )
      |> Ash.create!()

    {:ok, updated} = User.update_role_profile(viewer_user_fixture(), %{role_profile_id: profile.id}, actor: system)
    RBAC.invalidate_user_cache(updated.id)
    RBAC.clear_process_cache()
    updated
  end

  defp create_lockout!(actor_id) do
    AuthLockout.lock_actor!(
      %{
        actor_id: actor_id,
        reason: "cross_ip_failed_login_threshold",
        locked_by: "system",
        expires_at: DateTime.shift(DateTime.utc_now(), minute: 30)
      },
      actor: SystemActor.system(:auth_lockout_controller_test)
    )
  end
end
