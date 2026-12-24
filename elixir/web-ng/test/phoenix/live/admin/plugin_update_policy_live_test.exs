defmodule ServiceRadarWebNGWeb.Admin.PluginUpdatePolicyLiveTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import ServiceRadarWebNG.AshTestHelpers, only: [admin_user_fixture: 0, system_actor: 0]

  alias ServiceRadar.Plugins.AddonRollout
  alias ServiceRadar.Plugins.Plugin
  alias ServiceRadar.Plugins.PluginAssignment
  alias ServiceRadar.Plugins.PluginPackage
  alias ServiceRadar.Plugins.PluginTargetPolicy
  alias ServiceRadar.Repo
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Plugins.PluginUpdatePolicies

  @moduletag :web_ng_shared_fixture_db

  setup %{conn: conn} do
    # The page checks for the package blob; answer from memory.
    store = :"plugin_update_policy_store_#{System.unique_integer([:positive])}"
    {:ok, _store} = ServiceRadarWebNG.PluginStorageTestClient.start_link(store)
    original = Application.fetch_env(:serviceradar_web_ng, :plugin_storage)

    Application.put_env(:serviceradar_web_ng, :plugin_storage,
      backend: :jetstream,
      jetstream_client: ServiceRadarWebNG.PluginStorageTestClient,
      test_store: store,
      signing_secret: "test-secret"
    )

    on_exit(fn ->
      case original do
        {:ok, value} -> Application.put_env(:serviceradar_web_ng, :plugin_storage, value)
        :error -> Application.delete_env(:serviceradar_web_ng, :plugin_storage)
      end
    end)

    plugin_id = "example-update-policy-#{System.unique_integer([:positive])}"

    Plugin
    |> Ash.Changeset.for_create(:create, %{plugin_id: plugin_id, name: "Example check"})
    |> Ash.create!(actor: system_actor())

    user = admin_user_fixture()

    %{
      conn: log_in_user(conn, user),
      scope: Scope.for_user(user),
      current: package!(plugin_id, "1.0.0"),
      candidate: package!(plugin_id, "1.1.0")
    }
  end

  test "an operator pins a manual assignment, which stops its running update", %{conn: conn} = ctx do
    assignment = assignment!(ctx.current, "manual", nil)
    rollout = running_rollout!(ctx, assignment)

    {:ok, lv, _html} = live(conn, ~p"/settings/agents/plugins/#{ctx.current.id}")
    assert has_element?(lv, "#assignment-update-policy-#{assignment.id}", "automatic updates")

    html = lv |> element("#set-update-policy-#{assignment.id}", "Pin") |> render_click()

    assert html =~ "Update policy changed."
    assert has_element?(lv, "#assignment-update-policy-#{assignment.id}", "Not updating to 1.1.0")
    assert %{update_policy: :pinned, update_policy_source: :operator} = reload(assignment)
    assert %{state: :canceled} = reload(rollout)

    lv |> element("#set-update-policy-#{assignment.id}", "Enable auto-update") |> render_click()
    assert %{update_policy: :track_latest_approved, update_policy_source: :operator} = reload(assignment)
  end

  test "the control on a target policy's assignment changes the policy", %{conn: conn} = ctx do
    policy =
      PluginTargetPolicy
      |> Ash.Changeset.for_create(:create, %{
        name: "Example update policy #{ctx.current.plugin_id}",
        plugin_package_id: ctx.current.id,
        update_policy: :pinned
      })
      |> Ash.create!(actor: system_actor())

    assignment = assignment!(ctx.current, "policy", policy.id)

    {:ok, lv, _html} = live(conn, ~p"/settings/agents/plugins/#{ctx.current.id}")
    assert has_element?(lv, "#assignment-update-policy-#{assignment.id}", "set by policy #{policy.name}")

    lv |> element("#set-update-policy-#{assignment.id}", "Enable auto-update") |> render_click()

    assert %{update_policy: :track_latest_approved, update_policy_source: :operator} = reload(policy)
    assert has_element?(lv, "#assignment-update-policy-#{assignment.id}", "automatic updates")
  end

  test "reviewing a version updates why an assignment is not updating", %{conn: conn} = ctx do
    assignment = assignment!(ctx.current, "manual", nil)

    Repo.query!(
      "UPDATE platform.plugin_assignments SET update_policy = 'pinned' WHERE id = $1::text::uuid",
      [assignment.id]
    )

    {:ok, lv, _html} = live(conn, ~p"/settings/agents/plugins/#{ctx.candidate.id}")
    assert has_element?(lv, "#assignment-update-policy-#{assignment.id}", "Not updating to 1.1.0")

    lv |> element("button[phx-click='revoke_package']") |> render_click()

    assert has_element?(lv, "#assignment-update-policy-#{assignment.id}", "version pinned")
    refute has_element?(lv, "#assignment-update-policy-#{assignment.id}", "Not updating to 1.1.0")
  end

  test "the row of a policy-owned assignment cannot be given a policy of its own", ctx do
    rule_owned = assignment!(ctx.current, "policy", "network-credential-rule:example-rule:inventory")

    assert {:error, :policy_owned_assignment} =
             PluginUpdatePolicies.set("assignment", rule_owned.id, "pinned", ctx.scope)
  end

  defp package!(plugin_id, version) do
    PluginPackage
    |> Ash.Changeset.for_create(:create, %{
      plugin_id: plugin_id,
      name: "Example check",
      version: version,
      entrypoint: "run_check",
      runtime: "wasi-preview1",
      outputs: "serviceradar.plugin_result.v1",
      manifest: %{
        "id" => plugin_id,
        "name" => "Example check",
        "version" => version,
        "entrypoint" => "run_check",
        "runtime" => "wasi-preview1",
        "outputs" => "serviceradar.plugin_result.v1",
        "capabilities" => ["get_config"],
        "resources" => %{"requested_cpu_ms" => 1000, "requested_memory_mb" => 64}
      },
      config_schema: %{},
      display_contract: %{},
      signature: %{},
      source_type: :upload,
      content_hash: "sha256:#{plugin_id}-#{version}"
    })
    |> Ash.create!(actor: system_actor())
    |> Ash.Changeset.for_update(:approve, %{approved_by: "example-reviewer"})
    |> Ash.update!(actor: system_actor())
  end

  # Inserted directly: the page only needs the row, not a connected agent.
  defp assignment!(package, source, policy_id) do
    id = Ecto.UUID.generate()

    Repo.query!(
      """
      INSERT INTO platform.plugin_assignments
        (id, agent_uid, partition_id, plugin_id, plugin_package_id, source, source_key, policy_id,
         enabled, update_policy)
      VALUES ($1::text::uuid, $2, 'default', $3, $4::text::uuid, $5, $6, $7, true, 'track_latest_approved')
      """,
      [id, "agent-#{id}", package.plugin_id, package.id, source, "example-#{id}", policy_id]
    )

    Ash.get!(PluginAssignment, id, actor: system_actor())
  end

  defp running_rollout!(ctx, assignment) do
    AddonRollout
    |> Ash.Changeset.for_create(:create, %{
      artifact_kind: :wasm_plugin,
      addon_id: ctx.current.plugin_id,
      source_type: :assignment,
      source_id: assignment.id,
      previous_plugin_package_id: ctx.current.id,
      candidate_plugin_package_id: ctx.candidate.id,
      trigger: :track_latest,
      state: :running
    })
    |> Ash.create!(actor: system_actor())
  end

  defp reload(%resource{id: id}), do: Ash.get!(resource, id, actor: system_actor())
end
