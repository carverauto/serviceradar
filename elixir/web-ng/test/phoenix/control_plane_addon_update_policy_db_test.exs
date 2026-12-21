defmodule ServiceRadarWebNGWeb.ControlPlaneAddonUpdatePolicyDBTest do
  use ServiceRadarWebNG.DataCase, async: false

  import ServiceRadarWebNG.AshTestHelpers, only: [system_actor: 0]

  alias ServiceRadar.Plugins.AddonAssignment
  alias ServiceRadar.Plugins.AddonPackage
  alias ServiceRadar.Plugins.AddonProfile
  alias ServiceRadar.Plugins.AddonRollout
  alias ServiceRadarWebNGWeb.ControlPlaneRuntimeRouter

  require Ash.Query

  @moduletag :web_ng_shared_fixture_db
  @moduletag sandbox: :unboxed

  @account_token "synthetic-addon-policy-token-with-more-than-32-bytes"

  setup do
    previous = Application.get_env(:serviceradar_web_ng, :control_plane_runtime)
    Application.put_env(:serviceradar_web_ng, :control_plane_runtime, token: @account_token)

    addon_id = "cp-policy-addon-#{System.unique_integer([:positive])}"
    other_addon_id = "cp-other-addon-#{System.unique_integer([:positive])}"

    on_exit(fn ->
      if previous,
        do: Application.put_env(:serviceradar_web_ng, :control_plane_runtime, previous),
        else: Application.delete_env(:serviceradar_web_ng, :control_plane_runtime)

      for id <- [addon_id, other_addon_id] do
        ServiceRadar.Repo.query!("DELETE FROM platform.addon_rollouts WHERE addon_id = $1", [id])

        ServiceRadar.Repo.query!("DELETE FROM platform.addon_assignments WHERE addon_id = $1", [
          id
        ])

        ServiceRadar.Repo.query!("DELETE FROM platform.addon_profiles WHERE addon_id = $1", [id])
        ServiceRadar.Repo.query!("DELETE FROM platform.addon_packages WHERE addon_id = $1", [id])
      end
    end)

    {:ok, _} = Application.ensure_all_started(:req)

    listener =
      start_supervised!(
        {Bandit, plug: ControlPlaneRuntimeRouter, scheme: :http, ip: {127, 0, 0, 1}, port: 0}
      )

    {:ok, {_addr, port}} = ThousandIsland.listener_info(listener)
    %{port: port, addon_id: addon_id, other_addon_id: other_addon_id}
  end

  defp create_approved_package!(addon_id, version) do
    AddonPackage
    |> Ash.Changeset.for_create(
      :create,
      %{
        addon_id: addon_id,
        name: "Test #{addon_id}",
        version: version,
        description: "Test add-on",
        kind: :native,
        delivery: :pushed_artifact,
        supervision: :agent_sidecar,
        binary: "serviceradar-addon",
        install_path: "/usr/local/lib/serviceradar/bin",
        capabilities: ["addon.run"],
        config_schema: %{},
        artifacts: %{},
        requires: %{},
        source_type: :first_party,
        source_oci_ref: "registry.carverauto.dev/serviceradar/addon:#{version}",
        source_oci_digest: "sha256:#{String.duplicate("a", 64)}",
        source_release_tag: "v#{version}",
        source_metadata: %{},
        imported_at: DateTime.utc_now(),
        verification_status: "verified"
      },
      actor: system_actor()
    )
    |> Ash.create!()
    |> Ash.Changeset.for_update(
      :approve,
      %{approved_capabilities: ["addon.run"], approved_by: "test"},
      actor: system_actor()
    )
    |> Ash.update!()
  end

  test "PUT/GET update-policy pins assignments and profiles and cancels active auto rollouts",
       ctx do
    actor = system_actor()
    pkg1 = create_approved_package!(ctx.addon_id, "1.0.0")
    pkg2 = create_approved_package!(ctx.addon_id, "1.1.0")
    other_pkg = create_approved_package!(ctx.other_addon_id, "1.0.0")

    assignment =
      AddonAssignment
      |> Ash.Changeset.for_create(
        :create,
        %{
          agent_uid: "agent-#{System.unique_integer([:positive])}",
          addon_package_id: pkg1.id,
          enabled: true,
          update_policy: :track_latest_approved
        },
        actor: actor
      )
      |> Ash.create!()

    other_assignment =
      AddonAssignment
      |> Ash.Changeset.for_create(
        :create,
        %{
          agent_uid: "agent-other-#{System.unique_integer([:positive])}",
          addon_package_id: other_pkg.id,
          enabled: true,
          update_policy: :track_latest_approved
        },
        actor: actor
      )
      |> Ash.create!()

    profile =
      AddonProfile
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Profile #{ctx.addon_id}",
          addon_package_id: pkg1.id,
          target_query: "in:agents",
          params: %{},
          args: [],
          enabled: true,
          update_policy: :track_latest_approved
        },
        actor: actor
      )
      |> Ash.create!()

    rollout =
      AddonRollout
      |> Ash.Changeset.for_create(
        :create,
        %{
          artifact_kind: :native_addon,
          addon_id: ctx.addon_id,
          source_type: :assignment,
          source_id: assignment.id,
          previous_package_id: pkg1.id,
          candidate_package_id: pkg2.id,
          trigger: :track_latest,
          state: :running
        },
        actor: actor
      )
      |> Ash.create!()

    rolling_back =
      AddonRollout
      |> Ash.Changeset.for_create(
        :create,
        %{
          artifact_kind: :native_addon,
          addon_id: ctx.addon_id,
          source_type: :profile,
          source_id: profile.id,
          previous_package_id: pkg1.id,
          candidate_package_id: pkg2.id,
          trigger: :track_latest,
          state: :rolling_back
        },
        actor: actor
      )
      |> Ash.create!()

    headers = [{"x-serviceradar-control-plane-authorization", "Bearer " <> @account_token}]
    url = "http://127.0.0.1:#{ctx.port}/v1/addons/#{ctx.addon_id}/update-policy"

    before_resp = Req.get!(url, headers: headers, retry: false)
    assert before_resp.status == 200
    assert before_resp.body["data"]["active_auto_rollouts"] == 2

    pin_resp =
      Req.put!(url, headers: headers, json: %{"update_policy" => "manual_pin"}, retry: false)

    assert pin_resp.status == 200

    assert %{
             "data" => %{
               "addon_id" => addon_id,
               "update_policy" => "manual_pin",
               "explicit_version_pin" => true,
               "assignments_updated" => 1,
               "profiles_updated" => 1,
               "rollouts_canceled" => 2
             }
           } = pin_resp.body

    assert addon_id == ctx.addon_id

    reloaded_assignment = Ash.get!(AddonAssignment, assignment.id, actor: actor)
    assert reloaded_assignment.update_policy == :manual_pin
    assert reloaded_assignment.explicit_version_pin == true

    reloaded_profile = Ash.get!(AddonProfile, profile.id, actor: actor)
    assert reloaded_profile.update_policy == :manual_pin
    assert reloaded_profile.explicit_version_pin == true

    reloaded_rollout = Ash.get!(AddonRollout, rollout.id, actor: actor)
    assert reloaded_rollout.state == :canceled

    assert Ash.get!(AddonRollout, rolling_back.id, actor: actor).state == :canceled

    untouched_other = Ash.get!(AddonAssignment, other_assignment.id, actor: actor)
    assert untouched_other.update_policy == :track_latest_approved

    get_resp = Req.get!(url, headers: headers, retry: false)
    assert get_resp.status == 200
    assert get_resp.body["data"]["active_auto_rollouts"] == 0

    assignment_id = assignment.id
    profile_id = profile.id

    assert [
             %{
               "id" => ^assignment_id,
               "update_policy" => "manual_pin",
               "explicit_version_pin" => true
             }
           ] = get_resp.body["data"]["assignments"]

    assert [
             %{
               "id" => ^profile_id,
               "update_policy" => "manual_pin",
               "explicit_version_pin" => true
             }
           ] = get_resp.body["data"]["profiles"]

    unpin_resp =
      Req.put!(url,
        headers: headers,
        json: %{"update_policy" => "track_latest_approved"},
        retry: false
      )

    assert unpin_resp.status == 200
    assert unpin_resp.body["data"]["explicit_version_pin"] == false

    restored_assignment = Ash.get!(AddonAssignment, assignment.id, actor: actor)
    assert restored_assignment.update_policy == :track_latest_approved
    assert restored_assignment.explicit_version_pin == false

    restored_profile = Ash.get!(AddonProfile, profile.id, actor: actor)
    assert restored_profile.update_policy == :track_latest_approved
    assert restored_profile.explicit_version_pin == false
  end
end
