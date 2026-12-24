defmodule ServiceRadarWebNG.Dashboards.DefinitionLoaderTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNG.Dashboards.DefinitionLoader
  alias ServiceRadarWebNG.Dashboards.SystemReports

  @moduletag :db_free

  defp definition(overrides \\ %{}) do
    Map.merge(
      %{
        "version" => 1,
        "slug" => "example",
        "title" => "Example",
        "panels" => [
          %{
            "title" => "A panel",
            "srql_query" => "in:devices limit:20",
            "visual_type" => "table",
            "layout" => %{"x" => 0, "y" => 0, "w" => 6, "h" => 5}
          }
        ]
      },
      overrides
    )
  end

  describe "shipped definitions" do
    test "every definition that ships with the product validates" do
      # The definitions are data, so nothing else would catch a malformed one
      # until a dashboard failed to appear in the library with no explanation.
      assert SystemReports.definition_errors() == []
    end

    test "the shipped set includes all built-in dashboards" do
      slugs = Enum.map(SystemReports.dashboard_specs(), & &1.slug)

      assert SystemReports.new_devices_slug() in slugs
      assert SystemReports.mtr_path_analytics_slug() in slugs
      assert SystemReports.result_ingestion_lanes_slug() in slugs
    end

    test "the new-devices query is still derived from its definition" do
      # Callers outside this module read this; it used to be a module constant.
      assert SystemReports.new_devices_query() =~ "in:devices"
      assert SystemReports.new_devices_query() =~ "first_seen:last_30d"
    end

    test "the loader reports a bad file rather than skipping it" do
      with_definition_dir(
        %{
          "index.json" => index_json([{"broken", "broken.json", true}]),
          "broken.json" => ~s({"version": 1, "slug": "broken"})
        },
        fn dir ->
          assert %{definitions: [], errors: [error]} = DefinitionLoader.load_all(dir)
          assert error =~ "broken.json"
        end
      )
    end

    test "a definition file the index does not list is an error, not an omission" do
      with_definition_dir(
        %{
          "index.json" => index_json([{"example", "example.json", true}]),
          "example.json" => Jason.encode!(definition()),
          "forgotten.json" => Jason.encode!(definition(%{"slug" => "forgotten"}))
        },
        fn dir ->
          assert %{definitions: [%{slug: "example"}], errors: [error]} = DefinitionLoader.load_all(dir)
          assert error =~ "forgotten.json"
          assert error =~ "not listed"
        end
      )
    end

    test "a definition whose slug differs from its index entry is refused" do
      with_definition_dir(
        %{
          "index.json" => index_json([{"advertised", "example.json", true}]),
          "example.json" => Jason.encode!(definition())
        },
        fn dir ->
          assert %{definitions: [], errors: [error]} = DefinitionLoader.load_all(dir)
          assert error =~ "does not match its index entry"
        end
      )
    end

    test "definition files without an index are refused" do
      with_definition_dir(%{"example.json" => Jason.encode!(definition())}, fn dir ->
        assert %{definitions: [], errors: [error]} = DefinitionLoader.load_all(dir)
        assert error =~ "index.json"
      end)
    end

    test "each loaded definition carries its index flag, path and content hash" do
      body = Jason.encode!(definition())

      with_definition_dir(
        %{"index.json" => index_json([{"example", "example.json", false}]), "example.json" => body},
        fn dir ->
          assert %{definitions: [loaded], errors: []} = DefinitionLoader.load_all(dir)
          assert loaded.enabled_by_default == false
          assert loaded.source_path == "example.json"
          assert loaded.content_hash == :sha256 |> :crypto.hash(body) |> Base.encode16(case: :lower)
        end
      )
    end

    test "an unreadable directory yields no definitions and no crash" do
      assert %{definitions: [], errors: []} =
               DefinitionLoader.load_all(Path.join(System.tmp_dir!(), "sr_defs_absent"))
    end
  end

  defp index_json(entries) do
    Jason.encode!(%{
      "version" => 1,
      "reports" =>
        Enum.map(entries, fn {slug, path, enabled} ->
          %{"slug" => slug, "path" => path, "enabled_by_default" => enabled}
        end)
    })
  end

  defp with_definition_dir(files, fun) do
    dir = Path.join(System.tmp_dir!(), "sr_defs_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    Enum.each(files, fn {name, body} -> File.write!(Path.join(dir, name), body) end)

    try do
      fun.(dir)
    after
      File.rm_rf!(dir)
    end
  end
end
