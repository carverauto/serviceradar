defmodule ServiceRadarWebNGWeb.Settings.AgentsReleasesLiveTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  import Ash.Expr
  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest

  alias ServiceRadar.AgentTracker
  alias ServiceRadar.Edge.AgentRelease
  alias ServiceRadar.Edge.AgentReleaseManager
  alias ServiceRadar.Edge.AgentReleaseRollout
  alias ServiceRadar.Edge.AgentReleaseTarget
  alias ServiceRadar.Edge.ReleaseManifestValidator
  alias ServiceRadar.Infrastructure.Agent
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.AccountsFixtures
  alias ServiceRadarWebNG.ReleaseSourceCache

  require Ash.Query

  @moduletag :web_ng_shared_fixture_db

  @release_public_key "ot8W1BsqSvXV7KEjLL+RkQz106lzcIJNCY91OXSqBpk="
  @release_private_key "kRqU4UnTUPjychwJGH4ZdsuijaxuGUNFPezyY+iSnBY="

  defmodule ReleaseImportClient do
    @moduledoc false
    @release_private_key "kRqU4UnTUPjychwJGH4ZdsuijaxuGUNFPezyY+iSnBY="

    def get(url, _opts) do
      cond do
        String.contains?(url, "api.github.com/repos/carverauto/serviceradar/releases?per_page=") ->
          {:ok,
           %Req.Response{
             status: 200,
             body: recent_releases()
           }}

        String.contains?(url, "api.github.com/repos/carverauto/serviceradar/releases/tags/v7.0.0") ->
          {:ok,
           %Req.Response{
             status: 200,
             body: %{
               "tag_name" => "v7.0.0",
               "name" => "ServiceRadar 7.0.0",
               "body" => "Imported release notes",
               "html_url" => "https://github.com/carverauto/serviceradar/releases/tag/v7.0.0",
               "assets" => [
                 %{
                   "name" => "serviceradar-agent-release-manifest.json",
                   "browser_download_url" =>
                     "https://github.com/carverauto/serviceradar/releases/download/v7.0.0/manifest.json"
                 },
                 %{
                   "name" => "serviceradar-agent-release-manifest.sig",
                   "browser_download_url" =>
                     "https://github.com/carverauto/serviceradar/releases/download/v7.0.0/manifest.sig"
                 }
               ]
             }
           }}

        String.ends_with?(url, "/manifest.json") ->
          manifest = release_manifest("7.0.0")
          {:ok, %Req.Response{status: 200, body: Jason.encode!(manifest)}}

        String.ends_with?(url, "/manifest.sig") ->
          {:ok,
           %Req.Response{
             status: 200,
             body: "7.0.0" |> release_manifest() |> sign_manifest() |> Kernel.<>("\n")
           }}

        true ->
          {:ok, %Req.Response{status: 404, body: ""}}
      end
    end

    defp release_manifest(version) do
      %{
        "version" => version,
        "artifacts" => [
          %{
            "os" => "linux",
            "arch" => "amd64",
            "format" => "tar.gz",
            "entrypoint" => "serviceradar-agent",
            "url" => "https://1.1.1.1/releases/download/v#{version}/serviceradar-agent-linux-amd64.tar.gz",
            "sha256" => String.duplicate("a", 64)
          }
        ]
      }
    end

    defp recent_releases do
      [
        release_summary(
          "netprobe-v0.2.9",
          "Native add-on netprobe 0.2.9",
          "Add-on only release",
          addon?: true
        ),
        release_summary(
          "endpoint-inventory-v0.1.1",
          "Native add-on endpoint inventory 0.1.1",
          "Add-on only release",
          addon?: true
        ),
        release_summary("v7.0.0", "ServiceRadar 7.0.0", "Imported release notes"),
        release_summary("v6.9.9", "ServiceRadar 6.9.9", "Missing manifest", manifest?: false)
        | Enum.map(
            ~w(v6.9.8 v6.9.7 v6.9.6 v6.9.5 v6.9.4 v6.9.3 v6.9.2 v6.9.1 v6.9.0 v6.8.9),
            fn tag ->
              release_summary(
                tag,
                "ServiceRadar #{String.trim_leading(tag, "v")}",
                "Patch release"
              )
            end
          )
      ]
    end

    defp release_summary(tag, name, body, opts \\ []) do
      assets =
        if Keyword.get(opts, :addon?, false) do
          [
            release_asset(tag, "serviceradar-native-addon-index.json", "native-addons.json"),
            release_asset(tag, "serviceradar-native-addon-index.sig", "native-addons.sig")
          ]
        else
          Enum.reject(
            [
              Keyword.get(opts, :manifest?, true) &&
                release_asset(tag, "serviceradar-agent-release-manifest.json", "manifest.json"),
              Keyword.get(opts, :signature?, true) &&
                release_asset(tag, "serviceradar-agent-release-manifest.sig", "manifest.sig")
            ],
            &(&1 in [nil, false])
          )
        end

      %{
        "tag_name" => tag,
        "name" => name,
        "body" => body,
        "html_url" => "https://github.com/carverauto/serviceradar/releases/tag/#{tag}",
        "published_at" => "2026-03-28T20:00:00Z",
        "assets" => assets
      }
    end

    defp release_asset(tag, name, file_name) do
      %{
        "name" => name,
        "browser_download_url" => "https://github.com/carverauto/serviceradar/releases/download/#{tag}/#{file_name}"
      }
    end

    defp sign_manifest(manifest) do
      {:ok, payload} = ReleaseManifestValidator.canonical_json(manifest)
      private_key = Base.decode64!(@release_private_key)

      :eddsa
      |> :crypto.sign(:none, payload, [private_key, :ed25519])
      |> Base.encode64()
    end
  end

  defmodule ReleaseArtifactMirrorStub do
    @moduledoc false

    def prepare_publish_attrs(attrs), do: {:ok, attrs}
  end

  # Holds the mirror step open until the test answers, so the in-flight page
  # state can be observed. The test registers itself under this module's name.
  defmodule BlockingReleaseArtifactMirror do
    @moduledoc false

    def prepare_publish_attrs(_attrs) do
      send(__MODULE__, {:release_mirror_started, self()})

      receive do
        {:release_mirror_reply, reply} -> reply
      end
    end
  end

  setup :register_and_log_in_admin_user

  setup_all do
    previous = Application.get_env(:serviceradar_core, :agent_release_public_key)
    Application.put_env(:serviceradar_core, :agent_release_public_key, @release_public_key)

    on_exit(fn ->
      if is_nil(previous) do
        Application.delete_env(:serviceradar_core, :agent_release_public_key)
      else
        Application.put_env(:serviceradar_core, :agent_release_public_key, previous)
      end
    end)

    :ok
  end

  setup do
    original_client = Application.get_env(:serviceradar_web_ng, :agent_release_import_http_client)

    original_rdp_enabled =
      Application.get_env(:serviceradar_core, :remote_access_desktop_rdp_enabled)

    original_mirror =
      Application.get_env(:serviceradar_core, :agent_release_artifact_mirror_module)

    Application.put_env(
      :serviceradar_web_ng,
      :agent_release_import_http_client,
      ReleaseImportClient
    )

    Application.put_env(
      :serviceradar_core,
      :agent_release_artifact_mirror_module,
      ReleaseArtifactMirrorStub
    )

    on_exit(fn ->
      if is_nil(original_client) do
        Application.delete_env(:serviceradar_web_ng, :agent_release_import_http_client)
      else
        Application.put_env(
          :serviceradar_web_ng,
          :agent_release_import_http_client,
          original_client
        )
      end

      if is_nil(original_mirror) do
        Application.delete_env(:serviceradar_core, :agent_release_artifact_mirror_module)
      else
        Application.put_env(
          :serviceradar_core,
          :agent_release_artifact_mirror_module,
          original_mirror
        )
      end

      restore_core_env(:remote_access_desktop_rdp_enabled, original_rdp_enabled)
    end)

    :ok
  end

  test "renders releases settings page", %{conn: conn} do
    {:ok, _lv, html} = live(conn, ~p"/settings/agents/releases")

    assert html =~ "Agent Releases"
    assert html =~ "Publish Release"
    assert html =~ "Create Rollout"
    assert html =~ "https://github.com/carverauto/serviceradar"
    refute html =~ "Release Provider"
  end

  test "prefills the rollout form from agent inventory handoff params", %{
    conn: conn,
    scope: scope
  } do
    # The newer release would be the default; the handoff must select 4.2.0.
    for version <- ["4.2.0", "4.3.0"] do
      {:ok, _release} =
        AgentReleaseManager.publish_release(
          %{
            version: version,
            signature: sign_manifest(release_manifest(version)),
            manifest: release_manifest(version)
          },
          scope: scope
        )
    end

    params = %{
      "version" => "4.2.0",
      "cohort" => "custom",
      "agent_ids" => "agent-a\nagent-b",
      "notes" => "Imported from /agents inventory view",
      "source" => "agents"
    }

    {:ok, lv, html} = live(conn, ~p"/settings/agents/releases?#{params}")

    assert html =~ "Prefilled 2 visible agents from the inventory view."
    assert has_element?(lv, "#rollout_version option[value='4.2.0'][selected]")
    assert html =~ "agent-a"
    assert html =~ "agent-b"
    assert html =~ "Imported from /agents inventory view"
  end

  test "prefills the rollout form from selected inventory agents", %{conn: conn} do
    params = %{
      "version" => "4.2.1",
      "cohort" => "custom",
      "agent_ids" => "agent-a\nagent-b\nagent-c",
      "notes" => "Imported from selected /agents rows",
      "source" => "agents_selection"
    }

    {:ok, _lv, html} = live(conn, ~p"/settings/agents/releases?#{params}")

    assert html =~ "Prefilled 3 selected agents from the inventory view."
    assert html =~ "Imported from selected /agents rows"
  end

  test "publishes a release from the UI", %{conn: conn, scope: scope} do
    version = "2.0.#{System.unique_integer([:positive])}"
    manifest = release_manifest(version)
    signature = sign_manifest(manifest)

    {:ok, lv, _html} = live(conn, ~p"/settings/agents/releases")

    lv
    |> form("#publish-release-form", %{
      "release" => %{
        "version" => version,
        "signature" => signature,
        "artifact_url" => "https://1.1.1.1/releases/download/v#{version}/serviceradar-agent.tar.gz",
        "artifact_sha256" => String.duplicate("a", 64),
        "artifact_format" => "tar.gz",
        "entrypoint" => "serviceradar-agent",
        "os" => "linux",
        "arch" => "amd64",
        "release_notes" => "Release #{version}"
      }
    })
    |> render_submit()

    assert render_async(lv) =~ "Published agent release #{version}"
    assert has_element?(lv, "td", version)
    assert render(lv) =~ "linux/amd64"

    release =
      AgentRelease
      |> Ash.Query.for_read(:by_version, %{version: version})
      |> Ash.read_one!(scope: scope)

    assert release.version == version
    assert release.signature == signature
  end

  test "imports and publishes a release from a repository release", %{conn: conn, scope: scope} do
    Application.put_env(
      :serviceradar_web_ng,
      :agent_release_import_http_client,
      ReleaseImportClient
    )

    {:ok, lv, _html} = live(conn, ~p"/settings/agents/releases")

    lv
    |> form("#import-release-form", %{
      "release_import" => %{
        "repo_url" => "https://github.com/carverauto/serviceradar",
        "release_tag" => "v7.0.0",
        "manifest_asset_name" => "serviceradar-agent-release-manifest.json",
        "signature_asset_name" => "serviceradar-agent-release-manifest.sig"
      }
    })
    |> render_submit()

    assert render_async(lv) =~ "Imported and published agent release 7.0.0 from GitHub Releases"
    assert render(lv) =~ "GitHub Releases"
    assert render(lv) =~ "carverauto/serviceradar"

    release =
      AgentRelease
      |> Ash.Query.for_read(:by_version, %{version: "7.0.0"})
      |> Ash.read_one!(scope: scope)

    assert release.release_notes == "Imported release notes"
    assert get_in(release.metadata, ["source", "provider"]) == "github"
    assert get_in(release.metadata, ["source", "release_tag"]) == "v7.0.0"
  end

  test "loads recent repository releases automatically and disables missing-asset imports", %{
    conn: conn
  } do
    Application.put_env(
      :serviceradar_web_ng,
      :agent_release_import_http_client,
      ReleaseImportClient
    )

    {:ok, lv, _html} = live(conn, ~p"/settings/agents/releases")
    html = render_async(lv)

    assert html =~ "Recent Repository Releases"
    assert html =~ "latest 5 agent releases"
    assert html =~ "v7.0.0"
    assert html =~ "v6.9.9"
    assert html =~ "v6.9.6"
    refute html =~ "netprobe-v0.2.9"
    refute html =~ "endpoint-inventory-v0.1.1"
    refute html =~ "v6.9.5"
    refute html =~ "v6.8.9"
    refute html =~ "Showing 1-"
    refute has_element?(lv, "#repo-release-next-page")
    assert has_element?(lv, "button[phx-value-release_tag='v7.0.0']:not([disabled])")
    assert has_element?(lv, "button[phx-value-release_tag='v6.9.9'][disabled]")
  end

  defmodule CountingReleaseImportClient do
    @moduledoc false

    def get(url, opts) do
      if String.contains?(url, "/releases?per_page=") do
        send(__MODULE__, {:recent_releases_requested, url})
      end

      ReleaseImportClient.get(url, opts)
    end
  end

  test "disconnected SSR skips GitHub fetches and connected refreshes do not re-fetch recent releases",
       %{conn: conn} do
    ReleaseSourceCache.init()
    ReleaseSourceCache.clear()

    on_exit(fn ->
      ReleaseSourceCache.clear()
    end)

    Process.register(self(), CountingReleaseImportClient)

    Application.put_env(
      :serviceradar_web_ng,
      :agent_release_import_http_client,
      CountingReleaseImportClient
    )

    # Disconnected GET renders cleanly without hitting GitHub or flashing empty state.
    conn_resp = get(conn, ~p"/settings/agents/releases")
    ssr_html = html_response(conn_resp, 200)
    assert ssr_html =~ "Agent Releases"
    assert ssr_html =~ "Loading recent releases from GitHub…"
    refute ssr_html =~ "No recent releases were returned for this repository."
    refute_received {:recent_releases_requested, _}

    # Connected mount fetches GitHub releases once asynchronously.
    {:ok, lv, _html} = live(conn_resp)
    assert_receive {:recent_releases_requested, _}
    assert render_async(lv) =~ "v7.0.0"

    # Debounced refresh ticks (PubSub/poll) must not hit GitHub again.
    send(lv.pid, :refresh_releases_page)
    _ = render(lv)
    refute_received {:recent_releases_requested, _}

    # Typing a specific release tag does not change the repo source key.
    lv
    |> form("#import-release-form", %{
      "release_import" => %{
        "release_tag" => "v7.0.0"
      }
    })
    |> render_change()

    refute_received {:recent_releases_requested, _}

    # Explicit Refresh button bypasses the cache and re-fetches from GitHub.
    lv
    |> element("button[phx-click='refresh']")
    |> render_click()

    assert_receive {:recent_releases_requested, _}
    assert render_async(lv) =~ "v7.0.0"
  end

  test "published releases list is capped to the latest five", %{conn: conn, scope: scope} do
    base_time = ~U[2026-05-17 00:00:00Z]

    for index <- 0..6 do
      version = "8.0.#{index}"
      manifest = release_manifest(version)

      {:ok, _release} =
        AgentReleaseManager.publish_release(
          %{
            version: version,
            signature: sign_manifest(manifest),
            manifest: manifest,
            published_at: DateTime.shift(base_time, second: index)
          },
          scope: scope
        )
    end

    {:ok, _lv, html} = live(conn, ~p"/settings/agents/releases")

    assert html =~ "8.0.6"
    assert html =~ "8.0.5"
    assert html =~ "8.0.4"
    assert html =~ "8.0.3"
    assert html =~ "8.0.2"
    refute html =~ "8.0.1"
    refute html =~ "8.0.0"
  end

  @tag :web_ng_shared_fixture_db
  test "release notes show the chosen release's full safe Markdown without changing rollout", %{
    conn: conn,
    scope: scope
  } do
    notes = """
    ## Synthetic improvements

    - **Faster** discovery with *clearer* status
    - Read the [guide](https://example.com/guide)

    Use `status` to inspect progress.

    ```text
    synthetic command output
    ```

    [Unsafe link](javascript:alert(1))
    <script>alert('unsafe')</script>

    #{String.duplicate("Additional synthetic detail. ", 80)}

    Final synthetic note.
    """

    releases =
      for {version, content} <- [{"9.3.1", notes}, {"9.3.2", "Other release notes"}] do
        manifest = release_manifest(version)

        {:ok, release} =
          AgentReleaseManager.publish_release(
            %{
              version: version,
              release_notes: content,
              signature: sign_manifest(manifest),
              manifest: manifest
            },
            scope: scope
          )

        release
      end

    [release, other] = releases
    {:ok, lv, _html} = live(conn, ~p"/settings/agents/releases")
    lv |> element("#use-release-9-3-2") |> render_click()
    assert has_element?(lv, "#rollout_version option[value='9.3.2'][selected]")

    lv |> element("#release-notes-#{release.id}") |> render_click()

    assert has_element?(lv, "#release-notes-modal[aria-labelledby='release-notes-modal-title']")
    assert has_element?(lv, "#release-notes-modal-title", "9.3.1")
    assert has_element?(lv, "#release-notes-content h2", "Synthetic improvements")
    assert has_element?(lv, "#release-notes-content li strong", "Faster")
    assert has_element?(lv, "#release-notes-content em", "clearer")
    assert has_element?(lv, "#release-notes-content a[href='https://example.com/guide']")
    assert has_element?(lv, "#release-notes-content code", "status")
    assert has_element?(lv, "#release-notes-content pre code", "synthetic command output")
    assert has_element?(lv, "#release-notes-content", "Final synthetic note.")
    refute has_element?(lv, "#release-notes-content script")
    refute has_element?(lv, "#release-notes-content a[href^='javascript:']")
    assert has_element?(lv, "#rollout_version option[value='9.3.2'][selected]")

    lv |> element("#release-notes-modal button[aria-label='Close']") |> render_click()
    refute has_element?(lv, "#release-notes-modal")
    assert has_element?(lv, "#rollout_version option[value='9.3.2'][selected]")

    lv |> element("#release-version-#{other.id}") |> render_click()
    assert has_element?(lv, "#release-notes-modal-title", "9.3.2")
    assert has_element?(lv, "#release-notes-content", "Other release notes")
    refute has_element?(lv, "#release-notes-content h2")
    render_click(lv, "hide_release_notes")
    refute has_element?(lv, "#release-notes-modal")
  end

  @tag :web_ng_shared_fixture_db
  test "release without notes has an honest empty state", %{conn: conn, scope: scope} do
    version = "9.4.0"
    manifest = release_manifest(version)

    {:ok, release} =
      AgentReleaseManager.publish_release(
        %{version: version, signature: sign_manifest(manifest), manifest: manifest},
        scope: scope
      )

    {:ok, lv, _html} = live(conn, ~p"/settings/agents/releases")
    refute has_element?(lv, "#release-notes-#{release.id}")
    lv |> element("#release-version-#{release.id}") |> render_click()
    assert has_element?(lv, "#release-notes-content", "No release notes were provided")
    lv |> element("#release-notes-modal button[aria-label='Close']") |> render_click()
    refute has_element?(lv, "#release-notes-modal")
    lv |> element("#use-release-9-4-0") |> render_click()
    assert has_element?(lv, "#rollout_version option[value='9.4.0'][selected]")
  end

  test "imports a recent repository release with one click", %{conn: conn, scope: scope} do
    Application.put_env(
      :serviceradar_web_ng,
      :agent_release_import_http_client,
      ReleaseImportClient
    )

    {:ok, lv, _html} = live(conn, ~p"/settings/agents/releases")
    render_async(lv)

    lv
    |> element("button[phx-value-release_tag='v7.0.0']")
    |> render_click()

    assert render_async(lv) =~ "Imported and published agent release 7.0.0 from GitHub Releases"

    release =
      AgentRelease
      |> Ash.Query.for_read(:by_version, %{version: "7.0.0"})
      |> Ash.read_one!(scope: scope)

    assert release.version == "7.0.0"
  end

  test "an import in flight shows a spinner, blocks other publishes, and logs its failure", %{
    conn: conn
  } do
    Application.put_env(
      :serviceradar_web_ng,
      :agent_release_import_http_client,
      ReleaseImportClient
    )

    Application.put_env(
      :serviceradar_core,
      :agent_release_artifact_mirror_module,
      BlockingReleaseArtifactMirror
    )

    Process.register(self(), BlockingReleaseArtifactMirror)

    {:ok, lv, _html} = live(conn, ~p"/settings/agents/releases")
    render_async(lv)

    lv
    |> element("button[phx-value-release_tag='v7.0.0']")
    |> render_click()

    assert_receive {:release_mirror_started, mirror_pid}
    assert has_element?(lv, "button[phx-value-release_tag='v7.0.0'][disabled]", "Importing")
    assert has_element?(lv, "#import-release-form button[type='submit'][disabled]")
    assert has_element?(lv, "#publish-release-form button[type='submit'][disabled]")

    log =
      capture_log(fn ->
        send(mirror_pid, {:release_mirror_reply, {:error, "datasvc object upload failed"}})
        assert render_async(lv) =~ "Import failed: datasvc object upload failed"
      end)

    assert log =~ "Agent release import of v7.0.0 failed: datasvc object upload failed"
    assert has_element?(lv, "button[phx-value-release_tag='v7.0.0']:not([disabled])", "Import")
    assert has_element?(lv, "#publish-release-form button[type='submit']:not([disabled])")
  end

  test "shows rollout compatibility preview for the connected cohort", %{conn: conn, scope: scope} do
    version = "2.1.#{System.unique_integer([:positive])}"
    manifest = release_manifest(version)

    {:ok, _release} =
      AgentReleaseManager.publish_release(
        %{
          version: version,
          signature: sign_manifest(manifest),
          manifest: manifest
        },
        scope: scope
      )

    gateway = gateway_fixture()

    for {agent_id, arch} <- [
          {"agent-preview-compatible-#{System.unique_integer([:positive])}", "amd64"},
          {"agent-preview-unsupported-#{System.unique_integer([:positive])}", "arm64"}
        ] do
      Agent
      |> Ash.Changeset.for_create(
        :register_connected,
        %{
          uid: agent_id,
          name: "Preview Agent #{arch}",
          gateway_id: gateway.id,
          version: "1.0.0",
          type_id: 4,
          type: "Performance",
          capabilities: ["agent"],
          metadata: %{"os" => "linux", "arch" => arch}
        },
        actor: system_actor()
      )
      |> Ash.create!()
    end

    {:ok, lv, html} = live(conn, ~p"/settings/agents/releases")

    assert html =~ "Compatibility Preview"
    assert html =~ "Current connected cohort"
    assert html =~ "2 selected"
    assert html =~ "1 compatible"
    assert html =~ "1 unsupported"
    assert html =~ "Release Supports"
    assert html =~ "linux/amd64"
    assert html =~ "linux/arm64"
    assert html =~ "Unsupported Targets"

    assert html =~
             "Unsupported agents will be skipped; the rollout will target the compatible subset."

    refute has_element?(lv, "#create-rollout-form button[disabled]")
  end

  test "hides RDP-only agent releases when remote access desktop is disabled", %{
    conn: conn,
    scope: scope
  } do
    version = "2.2.#{System.unique_integer([:positive])}"
    manifest = rdp_release_manifest(version)

    {:ok, _release} =
      AgentReleaseManager.publish_release(
        %{
          version: version,
          signature: sign_manifest(manifest),
          manifest: manifest
        },
        scope: scope
      )

    Application.put_env(:serviceradar_core, :remote_access_desktop_rdp_enabled, false)

    # Scoped to the release surfaces: the settings shell's status card names the
    # newest stored release whatever its artifacts, so the whole page is not.
    release_row = "#use-release-#{String.replace(version, ~r/[^A-Za-z0-9_-]+/, "-")}"
    rollout_option = "#rollout_version option[value='#{version}']"

    {:ok, lv, _html} = live(conn, ~p"/settings/agents/releases")

    refute has_element?(lv, release_row)
    refute has_element?(lv, rollout_option)

    Application.put_env(:serviceradar_core, :remote_access_desktop_rdp_enabled, true)

    {:ok, lv, _html} = live(conn, ~p"/settings/agents/releases")

    assert has_element?(lv, release_row)
    assert has_element?(lv, rollout_option)
  end

  test "treats atom-key agent metadata as compatible in rollout preview", %{
    conn: conn,
    scope: scope
  } do
    version = "2.2.#{System.unique_integer([:positive])}"
    manifest = release_manifest(version)

    {:ok, _release} =
      AgentReleaseManager.publish_release(
        %{
          version: version,
          signature: sign_manifest(manifest),
          manifest: manifest
        },
        scope: scope
      )

    gateway = gateway_fixture()

    Agent
    |> Ash.Changeset.for_create(
      :register_connected,
      %{
        uid: "agent-preview-atom-#{System.unique_integer([:positive])}",
        name: "Atom Metadata Agent",
        gateway_id: gateway.id,
        version: "1.0.0",
        type_id: 4,
        type: "Performance",
        capabilities: ["agent"],
        metadata: %{os: "linux", arch: "amd64"}
      },
      actor: system_actor()
    )
    |> Ash.create!()

    {:ok, lv, html} = live(conn, ~p"/settings/agents/releases")

    assert html =~ "Compatibility Preview"
    assert html =~ "1 selected"
    assert html =~ "1 compatible"
    refute html =~ "1 unsupported"
    refute html =~ "unknown platform"
    refute has_element?(lv, "#create-rollout-form button[disabled]")
  end

  test "uses live tracker metadata in rollout preview when persisted agent metadata is blank", %{
    conn: conn,
    scope: scope
  } do
    version = "2.2-live.#{System.unique_integer([:positive])}"
    manifest = release_manifest(version)

    {:ok, _release} =
      AgentReleaseManager.publish_release(
        %{
          version: version,
          signature: sign_manifest(manifest),
          manifest: manifest
        },
        scope: scope
      )

    gateway = gateway_fixture()
    agent_id = "agent-preview-live-#{System.unique_integer([:positive])}"

    on_exit(fn ->
      AgentTracker.remove_agent(agent_id)
    end)

    Agent
    |> Ash.Changeset.for_create(
      :register_connected,
      %{
        uid: agent_id,
        name: "Live Tracker Metadata Agent",
        gateway_id: gateway.id,
        version: "1.0.0",
        type_id: 4,
        type: "Performance",
        capabilities: ["agent"],
        metadata: %{}
      },
      actor: system_actor()
    )
    |> Ash.create!()

    :ok =
      AgentTracker.track_agent(agent_id, %{
        version: "1.2.20",
        gateway_id: gateway.id,
        os: "linux",
        arch: "amd64"
      })

    {:ok, lv, html} = live(conn, ~p"/settings/agents/releases")

    assert html =~ "Compatibility Preview"
    assert html =~ "1 selected"
    assert html =~ "1 compatible"
    refute html =~ "1 unsupported"
    refute html =~ "unknown platform"
    refute has_element?(lv, "#create-rollout-form button[disabled]")
  end

  test "ignores container-managed agents in the connected rollout cohort", %{
    conn: conn,
    scope: scope
  } do
    version = "2.3.#{System.unique_integer([:positive])}"
    manifest = release_manifest(version)

    {:ok, _release} =
      AgentReleaseManager.publish_release(
        %{
          version: version,
          signature: sign_manifest(manifest),
          manifest: manifest
        },
        scope: scope
      )

    gateway = gateway_fixture()

    for attrs <- [
          %{
            uid: "agent-preview-host-#{System.unique_integer([:positive])}",
            name: "Host Agent",
            metadata: %{"os" => "linux", "arch" => "amd64", "deployment_type" => "bare-metal"}
          },
          %{
            uid: "agent-preview-docker-#{System.unique_integer([:positive])}",
            name: "Docker Agent",
            metadata: %{"os" => "linux", "arch" => "amd64", "deployment_type" => "docker"}
          },
          %{
            uid: "agent-preview-k8s-#{System.unique_integer([:positive])}",
            name: "Kubernetes Agent",
            metadata: %{"os" => "linux", "arch" => "amd64", "deployment_type" => "kubernetes"}
          }
        ] do
      Agent
      |> Ash.Changeset.for_create(
        :register_connected,
        %{
          uid: attrs.uid,
          name: attrs.name,
          gateway_id: gateway.id,
          version: "1.0.0",
          type_id: 4,
          type: "Performance",
          capabilities: ["agent"],
          metadata: attrs.metadata
        },
        actor: system_actor()
      )
      |> Ash.create!()
    end

    {:ok, lv, html} = live(conn, ~p"/settings/agents/releases")

    assert html =~ "1 selected"
    assert html =~ "1 compatible"
    refute html =~ "3 selected"
    refute html =~ "Unsupported agents will be skipped"
    refute has_element?(lv, "#create-rollout-form button[disabled]")
  end

  test "creates a rollout for connected agents from the UI", %{conn: conn, scope: scope} do
    version = "3.0.#{System.unique_integer([:positive])}"
    manifest = release_manifest(version)

    {:ok, _release} =
      AgentReleaseManager.publish_release(
        %{
          version: version,
          signature: sign_manifest(manifest),
          manifest: manifest
        },
        scope: scope
      )

    gateway = gateway_fixture()
    agent_id = "agent-release-ui-#{System.unique_integer([:positive])}"

    _agent =
      Agent
      |> Ash.Changeset.for_create(
        :register_connected,
        %{
          uid: agent_id,
          name: "Release Test Agent",
          gateway_id: gateway.id,
          version: "1.0.0",
          type_id: 4,
          type: "Performance",
          capabilities: ["agent"],
          metadata: %{"os" => "linux", "arch" => "amd64"}
        },
        actor: system_actor()
      )
      |> Ash.create!()

    {:ok, lv, _html} = live(conn, ~p"/settings/agents/releases")

    refute has_element?(lv, "#create-rollout-form button[disabled]")

    lv
    |> form("#create-rollout-form", %{
      "rollout" => %{
        "version" => version,
        "cohort" => "connected",
        "batch_size" => "1",
        "batch_delay_seconds" => "0",
        "agent_ids" => "",
        "notes" => "Roll out #{version}"
      }
    })
    |> render_submit()

    assert render(lv) =~ "Created rollout for #{version} targeting 1 agents"
    assert has_element?(lv, "td", version)

    rollout =
      AgentReleaseRollout
      |> Ash.Query.for_read(:read, %{})
      |> Ash.Query.filter(expr(desired_version == ^version))
      |> Ash.Query.sort(inserted_at: :desc)
      |> Ash.Query.limit(1)
      |> Ash.read!(scope: scope)
      |> List.first()

    assert rollout
    assert rollout.cohort_agent_ids == [agent_id]

    target =
      AgentReleaseTarget
      |> Ash.Query.for_read(:read, %{})
      |> Ash.Query.filter(expr(rollout_id == ^rollout.id and agent_id == ^agent_id))
      |> Ash.read_one!(scope: scope)

    assert target.status == :pending
    assert target.desired_version == version
  end

  test "custom cohorts ignore container-managed agents", %{conn: conn, scope: scope} do
    version = "3.0.#{System.unique_integer([:positive])}"
    manifest = release_manifest(version)

    {:ok, _release} =
      AgentReleaseManager.publish_release(
        %{
          version: version,
          signature: sign_manifest(manifest),
          manifest: manifest
        },
        scope: scope
      )

    gateway = gateway_fixture()

    host_id = "agent-preview-custom-host-#{System.unique_integer([:positive])}"
    docker_id = "agent-preview-custom-docker-#{System.unique_integer([:positive])}"
    k8s_id = "agent-preview-custom-k8s-#{System.unique_integer([:positive])}"

    for attrs <- [
          %{
            uid: host_id,
            name: "Host Agent",
            metadata: %{"os" => "linux", "arch" => "amd64", "deployment_type" => "bare-metal"}
          },
          %{
            uid: docker_id,
            name: "Docker Agent",
            metadata: %{"os" => "linux", "arch" => "amd64", "deployment_type" => "docker"}
          },
          %{
            uid: k8s_id,
            name: "Kubernetes Agent",
            metadata: %{"os" => "linux", "arch" => "amd64", "deployment_type" => "kubernetes"}
          }
        ] do
      Agent
      |> Ash.Changeset.for_create(
        :register_connected,
        %{
          uid: attrs.uid,
          name: attrs.name,
          gateway_id: gateway.id,
          version: "1.0.0",
          type_id: 4,
          type: "Performance",
          capabilities: ["agent"],
          metadata: attrs.metadata
        },
        actor: system_actor()
      )
      |> Ash.create!()
    end

    {:ok, lv, html} = live(conn, ~p"/settings/agents/releases")

    html =
      lv
      |> form("#create-rollout-form", %{
        "rollout" => %{
          "version" => version,
          "cohort" => "custom",
          "batch_size" => "1",
          "batch_delay_seconds" => "0",
          "agent_ids" => Enum.join([host_id, docker_id, k8s_id], "\n"),
          "notes" => "custom cohort filter"
        }
      })
      |> render_submit()

    assert html =~ "Created rollout for #{version} targeting 1 agents"

    rollout =
      AgentReleaseRollout
      |> Ash.Query.for_read(:read, %{})
      |> Ash.Query.filter(expr(desired_version == ^version))
      |> Ash.Query.sort(inserted_at: :desc)
      |> Ash.Query.limit(1)
      |> Ash.read!(scope: scope)
      |> List.first()

    assert rollout
    assert rollout.cohort_agent_ids == [host_id]
  end

  test "updates rollout compatibility preview for custom cohorts with unresolved ids", %{
    conn: conn,
    scope: scope
  } do
    version = "3.0.#{System.unique_integer([:positive])}"
    manifest = release_manifest(version)

    {:ok, _release} =
      AgentReleaseManager.publish_release(
        %{
          version: version,
          signature: sign_manifest(manifest),
          manifest: manifest
        },
        scope: scope
      )

    gateway = gateway_fixture()
    agent_id = "agent-preview-custom-#{System.unique_integer([:positive])}"

    Agent
    |> Ash.Changeset.for_create(
      :register_connected,
      %{
        uid: agent_id,
        name: "Custom Preview Agent",
        gateway_id: gateway.id,
        version: "1.0.0",
        type_id: 4,
        type: "Performance",
        capabilities: ["agent"],
        metadata: %{"os" => "linux", "arch" => "amd64"}
      },
      actor: system_actor()
    )
    |> Ash.create!()

    {:ok, lv, _html} = live(conn, ~p"/settings/agents/releases")

    html =
      lv
      |> form("#create-rollout-form", %{
        "rollout" => %{
          "version" => version,
          "cohort" => "custom",
          "batch_size" => "1",
          "batch_delay_seconds" => "0",
          "agent_ids" => "#{agent_id}\nmissing-agent-1",
          "notes" => "preview"
        }
      })
      |> render_change()

    assert html =~ "Compatibility Preview"
    assert html =~ "Current custom cohort"
    assert html =~ "2 selected"
    assert html =~ "1 compatible"
    assert html =~ "1 unresolved"
    assert html =~ "Unresolved Agent IDs"
    assert html =~ "missing-agent-1"

    assert html =~
             "Rollout creation is blocked until unresolved agent IDs are corrected or removed."

    assert has_element?(lv, "#create-rollout-form button[disabled]")
  end

  test "shows detailed rollout progress badges for per-agent states", %{conn: conn, scope: scope} do
    version = "3.1.#{System.unique_integer([:positive])}"
    manifest = release_manifest(version)

    {:ok, _release} =
      AgentReleaseManager.publish_release(
        %{
          version: version,
          signature: sign_manifest(manifest),
          manifest: manifest
        },
        scope: scope
      )

    gateway = gateway_fixture()
    agent_id = "agent-release-progress-#{System.unique_integer([:positive])}"

    _agent =
      Agent
      |> Ash.Changeset.for_create(
        :register_connected,
        %{
          uid: agent_id,
          name: "Progress Test Agent",
          gateway_id: gateway.id,
          version: "1.0.0",
          type_id: 4,
          type: "Performance",
          capabilities: ["agent"],
          metadata: %{"os" => "linux", "arch" => "amd64"}
        },
        actor: system_actor()
      )
      |> Ash.create!()

    {:ok, rollout} =
      AgentReleaseManager.create_rollout(
        %{
          version: version,
          agent_ids: [agent_id],
          batch_size: 1,
          batch_delay_seconds: 0,
          notes: "progress badges"
        },
        scope: scope
      )

    target =
      AgentReleaseTarget
      |> Ash.Query.for_read(:read, %{})
      |> Ash.Query.filter(expr(rollout_id == ^rollout.id and agent_id == ^agent_id))
      |> Ash.read_one!(scope: scope)

    {:ok, _target} =
      AgentReleaseTarget.set_status(
        target,
        %{
          status: :downloading,
          progress_percent: 42,
          last_status_message: "downloading artifact"
        },
        scope: scope
      )

    {:ok, _lv, html} = live(conn, ~p"/settings/agents/releases")

    assert html =~ "1 downloading"
    assert html =~ "0/1 healthy"
  end

  test "paginates recent rollouts into a concise table", %{conn: conn, scope: scope} do
    version = "3.1-page.#{System.unique_integer([:positive])}"
    manifest = release_manifest(version)

    {:ok, _release} =
      AgentReleaseManager.publish_release(
        %{
          version: version,
          signature: sign_manifest(manifest),
          manifest: manifest
        },
        scope: scope
      )

    gateway = gateway_fixture()
    agent_id = "agent-release-rollout-page-#{System.unique_integer([:positive])}"

    Agent
    |> Ash.Changeset.for_create(
      :register_connected,
      %{
        uid: agent_id,
        name: "Rollout Pagination Agent",
        gateway_id: gateway.id,
        version: "1.0.0",
        type_id: 4,
        type: "Performance",
        capabilities: ["agent"],
        metadata: %{"os" => "linux", "arch" => "amd64"}
      },
      actor: system_actor()
    )
    |> Ash.create!()

    for index <- 1..12 do
      {:ok, _rollout} =
        AgentReleaseManager.create_rollout(
          %{
            version: version,
            agent_ids: [agent_id],
            batch_size: 1,
            batch_delay_seconds: 0,
            notes: "pagination #{index}"
          },
          scope: scope
        )
    end

    {:ok, lv, html} = live(conn, ~p"/settings/agents/releases")

    assert html =~ "Showing 1-10 of 12"

    html =
      lv
      |> element("#rollout-next-page")
      |> render_click()

    assert html =~ "Showing 11-12 of 12"
  end

  test "shows recent target diagnostics in a rollout details modal", %{conn: conn, scope: scope} do
    version = "3.2.#{System.unique_integer([:positive])}"
    manifest = release_manifest(version)

    {:ok, _release} =
      AgentReleaseManager.publish_release(
        %{
          version: version,
          signature: sign_manifest(manifest),
          manifest: manifest
        },
        scope: scope
      )

    gateway = gateway_fixture()
    agent_id = "agent-release-failure-#{System.unique_integer([:positive])}"

    _agent =
      Agent
      |> Ash.Changeset.for_create(
        :register_connected,
        %{
          uid: agent_id,
          name: "Failure Test Agent",
          gateway_id: gateway.id,
          version: "1.0.0",
          type_id: 4,
          type: "Performance",
          capabilities: ["agent"],
          metadata: %{"os" => "linux", "arch" => "amd64"}
        },
        actor: system_actor()
      )
      |> Ash.create!()

    {:ok, rollout} =
      AgentReleaseManager.create_rollout(
        %{
          version: version,
          agent_ids: [agent_id],
          batch_size: 1,
          batch_delay_seconds: 0,
          notes: "target diagnostics"
        },
        scope: scope
      )

    target =
      AgentReleaseTarget
      |> Ash.Query.for_read(:read, %{})
      |> Ash.Query.filter(expr(rollout_id == ^rollout.id and agent_id == ^agent_id))
      |> Ash.read_one!(scope: scope)

    {:ok, _target} =
      AgentReleaseTarget.set_status(
        target,
        %{
          status: :failed,
          progress_percent: 100,
          last_status_message: "verification failed",
          last_error: "digest mismatch"
        },
        scope: scope
      )

    {:ok, lv, html} = live(conn, ~p"/settings/agents/releases")

    refute html =~ "Target States"
    refute html =~ "digest mismatch"

    html =
      lv
      |> element("#rollout-details-#{rollout.id}")
      |> render_click()

    assert html =~ "Target States"
    assert html =~ agent_id
    assert html =~ "digest mismatch"
    assert html =~ "verification failed"
  end

  test "blocks rollout creation when the cohort has no compatible agents", %{
    conn: conn,
    scope: scope
  } do
    version = "3.3.#{System.unique_integer([:positive])}"
    manifest = release_manifest(version)

    {:ok, _release} =
      AgentReleaseManager.publish_release(
        %{
          version: version,
          signature: sign_manifest(manifest),
          manifest: manifest
        },
        scope: scope
      )

    gateway = gateway_fixture()
    agent_id = "agent-release-platform-#{System.unique_integer([:positive])}"

    _agent =
      Agent
      |> Ash.Changeset.for_create(
        :register_connected,
        %{
          uid: agent_id,
          name: "Platform Test Agent",
          gateway_id: gateway.id,
          version: "1.0.0",
          type_id: 4,
          type: "Performance",
          capabilities: ["agent"],
          metadata: %{"os" => "linux", "arch" => "arm64"}
        },
        actor: system_actor()
      )
      |> Ash.create!()

    {:ok, lv, _html} = live(conn, ~p"/settings/agents/releases")

    html =
      lv
      |> form("#create-rollout-form", %{
        "rollout" => %{
          "version" => version,
          "cohort" => "custom",
          "batch_size" => "1",
          "batch_delay_seconds" => "0",
          "agent_ids" => agent_id,
          "notes" => "platform diagnostics"
        }
      })
      |> render_submit()

    assert html =~ "linux/amd64"
    assert html =~ "linux/arm64"
    assert html =~ "1 unsupported"

    assert html =~
             "Rollout creation is blocked until the cohort includes at least one agent supported by the published release."

    assert has_element?(lv, "#create-rollout-form button[disabled]")
    assert html =~ "No compatible agents are available for the selected release"
  end

  test "creates a rollout for the compatible subset when the cohort includes unsupported agents",
       %{
         conn: conn,
         scope: scope
       } do
    version = "3.3.#{System.unique_integer([:positive])}"
    manifest = release_manifest(version)

    {:ok, _release} =
      AgentReleaseManager.publish_release(
        %{
          version: version,
          signature: sign_manifest(manifest),
          manifest: manifest
        },
        scope: scope
      )

    gateway = gateway_fixture()
    compatible_id = "agent-release-compatible-#{System.unique_integer([:positive])}"
    unsupported_id = "agent-release-unsupported-#{System.unique_integer([:positive])}"

    for {agent_id, arch} <- [{compatible_id, "amd64"}, {unsupported_id, "arm64"}] do
      Agent
      |> Ash.Changeset.for_create(
        :register_connected,
        %{
          uid: agent_id,
          name: "Subset Test Agent #{arch}",
          gateway_id: gateway.id,
          version: "1.0.0",
          type_id: 4,
          type: "Performance",
          capabilities: ["agent"],
          metadata: %{"os" => "linux", "arch" => arch}
        },
        actor: system_actor()
      )
      |> Ash.create!()
    end

    {:ok, lv, _html} = live(conn, ~p"/settings/agents/releases")

    html =
      lv
      |> form("#create-rollout-form", %{
        "rollout" => %{
          "version" => version,
          "cohort" => "custom",
          "batch_size" => "1",
          "batch_delay_seconds" => "0",
          "agent_ids" => "#{compatible_id}
#{unsupported_id}",
          "notes" => "subset rollout"
        }
      })
      |> render_submit()

    assert html =~
             "Created rollout for #{version} targeting 1 agents and skipped 1 unsupported agent"

    rollout =
      AgentReleaseRollout
      |> Ash.Query.for_read(:read, %{})
      |> Ash.Query.filter(expr(desired_version == ^version))
      |> Ash.Query.sort(inserted_at: :desc)
      |> Ash.Query.limit(1)
      |> Ash.read!(scope: scope)
      |> List.first()

    assert rollout
    assert rollout.cohort_agent_ids == [compatible_id]
    assert get_in(rollout.metadata || %{}, ["skipped_unsupported_agent_ids"]) == [unsupported_id]
  end

  test "rollout metadata keeps all skipped unsupported agent ids", %{conn: conn, scope: scope} do
    version = "3.4.#{System.unique_integer([:positive])}"
    manifest = release_manifest(version)

    {:ok, _release} =
      AgentReleaseManager.publish_release(
        %{
          version: version,
          signature: sign_manifest(manifest),
          manifest: manifest
        },
        scope: scope
      )

    gateway = gateway_fixture()
    compatible_id = "agent-release-compatible-#{System.unique_integer([:positive])}"

    unsupported_ids =
      for _ <- 1..9 do
        "agent-release-unsupported-#{System.unique_integer([:positive])}"
      end

    for {agent_id, arch} <- [{compatible_id, "amd64"} | Enum.map(unsupported_ids, &{&1, "arm64"})] do
      Agent
      |> Ash.Changeset.for_create(
        :register_connected,
        %{
          uid: agent_id,
          name: "Metadata Test Agent #{arch}",
          gateway_id: gateway.id,
          version: "1.0.0",
          type_id: 4,
          type: "Performance",
          capabilities: ["agent"],
          metadata: %{"os" => "linux", "arch" => arch}
        },
        actor: system_actor()
      )
      |> Ash.create!()
    end

    {:ok, lv, _html} = live(conn, ~p"/settings/agents/releases")

    html =
      lv
      |> form("#create-rollout-form", %{
        "rollout" => %{
          "version" => version,
          "cohort" => "custom",
          "batch_size" => "1",
          "batch_delay_seconds" => "0",
          "agent_ids" => Enum.join([compatible_id | unsupported_ids], "\n"),
          "notes" => "metadata rollout"
        }
      })
      |> render_submit()

    assert html =~
             "Created rollout for #{version} targeting 1 agents and skipped 9 unsupported agents"

    rollout =
      AgentReleaseRollout
      |> Ash.Query.for_read(:read, %{})
      |> Ash.Query.filter(expr(desired_version == ^version))
      |> Ash.Query.sort(inserted_at: :desc)
      |> Ash.Query.limit(1)
      |> Ash.read!(scope: scope)
      |> List.first()

    assert rollout
    assert rollout.cohort_agent_ids == [compatible_id]
    assert get_in(rollout.metadata || %{}, ["skipped_unsupported_agent_ids"]) == unsupported_ids
  end

  test "create rollout normalizes surrounding whitespace in the selected version", %{
    conn: conn,
    scope: scope
  } do
    version = "4.4.#{System.unique_integer([:positive])}"
    manifest = release_manifest(version)

    {:ok, _release} =
      AgentReleaseManager.publish_release(
        %{
          version: version,
          signature: sign_manifest(manifest),
          manifest: manifest
        },
        scope: scope
      )

    gateway = gateway_fixture()
    compatible_id = "agent-release-whitespace-#{System.unique_integer([:positive])}"

    Agent
    |> Ash.Changeset.for_create(
      :register_connected,
      %{
        uid: compatible_id,
        name: "Whitespace Version Agent",
        gateway_id: gateway.id,
        version: "1.0.0",
        type_id: 4,
        type: "Performance",
        capabilities: ["agent"],
        metadata: %{"os" => "linux", "arch" => "amd64"}
      },
      actor: system_actor()
    )
    |> Ash.create!()

    {:ok, lv, _html} = live(conn, ~p"/settings/agents/releases")

    # The version is a select of published releases, so a padded value can only
    # arrive as a crafted submission; send it outside the validated form data.
    html =
      lv
      |> form("#create-rollout-form", %{
        "rollout" => %{
          "cohort" => "custom",
          "batch_size" => "1",
          "batch_delay_seconds" => "0",
          "agent_ids" => compatible_id,
          "notes" => "whitespace rollout"
        }
      })
      |> render_submit(%{"rollout" => %{"version" => "  #{version}  "}})

    assert html =~ "Created rollout for #{version} targeting 1 agents"
  end

  test "selecting a published release updates the rollout form version", %{
    conn: conn,
    scope: scope
  } do
    older = "5.0.#{System.unique_integer([:positive])}"
    newer = "5.1.#{System.unique_integer([:positive])}"

    for version <- [newer, older] do
      {:ok, _release} =
        AgentReleaseManager.publish_release(
          %{
            version: version,
            signature: sign_manifest(release_manifest(version)),
            manifest: release_manifest(version)
          },
          scope: scope
        )
    end

    {:ok, lv, _html} = live(conn, ~p"/settings/agents/releases")

    release_selector = "#use-release-#{String.replace(older, ~r/[^A-Za-z0-9_-]+/, "-")}"

    assert has_element?(lv, release_selector)

    lv
    |> element(release_selector)
    |> render_click()

    assert has_element?(
             lv,
             "select[name='rollout[version]'] option[selected][value='#{older}']"
           )
  end

  test "release command updates trigger a debounced page refresh", %{conn: conn, scope: scope} do
    version = "6.0.#{System.unique_integer([:positive])}"
    manifest = release_manifest(version)

    {:ok, _release} =
      AgentReleaseManager.publish_release(
        %{
          version: version,
          signature: sign_manifest(manifest),
          manifest: manifest
        },
        scope: scope
      )

    gateway = gateway_fixture()
    agent_id = "agent-release-refresh-#{System.unique_integer([:positive])}"

    _agent =
      Agent
      |> Ash.Changeset.for_create(
        :register_connected,
        %{
          uid: agent_id,
          name: "Refresh Test Agent",
          gateway_id: gateway.id,
          version: "1.0.0",
          type_id: 4,
          type: "Performance",
          capabilities: ["agent"],
          metadata: %{"os" => "linux", "arch" => "amd64"}
        },
        actor: system_actor()
      )
      |> Ash.create!()

    {:ok, lv, html} = live(conn, ~p"/settings/agents/releases")
    assert html =~ "No rollouts have been created yet."

    {:ok, rollout} =
      AgentReleaseManager.create_rollout(
        %{
          version: version,
          agent_ids: [agent_id],
          batch_size: 1,
          batch_delay_seconds: 0,
          notes: "refresh test"
        },
        scope: scope
      )

    send(
      lv.pid,
      {:command_progress, %{"command_type" => "agent.update_release", "agent_id" => agent_id}}
    )

    send(lv.pid, :refresh_releases_page)

    assert has_element?(lv, "#rollout-details-#{rollout.id}")
    refute render(lv) =~ "No rollouts have been created yet."
  end

  test "delayed final rollout updates still refresh to healthy without a manual reload", %{
    conn: conn,
    scope: scope
  } do
    version = "6.1.#{System.unique_integer([:positive])}"
    manifest = release_manifest(version)

    {:ok, _release} =
      AgentReleaseManager.publish_release(
        %{
          version: version,
          signature: sign_manifest(manifest),
          manifest: manifest
        },
        scope: scope
      )

    gateway = gateway_fixture()
    agent_id = "agent-release-race-#{System.unique_integer([:positive])}"

    _agent =
      Agent
      |> Ash.Changeset.for_create(
        :register_connected,
        %{
          uid: agent_id,
          name: "Race Test Agent",
          gateway_id: gateway.id,
          version: "1.0.0",
          type_id: 4,
          type: "Performance",
          capabilities: ["agent"],
          metadata: %{"os" => "linux", "arch" => "amd64"}
        },
        actor: system_actor()
      )
      |> Ash.create!()

    {:ok, rollout} =
      AgentReleaseManager.create_rollout(
        %{
          version: version,
          agent_ids: [agent_id],
          batch_size: 1,
          batch_delay_seconds: 0,
          notes: "refresh race test"
        },
        scope: scope
      )

    target = dispatched_target!(rollout, agent_id, scope)

    :ok =
      AgentReleaseManager.handle_command_progress(
        %{
          command_type: "agent.update_release",
          command_id: target.command_id,
          message: "restarting",
          progress_percent: 95
        },
        scope: scope
      )

    {:ok, lv, html} = live(conn, ~p"/settings/agents/releases")
    assert html =~ "1 restarting"

    send(lv.pid, {:command_progress, %{"command_type" => "agent.update_release"}})
    Process.sleep(200)
    send(lv.pid, {:command_result, %{"command_type" => "agent.update_release"}})
    Process.sleep(125)

    :ok =
      AgentReleaseManager.handle_command_result(
        %{
          command_type: "agent.update_release",
          command_id: target.command_id,
          success: true,
          message: "release activated",
          payload: %{"status" => "healthy", "current_version" => version}
        },
        scope: scope
      )

    # The result's own target broadcast re-arms the page's 250ms refresh
    # debounce, so wait for the refresh rather than a fixed interval shorter
    # than it. Bounded well below the 5s active-rollout poll, so only the event
    # path can satisfy it.
    assert await_render(lv, "1/1 healthy", 2_000) =~ "1/1 healthy"
  end

  test "failed rollouts render failed status and hide cancel even if the rollout row is stale active",
       %{
         conn: conn,
         scope: scope
       } do
    version = "6.2.#{System.unique_integer([:positive])}"
    manifest = release_manifest(version)

    {:ok, _release} =
      AgentReleaseManager.publish_release(
        %{
          version: version,
          signature: sign_manifest(manifest),
          manifest: manifest
        },
        scope: scope
      )

    gateway = gateway_fixture()
    agent_id = "agent-release-failed-#{System.unique_integer([:positive])}"

    _agent =
      Agent
      |> Ash.Changeset.for_create(
        :register_connected,
        %{
          uid: agent_id,
          name: "Failed Rollout Agent",
          gateway_id: gateway.id,
          version: "1.0.0",
          type_id: 4,
          type: "Performance",
          capabilities: ["agent"],
          metadata: %{"os" => "linux", "arch" => "amd64"}
        },
        actor: system_actor()
      )
      |> Ash.create!()

    {:ok, rollout} =
      AgentReleaseManager.create_rollout(
        %{
          version: version,
          agent_ids: [agent_id],
          batch_size: 1,
          batch_delay_seconds: 0,
          notes: "failed rollout test"
        },
        scope: scope
      )

    target = dispatched_target!(rollout, agent_id, scope)

    :ok =
      AgentReleaseManager.handle_command_result(
        %{
          command_type: "agent.update_release",
          command_id: target.command_id,
          success: false,
          message: "release manifest signature verification failed",
          payload: %{
            "status" => "failed",
            "reason" => "release manifest signature verification failed"
          }
        },
        scope: scope
      )

    Ecto.Adapters.SQL.query!(
      ServiceRadar.Repo,
      """
      UPDATE platform.agent_release_rollouts
      SET status = 'active', completed_at = NULL
      WHERE rollout_id = $1
      """,
      [Ecto.UUID.dump!(rollout.id)]
    )

    {:ok, lv, html} = live(conn, ~p"/settings/agents/releases")

    assert html =~ version
    assert html =~ "Failed"
    refute has_element?(lv, "button[phx-click='cancel_rollout'][phx-value-id='#{rollout.id}']")
  end

  test "viewer is blocked from releases settings", %{conn: conn} do
    user = AccountsFixtures.user_fixture(%{role: :viewer})
    conn = log_in_user(conn, user)

    assert {:error, {:live_redirect, %{to: to, flash: flash}}} =
             live(conn, ~p"/settings/agents/releases")

    assert to == ~p"/settings/profile"
    assert flash["error"] == "You do not have access to agent release management"
  end

  defp await_render(lv, needle, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_await_render(lv, needle, deadline)
  end

  defp do_await_render(lv, needle, deadline) do
    html = render(lv)

    if html =~ needle or System.monotonic_time(:millisecond) >= deadline do
      html
    else
      Process.sleep(50)
      do_await_render(lv, needle, deadline)
    end
  end

  # No agent control stream is connected in this suite, so the rollout leaves its
  # target pending without a command. Record the dispatch the command bus would
  # have made, so progress and results can be reported against its command id.
  defp dispatched_target!(rollout, agent_id, scope) do
    target =
      AgentReleaseTarget
      |> Ash.Query.for_read(:read, %{}, actor: scope)
      |> Ash.Query.filter(expr(rollout_id == ^rollout.id and agent_id == ^agent_id))
      |> Ash.read_one!()

    {:ok, target} =
      AgentReleaseTarget.set_status(
        target,
        %{
          status: :dispatched,
          command_id: Ecto.UUID.generate(),
          progress_percent: 0,
          last_status_message: "release command dispatched"
        },
        scope: scope
      )

    target
  end

  defp register_and_log_in_admin_user(%{conn: conn}) do
    user = AccountsFixtures.user_fixture(%{role: :admin})
    scope = Scope.for_user(user)

    %{conn: log_in_user(conn, user), user: user, scope: scope}
  end

  defp release_manifest(version) do
    %{
      "version" => version,
      "artifacts" => [
        %{
          "os" => "linux",
          "arch" => "amd64",
          "format" => "tar.gz",
          "entrypoint" => "serviceradar-agent",
          "url" => "https://1.1.1.1/releases/download/v#{version}/serviceradar-agent.tar.gz",
          "sha256" => String.duplicate("a", 64)
        }
      ]
    }
  end

  defp rdp_release_manifest(version) do
    %{
      "version" => version,
      "artifacts" => [
        %{
          "os" => "linux",
          "arch" => "amd64",
          "format" => "tar.gz",
          "entrypoint" => "serviceradar-agent",
          "capabilities" => ["agent", "remote_access.rdp"],
          "helper_protocol_version" => "srdp-helper-v1",
          "compatible_agent_versions" => %{"min" => version, "max" => version},
          "url" => "https://1.1.1.1/releases/download/v#{version}/serviceradar-agent-rdp-linux-amd64.tar.gz",
          "sha256" => String.duplicate("b", 64),
          "deployment_requirements" => %{
            "helper" => "serviceradar-rdp-adapter",
            "install_path" => "/usr/local/bin/serviceradar-rdp-adapter",
            "helper_capabilities_arg" => "--capabilities",
            "helper_connector_ready" => false,
            "helper_connector_ready_reason" => "connector_loop_not_implemented",
            "requires_helper_readiness_probe" => true,
            "release_phase" => "experimental"
          }
        }
      ]
    }
  end

  defp sign_manifest(manifest) do
    {:ok, payload} = ReleaseManifestValidator.canonical_json(manifest)
    private_key = Base.decode64!(@release_private_key)

    :eddsa
    |> :crypto.sign(:none, payload, [private_key, :ed25519])
    |> Base.encode64()
  end

  defp restore_core_env(key, nil), do: Application.delete_env(:serviceradar_core, key)
  defp restore_core_env(key, value), do: Application.put_env(:serviceradar_core, key, value)
end
