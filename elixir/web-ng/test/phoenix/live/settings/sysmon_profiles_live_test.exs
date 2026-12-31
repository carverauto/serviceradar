defmodule ServiceRadarWebNGWeb.Settings.SysmonProfilesLiveTest do
  use ServiceRadarWebNGWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias ServiceRadarWebNG.AshTestHelpers

  @moduletag :web_ng_shared_fixture_db

  setup %{conn: conn} do
    user = AshTestHelpers.admin_user_fixture()

    %{
      conn: log_in_user(conn, user),
      user: user,
      scope: ServiceRadarWebNG.Accounts.Scope.for_user(user)
    }
  end

  test "the form counts only an exact device and refuses unsupported restrictions", %{conn: conn, scope: scope} do
    %{uid: uid} = AshTestHelpers.device_fixture(uid: "sr:" <> Ash.UUID.generate())
    AshTestHelpers.device_fixture(uid: "sr:" <> Ash.UUID.generate())
    name = "Host #{Ash.UUID.generate()}"
    {:ok, lv, _html} = live(conn, ~p"/settings/sysmon/new")

    lv
    |> form("#sysmon-profile-form", form: %{name: name, target_query: ~s(in:devices uid:"#{uid}")})
    |> render_change()

    assert has_element?(lv, "#sysmon-profile-form span.font-semibold", "1")

    invalid = %{name: name, target_query: "in:devices time:last_24h"}

    lv |> form("#sysmon-profile-form", form: invalid) |> render_change()
    refute has_element?(lv, "#sysmon-profile-form span", "device(s) match this query")
    lv |> form("#sysmon-profile-form", form: invalid) |> render_submit()
    assert has_element?(lv, "#sysmon-profile-form")
    assert {:ok, profiles} = ServiceRadarWebNG.HostHealth.list(scope)
    refute Enum.any?(profiles, &(&1.name == name))
  end

  test "editing a profile retains the monitored and excluded mount lists", %{conn: conn, scope: scope} do
    name = "Storage #{Ash.UUID.generate()}"
    paths = ["/mnt/data\narchive", "/mnt/a,b"]
    excludes = ["/var/cache\r\nold", "/tmp/c\rd,e"]
    displayed_paths = "/mnt/dataarchive, /mnt/a,b"
    displayed_excludes = "/var/cacheold, /tmp/cd,e"
    attrs = %{name: name, disk_paths: paths, disk_exclude_paths: excludes}

    assert {:ok, profile} = ServiceRadarWebNG.HostHealth.create(scope, attrs)
    {:ok, lv, _html} = live(conn, ~p"/settings/sysmon/#{profile.id}/edit")

    assert has_element?(lv, "input[name='form[disk_paths]'][value='#{displayed_paths}']")
    assert has_element?(lv, "input[name='form[disk_exclude_paths]'][value='#{displayed_excludes}']")
    assert has_element?(lv, "input[name='form[process_limit]'][max='2147483647']")

    unrelated = %{
      name: name <> " updated",
      disk_paths: displayed_paths,
      disk_exclude_paths: displayed_excludes
    }

    lv |> form("#sysmon-profile-form", form: unrelated) |> render_change()
    lv |> form("#sysmon-profile-form", form: unrelated) |> render_submit()

    assert {:ok, saved} = ServiceRadarWebNG.HostHealth.get(scope, profile.id)
    assert saved.name == name <> " updated"
    assert saved.disk_paths == paths
    assert saved.disk_exclude_paths == excludes

    {:ok, edit_lv, _html} = live(conn, ~p"/settings/sysmon/#{profile.id}/edit")

    edit_lv
    |> form("#sysmon-profile-form", form: %{disk_paths: "/, /srv", disk_exclude_paths: displayed_excludes})
    |> render_change()

    edit_lv
    |> form("#sysmon-profile-form", form: %{disk_paths: "/, /srv", disk_exclude_paths: displayed_excludes})
    |> render_submit()

    assert {:ok, updated} = ServiceRadarWebNG.HostHealth.get(scope, profile.id)
    assert updated.disk_paths == ["/", "/srv"]
    assert updated.disk_exclude_paths == excludes
  end

  test "syncs builder when SRQL query is pasted", %{conn: conn} do
    {:ok, lv, _html} = live(conn, ~p"/settings/sysmon/new")

    lv
    |> element("button[phx-click='builder_toggle']")
    |> render_click()

    query = ~s(in:devices uid:"sr:#{Ash.UUID.generate()}")

    lv
    |> form("#sysmon-profile-form", form: %{target_query: query})
    |> render_change()

    assert has_element?(
             lv,
             "select[name='builder[filters][0][field]'] option[value='uid'][selected]"
           )

    assert has_element?(
             lv,
             "input[name='builder[filters][0][value]'][value*='sr:']"
           )

    refute has_element?(lv, "button[phx-click='builder_apply']")
  end

  test "builder offers only supported operations and does not drop query restrictions", %{conn: conn} do
    {:ok, lv, _} = live(conn, ~p"/settings/sysmon/new")
    lv |> element("button[phx-click='builder_toggle']") |> render_click()
    field = "select[name='builder[filters][0][field]']"
    op = "select[name='builder[filters][0][op]']"

    assert has_element?(lv, field <> " option[value='agent_id']")
    refute has_element?(lv, field <> " option[value='discovery_sources']")
    refute has_element?(lv, op <> " option[value='not_contains']")
    assert has_element?(lv, op <> " option[value='contains']")

    lv |> form("#sysmon-profile-form", form: %{target_query: "agent_id:sample"}) |> render_change()
    assert has_element?(lv, field <> " option[value='agent_id'][selected]")
    assert has_element?(lv, op <> " option[value='equals'][selected]")
    refute has_element?(lv, op <> " option[value='contains']")

    for query <- ["hostname:sample limit:1", "in:logs hostname:sample", "hostname:sample time:last_1h"] do
      lv |> form("#sysmon-profile-form", form: %{target_query: query}) |> render_change()
      assert has_element?(lv, "button[phx-click='builder_apply']"), query
    end
  end

  test "marks builder as not applied for unsupported SRQL", %{conn: conn} do
    {:ok, lv, _html} = live(conn, ~p"/settings/sysmon/new")

    lv
    |> element("button[phx-click='builder_toggle']")
    |> render_click()

    query =
      ~s(in:devices uid:"sr:a24204a8-9989-43e9-b9da-df7eb2f9bb7e" OR hostname:db-01)

    lv
    |> form("#sysmon-profile-form", form: %{target_query: query})
    |> render_change()

    assert has_element?(lv, "button[phx-click='builder_apply']")
  end

  test "unsynchronized builder edits preserve typed selector until explicitly applied", %{conn: conn, scope: scope} do
    name = "Tagged #{Ash.UUID.generate()}"
    tag_query = "in:devices tags.role:database"

    {:ok, lv, _html} = live(conn, ~p"/settings/sysmon/new")
    lv |> element("button[phx-click='builder_toggle']") |> render_click()

    lv
    |> form("#sysmon-profile-form", form: %{name: name, target_query: "hostname:example"})
    |> render_change()

    lv
    |> form("#sysmon-profile-form", form: %{name: name, target_query: tag_query})
    |> render_change()

    assert has_element?(lv, "button[phx-click='builder_apply']")
    refute has_element?(lv, "input[name='builder[filters][0][value]'][value='example']")

    lv |> element("button[phx-click='builder_add_filter']") |> render_click()

    lv
    |> element("#sysmon-builder-form")
    |> render_change(%{
      "builder" => %{"filters" => %{"0" => %{"field" => "hostname", "op" => "equals", "value" => "other"}}}
    })

    lv |> element("button[phx-click='builder_remove_filter'][phx-value-idx='0']") |> render_click()

    assert has_element?(lv, "button[phx-click='builder_apply']")
    assert has_element?(lv, "input[name='form[target_query]'][value='#{tag_query}']")

    lv
    |> form("#sysmon-profile-form", form: %{name: name, target_query: tag_query})
    |> render_submit()

    assert {:ok, profiles} = ServiceRadarWebNG.HostHealth.list(scope)
    saved = Enum.find(profiles, &(&1.name == name))
    assert saved.target_query == tag_query

    {:ok, edit_lv, _html} = live(conn, ~p"/settings/sysmon/#{saved.id}/edit")
    edit_lv |> element("button[phx-click='builder_toggle']") |> render_click()
    assert has_element?(edit_lv, "button[phx-click='builder_apply']")

    edit_lv |> element("button[phx-click='builder_add_filter']") |> render_click()
    assert has_element?(edit_lv, "button[phx-click='builder_apply']")
    assert has_element?(edit_lv, "input[name='form[target_query]'][value='#{tag_query}']")

    edit_lv
    |> element("#sysmon-builder-form")
    |> render_change(%{
      "builder" => %{"filters" => %{"0" => %{"field" => "hostname", "op" => "equals", "value" => "applied-host"}}}
    })

    edit_lv |> element("button[phx-click='builder_apply']") |> render_click()
    refute has_element?(edit_lv, "button[phx-click='builder_apply']")
    assert has_element?(edit_lv, "input[name='form[target_query]'][value='in:devices hostname:applied-host']")
    assert has_element?(edit_lv, "input[name='form[name]'][value='#{name}']")
  end

  test "saves and displays Linux cgroup v2 workload settings", %{conn: conn, scope: scope} do
    name = "Workloads #{Ash.UUID.generate()}"
    {:ok, lv, _html} = live(conn, ~p"/settings/sysmon/new")

    attrs = %{
      name: name,
      collect_cgroups: "true",
      cgroup_roots: "/sys/fs/cgroup/system.slice",
      cgroup_include: "/system.slice/*.service, /user.slice/*.slice",
      cgroup_exclude: "/system.slice/skip.service",
      cgroup_limit: "64"
    }

    lv |> form("#sysmon-profile-form", form: attrs) |> render_change()
    lv |> form("#sysmon-profile-form", form: attrs) |> render_submit()

    assert {:ok, profiles} = ServiceRadarWebNG.HostHealth.list(scope)
    saved = Enum.find(profiles, &(&1.name == name))
    assert saved.collect_cgroups == true
    assert saved.cgroup_roots == ["/sys/fs/cgroup/system.slice"]
    assert saved.cgroup_include == ["/system.slice/*.service", "/user.slice/*.slice"]
    assert saved.cgroup_exclude == ["/system.slice/skip.service"]
    assert saved.cgroup_limit == 64

    {:ok, index_lv, _html} = live(conn, ~p"/settings/sysmon")
    assert has_element?(index_lv, "span", "Workloads")

    {:ok, edit_lv, _html} = live(conn, ~p"/settings/sysmon/#{saved.id}/edit")
    assert has_element?(edit_lv, "input[name='form[cgroup_limit]'][value='64'][max='128']")
    assert has_element?(edit_lv, "input[name='form[cgroup_roots]'][value='/sys/fs/cgroup/system.slice']")
    assert has_element?(edit_lv, "pre", "\"collect_cgroups\": true")
  end
end
