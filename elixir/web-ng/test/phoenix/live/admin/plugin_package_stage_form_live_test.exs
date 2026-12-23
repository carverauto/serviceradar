defmodule ServiceRadarWebNGWeb.Admin.PluginPackageStageFormLiveTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import ServiceRadarWebNG.AshTestHelpers, only: [actor_for_user: 1, admin_user_fixture: 0]

  alias ServiceRadarWebNG.Plugins.Packages

  @moduletag :web_ng_shared_fixture_db

  setup %{conn: conn} do
    user = admin_user_fixture()

    %{
      conn: log_in_user(conn, user),
      actor: actor_for_user(user),
      plugin_id: "stage-form-#{System.unique_integer([:positive])}"
    }
  end

  test "stages a plugin that declares a credential profile without optional settings", %{
    conn: conn,
    actor: actor,
    plugin_id: plugin_id
  } do
    {:ok, lv, _html} = live(conn, ~p"/settings/agents/plugins/new")

    submit_manifest(lv, manifest_yaml(plugin_id))

    [package] = Packages.list(%{"plugin_id" => plugin_id}, actor: actor)
    assert_redirect(lv, ~p"/settings/agents/plugins/#{package.id}")

    assert package.status == :staged

    # Stored as written: no defaults the author never declared.
    assert [%{"auth_methods" => [auth_method]}] =
             package.manifest["integrations"]["credential_profiles"]

    refute Map.has_key?(auth_method, "tls_policies")
    refute Map.has_key?(package.manifest["integrations"], "documentation")
  end

  test "names the problem and stages nothing when the manifest is invalid", %{
    conn: conn,
    actor: actor,
    plugin_id: plugin_id
  } do
    {:ok, lv, _html} = live(conn, ~p"/settings/agents/plugins/new")

    html =
      submit_manifest(
        lv,
        String.replace(manifest_yaml(plugin_id), "control: password", "control: hologram")
      )

    assert html =~ "Validation errors"
    assert html =~ "fields[2].control must be one of: text, password, textarea"
    assert Packages.list(%{"plugin_id" => plugin_id}, actor: actor) == []
  end

  test "rejects an explicitly empty tls_policies list and stages nothing", %{
    conn: conn,
    actor: actor,
    plugin_id: plugin_id
  } do
    {:ok, lv, _html} = live(conn, ~p"/settings/agents/plugins/new")

    html =
      submit_manifest(
        lv,
        String.replace(
          manifest_yaml(plugin_id),
          "credential_kind: username_password\n",
          "credential_kind: username_password\n          tls_policies: []\n"
        )
      )

    assert html =~ "Validation errors"
    assert html =~ "tls_policies must be a non-empty list"
    assert Packages.list(%{"plugin_id" => plugin_id}, actor: actor) == []
  end

  defp submit_manifest(lv, yaml) do
    lv
    |> form("form[phx-submit='create_package']", create: %{manifest_yaml: yaml})
    |> render_submit()
  end

  defp manifest_yaml(plugin_id) do
    """
    id: #{plugin_id}
    name: Stage Form Plugin
    version: 1.0.0
    entrypoint: run_check
    runtime: wasi-preview1
    outputs: serviceradar.plugin_result.v1
    capabilities:
      - get_config
    resources:
      requested_cpu_ms: 1000
      requested_memory_mb: 64
    integrations:
      credential_profiles:
        - provider: #{plugin_id}
          label: Stage form devices
          description: Devices that need a login.
          supports_rules: true
          auth_methods:
            - id: username_password
              label: Username and password
              credential_kind: username_password
              fields:
                - id: username
                  label: Username
                  control: text
                  required: true
                  secret: false
                  public: true
                - id: password
                  label: Password
                  control: password
                  required: true
                  secret: true
                  public: false
              payload:
                format: scalar
                field: password
                username_field: username
          purposes:
            - device_inventory
          scope_types:
            - agent
          rule_defaults:
            auth_method: username_password
            purposes:
              - device_inventory
            target_query: "in:devices vendor:example"
            scope_type: agent
            tls_policy: verify
          provisioning:
            mode: target_policy
            consumers:
              - purpose: device_inventory
                plugin_id: #{plugin_id}
                auth_methods:
                  - username_password
                constraints: {}
                grant:
                  grant_type: stage_form
                  resolution_location: control_plane
                  ttl_seconds: 300
                params:
                  password_secret_ref:
                    $source: secret_ref
    """
  end
end
