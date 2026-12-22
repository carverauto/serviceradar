defmodule ServiceRadarWebNG.Plugins.NativeAddonExtraSourcesTest do
  @moduledoc """
  DB-free tests for generic additional trusted native add-on catalog sources
  (`extra_sources` under `:serviceradar_web_ng, :native_addon_import`).
  """

  use ExUnit.Case, async: false

  alias ServiceRadarWebNG.Plugins.FirstPartyReleaseClient
  alias ServiceRadarWebNG.Plugins.ImportFailureMessages
  alias ServiceRadarWebNG.Plugins.NativeAddonImporter
  alias ServiceRadarWebNG.Plugins.NativeAddonSync

  @moduletag :db_free

  @index_media_type "application/vnd.serviceradar.native-addon.index.v1+json"
  @oci_index_ref "registry.carverauto.dev/partner-addons/native-addon-index:latest"
  @oci_index_digest "sha256:" <> String.duplicate("1", 64)
  @public_index_url "https://1.1.1.1/native-addon-index.json"

  defmodule StubCosignVerifier do
    @moduledoc false

    def verify(artifact) do
      Process.put(:extra_sources_cosign_calls, [artifact | Process.get(:extra_sources_cosign_calls, [])])

      case Process.get(:extra_sources_cosign_result) do
        nil ->
          {:ok,
           %{"status" => "verified", "log_id" => String.duplicate("a", 64), "log_index" => 1, "integrated_time" => 1}}

        result ->
          result
      end
    end
  end

  defmodule StubHttpClient do
    @moduledoc false

    def fetch_body(url, opts), do: get(url, opts)

    def get(url, opts) do
      headers = Keyword.get(opts, :headers, [])
      Process.put(:extra_sources_http_requests, [{url, headers} | Process.get(:extra_sources_http_requests, [])])

      handler = Process.get(:extra_sources_http_handler)
      handler.(url, headers)
    end
  end

  setup do
    original_http = Application.get_env(:serviceradar_web_ng, :first_party_plugin_import_http_client)
    original_cosign = Application.get_env(:serviceradar_web_ng, :first_party_plugin_cosign_verifier)
    original_native = Application.get_env(:serviceradar_web_ng, :native_addon_import)
    original_first_party = Application.get_env(:serviceradar_web_ng, :first_party_plugin_import)

    Application.put_env(:serviceradar_web_ng, :first_party_plugin_import_http_client, StubHttpClient)
    Application.put_env(:serviceradar_web_ng, :first_party_plugin_cosign_verifier, StubCosignVerifier)

    Process.delete(:extra_sources_cosign_calls)
    Process.delete(:extra_sources_cosign_result)
    Process.delete(:extra_sources_http_requests)

    on_exit(fn ->
      restore_env(:first_party_plugin_import_http_client, original_http)
      restore_env(:first_party_plugin_cosign_verifier, original_cosign)
      restore_env(:native_addon_import, original_native)
      restore_env(:first_party_plugin_import, original_first_party)
    end)

    :ok
  end

  defp restore_env(key, nil), do: Application.delete_env(:serviceradar_web_ng, key)
  defp restore_env(key, value), do: Application.put_env(:serviceradar_web_ng, key, value)

  defp sha256_digest(bytes) do
    "sha256:" <> (:sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower))
  end

  defp sample_index_json(release_tag, addon_id, version, oci_ref) do
    Jason.encode!(%{
      "schema_version" => 1,
      "release_tag" => release_tag,
      "addons" => [
        %{
          "addon_id" => addon_id,
          "name" => "Partner Addon",
          "version" => version,
          "oci_ref" => oci_ref,
          "oci_digest" => "sha256:" <> String.duplicate("2", 64),
          "bundle_digest" => "sha256:" <> String.duplicate("3", 64),
          "artifacts" => [
            %{
              "os" => "linux",
              "arch" => "amd64",
              "tarball_sha256" => String.duplicate("4", 64),
              "tarball_digest" => "sha256:" <> String.duplicate("4", 64),
              "signature_digest" => "sha256:" <> String.duplicate("5", 64)
            }
          ]
        }
      ]
    })
  end

  test "configured_extra_sources parses inline oci, github, and https sources and file-backed entries" do
    tmp_dir = Path.join(System.tmp_dir!(), "sr-extra-sources-#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp_dir)
    on_exit(fn -> File.rm_rf!(tmp_dir) end)

    token_file = Path.join(tmp_dir, "token.txt")
    File.write!(token_file, "file-secret-token\n")

    sources_file = Path.join(tmp_dir, "sources.json")

    File.write!(
      sources_file,
      Jason.encode!([
        %{
          "name" => "file-https",
          "type" => "https",
          "index_url" => "https://catalog.example.com/native-addon-index.json",
          "token_file" => token_file
        }
      ])
    )

    Application.put_env(:serviceradar_web_ng, :native_addon_import,
      repo_url: "https://github.com/carverauto/serviceradar",
      extra_sources: [
        %{
          "name" => "private-oci",
          "type" => "oci",
          "oci_ref" => @oci_index_ref,
          "cosign_public_key" => "PEM-DATA"
        },
        %{
          "name" => "partner-gh",
          "type" => "github",
          "repo_url" => "https://github.com/example-org/addons",
          "token" => "ghp_example"
        },
        %{"name" => "invalid-empty"},
        %{"name" => "untyped", "index_url" => "https://catalog.example.com/untyped.json"}
      ],
      extra_sources_file: sources_file
    )

    sources = NativeAddonImporter.configured_extra_sources()

    assert Enum.map(sources, &{&1.name, &1.type}) == [
             {"private-oci", :oci},
             {"partner-gh", :github},
             {"file-https", :https}
           ]

    [oci, gh, https] = sources
    assert oci.cosign_public_key == "PEM-DATA"
    assert gh.token == "ghp_example"
    assert https.token == "file-secret-token"
  end

  test "list_source_addons verifies cosign signature and blob digest for private OCI catalog source" do
    index_bytes =
      sample_index_json(
        "v0.2.0",
        "partner-signer",
        "0.2.0",
        "registry.carverauto.dev/partner-addons/partner-signer:v0.2.0"
      )

    index_blob_digest = sha256_digest(index_bytes)

    manifest = %{
      "schemaVersion" => 2,
      "layers" => [
        %{"mediaType" => @index_media_type, "digest" => index_blob_digest, "size" => byte_size(index_bytes)}
      ]
    }

    docker_config =
      Jason.encode!(%{
        "auths" => %{
          "registry.carverauto.dev" => %{"username" => "robot$reader", "password" => "secret-pass"}
        }
      })

    Process.put(:extra_sources_http_handler, fn url, headers ->
      cond do
        String.contains?(url, "/v2/partner-addons/native-addon-index/manifests/latest") ->
          if Enum.any?(headers, fn {k, v} -> String.downcase(k) == "authorization" and v == "Bearer oci-tok" end) do
            {:ok,
             %Req.Response{
               status: 200,
               body: manifest,
               headers: %{"docker-content-digest" => [@oci_index_digest]}
             }}
          else
            {:ok,
             %Req.Response{
               status: 401,
               body: "",
               headers: %{
                 "www-authenticate" => [
                   ~s(Bearer realm="https://registry.carverauto.dev/service/token",service="harbor-registry",scope="repository:partner-addons/native-addon-index:pull")
                 ]
               }
             }}
          end

        String.starts_with?(url, "https://registry.carverauto.dev/service/token") ->
          expected_basic = "Basic " <> Base.encode64("robot$reader:secret-pass")

          assert Enum.any?(headers, fn {k, v} ->
                   String.downcase(k) == "authorization" and v == expected_basic
                 end)

          {:ok, %Req.Response{status: 200, body: %{"token" => "oci-tok"}}}

        String.ends_with?(url, "/manifests/sha256-#{String.duplicate("1", 64)}.sig") ->
          {:ok,
           %Req.Response{
             status: 200,
             body: %{"layers" => [%{"annotations" => %{"dev.cosignproject.cosign/signature" => "sig"}}]}
           }}

        String.ends_with?(url, "/blobs/#{index_blob_digest}") ->
          {:ok, %Req.Response{status: 200, body: index_bytes}}

        true ->
          {:ok, %Req.Response{status: 404, body: ""}}
      end
    end)

    source = %{
      "name" => "partner-oci",
      "type" => "oci",
      "oci_ref" => @oci_index_ref,
      "cosign_public_key" => "CUSTOM-PUB-KEY",
      "registry_docker_config_json" => docker_config
    }

    assert {:ok, [addon]} = NativeAddonImporter.list_source_addons(source)
    assert addon.addon_id == "partner-signer"
    assert addon.version == "0.2.0"
    assert addon.release_tag == "v0.2.0"
    assert addon.source_name == "partner-oci"
    assert addon.import_ready? == true

    assert [
             %{
               ref: @oci_index_ref,
               digest: @oci_index_digest,
               cosign_public_key: "CUSTOM-PUB-KEY",
               registry_docker_config_json: ^docker_config
             }
           ] =
             Process.get(:extra_sources_cosign_calls)
  end

  test "list_recent_addons_with_summary merges primary and extra sources and isolates extra-source failures" do
    primary_index =
      sample_index_json(
        "v1.12.0",
        "primary-addon",
        "1.12.0",
        "registry.carverauto.dev/serviceradar/native-addon-primary:v1.12.0"
      )

    extra_index =
      sample_index_json(
        "v0.2.0",
        "extra-addon",
        "0.2.0",
        "registry.carverauto.dev/partner-addons/native-addon-extra:v0.2.0"
      )

    extra_blob_digest = sha256_digest(extra_index)

    Process.put(:extra_sources_http_handler, fn url, _headers ->
      cond do
        String.contains?(url, "api.github.com/repos/carverauto/serviceradar/releases?per_page=") ->
          {:ok,
           %Req.Response{
             status: 200,
             body: [
               %{
                 "tag_name" => "v1.12.0",
                 "html_url" => "https://github.com/carverauto/serviceradar/releases/tag/v1.12.0",
                 "assets" => [
                   %{
                     "name" => "serviceradar-native-addon-index.json",
                     "browser_download_url" =>
                       "https://github.com/carverauto/serviceradar/releases/download/v1.12.0/serviceradar-native-addon-index.json"
                   }
                 ]
               }
             ]
           }}

        String.ends_with?(url, "/serviceradar-native-addon-index.json") ->
          {:ok, %Req.Response{status: 200, body: primary_index}}

        String.contains?(url, "/v2/partner-addons/native-addon-index/manifests/latest") ->
          {:ok,
           %Req.Response{
             status: 200,
             body: %{"layers" => [%{"mediaType" => @index_media_type, "digest" => extra_blob_digest}]},
             headers: %{"docker-content-digest" => [@oci_index_digest]}
           }}

        String.ends_with?(url, "/manifests/sha256-#{String.duplicate("1", 64)}.sig") ->
          {:ok,
           %Req.Response{
             status: 200,
             body: %{"layers" => [%{"annotations" => %{"dev.cosignproject.cosign/signature" => "sig"}}]}
           }}

        String.ends_with?(url, "/blobs/#{extra_blob_digest}") ->
          {:ok, %Req.Response{status: 200, body: extra_index}}

        String.contains?(url, "/v2/partner-addons/broken-index/manifests/latest") ->
          {:ok, %Req.Response{status: 403, body: ""}}

        true ->
          {:ok, %Req.Response{status: 404, body: ""}}
      end
    end)

    Application.put_env(:serviceradar_web_ng, :native_addon_import,
      repo_url: "https://github.com/carverauto/serviceradar",
      extra_sources: [
        %{"name" => "partner-ok", "type" => "oci", "oci_ref" => @oci_index_ref},
        %{
          "name" => "partner-broken",
          "type" => "oci",
          "oci_ref" => "registry.carverauto.dev/partner-addons/broken-index:latest"
        }
      ]
    )

    assert {:ok, summary} = NativeAddonImporter.list_recent_addons_with_summary(%{}, 5)

    assert Enum.map(summary.addons, &{&1.addon_id, &1.release_tag, Map.get(&1, :source_name)}) == [
             {"primary-addon", "v1.12.0", nil},
             {"extra-addon", "v0.2.0", "partner-ok"}
           ]

    assert [
             %{
               release_tag: "partner-broken",
               reason: {:catalog_source_unavailable, "partner-broken", {:oci_manifest_http_error, 403}}
             }
           ] =
             summary.failed_releases

    assert ImportFailureMessages.reason_to_text(hd(summary.failed_releases).reason) =~
             "catalog source partner-broken could not be loaded"
  end

  test "NativeAddonSync.candidates selects newest release independently per source and preserves source_name" do
    addons = [
      %{
        addon_id: "primary-a",
        version: "1.12.0",
        release_tag: "v1.12.0",
        import_ready?: true,
        oci_ref: "r/a:1",
        oci_digest: "d1",
        bundle_digest: "b1"
      },
      %{
        addon_id: "primary-old",
        version: "1.11.0",
        release_tag: "v1.11.0",
        import_ready?: true,
        oci_ref: "r/o:1",
        oci_digest: "d2",
        bundle_digest: "b2"
      },
      %{
        addon_id: "extra-a",
        version: "0.2.0",
        release_tag: "v0.2.0",
        source_name: "partner-oci",
        import_ready?: true,
        oci_ref: "r/e:2",
        oci_digest: "d3",
        bundle_digest: "b3"
      },
      %{
        addon_id: "extra-old",
        version: "0.1.0",
        release_tag: "v0.1.0",
        source_name: "partner-oci",
        import_ready?: true,
        oci_ref: "r/e:1",
        oci_digest: "d4",
        bundle_digest: "b4"
      }
    ]

    candidates = NativeAddonSync.candidates(addons)

    assert Enum.map(candidates, &{&1.addon_id, &1.release_tag}) == [
             {"primary-a", "v1.12.0"},
             {"extra-a", "v0.2.0"}
           ]

    extra_attrs = NativeAddonSync.import_attrs(Enum.at(candidates, 1))
    assert extra_attrs.source_name == "partner-oci"
  end

  test "validate_oci_registry honors per-source trusted registry and rejects untrusted hosts" do
    assert :ok == FirstPartyReleaseClient.validate_oci_registry("registry.carverauto.dev", %{})

    assert {:error, :untrusted_oci_registry} ==
             FirstPartyReleaseClient.validate_oci_registry("registry.example.com", %{})

    custom_repo = %{oci_registry: "registry.example.com"}
    assert :ok == FirstPartyReleaseClient.validate_oci_registry("registry.example.com", custom_repo)

    assert {:error, :untrusted_oci_registry} ==
             FirstPartyReleaseClient.validate_oci_registry("registry.carverauto.dev", custom_repo)
  end

  test "configured_extra_sources rejects every source sharing a name, including generated names" do
    Application.put_env(:serviceradar_web_ng, :native_addon_import,
      extra_sources: [
        %{"name" => "dup", "type" => "https", "index_url" => "https://a.example.com/index.json"},
        %{"name" => "dup", "type" => "https", "index_url" => "https://b.example.com/index.json"},
        %{"name" => "extra-source-4", "type" => "https", "index_url" => "https://c.example.com/index.json"},
        %{"type" => "https", "index_url" => "https://d.example.com/index.json"},
        %{"name" => "unique", "type" => "https", "index_url" => "https://e.example.com/index.json"}
      ]
    )

    assert Enum.map(NativeAddonImporter.configured_extra_sources(), & &1.name) == ["unique"]
  end

  test "list_recent_addons_with_summary keeps extra sources when the primary catalog is unavailable" do
    extra_index =
      sample_index_json("v0.3.0", "extra-addon", "0.3.0", "registry.carverauto.dev/partner-addons/extra:v0.3.0")

    Process.put(:extra_sources_http_handler, fn url, _headers ->
      cond do
        String.contains?(url, "api.github.com/repos/carverauto/serviceradar/releases") ->
          {:ok, %Req.Response{status: 503, body: ""}}

        url == @public_index_url ->
          {:ok, %Req.Response{status: 200, body: extra_index}}

        true ->
          {:ok, %Req.Response{status: 404, body: ""}}
      end
    end)

    Application.put_env(:serviceradar_web_ng, :native_addon_import,
      repo_url: "https://github.com/carverauto/serviceradar",
      extra_sources: [%{"name" => "partner-https", "type" => "https", "index_url" => @public_index_url}]
    )

    assert {:ok, summary} = NativeAddonImporter.list_recent_addons_with_summary(%{}, 5)
    assert Enum.map(summary.addons, &{&1.addon_id, &1.source_name}) == [{"extra-addon", "partner-https"}]

    assert [%{reason: {:catalog_source_unavailable, "https://github.com/carverauto/serviceradar", _}}] =
             summary.failed_releases

    assert {:error, _reason} =
             NativeAddonImporter.list_recent_addons_with_summary(%{include_extra_sources: false}, 5)
  end

  test "a malformed HTTPS catalog fails that source without raising" do
    malformed =
      Jason.encode!(%{
        "release_tag" => %{"nested" => "object"},
        "addons" => [%{"addon_id" => %{"x" => 1}, "version" => ["1"]}, "not-a-map"]
      })

    Process.put(:extra_sources_http_handler, fn _url, _headers ->
      {:ok, %Req.Response{status: 200, body: malformed}}
    end)

    source = %{"name" => "malformed", "type" => "https", "index_url" => @public_index_url}
    assert {:ok, []} = NativeAddonImporter.list_source_addons(source)
  end

  test "an HTTPS catalog larger than the index ceiling is refused" do
    oversized = Jason.encode!(%{"addons" => [], "padding" => String.duplicate("x", 4 * 1024 * 1024)})

    Process.put(:extra_sources_http_handler, fn _url, _headers ->
      {:ok, %Req.Response{status: 200, body: oversized}}
    end)

    source = %{"name" => "big", "type" => "https", "index_url" => @public_index_url}
    assert {:error, :response_too_large} = NativeAddonImporter.list_source_addons(source)
  end

  test "a source's registry docker config replaces the inherited json and file settings as a unit" do
    inherited = [registry_docker_config_json: ~s({"auths":{}}), registry_docker_config_file: "/inherited/config.json"]

    merged =
      FirstPartyReleaseClient.with_source_registry_config(inherited, %{
        registry_docker_config_file: "/source/config.json"
      })

    assert Keyword.get(merged, :registry_docker_config_json) == nil
    assert Keyword.get(merged, :registry_docker_config_file) == "/source/config.json"

    assert FirstPartyReleaseClient.with_source_registry_config(inherited, %{}) == inherited
  end
end
