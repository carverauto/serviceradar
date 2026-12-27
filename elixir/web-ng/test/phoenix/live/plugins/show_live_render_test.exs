defmodule ServiceRadarWebNGWeb.Plugins.ShowLiveRenderTest do
  @moduledoc false

  # Regression test for https://github.com/carverauto/serviceradar/issues/338:
  # viewing a plugin package whose manifest carries integrations
  # credential profiles (an api_token and an ssh_private_key auth method with
  # ssh_host_key_policies) crashed the detail view because the details
  # component read @current_scope without receiving it.
  #
  # Renders ShowLive.render/1 directly with a fabricated package so the test runs
  # in the database-free tier. Fails with KeyError :current_scope without the
  # fix, passes with it.

  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ServiceRadar.Plugins.PluginPackage
  alias ServiceRadarWebNG.Plugins.CredentialCoverage
  alias ServiceRadarWebNGWeb.Plugins.Components
  alias ServiceRadarWebNGWeb.Plugins.ShowLive

  @moduletag :unit
  @moduletag :db_free

  # Compact manifest with the salient shape from the issue: one credential
  # profile offering an api_token method and an ssh_private_key method that
  # carries ssh_host_key_policies.
  @manifest %{
    "id" => "example-inventory",
    "description" => "Collects synthetic inventory for rendering tests",
    "entrypoint" => "run_check",
    "integrations" => %{
      "credential_profiles" => [
        %{
          "provider" => "example",
          "label" => "Example inventory service",
          "default" => true,
          "auth_methods" => [
            %{
              "id" => "example_api_token",
              "label" => "API token",
              "credential_kind" => "api_token",
              "fields" => [
                %{
                  "id" => "access_token",
                  "label" => "Access token",
                  "control" => "password",
                  "required" => true,
                  "secret" => true,
                  "public" => false
                }
              ],
              "payload" => %{"format" => "json"}
            },
            %{
              "id" => "ssh_private_key",
              "label" => "SSH private key",
              "credential_kind" => "ssh_private_key",
              "ssh_host_key_policies" => ["known_hosts"],
              "fields" => [
                %{
                  "id" => "username",
                  "label" => "Username",
                  "control" => "text",
                  "required" => true,
                  "secret" => false,
                  "public" => true
                },
                %{
                  "id" => "private_key",
                  "label" => "Private key",
                  "control" => "textarea",
                  "required" => true,
                  "secret" => true,
                  "public" => false
                }
              ],
              "payload" => %{"format" => "json", "username_field" => "username"}
            }
          ]
        }
      ]
    }
  }

  @config_schema %{
    "type" => "object",
    "properties" => %{
      "timeout_ms" => %{"type" => "integer", "title" => "Timeout", "default" => 30_000},
      "include_guests" => %{"type" => "boolean", "title" => "Include guests", "default" => true}
    }
  }

  setup do
    ensure_endpoint_started()
    :ok
  end

  test "renders the package detail for a manifest with api_token and ssh_private_key methods" do
    package = package_fixture()
    assigns = assigns_fixture(package)

    html =
      assigns
      |> ShowLive.render()
      |> rendered_to_string()

    assert html =~ "Example Inventory"
    assert html =~ "example-inventory"
    assert html =~ "Version 2.3.4"
    # Manifest JSON (HTML-escaped) carries both auth methods.
    assert html =~ "example_api_token"
    assert html =~ "ssh_private_key"
    assert html =~ "ssh_host_key_policies"
    # Display contract key, config schema, and read-only detail sections render.
    assert html =~ "com.example.inventory.display@1.0.0"
    assert html =~ "Timeout"
    refute html =~ "Upload Wasm Blob"
    assert html =~ "Wasm Package Requests"
    assert html =~ "Version History"
    assert html =~ "Assign to Agent"
    # The crashed sites render user timezone-aware timestamps.
    assert html =~ "Etc/UTC"
  end

  test "package review shows a verification only for a source the server verifies" do
    imported = %{package_fixture() | gpg_key_id: "example-key"}
    uploaded = %{imported | source_type: :upload}

    imported_html = imported |> assigns_fixture() |> ShowLive.render() |> rendered_to_string()
    uploaded_html = uploaded |> assigns_fixture() |> ShowLive.render() |> rendered_to_string()

    verified_at_id = "admin-plugin-package-#{imported.id}-gpg-verified-at"

    assert imported_html =~ verified_at_id
    assert imported_html =~ "example-key"

    refute uploaded_html =~ verified_at_id
    refute uploaded_html =~ "example-key"
    assert uploaded_html =~ "Not verified"
  end

  test "package review highlights target page access as sensitive" do
    manifest = Map.put(@manifest, "capabilities", ["get_config", "get_target_page"])
    package = %{package_fixture() | manifest: manifest, status: :staged, approved_at: nil}

    warnings =
      package
      |> assigns_fixture()
      |> ShowLive.render()
      |> rendered_to_string()
      |> LazyHTML.from_document()
      |> LazyHTML.query(".sr-ui-badge-warning")

    assert LazyHTML.text(warnings) =~ "get_target_page"
    refute LazyHTML.text(warnings) =~ "get_config"
    target = Enum.find(warnings, &(LazyHTML.text(&1) =~ "get_target_page"))
    assert [title] = LazyHTML.attribute(target, "title")
    assert title =~ "assigned targets"
    refute title =~ "network egress"
  end

  test "viewer details omit upload controls and upload credentials" do
    package = %{package_fixture() | status: :staged, approved_at: nil}

    assigns =
      package
      |> assigns_fixture()
      |> Map.merge(%{
        can_stage_plugins: false,
        upload_url: "https://example.invalid/api/plugin-packages/package-id/blob",
        upload_token: "synthetic-upload-token"
      })

    html =
      assigns
      |> ShowLive.render()
      |> rendered_to_string()

    refute html =~ "Upload Wasm Blob"
    refute html =~ "synthetic-upload-token"
    refute html =~ "https://example.invalid/api/plugin-packages/package-id/blob"
    assert html =~ "Download token"

    stager_html =
      assigns
      |> Map.put(:can_stage_plugins, true)
      |> ShowLive.render()
      |> rendered_to_string()

    assert stager_html =~ "Upload Wasm Blob"
    assert stager_html =~ "synthetic-upload-token"
  end

  test "highlights emit_inventory_batch as a sensitive capability during package review" do
    manifest =
      Map.put(@manifest, "capabilities", [
        "get_config",
        "submit_result",
        "emit_inventory_batch"
      ])

    package = %{package_fixture() | status: :staged, approved_at: nil, manifest: manifest}

    html =
      package
      |> assigns_fixture()
      |> ShowLive.render()
      |> rendered_to_string()

    assert html =~ "emit_inventory_batch"
    assert html =~ "Sensitive capabilities (network egress or streaming inventory emission)"
  end

  test "plugin ids that differ only in punctuation get distinct DOM id segments" do
    assert Components.dom_id_segment("snmp.if") == "snmp-2eif"
    assert Components.dom_id_segment("snmp-if") == "snmp-2dif"
    assert Components.dom_id_segment("snmp_if") == "snmp_if"
  end

  test "declarative-check-runner hides manual assignment form and links to Solution Packs & Declarative Checks" do
    package = %{
      package_fixture()
      | plugin_id: "io.serviceradar.declarative-check-runner",
        name: "Declarative Check Runner",
        config_schema: %{
          "type" => "object",
          "properties" => %{
            "check_id" => %{"type" => "string", "title" => "check_id"},
            "nodes" => %{"type" => "array", "title" => "nodes"},
            "edges" => %{"type" => "array", "title" => "edges"}
          }
        }
    }

    html =
      package
      |> assigns_fixture()
      |> ShowLive.render()
      |> rendered_to_string()

    assert html =~ ~s(id="declarative-check-managed-banner")
    assert html =~ "Managed automatically by Solution Packs"
    assert html =~ ~s(href="/catalog")
    assert html =~ ~s(href="/settings/declarative-checks")
    assert html =~ ~s(href="/websites")
    assert html =~ "https://docs.serviceradar.cloud/docs/solution-packs"
    refute html =~ ~s(phx-submit="create_assignment")
  end

  defp package_fixture do
    now = ~U[2024-01-02 03:04:05Z]

    struct(PluginPackage,
      id: "00000000-0000-4000-8000-000000000042",
      plugin_id: "example-inventory",
      name: "Example Inventory",
      version: "2.3.4",
      description: "Collects synthetic inventory for rendering tests",
      entrypoint: "run_check",
      runtime: "wasi-preview1",
      outputs: "serviceradar.plugin_result.v1",
      manifest: @manifest,
      config_schema: @config_schema,
      display_contract: %{},
      display_contracts: %{
        "com.example.inventory.display@1.0.0" => %{
          "surface" => "signal",
          "schema_id" => "com.example.inventory"
        }
      },
      signal_schemas: [],
      producer_schedules: [],
      alert_rules: [],
      snmp_requirements: [],
      status: :approved,
      source_type: :first_party,
      approved_capabilities: [],
      approved_permissions: %{},
      approved_resources: %{},
      content_hash: "abc123",
      signature: %{},
      gpg_key_id: nil,
      # A verified package exercises the GPG user_time branch too.
      gpg_verified_at: now,
      verification_status: "verified",
      source_release_tag: "v1.2.3",
      source_oci_ref: "example",
      source_oci_digest: "sha256:abc",
      source_bundle_digest: "sha256:def",
      wasm_object_key: nil,
      inserted_at: now,
      updated_at: now,
      approved_at: now
    )
  end

  defp assigns_fixture(package) do
    scope = %{user: %{email: "probe@example.com", role: :admin, timezone: "Etc/UTC"}}

    %{
      flash: %{},
      current_scope: scope,
      current_path: "/settings/agents/plugins/#{package.id}",
      plugins_base_path: "/settings/agents/plugins",
      settings_active_view: nil,
      settings_active_category: nil,
      settings_breadcrumbs: [],
      settings_nav_tree: %{categories: [], groups: []},
      settings_palette: [],
      settings_stats: [],
      page_title: "Plugins",
      can_stage_plugins: true,
      can_approve_plugins: true,
      can_assign_plugins: true,
      can_reconcile_credential_rules: true,
      selected_package: package,
      review_form: %{
        "approved_capabilities" => "",
        "approved_permissions" => "",
        "approved_resources" => ""
      },
      assignment_form: %{
        "agent_uid" => "",
        "interval_seconds" => "60",
        "timeout_seconds" => "10",
        "params" => "",
        "params_raw" => "",
        "permissions_override" => "",
        "resources_override" => ""
      },
      assignments: [],
      update_policies: %{},
      authenticated_partition_preview: nil,
      recovery_confirmation: nil,
      policy_recovery_polls: %{},
      credential_fields: CredentialCoverage.materialized_fields(package.config_schema),
      credential_coverage: nil,
      assignment_coverage: %{},
      versions: [package],
      agents: [],
      verification_policy: %{require_gpg_for_github: false, allow_unsigned_uploads: true},
      upload_url: nil,
      upload_token: nil,
      upload_expires_at: nil,
      download_url: nil,
      download_token: nil,
      download_expires_at: nil,
      blob_present: nil,
      upload_errors: [],
      uploads: %{
        wasm_blob:
          struct(Phoenix.LiveView.UploadConfig,
            ref: "phx-test",
            name: "wasm_blob",
            accept: ".wasm",
            entries: [],
            auto_upload?: false,
            max_entries: 1
          )
      }
    }
  end

  defp ensure_endpoint_started do
    case ServiceRadarWebNGWeb.Endpoint.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end
  end
end
