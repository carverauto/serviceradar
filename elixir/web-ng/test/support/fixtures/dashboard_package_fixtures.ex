defmodule ServiceRadarWebNG.Dashboards.PackageFixtures do
  @moduledoc """
  Invented, enabled dashboard packages and instances for access-control tests.
  """

  import ServiceRadarWebNG.AshTestHelpers, only: [system_actor: 0]

  alias ServiceRadar.Dashboards.DashboardPackage
  alias ServiceRadarWebNG.Dashboards

  @doc "Creates an enabled package and one enabled instance of it, as the system."
  def instance_fixture(attrs \\ %{}) do
    package =
      DashboardPackage
      |> Ash.Changeset.for_create(:create, package_attrs())
      |> Ash.create!(actor: system_actor())
      |> Ash.Changeset.for_update(:enable, %{})
      |> Ash.update!(actor: system_actor())

    {:ok, instance} =
      Dashboards.create_instance(
        package,
        Map.merge(
          %{
            name: "Access Test",
            route_slug: "access-#{System.unique_integer([:positive])}",
            enabled: true,
            placement: :dashboard
          },
          Map.new(attrs)
        ),
        actor: system_actor()
      )

    {package, instance}
  end

  def package_attrs do
    unique = System.unique_integer([:positive])

    %{
      dashboard_id: "com.test.access.#{unique}",
      name: "Access Test",
      version: "0.1.0",
      manifest: %{
        "schema_version" => 1,
        "id" => "com.test.access.#{unique}",
        "name" => "Access Test",
        "version" => "0.1.0",
        "renderer" => %{
          "kind" => "browser_module",
          "interface_version" => "dashboard-browser-module-v1",
          "artifact" => "renderer.js",
          "sha256" => String.duplicate("a", 64),
          "trust" => "trusted"
        },
        "data_frames" => [
          %{"id" => "f1", "query" => "in:wifi_sites limit:1", "encoding" => "json_rows"}
        ],
        "capabilities" => ["srql.execute"]
      },
      renderer: %{
        "kind" => "browser_module",
        "interface_version" => "dashboard-browser-module-v1",
        "artifact" => "renderer.js",
        "sha256" => String.duplicate("a", 64)
      },
      data_frames: [],
      capabilities: [],
      settings_schema: %{},
      wasm_object_key: "dashboards/test/#{unique}.js",
      content_hash: String.duplicate("a", 64),
      verification_status: "verified"
    }
  end
end
