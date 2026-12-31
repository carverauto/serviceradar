defmodule ServiceRadarWebNG.Edge.ReleaseSourceImporterTest do
  use ExUnit.Case, async: false

  alias ServiceRadarWebNG.Edge.ReleaseSourceImporter
  alias ServiceRadarWebNG.ReleaseSourceCache

  @moduletag :unit
  @moduletag :db_free

  @manifest %{
    "version" => "1.2.3",
    "artifacts" => [
      %{
        "os" => "linux",
        "arch" => "amd64",
        "format" => "tar.gz",
        "entrypoint" => "serviceradar-agent",
        "url" =>
          "https://github.com/carverauto/serviceradar/releases/download/v1.2.3/serviceradar-agent-linux-amd64.tar.gz",
        "sha256" => String.duplicate("a", 64)
      }
    ]
  }

  @signature "signed-manifest"

  def manifest_json, do: Jason.encode!(@manifest)
  def signature, do: @signature

  defmodule GitHubClient do
    @moduledoc false

    alias ServiceRadarWebNG.Edge.ReleaseSourceImporterTest

    def get(url, _opts) do
      cond do
        String.contains?(url, "api.github.com/repos/carverauto/serviceradar/releases?per_page=") ->
          query = url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
          per_page = Map.fetch!(query, "per_page")

          {:ok,
           %Req.Response{
             status: 200,
             body: Enum.take(releases(), String.to_integer(per_page))
           }}

        String.contains?(url, "api.github.com/repos/carverauto/serviceradar/releases/tags/v1.2.3") ->
          {:ok,
           %Req.Response{
             status: 200,
             body: %{
               "tag_name" => "v1.2.3",
               "name" => "ServiceRadar 1.2.3",
               "body" => "GitHub release notes",
               "html_url" => "https://github.com/carverauto/serviceradar/releases/tag/v1.2.3",
               "assets" => [
                 %{
                   "name" => "serviceradar-agent-release-manifest.json",
                   "browser_download_url" =>
                     "https://github.com/carverauto/serviceradar/releases/download/v1.2.3/serviceradar-agent-release-manifest.json"
                 },
                 %{
                   "name" => "serviceradar-agent-release-manifest.sig",
                   "browser_download_url" =>
                     "https://github.com/carverauto/serviceradar/releases/download/v1.2.3/serviceradar-agent-release-manifest.sig"
                 }
               ]
             }
           }}

        String.ends_with?(url, "/serviceradar-agent-release-manifest.json") ->
          {:ok, %Req.Response{status: 200, body: ReleaseSourceImporterTest.manifest_json()}}

        String.ends_with?(url, "/serviceradar-agent-release-manifest.sig") ->
          {:ok, %Req.Response{status: 200, body: ReleaseSourceImporterTest.signature()}}

        true ->
          {:ok, %Req.Response{status: 404, body: ""}}
      end
    end

    # Newest first, as GitHub lists them. More add-on releases precede the
    # agent releases than the browser shows, so the agent releases are only
    # found when the scan reads past the visible limit.
    defp releases do
      addon_releases =
        for patch <- 9..5//-1 do
          %{
            "tag_name" => "netprobe-v0.2.#{patch}",
            "name" => "Native add-on netprobe 0.2.#{patch}",
            "body" => "Add-on only release",
            "html_url" => "https://github.com/carverauto/serviceradar/releases/tag/netprobe-v0.2.#{patch}",
            "published_at" => "2026-03-29T1#{patch}:00:00Z",
            "assets" => [
              %{"name" => "serviceradar-native-addon-index.json"},
              %{"name" => "serviceradar-native-addon-index.sig"}
            ]
          }
        end

      addon_releases ++
        [
          %{
            "tag_name" => "v1.2.4",
            "name" => "ServiceRadar 1.2.4",
            "body" => "Newest release",
            "html_url" => "https://github.com/carverauto/serviceradar/releases/tag/v1.2.4",
            "published_at" => "2026-03-28T20:00:00Z",
            "assets" => [
              %{"name" => "serviceradar-agent-release-manifest.json"},
              %{"name" => "serviceradar-agent-release-manifest.sig"}
            ]
          },
          %{
            "tag_name" => "v1.2.3",
            "name" => "ServiceRadar 1.2.3",
            "body" => "Missing manifest asset",
            "html_url" => "https://github.com/carverauto/serviceradar/releases/tag/v1.2.3",
            "published_at" => "2026-03-27T20:00:00Z",
            "assets" => [
              %{"name" => "serviceradar-agent-release-manifest.sig"}
            ]
          }
        ]
    end
  end

  setup do
    original_client = Application.get_env(:serviceradar_web_ng, :agent_release_import_http_client)

    on_exit(fn ->
      if is_nil(original_client) do
        Application.delete_env(:serviceradar_web_ng, :agent_release_import_http_client)
      else
        Application.put_env(:serviceradar_web_ng, :agent_release_import_http_client, original_client)
      end
    end)

    :ok
  end

  test "imports a GitHub release manifest and signature" do
    Application.put_env(:serviceradar_web_ng, :agent_release_import_http_client, GitHubClient)

    assert {:ok, attrs} =
             ReleaseSourceImporter.import(%{
               "repo_url" => "https://github.com/carverauto/serviceradar",
               "release_tag" => "v1.2.3"
             })

    assert attrs.version == "1.2.3"
    assert attrs.signature == @signature
    assert attrs.release_notes == "GitHub release notes"
    assert attrs.manifest == @manifest
    assert get_in(attrs, [:metadata, "source", "provider"]) == "github"

    assert get_in(attrs, [:metadata, "source", "repo_url"]) ==
             "https://github.com/carverauto/serviceradar"
  end

  test "rejects repository URLs on untrusted hosts" do
    assert {:error, "GitHub repository URL must look like https://github.com/<owner>/<repo>"} =
             ReleaseSourceImporter.import(%{
               "repo_url" => "https://forgejo.example.com/acme/serviceradar",
               "release_tag" => "v9.9.9"
             })
  end

  test "rejects Forgejo repository URLs for agent release import" do
    assert {:error, "GitHub repository URL must look like https://github.com/<owner>/<repo>"} =
             ReleaseSourceImporter.import(%{
               "repo_url" => "https://code.carverauto.dev/carverauto/serviceradar",
               "release_tag" => "v1.2.3"
             })
  end

  test "returns a helpful error when the release asset is missing" do
    Application.put_env(:serviceradar_web_ng, :agent_release_import_http_client, GitHubClient)

    assert {:error, "Release asset missing.sig was not found"} =
             ReleaseSourceImporter.import(%{
               "repo_url" => "https://github.com/carverauto/serviceradar",
               "release_tag" => "v1.2.3",
               "signature_asset_name" => "missing.sig"
             })
  end

  test "lists recent releases with import readiness" do
    Application.put_env(:serviceradar_web_ng, :agent_release_import_http_client, GitHubClient)

    assert {:ok, [latest, previous]} =
             ReleaseSourceImporter.list_recent_releases(%{
               "repo_url" => "https://github.com/carverauto/serviceradar"
             })

    assert latest.tag == "v1.2.4"
    assert latest.import_ready?
    assert latest.manifest_present?
    assert latest.signature_present?

    assert previous.tag == "v1.2.3"
    refute previous.import_ready?
    refute previous.manifest_present?
    assert previous.signature_present?
  end

  test "recent release browser ignores add-on only releases" do
    Application.put_env(:serviceradar_web_ng, :agent_release_import_http_client, GitHubClient)

    assert {:ok, releases} =
             ReleaseSourceImporter.list_recent_releases(%{
               "repo_url" => "https://github.com/carverauto/serviceradar"
             })

    refute Enum.any?(releases, &String.starts_with?(&1.tag, "netprobe-"))
  end

  # Visible list is 5. The scan window is that limit times 10, capped at 50
  # (ReleaseSourceImporter's documented recent-release scan). Five add-on
  # releases sit in front, then a draft that carries the agent assets, then
  # enough published agent releases that a correct browser keeps only five.
  defmodule ScanWindowClient do
    @moduledoc false

    def get(url, _opts) do
      query = url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
      per_page = Map.fetch!(query, "per_page")
      Process.put(:agent_release_scan_per_page, per_page)

      {:ok,
       %Req.Response{
         status: 200,
         body: Enum.take(releases(), String.to_integer(per_page))
       }}
    end

    defp releases do
      addons =
        for patch <- 5..1//-1 do
          %{
            "tag_name" => "netprobe-v0.3.#{patch}",
            "name" => "Native add-on netprobe 0.3.#{patch}",
            "draft" => false,
            "assets" => [
              %{"name" => "serviceradar-native-addon-index.json"},
              %{"name" => "serviceradar-native-addon-index.sig"}
            ]
          }
        end

      draft = %{
        "tag_name" => "v9.0.0",
        "name" => "ServiceRadar 9.0.0 draft",
        "draft" => true,
        "prerelease" => false,
        "assets" => [
          %{"name" => "serviceradar-agent-release-manifest.json"},
          %{"name" => "serviceradar-agent-release-manifest.sig"}
        ]
      }

      published =
        for patch <- 4..0//-1 do
          %{
            "tag_name" => "v8.0.#{patch}",
            "name" => "ServiceRadar 8.0.#{patch}",
            "draft" => false,
            "assets" => [
              %{"name" => "serviceradar-agent-release-manifest.json"},
              %{"name" => "serviceradar-agent-release-manifest.sig"}
            ]
          }
        end

      addons ++ [draft | published]
    end
  end

  test "sorts published releases ahead of drafts behind add-on releases and shows only five" do
    Application.put_env(:serviceradar_web_ng, :agent_release_import_http_client, ScanWindowClient)

    assert {:ok, releases} =
             ReleaseSourceImporter.list_recent_releases(%{
               "repo_url" => "https://github.com/carverauto/serviceradar"
             })

    # Default visible limit is 5, so the scan asks GitHub for 50, not 5.
    assert Process.get(:agent_release_scan_per_page) == "50"

    assert Enum.map(releases, & &1.tag) == ["v8.0.4", "v8.0.3", "v8.0.2", "v8.0.1", "v8.0.0"]

    refute Enum.any?(releases, & &1.draft?)
    assert Enum.all?(releases, & &1.import_ready?)
    refute Enum.any?(releases, &String.starts_with?(&1.tag, "netprobe-"))
  end

  defmodule UnsortedDraftClient do
    @moduledoc false

    def get(_url, _opts) do
      agent_assets = [
        %{"name" => "serviceradar-agent-release-manifest.json"},
        %{"name" => "serviceradar-agent-release-manifest.sig"}
      ]

      {:ok,
       %Req.Response{
         status: 200,
         body: [
           %{
             "tag_name" => "v1.16.1",
             "name" => "Draft 1.16.1",
             "draft" => true,
             "published_at" => "2026-12-20T12:00:00Z",
             "assets" => agent_assets
           },
           %{
             "tag_name" => "v1.16.3",
             "name" => "Draft 1.16.3",
             "draft" => true,
             "published_at" => "2026-12-29T12:00:00Z",
             "assets" => agent_assets
           },
           %{
             "tag_name" => "v1.16.0",
             "name" => "Published 1.16.0",
             "draft" => false,
             "published_at" => "2026-12-19T12:00:00Z",
             "assets" => agent_assets
           },
           %{
             "tag_name" => "v1.15.9",
             "name" => "Published 1.15.9 (invalid date)",
             "draft" => false,
             "published_at" => "not-a-timestamp",
             "assets" => agent_assets
           },
           %{
             "tag_name" => "v1.16.2",
             "name" => "Published 1.16.2",
             "draft" => false,
             "published_at" => "2026-12-28T12:00:00Z",
             "assets" => agent_assets
           }
         ]
       }}
    end
  end

  test "sorts published releases newest-first ahead of drafts sorted newest-first" do
    Application.put_env(:serviceradar_web_ng, :agent_release_import_http_client, UnsortedDraftClient)

    assert {:ok, releases} =
             ReleaseSourceImporter.list_recent_releases(%{
               "repo_url" => "https://github.com/carverauto/serviceradar"
             })

    assert Enum.map(releases, & &1.tag) == ["v1.16.2", "v1.16.0", "v1.15.9", "v1.16.3", "v1.16.1"]
    assert Enum.map(releases, & &1.draft?) == [false, false, false, true, true]
  end

  defmodule TimeoutFallbackHTTPClient do
    @moduledoc false

    def get(url, opts) do
      headers = Keyword.get(opts, :headers, [])
      send(self(), {:request, url, headers})

      cond do
        String.ends_with?(url, "/releases/tags/v2.1.0") ->
          {:ok,
           %Req.Response{
             status: 200,
             body: %{
               "id" => 99,
               "tag_name" => "v2.1.0",
               "name" => "ServiceRadar v2.1.0",
               "html_url" => "https://github.com/carverauto/serviceradar/releases/tag/v2.1.0",
               "published_at" => "2026-03-31T20:00:00Z",
               "assets" => [
                 %{
                   "name" => "serviceradar-agent-release-manifest.json",
                   "url" => "https://api.github.com/repos/carverauto/serviceradar/releases/assets/101",
                   "browser_download_url" =>
                     "https://github.com/carverauto/serviceradar/releases/download/v2.1.0/serviceradar-agent-release-manifest.json"
                 },
                 %{
                   "name" => "serviceradar-agent-release-manifest.sig",
                   "url" => "https://api.github.com/repos/carverauto/serviceradar/releases/assets/102",
                   "browser_download_url" =>
                     "https://github.com/carverauto/serviceradar/releases/download/v2.1.0/serviceradar-agent-release-manifest.sig"
                 },
                 %{
                   "name" => "serviceradar-agent_2.1.0_linux_amd64.tar.gz",
                   "url" => "https://api.github.com/repos/carverauto/serviceradar/releases/assets/103",
                   "browser_download_url" =>
                     "https://github.com/carverauto/serviceradar/releases/download/v2.1.0/serviceradar-agent_2.1.0_linux_amd64.tar.gz"
                 }
               ]
             }
           }}

        String.contains?(url, "github.com/carverauto/serviceradar/releases/download/v2.1.0/") ->
          {:error, :timeout}

        url == "https://api.github.com/repos/carverauto/serviceradar/releases/assets/101" ->
          {:ok,
           %Req.Response{
             status: 302,
             body: "",
             headers: %{
               "location" => ["https://release-assets.githubusercontent.com/signed/manifest-101"]
             }
           }}

        url == "https://release-assets.githubusercontent.com/signed/manifest-101" ->
          {:ok,
           %Req.Response{
             status: 200,
             body:
               Jason.encode!(%{
                 "version" => "2.1.0",
                 "artifacts" => [
                   %{
                     "os" => "linux",
                     "arch" => "amd64",
                     "format" => "tar.gz",
                     "entrypoint" => "serviceradar-agent",
                     "sha256" => String.duplicate("a", 64),
                     "url" =>
                       "https://github.com/carverauto/serviceradar/releases/download/v2.1.0/serviceradar-agent_2.1.0_linux_amd64.tar.gz"
                   }
                 ]
               })
           }}

        url == "https://api.github.com/repos/carverauto/serviceradar/releases/assets/102" ->
          {:ok, %Req.Response{status: 200, body: Base.encode16(:crypto.strong_rand_bytes(64), case: :lower)}}
      end
    end
  end

  test "import falls back to the GitHub API asset URL when browser_download_url times out and records asset_api_urls" do
    Application.put_env(
      :serviceradar_web_ng,
      :agent_release_import_http_client,
      TimeoutFallbackHTTPClient
    )

    assert {:ok, attrs} =
             ReleaseSourceImporter.import(%{
               "repo_url" => "https://github.com/carverauto/serviceradar",
               "release_tag" => "v2.1.0"
             })

    assert attrs.version == "2.1.0"

    assert attrs.manifest["artifacts"] == [
             %{
               "os" => "linux",
               "arch" => "amd64",
               "format" => "tar.gz",
               "entrypoint" => "serviceradar-agent",
               "sha256" => String.duplicate("a", 64),
               "url" =>
                 "https://github.com/carverauto/serviceradar/releases/download/v2.1.0/serviceradar-agent_2.1.0_linux_amd64.tar.gz"
             }
           ]

    assert attrs.metadata["source"]["asset_api_urls"] == %{
             "https://github.com/carverauto/serviceradar/releases/download/v2.1.0/serviceradar-agent-release-manifest.json" =>
               "https://api.github.com/repos/carverauto/serviceradar/releases/assets/101",
             "https://github.com/carverauto/serviceradar/releases/download/v2.1.0/serviceradar-agent-release-manifest.sig" =>
               "https://api.github.com/repos/carverauto/serviceradar/releases/assets/102",
             "https://github.com/carverauto/serviceradar/releases/download/v2.1.0/serviceradar-agent_2.1.0_linux_amd64.tar.gz" =>
               "https://api.github.com/repos/carverauto/serviceradar/releases/assets/103"
           }

    assert_received {:request, "https://api.github.com/repos/carverauto/serviceradar/releases/assets/101", api_headers}

    assert Enum.any?(api_headers, &match?({"accept", "application/octet-stream"}, &1))

    assert_received {:request, "https://release-assets.githubusercontent.com/signed/manifest-101", redirect_headers}

    refute Enum.any?(redirect_headers, &match?({"accept", "application/octet-stream"}, &1))
  end

  defmodule CachingHTTPClient do
    @moduledoc false

    def get(_url, _opts) do
      Agent.get_and_update(__MODULE__, fn {calls, responses} ->
        case responses do
          [next | rest] -> {next, {calls + 1, rest}}
          [] -> {{:ok, %Req.Response{status: 500, body: %{}}}, {calls + 1, []}}
        end
      end)
    end
  end

  test "list_recent_releases caches successful responses, bypasses on force: true, expires after TTL, and skips caching errors" do
    ReleaseSourceCache.init()
    ReleaseSourceCache.clear()

    on_exit(fn ->
      ReleaseSourceCache.clear()
    end)

    agent_assets = [
      %{"name" => "serviceradar-agent-release-manifest.json"},
      %{"name" => "serviceradar-agent-release-manifest.sig"}
    ]

    ok_response = fn tag ->
      {:ok,
       %Req.Response{
         status: 200,
         body: [
           %{
             "tag_name" => tag,
             "name" => "ServiceRadar #{tag}",
             "published_at" => "2026-12-28T12:00:00Z",
             "assets" => agent_assets
           }
         ]
       }}
    end

    start_supervised!(%{
      id: CachingHTTPClient,
      start:
        {Agent, :start_link,
         [
           fn ->
             {0,
              [
                {:ok, %Req.Response{status: 502, body: %{}}},
                ok_response.("v1.0.0"),
                ok_response.("v1.0.1"),
                ok_response.("v1.0.2")
              ]}
           end,
           [name: CachingHTTPClient]
         ]}
    })

    Application.put_env(:serviceradar_web_ng, :agent_release_import_http_client, CachingHTTPClient)

    attrs = %{"repo_url" => "https://github.com/carverauto/serviceradar"}

    # Errors are not cached.
    assert {:error, "Recent releases could not be loaded (HTTP 502)"} =
             ReleaseSourceImporter.list_recent_releases(attrs, 5)

    assert {:ok, [%{tag: "v1.0.0"}]} = ReleaseSourceImporter.list_recent_releases(attrs, 5)
    assert {:ok, [%{tag: "v1.0.0"}]} = ReleaseSourceImporter.list_recent_releases(attrs, 5)
    assert {2, _} = Agent.get(CachingHTTPClient, & &1)

    # force: true bypasses the cache and refreshes the cached value.
    assert {:ok, [%{tag: "v1.0.1"}]} =
             ReleaseSourceImporter.list_recent_releases(attrs, 5, force: true)

    assert {:ok, [%{tag: "v1.0.1"}]} = ReleaseSourceImporter.list_recent_releases(attrs, 5)
    assert {3, _} = Agent.get(CachingHTTPClient, & &1)

    # An expired entry triggers a refetch once its TTL has elapsed.
    assert {:ok, [%{tag: "v1.0.2"}]} =
             ReleaseSourceImporter.list_recent_releases(attrs, 5, force: true, cache_ttl_ms: 1)

    Process.sleep(10)

    assert {:error, "Recent releases could not be loaded (HTTP 500)"} =
             ReleaseSourceImporter.list_recent_releases(attrs, 5)

    assert {5, _} = Agent.get(CachingHTTPClient, & &1)
  end
end
