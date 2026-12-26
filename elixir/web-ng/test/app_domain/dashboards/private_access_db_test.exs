defmodule ServiceRadarWebNG.Dashboards.PrivateAccessDbTest do
  @moduledoc false
  use ServiceRadarWebNG.DataCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  alias Ash.Error.Forbidden
  alias ServiceRadar.Dashboards.AuthoredDashboard
  alias ServiceRadar.Identity.PrivilegedMembership
  alias ServiceRadar.Identity.RoleProfile
  alias ServiceRadar.Identity.User
  alias ServiceRadar.Identity.UserGroup
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Dashboards
  alias ServiceRadarWebNG.Dashboards.FrameRunner
  alias ServiceRadarWebNG.Dashboards.GroupAccess
  alias ServiceRadarWebNG.Homepage
  alias ServiceRadarWebNG.SRQL

  @moduletag :web_ng_shared_fixture_db

  @share "analytics.dashboards.share"
  @query "devices.view"

  setup do
    owner = scope!(["analytics.view", @query, "analytics.dashboards.create", @share, "identity.user_groups.view"])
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
      assert {:error, %Forbidden{}} = rename(viewer, dashboard)
    end

    assert_open.()

    set_visibility(owner, dashboard, :private)

    for scope <- [editor, viewer] do
      refute readable?(scope, dashboard)
      assert Dashboards.list_authored_panels(scope, dashboard.id) == []
      assert {:error, %Forbidden{}} = rename(scope, dashboard)
    end

    for scope <- [owner, bypass] do
      assert readable?(scope, dashboard)
      assert [_panel] = Dashboards.list_authored_panels(scope, dashboard.id)
    end

    assert {:ok, _dashboard} = rename(owner, dashboard)

    # The kept edit grant no longer lets its holder share the dashboard.
    assert {:error, %Forbidden{}} = grant_user(editor, dashboard, viewer, :view)
    assert stored(dashboard).visibility == :private

    set_visibility(owner, dashboard, :shared)
    assert_open.()
    assert {:ok, _grant} = grant_user(editor, dashboard, viewer, :view)
  end

  test "the edit permission alone reaches a dashboard and its panels only while it is not private", %{owner: owner} do
    dashboard = dashboard!(owner, :private)
    {:ok, panel} = create_panel(owner, dashboard)
    editor = scope!(["analytics.view", @query, "analytics.dashboards.edit"])
    admin = scope!(["analytics.view", @query, "analytics.dashboards.edit", "analytics.dashboards.view_all"])

    assert {:error, %Forbidden{}} = rename(editor, dashboard)
    assert {:error, %Forbidden{}} = restore(editor, dashboard)
    assert {:error, %Forbidden{}} = create_panel(editor, dashboard)
    assert {:error, %Forbidden{}} = Dashboards.update_authored_panel(editor, panel, %{title: "Refused"})
    assert {:error, %Forbidden{}} = Dashboards.delete_authored_panel(editor, panel)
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

    set_visibility(owner, dashboard, :shared)
    assert_editable.(editor)
    assert {:ok, _panel} = Dashboards.update_authored_panel(editor, panel, %{title: "Shared edit"})
    assert :ok = Dashboards.delete_authored_panel(editor, panel)
  end

  test "the delete permission reaches a private dashboard only for its owner or a view-all holder", %{owner: owner} do
    delete = "analytics.dashboards.delete"
    operator = scope!(["analytics.view", delete])
    deleting_owner = scope!(["analytics.view", "analytics.dashboards.create", delete])
    admin = scope!(["analytics.view", "analytics.dashboards.view_all", delete])

    dashboard = dashboard!(owner, :private)
    assert {:error, %Forbidden{}} = archive(operator, dashboard)
    assert {:error, %Forbidden{}} = destroy(operator, dashboard)
    assert stored(dashboard).status == :active

    # Ownership does not replace the delete permission.
    assert {:error, %Forbidden{}} = archive(owner, dashboard)
    assert {:error, %Forbidden{}} = destroy(owner, dashboard)

    set_visibility(owner, dashboard, :shared)
    assert {:ok, _dashboard} = archive(operator, dashboard)
    assert :ok = destroy(operator, dashboard)

    for scope <- [deleting_owner, admin] do
      private = dashboard!(deleting_owner, :private)
      assert {:ok, _dashboard} = archive(scope, private)
      assert :ok = destroy(scope, private)
    end
  end

  test "a user grant shares a private dashboard in the same transaction", %{owner: owner} do
    dashboard = dashboard!(owner, :private)
    viewer = scope!(["analytics.view"])

    # The grant fails on its foreign key after the dashboard was shared.
    assert {:error, _reason} =
             Dashboards.grant_authored_dashboard_to_user(owner, grant_attrs(dashboard, Ecto.UUID.generate()))

    assert stored(dashboard).visibility == :private

    assert {:ok, _grant} = grant_user(owner, dashboard, viewer, :view)
    assert stored(dashboard).visibility == :shared
    assert readable?(viewer, dashboard)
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

    set_visibility(owner, dashboard, :private)
    assert Homepage.audience_gap?(owner, homepage, group.id)
  end

  test "every dashboards entity name in SRQL returns only the dashboards the caller may see", %{owner: owner} do
    dashboard = dashboard!(owner, :private)
    viewer = scope!(["analytics.view"])

    for entity <- ~w(dashboards dashboard authored_dashboards authored_dashboard) do
      query = "in:#{entity} id:#{dashboard.id}"

      assert {:ok, %{"results" => [%{"id" => id}]}} = SRQL.query_request(%{"query" => query, "scope" => owner})
      assert id == dashboard.id
      assert {:ok, %{"results" => []}} = SRQL.query_request(%{"query" => query, "scope" => viewer})

      # A package frame that asks for Arrow is answered by the same search.
      frame = %{"id" => "dashboards", "query" => query, "encoding" => "arrow_ipc"}

      assert [%{"status" => "ok", "encoding" => "json_rows", "results" => [%{"id" => ^id}]}] =
               FrameRunner.run([frame], owner, srql_module: SRQL)

      assert [%{"status" => "ok", "encoding" => "json_rows", "results" => []}] =
               FrameRunner.run([frame], viewer, srql_module: SRQL)

      assert {:error, :arrow_not_supported} = SRQL.query_arrow(query, %{scope: viewer})
    end
  end

  defp readable?(scope, dashboard) do
    listed? = Enum.any?(Dashboards.list_authored_dashboards(scope, %{limit: 200}), &(&1.id == dashboard.id))

    opened? =
      case Dashboards.get_authored_dashboard(scope, dashboard.id) do
        {:ok, _dashboard} -> true
        {:error, :not_found} -> false
      end

    assert listed? == opened?
    opened?
  end

  defp set_visibility(scope, dashboard, visibility) do
    assert {:ok, _dashboard} = Dashboards.update_authored_dashboard(scope, stored(dashboard), %{visibility: visibility})
    assert stored(dashboard).visibility == visibility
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
