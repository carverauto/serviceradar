defmodule ServiceRadarWebNGWeb.Plugins.CatalogViewTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNG.Plugins.FirstPartyImporter
  alias ServiceRadarWebNG.Plugins.FirstPartyReleaseClient
  alias ServiceRadarWebNGWeb.Plugins.CatalogView
  alias ServiceRadarWebNGWeb.Plugins.CatalogView.Row

  @moduletag :unit
  @moduletag :db_free

  @all FirstPartyReleaseClient.admin_all_releases_sentinel()
  @repo_url "https://github.com/example-org/wasm-plugins"
  @digest "sha256:" <> String.duplicate("a", 64)
  @summary %{loaded: 3, scanned_releases: 2, indexed_releases: 2, index_asset_name: "wasm-plugin-index.json"}
  @banner_tail " Loaded 3 entry(s) from 2 indexed release(s)."
  @lookup_failed "The import state of the catalog entries could not be loaded; reload the page."

  @stored_v1 %{
    id: "00000000-0000-4000-8000-000000000001",
    plugin_id: "alpha-plugin",
    name: "Alpha Plugin",
    version: "1.0.0",
    source_repo_url: @repo_url,
    source_release_tag: "v1.0.0",
    source_bundle_digest: @digest,
    verification_status: "verified",
    status: :approved,
    inserted_at: ~U[2026-01-02 03:04:05Z],
    updated_at: ~U[2026-01-03 03:04:05Z]
  }
  @stored_v2 %{@stored_v1 | id: "00000000-0000-4000-8000-000000000002", source_release_tag: "v2.0.0"}

  @dom_v2 "admin-plugin-catalog-alpha-2dplugin-1-2e0-2e0-v2-2e0-2e0-updated-at"
  @dom_all "admin-plugin-catalog-alpha-2dplugin-1-2e0-2e0-updated-at"

  defp entry(release_tag, overrides \\ %{}) do
    Map.merge(
      %{
        plugin_id: "alpha-plugin",
        name: "Alpha Plugin",
        version: "1.0.0",
        release_tag: release_tag,
        repo_url: @repo_url,
        bundle_digest: @digest,
        index_entry: %{
          "bundle_url" => "https://downloads.example.com/#{release_tag}/alpha-plugin.zip",
          "upload_signature_url" => "https://downloads.example.com/#{release_tag}/alpha-plugin.upload-signature.json"
        }
      },
      overrides
    )
  end

  defp build(listed, stored, release_tag, extra \\ %{}) do
    in_view = if release_tag == @all, do: listed, else: Enum.filter(listed, &(&1.release_tag == release_tag))

    stored_state =
      case stored do
        {:error, _message} = error -> error
        packages -> {:ok, %{index: Map.new(packages, &{{&1.plugin_id, &1.version}, &1}), repository: packages}}
      end

    %{
      selection: FirstPartyImporter.release_selection(in_view),
      stored: stored_state,
      release_tag: release_tag,
      summary: @summary,
      repository_selected?: true,
      loading?: false,
      load_failed?: false,
      importing?: false
    }
    |> Map.merge(extra)
    |> CatalogView.build()
  end

  defp import_ready_row(release_tag, dom_id) do
    %Row{
      plugin_id: "alpha-plugin",
      name: "Alpha Plugin",
      version: "1.0.0",
      release_tag: release_tag,
      status: "import-ready",
      status_variant: "success",
      package: nil,
      updated_at: nil,
      dom_id: dom_id,
      importable?: true,
      import_all?: true
    }
  end

  defp stored_row(package, release_tag, dom_id) do
    %Row{
      plugin_id: "alpha-plugin",
      name: "Alpha Plugin",
      version: "1.0.0",
      release_tag: release_tag,
      status: :approved,
      status_variant: "success",
      package: package,
      updated_at: ~U[2026-01-03 03:04:05Z],
      dom_id: dom_id,
      importable?: false,
      import_all?: false
    }
  end

  defp offered(rows, extra \\ %{}) do
    struct!(
      %CatalogView{
        rows: rows,
        counts: %{importable: 1, imported: 0, total: 1},
        import_all_label: "Import All (1)",
        import_all_enabled?: true,
        import_all_keys: [{"alpha-plugin", "1.0.0", "v2.0.0"}],
        banner: "Showing 1 first-party plugin entry(s) from release v2.0.0." <> @banner_tail
      },
      extra
    )
  end

  defp imported(row, banner_release) do
    %CatalogView{
      rows: [row],
      counts: %{importable: 0, imported: 1, total: 1},
      import_all_label: "All 1 imported",
      import_all_enabled?: false,
      import_all_keys: [],
      banner: "Showing 1 first-party plugin entry(s) from release #{banner_release}." <> @banner_tail
    }
  end

  test "one release with an entry nothing stores offers it for import" do
    assert build([entry("v2.0.0")], [], "v2.0.0") == offered([import_ready_row("v2.0.0", @dom_v2)])
  end

  test "one release with an entry stored from that release shows the stored package" do
    assert build([entry("v2.0.0")], [@stored_v2], "v2.0.0") ==
             imported(stored_row(@stored_v2, "v2.0.0", @dom_v2), "v2.0.0")
  end

  test "all releases show a version stored from the older release as that stored package, not the newer offer" do
    listed = [entry("v2.0.0"), entry("v1.0.0")]

    assert build(listed, [@stored_v1], @all) ==
             %{
               imported(stored_row(@stored_v1, "v1.0.0", @dom_all), "v1.0.0")
               | repeat_notes: ["alpha-plugin 1.0.0 is also published in release v2.0.0"]
             }
  end

  test "all releases show a version two releases publish once, from the first release, with a neutral note" do
    listed = [entry("v2.0.0"), entry("v1.0.0")]

    assert build(listed, [], @all) ==
             offered([import_ready_row("v2.0.0", @dom_all)],
               repeat_notes: ["alpha-plugin 1.0.0 is also published in release v1.0.0"]
             )
  end

  for {case_name, left_out_entry, left_out, left_out_text} <- [
        {"a duplicate in one index", quote(do: entry("v2.0.0")),
         %{
           "plugin_id" => "alpha-plugin",
           "version" => "1.0.0",
           "reason" => "the release index lists this plugin id and version more than once"
         },
         "Not offered for import (1): alpha-plugin 1.0.0 - the release index lists this plugin id and version more than once"},
        {"an entry without a version", quote(do: entry("v2.0.0", %{plugin_id: "beta-plugin", version: nil})),
         %{
           "plugin_id" => "beta-plugin",
           "version" => nil,
           "reason" => "the release index lists an entry without a version"
         }, "Not offered for import (1): beta-plugin - the release index lists an entry without a version"}
      ] do
    test "one release with #{case_name} offers the usable entry and names the left-out one" do
      listed = [entry("v2.0.0"), unquote(left_out_entry)]

      assert build(listed, [], "v2.0.0") ==
               offered([import_ready_row("v2.0.0", @dom_v2)],
                 left_out: [unquote(Macro.escape(left_out))],
                 left_out_text: unquote(left_out_text)
               )
    end
  end

  test "an entry without a complete artifact location before a usable duplicate offers the usable one" do
    unsigned = entry("v2.0.0", %{index_entry: %{"bundle_url" => "https://downloads.example.com/v2.0.0/alpha-plugin.zip"}})

    assert build([unsigned, entry("v2.0.0")], [], "v2.0.0") ==
             offered([import_ready_row("v2.0.0", @dom_v2)],
               left_out: [
                 %{
                   "plugin_id" => "alpha-plugin",
                   "version" => "1.0.0",
                   "reason" => "the release index lists no complete artifact location"
                 }
               ],
               left_out_text:
                 "Not offered for import (1): alpha-plugin 1.0.0 - the release index lists no complete artifact location"
             )
  end

  test "a failed stored-package lookup shows no rows, no counts and the lookup message" do
    assert build([entry("v2.0.0")], {:error, @lookup_failed}, "v2.0.0") ==
             %CatalogView{
               rows: [],
               counts: %{importable: 0, imported: 0, total: 0},
               import_all_label: "Import All",
               import_all_enabled?: false,
               import_all_keys: [],
               banner: nil,
               lookup_message: @lookup_failed,
               empty?: false
             }
  end

  test "an import in progress disables Import All and says so" do
    assert build([entry("v2.0.0")], [], "v2.0.0", %{importing?: true}) ==
             offered([import_ready_row("v2.0.0", @dom_v2)], import_all_label: "Importing…", import_all_enabled?: false)
  end

  for {view, release_tag, dom_id} <- [{"all releases", @all, @dom_all}, {"one release", "v2.0.0", @dom_v2}] do
    test "#{view} offer a version that a stored package of the repository without a release tag also has" do
      untagged = %{@stored_v1 | id: "00000000-0000-4000-8000-000000000004", source_release_tag: nil, status: :staged}

      assert build([entry("v2.0.0")], [untagged], unquote(release_tag)) ==
               offered([import_ready_row("v2.0.0", unquote(dom_id))])
    end

    test "#{view} keep an entry whose version a reviewed stored package without a release tag holds with other bytes" do
      reviewed = %{
        @stored_v1
        | id: "00000000-0000-4000-8000-000000000005",
          source_release_tag: nil,
          source_bundle_digest: "sha256:" <> String.duplicate("b", 64)
      }

      assert build([entry("v2.0.0")], [reviewed], unquote(release_tag)) ==
               %CatalogView{
                 rows: [
                   %{
                     import_ready_row("v2.0.0", unquote(dom_id))
                     | status: "kept (reviewed)",
                       importable?: false,
                       import_all?: false
                   }
                 ],
                 counts: %{importable: 0, imported: 0, total: 1},
                 import_all_label: "Import All",
                 import_all_enabled?: false,
                 import_all_keys: [],
                 banner: "Showing 1 first-party plugin entry(s) from release v2.0.0." <> @banner_tail
               }
    end

    test "#{view} leave out of Import All an entry whose version an upload replaced on a package without a release tag" do
      replaced = %{
        @stored_v1
        | id: "00000000-0000-4000-8000-000000000006",
          source_release_tag: nil,
          status: :staged,
          verification_status: "replaced_by_upload"
      }

      assert build([entry("v2.0.0")], [replaced], unquote(release_tag)) ==
               %CatalogView{
                 rows: [%{import_ready_row("v2.0.0", unquote(dom_id)) | import_all?: false}],
                 counts: %{importable: 0, imported: 0, total: 1},
                 import_all_label: "Import All",
                 import_all_enabled?: false,
                 import_all_keys: [],
                 banner: "Showing 1 first-party plugin entry(s) from release v2.0.0." <> @banner_tail
               }
    end
  end

  test "with no release to select, a stored package of the repository without a release tag is no row" do
    github_package = %{@stored_v1 | id: "00000000-0000-4000-8000-000000000003", source_release_tag: nil}
    no_index = %{loaded: 0, scanned_releases: 2, indexed_releases: 0, index_asset_name: "wasm-plugin-index.json"}

    assert build([], [github_package], nil, %{summary: no_index}) ==
             %CatalogView{
               rows: [],
               counts: %{importable: 0, imported: 0, total: 0},
               import_all_label: "Import All",
               import_all_enabled?: false,
               import_all_keys: [],
               banner:
                 "Scanned 2 recent GitHub release(s), but none had wasm-plugin-index.json. " <>
                   "Publish the Wasm plugin import index to a release before importing.",
               empty?: true
             }
  end

  test "no selected repository shows the no-repository banner and no empty state" do
    assert build([], [], nil, %{repository_selected?: false, summary: nil}) ==
             %CatalogView{
               rows: [],
               counts: %{importable: 0, imported: 0, total: 0},
               import_all_label: "Import All",
               banner: "No enabled plugin repository. Add one, or enable an existing one, to browse a catalog.",
               empty?: false
             }
  end
end
