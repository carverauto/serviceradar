defmodule ServiceRadarWebNGWeb.DeviceLive.ArmisDeviceLinkDbTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias ServiceRadar.Infrastructure.Agent
  alias ServiceRadar.Integrations.IntegrationSource
  alias ServiceRadarWebNG.AshTestHelpers
  alias ServiceRadarWebNG.Repo

  @moduletag :web_ng_shared_fixture_db

  setup %{conn: conn} do
    %{conn: log_in_user(conn, AshTestHelpers.admin_user_fixture())}
  end

  test "shows the Armis device ID as text when no integration matches", %{conn: conn} do
    uid =
      insert_device!(%{
        "sync_service_id" => Ecto.UUID.generate(),
        "armis_device_url" => "https://stored.example.com/devices/4242"
      })

    {:ok, view, _html} = live(conn, ~p"/devices/#{uid}")

    assert has_element?(view, ~s(span[title="4242"]), "4242")
    refute has_element?(view, ~s(a[title="4242"]))
  end

  test "links the Armis device ID to the endpoint of the matching integration", %{conn: conn} do
    source = create_source!("https://armis.example.com/")

    uid =
      insert_device!(%{
        "sync_service_id" => source.id,
        "armis_device_url" => "javascript:void(0)"
      })

    {:ok, view, _html} = live(conn, ~p"/devices/#{uid}")

    assert has_element?(view, ~s(a[href="https://armis.example.com/inventory/devices/4242/"]), "4242")
    refute has_element?(view, ~s(a[href^="javascript:"]))
  end

  test "encodes a reported Armis device ID as one path segment", %{conn: conn} do
    source = create_source!("https://armis.example.com")
    uid = insert_device!(%{"sync_service_id" => source.id, "armis_device_id" => "42/42?tab=1"})

    {:ok, view, _html} = live(conn, ~p"/devices/#{uid}")

    assert has_element?(view, ~s(a[href="https://armis.example.com/inventory/devices/42%2F42%3Ftab%3D1/"]))
  end

  test "builds the Armis device link on the endpoint path without its query or fragment", %{conn: conn} do
    with_query = create_source!("https://armis.example.com/console/?region=west")
    with_fragment = create_source!("https://armis.example.com:8443/console#overview")
    query_uid = insert_device!(%{"sync_service_id" => with_query.id})
    fragment_uid = insert_device!(%{"sync_service_id" => with_fragment.id})

    {:ok, query_view, _html} = live(conn, ~p"/devices/#{query_uid}")
    {:ok, fragment_view, _html} = live(conn, ~p"/devices/#{fragment_uid}")

    assert has_element?(query_view, ~s(a[href="https://armis.example.com/console/inventory/devices/4242/"]), "4242")

    assert has_element?(
             fragment_view,
             ~s(a[href="https://armis.example.com:8443/console/inventory/devices/4242/"]),
             "4242"
           )
  end

  test "leaves the credentials of the endpoint out of the Armis device link", %{conn: conn} do
    source = create_source!("https://reader:example-password@armis.example.com:8443/console")
    uid = insert_device!(%{"sync_service_id" => source.id})

    {:ok, view, _html} = live(conn, ~p"/devices/#{uid}")

    assert has_element?(view, ~s(a[href="https://armis.example.com:8443/console/inventory/devices/4242/"]), "4242")
    refute render(view) =~ "example-password"
  end

  test "shows an Armis device ID that is a relative path step as text", %{conn: conn} do
    source = create_source!("https://armis.example.com")

    for id <- [".", ".."] do
      uid = insert_device!(%{"sync_service_id" => source.id, "armis_device_id" => id})

      {:ok, view, _html} = live(conn, ~p"/devices/#{uid}")

      assert has_element?(view, ~s(span[title="#{id}"]), id)
      refute has_element?(view, ~s(a[href^="https://armis.example.com"]))
    end
  end

  test "links only the sync service when the endpoint is not a web address", %{conn: conn} do
    for endpoint <- ["armis.example.com", "https://bad host.example.com"] do
      source = create_source!(endpoint)
      uid = insert_device!(%{"sync_service_id" => source.id})

      {:ok, view, _html} = live(conn, ~p"/devices/#{uid}")

      assert has_element?(view, ~s(span[title="4242"]), "4242")
      refute has_element?(view, ~s(a[title="4242"]))
      assert has_element?(view, ~s(a[href="/settings/networks/integrations/#{source.id}"][title="#{source.id}"]))
    end
  end

  test "links only the sync service when its integration is not Armis", %{conn: conn} do
    source = create_source!("https://netbox.example.com", :netbox)
    uid = insert_device!(%{"sync_service_id" => source.id})

    {:ok, view, _html} = live(conn, ~p"/devices/#{uid}")

    assert has_element?(view, ~s(span[title="4242"]), "4242")
    refute has_element?(view, ~s(a[title="4242"]))
    assert has_element?(view, ~s(a[href="/settings/networks/integrations/#{source.id}"][title="#{source.id}"]))
  end

  test "links the sync service only when its ID is an integration", %{conn: conn} do
    source = create_source!("https://armis.example.com")
    synced_uid = insert_device!(%{"sync_service_id" => source.id})
    discovered_uid = insert_device!(%{"sync_service_id" => "agent-example-01"})

    {:ok, synced, _html} = live(conn, ~p"/devices/#{synced_uid}")
    {:ok, discovered, _html} = live(conn, ~p"/devices/#{discovered_uid}")

    assert has_element?(synced, ~s(a[href="/settings/networks/integrations/#{source.id}"][title="#{source.id}"]))
    assert has_element?(discovered, ~s(span[title="agent-example-01"]), "agent-example-01")
    refute has_element?(discovered, ~s(a[title="agent-example-01"]))
  end

  test "shows the sync service as text to a user who cannot manage integrations", %{conn: conn} do
    source = create_source!("https://armis.example.com")
    uid = insert_device!(%{"sync_service_id" => source.id})
    conn = log_in_user(conn, AshTestHelpers.viewer_user_fixture())

    {:ok, view, _html} = live(conn, ~p"/devices/#{uid}")

    assert has_element?(view, ~s(span[title="#{source.id}"]), source.id)
    refute has_element?(view, ~s(a[href="/settings/networks/integrations/#{source.id}"]))
    assert has_element?(view, ~s(a[href="https://armis.example.com/inventory/devices/4242/"]), "4242")
  end

  test "ignores a stored sync service path when no integration matches", %{conn: conn} do
    sync_service_id = Ecto.UUID.generate()

    uid =
      insert_device!(%{
        "sync_service_id" => sync_service_id,
        "sync_service_path" => "https://stored.example.com/integrations/7"
      })

    {:ok, view, _html} = live(conn, ~p"/devices/#{uid}")

    assert has_element?(view, ~s(span[title="#{sync_service_id}"]), sync_service_id)
    refute has_element?(view, ~s(a[href^="https://stored.example.com"]))
  end

  defp insert_device!(metadata) do
    uid = "sr:armis-link-#{Ecto.UUID.generate()}"
    now = DateTime.truncate(DateTime.utc_now(), :second)

    Repo.insert_all("ocsf_devices", [
      %{
        uid: uid,
        type_id: 0,
        hostname: "host01.example.com",
        metadata: Map.merge(%{"integration_type" => "armis", "armis_device_id" => "4242"}, metadata),
        is_available: true,
        first_seen_time: now,
        last_seen_time: now
      }
    ])

    uid
  end

  defp create_source!(endpoint, source_type \\ :armis) do
    actor = AshTestHelpers.system_actor()
    unique = System.unique_integer([:positive])
    uid = "agent-armis-link-#{unique}"

    # An integration can be created only once an agent is connected.
    Agent
    |> Ash.Changeset.for_create(:register_connected, %{uid: uid, name: uid}, actor: actor)
    |> Ash.create!()

    IntegrationSource
    |> Ash.Changeset.for_create(
      :create,
      %{
        name: "Device Link Source #{unique}",
        source_type: source_type,
        endpoint: endpoint,
        agent_id: uid,
        custom_fields: [],
        northbound_enabled: false,
        northbound_interval_seconds: 3600,
        credentials: %{api_key: "key", api_secret: "secret"}
      },
      actor: actor
    )
    |> Ash.create!()
  end
end
