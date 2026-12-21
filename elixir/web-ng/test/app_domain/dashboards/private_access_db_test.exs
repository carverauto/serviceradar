defmodule ServiceRadarWebNG.Dashboards.PrivateAccessDbTest do
  @moduledoc false
  use ServiceRadarWebNG.DataCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  alias ServiceRadar.Dashboards.AuthoredDashboard
  alias ServiceRadar.Identity.PrivilegedMembership
  alias ServiceRadar.Identity.RoleProfile
  alias ServiceRadar.Identity.User
  alias ServiceRadar.Identity.UserGroup
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Dashboards
  alias ServiceRadarWebNG.Dashboards.GroupAccess
  alias ServiceRadarWebNG.Dashboards.UserAccess
  alias ServiceRadarWebNG.Homepage

  @moduletag :web_ng_shared_fixture_db

  @share "analytics.dashboards.share"

  setup do
    owner = scope!(["analytics.view", "analytics.dashboards.create", @share])
    {:ok, group} = UserGroup.create_group(%{name: "private-access-#{unique()}"}, actor: system_actor())

    %{owner: owner, group: group}
  end

  test "private withdraws granted view and edit, and sharing again restores both", %{owner: owner, group: group} do
    dashboard = dashboard!(owner, :shared)

    {:ok, panel} = create_panel(owner, dashboard)

    editor = scope!(["analytics.view", @share])
    viewer = scope!(["analytics.view"])
    bypass = scope!(["analytics.view", "analytics.dashboards.view_all"])

    {:ok, _membership} =
      PrivilegedMembership.add(Scope.for_user(admin_user_fixture()), group.id, viewer.user.id)

    {:ok, _grant} = grant_user(owner, dashboard, editor, :edit)
    {:ok, _result} = GroupAccess.set_group_access(owner, {:local, :authored}, dashboard.id, group.id, :view)

    assert_open = fn ->
      for scope <- [editor, viewer] do
        assert readable?(scope, dashboard)
        assert [%{id: id}] = Dashboards.list_authored_panels(scope, dashboard.id)
        assert id == panel.id
      end

      assert {:ok, _dashboard} = rename(editor, dashboard)
      assert {:error, _reason} = rename(viewer, dashboard)
    end

    assert_open.()

    {:ok, _dashboard} = Dashboards.update_authored_dashboard(owner, dashboard, %{visibility: :private})

    for scope <- [editor, viewer] do
      refute readable?(scope, dashboard)
      assert Dashboards.list_authored_panels(scope, dashboard.id) == []
      assert {:error, _reason} = rename(scope, dashboard)
    end

    for scope <- [owner, bypass] do
      assert readable?(scope, dashboard)
      assert [_panel] = Dashboards.list_authored_panels(scope, dashboard.id)
    end

    assert {:ok, _dashboard} = rename(owner, dashboard)

    # The kept edit grant no longer lets its holder share the dashboard.
    assert {:error, _reason} = grant_user(editor, dashboard, viewer, :view)
    assert stored(dashboard).visibility == :private

    {:ok, _dashboard} = Dashboards.update_authored_dashboard(owner, dashboard, %{visibility: :shared})
    assert_open.()
  end

  test "the edit permission alone reaches a dashboard and its panels only while it is not private", %{owner: owner} do
    dashboard = dashboard!(owner, :private)
    {:ok, panel} = create_panel(owner, dashboard)
    editor = scope!(["analytics.view", "analytics.dashboards.edit"])
    admin = scope!(["analytics.view", "analytics.dashboards.edit", "analytics.dashboards.view_all"])

    assert {:error, _reason} = rename(editor, dashboard)
    assert {:error, _reason} = restore(editor, dashboard)
    assert {:error, _reason} = create_panel(editor, dashboard)
    assert {:error, _reason} = Dashboards.update_authored_panel(editor, panel, %{title: "Refused"})
    assert {:error, _reason} = Dashboards.delete_authored_panel(editor, panel)
    assert [%{title: "Synthetic panel"}] = Dashboards.list_authored_panels(owner, dashboard.id)

    assert_editable = fn scope ->
      assert {:ok, _dashboard} = rename(scope, dashboard)
      assert {:ok, _dashboard} = restore(scope, dashboard)
      assert {:ok, added} = create_panel(scope, dashboard)
      assert {:ok, added} = Dashboards.update_authored_panel(scope, added, %{title: "Renamed panel"})
      assert :ok = Dashboards.delete_authored_panel(scope, added)
    end

    assert_editable.(owner)
    assert_editable.(admin)

    {:ok, _dashboard} = Dashboards.update_authored_dashboard(owner, dashboard, %{visibility: :shared})
    assert_editable.(editor)
  end

  test "the delete permission reaches a private dashboard only for its owner or a view-all holder", %{owner: owner} do
    delete = "analytics.dashboards.delete"
    operator = scope!(["analytics.view", delete])
    deleting_owner = scope!(["analytics.view", "analytics.dashboards.create", delete])
    admin = scope!(["analytics.view", "analytics.dashboards.view_all", delete])

    dashboard = dashboard!(owner, :private)
    assert {:error, _reason} = archive(operator, dashboard)
    assert {:error, _reason} = destroy(operator, dashboard)
    assert stored(dashboard).status == :active

    # Ownership does not replace the delete permission.
    assert {:error, _reason} = archive(owner, dashboard)
    assert {:error, _reason} = destroy(owner, dashboard)

    {:ok, _dashboard} = Dashboards.update_authored_dashboard(owner, dashboard, %{visibility: :shared})
    assert {:ok, _dashboard} = archive(operator, dashboard)
    assert :ok = destroy(operator, dashboard)

    for scope <- [deleting_owner, admin] do
      private = dashboard!(deleting_owner, :private)
      assert {:ok, _dashboard} = archive(scope, private)
      assert :ok = destroy(scope, private)
    end
  end

  test "a user grant shares a private dashboard in the same transaction and reports it", %{owner: owner} do
    dashboard = dashboard!(owner, :private)
    viewer = scope!(["analytics.view"])
    parent = self()
    audit = fn event -> send(parent, {:audit, event}) end

    # The grant fails on its foreign key after the dashboard was shared.
    assert {:error, _reason} =
             UserAccess.grant(owner, grant_attrs(dashboard, Ecto.UUID.generate()), audit_writer: audit)

    assert stored(dashboard).visibility == :private
    refute_received {:audit, _event}

    assert {:ok, _grant} = UserAccess.grant(owner, grant_attrs(dashboard, viewer.user.id), audit_writer: audit)
    assert stored(dashboard).visibility == :shared
    assert readable?(viewer, dashboard)
    assert_received {:audit, event}
    assert event[:resource_id] == dashboard.id
    assert event[:actor].id == owner.user.id
    assert event[:details].visibility_changed

    assert {:ok, _grant} = UserAccess.grant(owner, grant_attrs(dashboard, viewer.user.id), audit_writer: audit)
    assert_received {:audit, event}
    refute event[:details].visibility_changed
  end

  test "group grants from either editor share a private dashboard, and revoking leaves it shared", %{group: group} do
    owner = scope!(["analytics.view", "analytics.dashboards.create", @share, "settings.rbac.manage"])
    parent = self()

    for entrypoint <- [:local, :policy_editor] do
      dashboard = dashboard!(owner, :private)
      target = {entrypoint, :authored}

      assert {:error, :synthetic_grant_failure} =
               GroupAccess.ensure_group_view(owner, target, dashboard.id, group.id,
                 before_grant: fn -> {:error, :synthetic_grant_failure} end
               )

      assert stored(dashboard).visibility == :private

      assert {:ok, %{changed?: true, visibility_changed?: true}} =
               GroupAccess.ensure_group_view(owner, target, dashboard.id, group.id,
                 audit_writer: fn event -> send(parent, {:audit, entrypoint, event}) && :ok end
               )

      assert_received {:audit, ^entrypoint, event}
      assert event[:details].visibility_changed
      assert stored(dashboard).visibility == :shared

      assert {:ok, %{visibility_changed?: false}} =
               GroupAccess.revoke_group_view(owner, target, dashboard.id, group.id)

      assert stored(dashboard).visibility == :shared
    end
  end

  test "a granted group cannot open a private homepage until it is shared", %{owner: owner, group: group} do
    dashboard = dashboard!(owner, :shared)
    homepage = %{"kind" => "dashboard", "target_type" => "authored", "target_id" => dashboard.id}
    {:ok, _result} = GroupAccess.set_group_access(owner, {:local, :authored}, dashboard.id, group.id, :view)

    refute Homepage.audience_gap?(owner, homepage, group.id)

    {:ok, _dashboard} = Dashboards.update_authored_dashboard(owner, dashboard, %{visibility: :private})
    assert Homepage.audience_gap?(owner, homepage, group.id)
  end

  defp readable?(scope, dashboard) do
    listed? = Enum.any?(Dashboards.list_authored_dashboards(scope, %{limit: 200}), &(&1.id == dashboard.id))
    opened? = match?({:ok, _dashboard}, Dashboards.get_authored_dashboard(scope, dashboard.id))
    assert listed? == opened?
    opened?
  end

  defp rename(scope, dashboard) do
    Dashboards.update_authored_dashboard(scope, stored(dashboard), %{description: "Edited #{unique()}"})
  end

  defp restore(scope, dashboard) do
    dashboard |> stored() |> Ash.Changeset.for_update(:restore, %{}) |> Ash.update(scope: scope)
  end

  defp archive(scope, dashboard), do: Dashboards.archive_authored_dashboard(scope, stored(dashboard))
  defp destroy(scope, dashboard), do: dashboard |> stored() |> Ash.destroy(scope: scope)

  defp create_panel(scope, dashboard) do
    Dashboards.create_authored_panel(scope, %{
      dashboard_id: dashboard.id,
      title: "Synthetic panel",
      srql_query: "in:devices",
      visual_type: :table
    })
  end

  defp stored(dashboard), do: Ash.get!(AuthoredDashboard, dashboard.id, actor: system_actor())

  defp grant_user(scope, dashboard, recipient, access) do
    Dashboards.grant_authored_dashboard_to_user(scope, %{
      dashboard_id: dashboard.id,
      subject_user_id: recipient.user.id,
      access: access
    })
  end

  defp grant_attrs(dashboard, user_id), do: %{dashboard_id: dashboard.id, subject_user_id: user_id, access: :view}

  defp dashboard!(scope, visibility) do
    {:ok, dashboard} =
      Dashboards.create_authored_dashboard(scope, %{
        title: "Synthetic private access #{unique()}",
        status: :active,
        visibility: visibility
      })

    dashboard
  end

  defp scope!(permissions) do
    profile =
      RoleProfile
      |> Ash.Changeset.for_create(
        :create,
        %{name: "private-access-#{unique()}", permissions: permissions},
        actor: system_actor(),
        context: %{privilege_boundary_owned: true}
      )
      |> Ash.create!()

    {:ok, user} =
      User.update_role_profile(viewer_user_fixture(), %{role_profile_id: profile.id}, actor: system_actor())

    Scope.for_user(user)
  end

  defp unique, do: System.unique_integer([:positive])
end
