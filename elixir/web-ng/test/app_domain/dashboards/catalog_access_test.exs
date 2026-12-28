defmodule ServiceRadarWebNG.Dashboards.CatalogAccessTest do
  @moduledoc """
  Folder grants are inherited down the dashboard catalog for shared
  dashboards only, and revoking one ends access on the next request
  (dashboard-catalog spec, "Folder access is inherited").
  """
  use ServiceRadarWebNG.DataCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  alias ServiceRadar.Dashboards.DashboardAccessGrant
  alias ServiceRadar.Identity.RBAC
  alias ServiceRadar.Identity.UserGroup
  alias ServiceRadar.Identity.UserGroupMembership
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Dashboards
  alias ServiceRadarWebNG.Dashboards.Catalog
  alias ServiceRadarWebNG.Dashboards.Catalog.Folders
  alias ServiceRadarWebNG.Dashboards.PackageFixtures
  alias ServiceRadarWebNG.Homepage
  alias ServiceRadarWebNGWeb.DashboardHubLive.Items

  @moduletag :web_ng_shared_fixture_db

  setup do
    owner = operator_user_fixture()
    member = viewer_user_fixture()
    outsider = viewer_user_fixture()
    owner_scope = scope(owner)
    tag = System.unique_integer([:positive])

    {:ok, west} = Folders.create(owner_scope, nil, %{"name" => "Region West #{tag}"})
    {:ok, east} = Folders.create(owner_scope, nil, %{"name" => "Region East #{tag}"})
    {:ok, site} = Folders.create(owner_scope, west.id, %{"name" => "Site 01"})

    group = group_with_member!(member)
    {:ok, grant} = Folders.grant(owner_scope, west.id, :group, group.id, :view)

    %{
      owner: owner,
      owner_scope: owner_scope,
      member: member,
      member_scope: scope(member),
      outsider_scope: scope(outsider),
      west: west,
      east: east,
      site: site,
      grant: grant,
      group: group,
      tag: tag
    }
  end

  test "a grant on a regional folder reaches every folder and shared dashboard under it", ctx do
    shared = authored_in!(ctx.owner_scope, ctx.site, "Gate wall #{ctx.tag}", :shared)
    east_dashboard = authored_in!(ctx.owner_scope, ctx.east, "East wall #{ctx.tag}", :shared)

    {:ok, root} = Catalog.level(ctx.member_scope, nil)
    root_ids = Enum.map(root.folders.entries, & &1.id)
    assert ctx.west.id in root_ids
    refute ctx.east.id in root_ids

    {:ok, west} = Catalog.level(ctx.member_scope, ctx.west.id)
    assert Enum.map(west.folders.entries, & &1.id) == [ctx.site.id]

    {:ok, site} = Catalog.level(ctx.member_scope, ctx.site.id)
    assert Enum.map(site.authored.entries, & &1.id) == [shared.id]
    assert Enum.map(site.breadcrumbs, & &1.id) == [ctx.west.id, ctx.site.id]

    assert {:ok, _} = Dashboards.get_authored_dashboard(ctx.member_scope, shared.id)
    assert {:error, _} = Dashboards.get_authored_dashboard(ctx.member_scope, east_dashboard.id)
    assert {:error, :not_found} = Catalog.level(ctx.member_scope, ctx.east.id)
    assert {:error, :not_found} = Catalog.level(ctx.outsider_scope, ctx.site.id)
  end

  test "private dashboards in a granted folder stay with their owner everywhere", ctx do
    private = authored_in!(ctx.owner_scope, ctx.site, "Private wall #{ctx.tag}", :private)

    {_package, instance} =
      PackageFixtures.instance_fixture(
        name: "Private package #{ctx.tag}",
        visibility: :private,
        owner_id: ctx.owner.id,
        folder_id: ctx.site.id
      )

    {:ok, site} = Catalog.level(ctx.member_scope, ctx.site.id)
    assert site.authored.entries == []
    assert site.packages.entries == []

    search = Catalog.search(ctx.member_scope, text: ctx.tag)
    refute private.id in Enum.map(search.authored.entries, & &1.id)
    refute instance.id in Enum.map(search.packages.entries, & &1.id)

    assert {:error, _} = Dashboards.get_authored_dashboard(ctx.member_scope, private.id)

    assert {:error, :not_found} =
             Dashboards.get_enabled_instance_by_slug(instance.route_slug, scope: ctx.member_scope)

    {:ok, owner_site} = Catalog.level(ctx.owner_scope, ctx.site.id)
    assert Enum.map(owner_site.packages.entries, & &1.id) == [instance.id]
  end

  test "a view grant does not let the member edit; an edit grant does", ctx do
    shared = authored_in!(ctx.owner_scope, ctx.site, "Edit wall #{ctx.tag}", :shared)
    {:ok, dashboard} = Dashboards.get_authored_dashboard(ctx.member_scope, shared.id)

    assert {:error, _} = Dashboards.update_authored_dashboard(ctx.member_scope, dashboard, %{title: "Renamed"})

    {:ok, _} = Folders.grant(ctx.owner_scope, ctx.west.id, :user, ctx.member.id, :edit)

    assert {:ok, %{title: "Renamed"}} =
             Dashboards.update_authored_dashboard(ctx.member_scope, dashboard, %{title: "Renamed"})
  end

  test "editing a child folder does not allow filing its dashboard in the hidden parent", ctx do
    :ok = Folders.revoke(ctx.owner_scope, ctx.grant.id)
    {:ok, _} = Folders.grant(ctx.owner_scope, ctx.site.id, :user, ctx.member.id, :edit)
    shared = authored_in!(ctx.owner_scope, ctx.site, "Child wall #{ctx.tag}", :shared)

    assert {:error, :not_found} = Catalog.level(ctx.member_scope, ctx.west.id)
    assert {:ok, _} = Dashboards.update_authored_dashboard(ctx.member_scope, shared, %{title: "Renamed"})

    assert {:error, %Ash.Error.Forbidden{}} = Folders.move(ctx.member_scope, :authored, shared.id, ctx.west.id)
    assert {:ok, stored} = Dashboards.get_authored_dashboard(ctx.owner_scope, shared.id)
    assert stored.folder_id == ctx.site.id
  end

  test "a private folder stops inheritance below it", ctx do
    {:ok, hidden} = Folders.create(ctx.owner_scope, ctx.west.id, %{"name" => "Hidden", "visibility" => "private"})
    {:ok, below} = Folders.create(ctx.owner_scope, hidden.id, %{"name" => "Below"})
    shared = authored_in!(ctx.owner_scope, below, "Below wall #{ctx.tag}", :shared)

    assert {:error, :not_found} = Catalog.level(ctx.member_scope, hidden.id)
    assert {:error, :not_found} = Catalog.level(ctx.member_scope, below.id)
    assert {:error, _} = Dashboards.get_authored_dashboard(ctx.member_scope, shared.id)
  end

  test "revoking the folder grant ends access on the next request", ctx do
    shared = authored_in!(ctx.owner_scope, ctx.site, "Revoked wall #{ctx.tag}", :shared)
    assert {:ok, _} = Dashboards.get_authored_dashboard(ctx.member_scope, shared.id)

    :ok = Folders.revoke(ctx.owner_scope, ctx.grant.id)

    {:ok, root} = Catalog.level(ctx.member_scope, nil)
    refute ctx.west.id in Enum.map(root.folders.entries, & &1.id)
    assert {:error, _} = Dashboards.get_authored_dashboard(ctx.member_scope, shared.id)
  end

  test "making an authored dashboard private suspends its direct group grant", ctx do
    shared = authored_in!(ctx.owner_scope, ctx.east, "Direct #{ctx.tag}", :shared)
    homepage = %{"kind" => "dashboard", "target_type" => "authored", "target_id" => shared.id}

    assert {:error, _} = Dashboards.get_authored_dashboard(ctx.member_scope, shared.id)
    assert Homepage.audience_gap?(ctx.owner_scope, homepage, ctx.group.id)

    DashboardAccessGrant
    |> Ash.Changeset.for_create(
      :set_group_access,
      %{dashboard_id: shared.id, subject_group_id: ctx.group.id, granted_by_id: ctx.owner.id, access: :edit},
      actor: system_actor(),
      context: %{dashboard_group_access_boundary_owned: true}
    )
    |> Ash.create!()

    assert {:ok, _} = Dashboards.get_authored_dashboard(ctx.member_scope, shared.id)
    refute Homepage.audience_gap?(ctx.owner_scope, homepage, ctx.group.id)
    {:ok, root} = Catalog.level(ctx.member_scope, nil)
    assert shared.id in Enum.map(root.authored.entries, & &1.id)

    {:ok, private} = Dashboards.update_authored_dashboard(ctx.owner_scope, shared, %{visibility: :private})

    {:ok, root} = Catalog.level(ctx.member_scope, nil)
    refute private.id in Enum.map(root.authored.entries, & &1.id)
    search = Catalog.search(ctx.member_scope, text: "Direct #{ctx.tag}")
    refute private.id in Enum.map(search.authored.entries, & &1.id)
    assert {:error, _} = Dashboards.get_authored_dashboard(ctx.member_scope, private.id)
    assert {:error, _} = Dashboards.update_authored_dashboard(ctx.member_scope, private, %{title: "Renamed"})
    assert Homepage.audience_gap?(ctx.owner_scope, homepage, ctx.group.id)
    assert {:ok, %{visibility: :private}} = Dashboards.get_authored_dashboard(ctx.owner_scope, private.id)
  end

  test "a homepage reached through an inherited folder grant is no audience gap", ctx do
    shared = authored_in!(ctx.owner_scope, ctx.site, "Homepage wall #{ctx.tag}", :shared)
    other_group = group_with_member!(ctx.owner)
    homepage = %{"kind" => "dashboard", "target_type" => "authored", "target_id" => shared.id}

    refute Homepage.audience_gap?(ctx.owner_scope, homepage, ctx.group.id)
    assert Homepage.audience_gap?(ctx.owner_scope, homepage, other_group.id)

    {:ok, hidden} = Folders.create(ctx.owner_scope, ctx.west.id, %{"name" => "Hidden", "visibility" => "private"})
    below_private = authored_in!(ctx.owner_scope, hidden, "Below hidden #{ctx.tag}", :shared)
    below_homepage = %{"kind" => "dashboard", "target_type" => "authored", "target_id" => below_private.id}
    assert Homepage.audience_gap?(ctx.owner_scope, below_homepage, ctx.group.id)
  end

  test "a description search matches the placeholder shown for a dashboard without one", ctx do
    bare = authored_in!(ctx.owner_scope, ctx.site, "Bare #{ctx.tag}", :shared)
    described = authored_in!(ctx.owner_scope, ctx.site, "Described #{ctx.tag}", :shared)
    {:ok, _} = Dashboards.update_authored_dashboard(ctx.owner_scope, described, %{description: "Lobby feed"})

    found = Catalog.search(ctx.owner_scope, [{:title, "#{ctx.tag}"}, {:description, "SRQL dashboard"}])
    ids = Enum.map(found.authored.entries, & &1.id)

    assert bare.id in ids
    refute described.id in ids
  end

  test "a quoted title search stays one phrase", ctx do
    west = authored_in!(ctx.owner_scope, ctx.site, "Gate West #{ctx.tag}", :shared)
    east = authored_in!(ctx.owner_scope, ctx.site, "Gate East #{ctx.tag}", :shared)
    {:ok, _} = Dashboards.update_authored_dashboard(ctx.owner_scope, east, %{description: "Faces West"})

    filters = Items.search_filters(~s(in:dashboards title:"%Gate West%" limit:100))
    ids = Enum.map(Catalog.search(ctx.owner_scope, filters).authored.entries, & &1.id)

    assert west.id in ids
    refute east.id in ids
  end

  test "a level of 51 folders comes 50 at a time, like grants on a folder", ctx do
    for n <- 1..51, do: {:ok, _} = Folders.create(ctx.owner_scope, ctx.site.id, %{"name" => "Gate #{n}"})

    assert %{entries: first, more?: true} = Catalog.child_folders(ctx.owner_scope, ctx.site.id, 0)
    assert %{entries: [last], more?: false} = Catalog.child_folders(ctx.owner_scope, ctx.site.id, 1)
    assert length(first) == 50
    refute last.id in Enum.map(first, & &1.id)

    grant_id = ctx.grant.id

    assert {:ok, %{entries: [%{id: ^grant_id}], page: 0, more?: false}} =
             Folders.list_grants(ctx.owner_scope, ctx.west.id, 0)
  end

  test "hub root load looks up the system default once and returns root, subfolder, favorite, and missing states",
       ctx do
    shared = authored_in!(ctx.owner_scope, ctx.site, "Favorite wall #{ctx.tag}", :shared)
    {:ok, _} = Dashboards.set_dashboard_favorite(ctx.member_scope, :authored, shared.id, true)
    slug = Items.system_default_slug()

    {root_result, root_queries} =
      capture_repo_queries(fn -> Items.load(ctx.member_scope, %{folder_id: nil, page: 0}) end)

    assert {:ok, root} = root_result
    assert root.mode == :level
    assert root.folder == nil
    assert root.breadcrumbs == []
    assert root.templates == []
    assert ctx.west.id in Enum.map(root.folders, & &1.id)
    assert Enum.map(root.favorites, & &1.id) == [shared.id]
    assert Enum.count(root_queries, &(&1.query =~ "dashboard_instances" and slug in &1.params)) == 1

    # Pinning the system default as the user's personal homepage still queries it once.
    pinned_user = %{
      ctx.member
      | homepage: %{"kind" => "dashboard", "target_type" => "package", "target_id" => slug}
    }

    {pinned_result, pinned_queries} =
      capture_repo_queries(fn -> Items.load(scope(pinned_user), %{folder_id: nil, page: 0}) end)

    assert {:ok, _pinned} = pinned_result
    assert Enum.count(pinned_queries, &(&1.query =~ "dashboard_instances" and slug in &1.params)) == 1

    assert {:ok, site} = Items.load(ctx.member_scope, %{folder_id: ctx.site.id, page: 0})
    assert site.folder.id == ctx.site.id
    assert Enum.map(site.breadcrumbs, & &1.id) == [ctx.west.id, ctx.site.id]
    assert Enum.map(site.authored, & &1.id) == [shared.id]
    assert site.favorites == []
    assert site.default_item == nil
    assert site.system_default_missing? == false

    assert {:error, :not_found} = Items.load(ctx.member_scope, %{folder_id: Ecto.UUID.generate(), page: 0})
    assert {:message_queue_len, 0} = Process.info(self(), :message_queue_len)

    {empty_favs, fav_queries} = capture_repo_queries(fn -> Catalog.favorites(ctx.member_scope, [], [], 0) end)

    assert empty_favs == %{
             authored: %{entries: [], page: 0, more?: false},
             packages: %{entries: [], page: 0, more?: false}
           }

    assert fav_queries == []
  end

  defp capture_repo_queries(fun) do
    test_pid = self()
    handler_id = {__MODULE__, :repo_query, System.unique_integer([:positive])}

    :telemetry.attach(
      handler_id,
      [:service_radar, :repo, :query],
      fn _event, _measurements, metadata, _config ->
        if self() == test_pid or test_pid in Process.get(:"$callers", []) do
          send(test_pid, {:repo_query, %{query: metadata.query, params: metadata.params || []}})
        end
      end,
      nil
    )

    try do
      result = fun.()
      {result, drain_repo_queries([])}
    after
      :telemetry.detach(handler_id)
    end
  end

  defp drain_repo_queries(acc) do
    receive do
      {:repo_query, entry} -> drain_repo_queries([entry | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp authored_in!(scope, folder, title, visibility) do
    {:ok, dashboard} =
      Dashboards.create_authored_dashboard(scope, %{title: title, visibility: visibility, status: :active})

    {:ok, moved} = Folders.move(scope, :authored, dashboard.id, folder.id)
    moved
  end

  defp group_with_member!(user) do
    {:ok, group} =
      UserGroup
      |> Ash.Changeset.for_create(:create, %{name: "catalog-#{System.unique_integer([:positive])}"})
      |> Ash.create(actor: system_actor())

    {:ok, _membership} =
      UserGroupMembership
      |> Ash.Changeset.for_create(:create_manual, %{group_id: group.id, user_id: user.id},
        context: %{privilege_boundary_owned: true}
      )
      |> Ash.create(actor: system_actor())

    group
  end

  defp scope(user), do: Scope.for_user(user, permissions: RBAC.permissions_for_user(user))
end
