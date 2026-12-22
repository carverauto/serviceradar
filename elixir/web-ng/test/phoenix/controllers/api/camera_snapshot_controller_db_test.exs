defmodule ServiceRadarWebNGWeb.Api.CameraSnapshotControllerDBTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  alias ServiceRadar.Camera.Snapshot
  alias ServiceRadar.Camera.Source
  alias ServiceRadar.Identity.RBAC
  alias ServiceRadar.Identity.RBAC.Cache
  alias ServiceRadar.Identity.RoleProfile
  alias ServiceRadar.Test.CameraAccessFixtures

  @moduletag :web_ng_shared_fixture_db

  @jpeg <<0xFF, 0xD8, 0xFF, 0xE0, "synthetic-cached-still", 0xFF, 0xD9>>

  setup do
    actor = system_actor()
    %{actor: actor, source: create_source!(actor)}
  end

  test "serves the cached still with its capture time to a live viewer, and to nobody without the permission",
       %{source: source, actor: actor} do
    captured_at = DateTime.shift(DateTime.utc_now(), minute: -3)
    cache_still!(source, captured_at, actor)
    path = ~p"/api/cameras/#{source.id}/snapshot"

    response = get(viewer_conn(["devices.view", "devices.cameras.view"], actor), path)
    assert response.status == 200
    assert response.resp_body == @jpeg
    assert get_resp_header(response, "content-type") == ["image/jpeg"]
    assert get_resp_header(response, "x-camera-image-source") == ["cache"]
    assert get_resp_header(response, "x-camera-captured-at") == [DateTime.to_iso8601(captured_at)]
    assert get_resp_header(response, "cache-control") == ["private, no-store"]

    assert get(build_conn(), path).status == 401

    for permissions <- [
          ["devices.view"],
          ["devices.view", "devices.cameras.recordings.view"]
        ] do
      refused = get(viewer_conn(permissions, actor), path)
      assert refused.status in [403, 404]
      refute refused.resp_body =~ "synthetic-cached-still"
    end
  end

  test "a device group grant shows the stills of that group's cameras only", %{source: outside, actor: actor} do
    on_exit(&RBAC.invalidate_all_caches/0)
    group = CameraAccessFixtures.group!()
    camera = CameraAccessFixtures.camera!([group])
    member = CameraAccessFixtures.user!([])
    now = DateTime.utc_now()
    for source <- [camera.source, outside], do: cache_still!(source, now, actor)
    fetch = fn id -> build_conn() |> log_in_user(member) |> get(~p"/api/cameras/#{id}/snapshot") end

    assert fetch.(camera.id).status == 403

    grant = CameraAccessFixtures.grant!(member, group, ["devices.cameras.view"])
    assert fetch.(camera.id).resp_body == @jpeg

    # Outside the grant is answered exactly like a camera that does not exist.
    unknown = fetch.(Ecto.UUID.generate())
    refused = fetch.(outside.id)
    assert {refused.status, refused.resp_body} == {404, unknown.resp_body}

    CameraAccessFixtures.revoke!(member, grant)
    assert fetch.(camera.id).status == 403
  end

  test "a camera without a still, a removed camera and an unknown camera are told apart",
       %{source: source, actor: actor} do
    conn = fn -> viewer_conn(["devices.view", "devices.cameras.view"], actor) end
    path = ~p"/api/cameras/#{source.id}/snapshot"

    # The invented camera has no plugin assignment to ask.
    assert %{
             "error" => "snapshot_not_available",
             "availability_status" => "available",
             "reason" => "snapshot_unsupported"
           } = conn.() |> get(path) |> json_response(404)

    cache_still!(source, DateTime.utc_now(), actor)

    source
    |> Ash.Changeset.for_update(
      :retire,
      %{reason: "operator_removed", changed_by: "user-invented", at: DateTime.utc_now()},
      actor: actor
    )
    |> Ash.update!()

    assert %{"error" => "camera_retired"} = conn.() |> get(path) |> json_response(409)

    unknown = conn.() |> get(~p"/api/cameras/#{Ecto.UUID.generate()}/snapshot") |> json_response(404)
    refute unknown["error"] == "snapshot_not_available"

    assert %{"error" => "invalid_request"} =
             conn.() |> get("/api/cameras/not-a-uuid/snapshot") |> json_response(400)
  end

  defp create_source!(actor) do
    key = Ecto.UUID.generate()

    Source.create_source!(
      %{
        device_uid: "sr:synthetic-snapshot-cam-#{key}",
        vendor: "synthetic",
        vendor_camera_id: key,
        display_name: "Synthetic Snapshot Camera",
        availability_status: "available"
      },
      actor: actor
    )
  end

  defp cache_still!(source, captured_at, actor) do
    now = DateTime.utc_now()

    Snapshot
    |> Ash.Changeset.for_create(
      :claim,
      %{
        camera_source_id: source.id,
        request_id: Ecto.UUID.generate(),
        requested_at: now,
        next_request_at: DateTime.shift(now, hour: 1)
      },
      actor: actor
    )
    |> Ash.create!()
    |> Ash.Changeset.for_update(
      :store,
      %{image: @jpeg, captured_at: captured_at, next_request_at: DateTime.shift(now, hour: 1)},
      actor: actor
    )
    |> Ash.update!()
  end

  defp viewer_conn(permissions, actor) do
    user = user_fixture()

    profile =
      RoleProfile
      |> Ash.Changeset.for_create(
        :create,
        %{name: "Synthetic snapshot #{Ecto.UUID.generate()}", permissions: permissions},
        actor: actor,
        context: %{privilege_boundary_owned: true}
      )
      |> Ash.create!()

    user =
      user
      |> Ash.Changeset.for_update(:update_role_profile, %{role_profile_id: profile.id}, actor: actor)
      |> Ash.update!()

    Cache.put(user.id, MapSet.new(permissions))
    on_exit(fn -> Cache.invalidate(user.id) end)
    log_in_user(build_conn(), user)
  end
end
