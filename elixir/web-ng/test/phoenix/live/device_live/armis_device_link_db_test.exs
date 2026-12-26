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
    source = create_armis_source!("https://armis.example.com/")

    uid =
      insert_device!(%{
        "sync_service_id" => source.id,
        "armis_device_url" => "javascript:void(0)"
      })

    {:ok, view, _html} = live(conn, ~p"/devices/#{uid}")

    assert has_element?(view, ~s(a[href="https://armis.example.com/inventory/devices/4242/"]), "4242")
    refute has_element?(view, ~s(a[href^="javascript:"]))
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

  defp create_armis_source!(endpoint) do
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
        name: "Armis Link Source #{unique}",
        source_type: :armis,
        endpoint: endpoint,
        agent_id: uid,
        credentials: %{api_key: "key", api_secret: "secret"}
      },
      actor: actor
    )
    |> Ash.create!()
  end
end
