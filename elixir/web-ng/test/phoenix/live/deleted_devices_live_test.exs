defmodule ServiceRadarWebNGWeb.DeletedDevicesLiveTest do
  @moduledoc """
  "Deleted, still seen" against the database: which devices are listed, what each action writes,
  and who may take it. Every read is filtered to a sweep group of the test's own, so rows from
  another test cannot change the result.
  """
  use ServiceRadarWebNGWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias ServiceRadar.Identity.DeviceLookup
  alias ServiceRadar.Infrastructure.Agent
  alias ServiceRadar.Inventory.DeletedDeviceSighting
  alias ServiceRadar.Inventory.DeletedDeviceSightings
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Repo
  alias ServiceRadar.SweepJobs.SweepGroup
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.AshTestHelpers
  alias ServiceRadarWebNG.Devices.DeletedStillSeen
  alias ServiceRadarWebNG.Devices.DeletedStillSeen.Decisions
  alias ServiceRadarWebNG.Devices.DeletedStillSeen.Observers

  require Ash.Query

  @moduletag :web_ng_shared_fixture_db

  setup do
    group =
      SweepGroup
      |> Ash.Changeset.for_create(:create, %{name: "Sweep #{System.unique_integer([:positive])}"},
        actor: AshTestHelpers.system_actor()
      )
      |> Ash.create!()

    %{group: group, filter: %{sweep_group_id: group.id}}
  end

  describe "an operator" do
    setup %{conn: conn} do
      operator = AshTestHelpers.operator_user_fixture()
      %{conn: log_in_user(conn, operator), operator: operator, scope: Scope.for_user(operator)}
    end

    test "sees who deleted a device, what finds it and what it now reports", ctx do
      device = deleted_device!(%{hostname: "old01.example.com"}, to_string(ctx.operator.id))
      see(device, ctx.group.id, hostname: "new01.example.com")

      {:ok, view, _html} = live(ctx.conn, view_path(ctx.group))

      assert has_element?(view, row(device), "old01.example.com")
      assert has_element?(view, row(device), device.ip)
      assert has_element?(view, row(device), to_string(ctx.operator.email))
      assert has_element?(view, row(device), ctx.group.name)
      assert has_element?(view, "#{row(device)} [data-reported=hostname]", "new01.example.com")
    end

    test "names a plugin observer by the package its agent runs during a rollout", ctx do
      %{assignment: assignment, agent: agent, candidate: candidate} = rolled_out_assignment!()

      observer = %{name: "#{candidate.name} on #{agent}", target: {:plugin, candidate.id}}

      assert Observers.resolve(ctx.scope, [{:sync, assignment}, {:camera, assignment}]) ==
               %{{:sync, assignment} => observer, {:camera, assignment} => observer}
    end

    test "gets devices with an agent online first, one row and one count per device", ctx do
      gateway = AshTestHelpers.gateway_fixture()
      [running, stopped, quiet] = devices = for _ <- 1..3, do: deleted_device!()

      for {device, agent} <- [
            {running, connected_agent!(gateway)},
            {stopped, AshTestHelpers.agent_fixture(gateway)}
          ] do
        DeletedDeviceSightings.record(:agent, [%{device_uid: device.uid, observer_ref: agent.uid}])
      end

      # The most recently seen last, so that only the online agent can put its device first.
      for device <- devices, do: see(device, ctx.group.id)

      assert {:ok, 3} = DeletedStillSeen.count(ctx.scope, ctx.filter)

      assert {1, [running.uid, quiet.uid, stopped.uid]} == page!(ctx, 1)
      assert {1, [running.uid, quiet.uid, stopped.uid]} == page!(ctx, 2)
    end

    test "keeps a device deleted until something new is reported", ctx do
      device = deleted_device!()
      see(device, ctx.group.id, hostname: "seen01.example.com")
      {:ok, view, _html} = live(ctx.conn, view_path(ctx.group))

      click(view, device, "keep")

      refute has_element?(view, row(device))
      assert {:ok, 0} = DeletedStillSeen.count(ctx.scope, ctx.filter)
      assert [%{acknowledged: true, acknowledged_by: by}] = sightings(device)
      assert by == to_string(ctx.operator.email)

      view |> element("#deleted-seen-show-kept") |> render_click()
      assert has_element?(view, row(device), "Kept")

      # Something else finding it takes it off this sweep's Kept deleted tab, not onto its count.
      DeletedDeviceSightings.record(:mapper, [%{device_uid: device.uid, observer_ref: Ecto.UUID.generate()}])
      view |> element("#deleted-seen-refresh") |> render_click()
      refute has_element?(view, row(device))
      assert {:ok, 0} = DeletedStillSeen.count(ctx.scope, ctx.filter)

      see(device, ctx.group.id, hostname: "seen02.example.com")
      assert {:ok, 1} = DeletedStillSeen.count(ctx.scope, ctx.filter)
    end

    test "does not acknowledge a report that arrived after the page was loaded", ctx do
      device = deleted_device!()
      see(device, ctx.group.id, hostname: "seen01.example.com")
      {:ok, view, _html} = live(ctx.conn, view_path(ctx.group))
      see(device, ctx.group.id, hostname: "seen02.example.com")

      click(view, device, "keep")

      assert has_element?(view, "[role=alert]", "Something new was reported")
      assert has_element?(view, row(device), "seen02.example.com")
      assert [%{acknowledged: false}] = sightings(device)
    end

    test "acts on the reports it showed, not on ones loaded while a click was queued", ctx do
      device = deleted_device!()
      see(device, ctx.group.id, hostname: "seen01.example.com")
      {:ok, view, _html} = live(ctx.conn, view_path(ctx.group))
      shown = rendered_reports(view, device, "keep")

      see(device, ctx.group.id, hostname: "seen02.example.com")
      view |> element("#deleted-seen-refresh") |> render_click()
      assert has_element?(view, row(device), "seen02.example.com")

      for {event, extra} <- [{"keep", %{}}, {"add_as_new", %{"address" => device.ip}}] do
        html = render_click(view, event, Map.merge(extra, %{"uid" => device.uid, "reports" => shown}))
        assert html =~ "Something new was reported"
        assert render_click(view, event, Map.put(extra, "uid", device.uid)) =~ "Something new was reported"
      end

      assert [%{acknowledged: false}] = sightings(device)
      assert deleted?(device)
    end

    test "adds a separate device that later sweeps of the address find", ctx do
      device = deleted_device!()
      reported = String.replace_prefix(device.ip, "2001:db8:", "2001:0db8:")
      see(device, ctx.group.id, address: reported, hostname: "replacement.example.com", mac: "00:00:5E:00:53:0A")
      {:ok, view, _html} = live(ctx.conn, view_path(ctx.group))

      click(view, device, "add_as_new", %{"address" => reported})

      refute has_element?(view, row(device))
      assert deleted?(device)
      assert [%{acknowledged: true, acknowledged_by: by}] = sightings(device)
      assert by == to_string(ctx.operator.email)

      assert {:ok, %{} = holders} =
               DeviceLookup.batch_live_holders([device.ip], device.partition, AshTestHelpers.system_actor())

      new_uid = Map.fetch!(holders, device.ip)
      assert new_uid != device.uid
      assert {:ok, added} = Device.get_by_uid(new_uid, false, actor: AshTestHelpers.system_actor())
      assert {added.ip, added.hostname, added.mac} == {device.ip, "replacement.example.com", "00005E00530A"}

      resolved =
        DeviceLookup.batch_resolve_by_ip([device.ip],
          actor: AshTestHelpers.system_actor(),
          partition: device.partition,
          include_deleted: true
        )

      assert {%{canonical_device_id: ^new_uid}, _alias} = resolved[device.ip]

      # The same request again adds nothing.
      assert {:error, :address_in_use} =
               Decisions.add_as_new(ctx.scope, device.uid, reported, DeletedStillSeen.reports_digest(sightings(device)))
    end

    test "does not add a device from a report acknowledged after the kept row was shown", ctx do
      device = deleted_device!()
      see(device, ctx.group.id, hostname: "seen01.example.com")
      :ok = Decisions.keep_deleted(ctx.scope, device.uid, DeletedStillSeen.reports_digest(sightings(device)))
      shown = DeletedStillSeen.reports_digest(sightings(device))

      :ok =
        DeletedDeviceSightings.record(:mapper, [
          %{
            device_uid: device.uid,
            observer_ref: Ecto.UUID.generate(),
            address: device.ip,
            hostname: "seen02.example.com"
          }
        ])

      :ok = Decisions.keep_deleted(ctx.scope, device.uid, DeletedStillSeen.reports_digest(sightings(device)))

      assert {:error, :changed} = Decisions.add_as_new(ctx.scope, device.uid, device.ip, shown)

      assert {:ok, holders} =
               DeviceLookup.batch_live_holders([device.ip], device.partition, AshTestHelpers.system_actor())

      assert holders == %{}
      assert deleted?(device)
    end

    test "adds a device only at an address the deleted one was seen at", ctx do
      device = deleted_device!()
      see(device, ctx.group.id)
      {:ok, view, _html} = live(ctx.conn, view_path(ctx.group))

      click(view, device, "add_as_new", %{"address" => "192.0.2.254"})

      assert has_element?(view, "[role=alert]", "no longer seen at that address")
      assert [%{acknowledged: false}] = sightings(device)
    end

    test "restores a device once, and a second click changes nothing", ctx do
      device = deleted_device!()
      see(device, ctx.group.id)
      {:ok, view, _html} = live(ctx.conn, view_path(ctx.group))

      click(view, device, "restore")

      refute deleted?(device)
      refute has_element?(view, row(device))

      assert render_click(view, "restore", %{"uid" => device.uid}) =~ "no longer in this list"
      refute deleted?(device)
    end

    test "is refused once devices.update is revoked, though the open page still holds it", ctx do
      device = deleted_device!()
      see(device, ctx.group.id)
      {:ok, view, _html} = live(ctx.conn, view_path(ctx.group))

      ctx.operator
      |> Ash.Changeset.for_update(:update_role, %{role: :viewer}, actor: AshTestHelpers.system_actor())
      |> Ash.update!()

      assert click(view, device, "keep") =~ "permission to do that"
      refute has_element?(view, "#{row(device)} button")
      assert [%{acknowledged: false}] = sightings(device)

      assert render_click(view, "restore", %{"uid" => device.uid}) =~ "permission to do that"
      assert deleted?(device)
    end

    test "finds the kept sighting on the deleted device's own page", ctx do
      device = deleted_device!()
      see(device, ctx.group.id)
      [sighting] = sightings(device)
      :ok = Decisions.keep_deleted(ctx.scope, device.uid, DeletedStillSeen.reports_digest([sighting]))

      {:ok, view, _html} = live(ctx.conn, ~p"/devices/#{device.uid}")
      render_async(view, 10_000)

      assert has_element?(view, "#deletion-sighting-#{sighting.id}", ctx.group.name)
      assert has_element?(view, "#deletion-sighting-#{sighting.id}", to_string(ctx.operator.email))
    end
  end

  test "a user who may only create devices can add one, which acknowledges the sightings", ctx do
    device = deleted_device!()
    see(device, ctx.group.id)
    [sighting] = sightings(device)
    reports = DeletedStillSeen.reports_digest([sighting])
    scope = create_only_scope()

    assert {:error, :forbidden} = Decisions.keep_deleted(scope, device.uid, reports)
    assert [%{acknowledged: false}] = sightings(device)

    assert {:ok, %Device{}} = Decisions.add_as_new(scope, device.uid, device.ip, reports)
    assert [%{acknowledged: true, acknowledged_by: "creator@example.com"}] = sightings(device)
  end

  test "a sweep job's page counts the deleted devices it finds and links to them", ctx do
    device = deleted_device!()
    see(device, ctx.group.id)
    conn = log_in_user(ctx.conn, AshTestHelpers.admin_user_fixture())

    {:ok, view, _html} = live(conn, ~p"/settings/networks/groups/#{ctx.group.id}")
    assert has_element?(view, "#sweep-group-deleted-devices a", "1")

    {:ok, list, _html} =
      view |> element("#sweep-group-deleted-devices a") |> render_click() |> follow_redirect(conn)

    assert has_element?(list, row(device))
  end

  test "a viewer reads the list, and a forged action is refused", ctx do
    device = deleted_device!()
    see(device, ctx.group.id)
    conn = log_in_user(ctx.conn, AshTestHelpers.viewer_user_fixture())
    {:ok, view, _html} = live(conn, view_path(ctx.group))

    assert has_element?(view, row(device), ctx.group.name)
    refute has_element?(view, "#{row(device)} button")

    for {event, extra} <- [{"restore", %{}}, {"keep", %{}}, {"add_as_new", %{"address" => device.ip}}] do
      assert render_click(view, event, Map.put(extra, "uid", device.uid)) =~ "permission to do that"
    end

    assert deleted?(device)
    assert [%{acknowledged: false}] = sightings(device)
  end

  defp create_only_scope do
    permissions = MapSet.new(["devices.view", "devices.create"])

    user = %{
      id: Ecto.UUID.generate(),
      email: "creator@example.com",
      role: :custom,
      permissions: permissions
    }

    %Scope{user: user, permissions: permissions}
  end

  defp view_path(group), do: ~p"/devices/deleted-seen?#{[sweep_group_id: group.id]}"

  defp row(device), do: ~s(#deleted-seen-rows tr[data-device-uid="#{device.uid}"])

  # Through the button, so that a hidden or disabled one fails the test.
  defp click(view, device, event, values \\ %{}) do
    view |> element(~s(#{row(device)} button[phx-click="#{event}"])) |> render_click(values)
  end

  defp rendered_reports(view, device, event) do
    view
    |> element(~s(#{row(device)} button[phx-click="#{event}"]))
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.attribute("phx-value-reports")
    |> List.first()
  end

  defp page!(ctx, page) do
    {:ok, %{entries: entries, total: 3, page: shown}} = DeletedStillSeen.page(ctx.scope, ctx.filter, page: page)
    {shown, Enum.map(entries, & &1.uid)}
  end

  defp connected_agent!(gateway) do
    Agent
    |> Ash.Changeset.for_create(
      :register_connected,
      %{uid: "agent-#{System.unique_integer([:positive])}", type_id: 0, gateway_id: gateway.id},
      actor: AshTestHelpers.system_actor()
    )
    |> Ash.create!()
  end

  defp deleted_device!(attrs \\ %{}, deleted_by \\ "operator@example.com") do
    device =
      %{uid: "sr:" <> Ecto.UUID.generate(), ip: free_address()}
      |> Map.merge(attrs)
      |> AshTestHelpers.device_fixture()

    {:ok, _deleted} = Device.soft_delete(device, "ui_delete", deleted_by, actor: AshTestHelpers.system_actor())
    device
  end

  # One address per device, from the documentation prefix and in canonical form.
  defp free_address do
    n = System.unique_integer([:positive])
    "2001:db8::#{hextet(div(n, 65_535))}:#{hextet(n)}"
  end

  defp hextet(n), do: (rem(n, 65_535) + 1) |> Integer.to_string(16) |> String.downcase()

  defp see(device, group_id, reported \\ []) do
    :ok =
      DeletedDeviceSightings.record(:sweep, [
        Map.merge(%{device_uid: device.uid, observer_ref: group_id, address: device.ip}, Map.new(reported))
      ])
  end

  # An assignment whose agent runs a rollout candidate instead of its stable package.
  defp rolled_out_assignment! do
    n = System.unique_integer([:positive])
    plugin_id = "invented-discovery-plugin-#{n}"
    agent = "invented-agent-#{n}"
    assignment = Ecto.UUID.generate()

    Repo.query!("INSERT INTO platform.plugins (plugin_id, name) VALUES ($1, $1)", [plugin_id])

    [stable, candidate] =
      for version <- ["1.0.0", "1.1.0"] do
        name = "invented-discovery-#{n}-#{version}"

        %{rows: [[id]]} =
          Repo.query!(
            """
            INSERT INTO platform.plugin_packages (plugin_id, name, version, entrypoint, outputs)
            VALUES ($1, $2, $3, 'run_check', 'serviceradar.plugin_result.v1')
            RETURNING id::text
            """,
            [plugin_id, name, version]
          )

        %{id: id, name: name}
      end

    %{rows: [[rollout]]} =
      Repo.query!(
        """
        INSERT INTO platform.addon_rollouts
          (artifact_kind, addon_id, source_type, source_id, partition_id,
           previous_plugin_package_id, candidate_plugin_package_id, state, inserted_at, updated_at)
        VALUES ('wasm_plugin', $1, 'assignment', $2::text::uuid, 'default',
                $3::text::uuid, $4::text::uuid, 'running', now(), now())
        RETURNING id::text
        """,
        [plugin_id, assignment, stable.id, candidate.id]
      )

    Repo.query!(
      """
      INSERT INTO platform.plugin_assignments
        (id, agent_uid, partition_id, plugin_package_id, plugin_id,
         rollout_plugin_package_id, rollout_id, rollout_started_at)
      VALUES ($1::text::uuid, $2, 'default', $3::text::uuid, $4,
              $5::text::uuid, $6::text::uuid, now())
      """,
      [assignment, agent, stable.id, plugin_id, candidate.id, rollout]
    )

    %{assignment: assignment, agent: agent, candidate: candidate}
  end

  defp sightings(device) do
    DeletedDeviceSighting
    |> Ash.Query.filter(device_uid == ^device.uid)
    |> Ash.read!(actor: AshTestHelpers.system_actor())
  end

  defp deleted?(device) do
    {:ok, found} = Device.get_by_uid(device.uid, true, actor: AshTestHelpers.system_actor())
    not is_nil(found.deleted_at)
  end
end
