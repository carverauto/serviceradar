defmodule ServiceRadarWebNGWeb.Settings.AnsibleCredentialPermissionLiveTest do
  @moduledoc """
  `/settings/ansible` saves controllers, repositories and pasted tokens as the
  signed-in user, so moving a stored credential needs
  `settings.credentials.manage`. Core tests cover the rule itself.
  """

  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  import Phoenix.LiveViewTest

  alias ServiceRadar.Automation.Ansible.Controller
  alias ServiceRadar.Automation.Ansible.PlaybookRepository
  alias ServiceRadar.Credentials.NetworkCredentialSecret
  alias ServiceRadar.Identity.RBAC
  alias ServiceRadar.Identity.RoleProfile
  alias ServiceRadar.Repo
  alias ServiceRadarWebNG.AccountsFixtures

  @moduletag :web_ng_shared_fixture_db

  @refusal "Changing where a stored credential is used needs permission to manage credentials. Ask an administrator."

  setup do
    %{user: AccountsFixtures.user_fixture(%{role: :admin})}
  end

  test "a controller manager cannot change the address of a controller with a token", %{conn: conn, user: user} do
    controller = controller!()
    lv = open(conn, user, ["ansible.controllers.manage"])

    edit_controller(lv, controller, %{"base_url" => "https://awx2.example.com"})

    assert flash_message(lv, "error") == @refusal
    assert reload(controller).base_url == controller.base_url
  end

  for {label, state} <- [
        {"a controller", :current},
        {"an older controller", :legacy},
        {"a controller whose two tokens differ", :differing}
      ] do
    test "a controller manager can still rename #{label} with a token", %{conn: conn, user: user} do
      controller = controller_in_state!(unquote(state))
      name = unique_name()
      lv = open(conn, user, ["ansible.controllers.manage"])

      edit_controller(lv, controller, %{"name" => name})

      assert flash_message(lv, "info") == ~s(Controller "#{name}" updated.)

      assert %{
               name: ^name,
               sync_credential_secret_id: sync_id,
               credential_secret_id: legacy_id
             } = reload(controller)

      assert {sync_id, legacy_id} == {controller.sync_credential_secret_id, controller.credential_secret_id}
    end
  end

  test "a controller manager can delete a controller under their own identity", %{conn: conn, user: user} do
    controller = controller!()
    lv = open(conn, user, ["ansible.controllers.manage"])

    lv
    |> element(~s(button[phx-click="delete_controller"][phx-value-id="#{controller.id}"]))
    |> render_click()

    assert flash_message(lv, "info") == ~s(Controller "#{controller.name}" deleted.)
    refute Ash.get!(Controller, controller.id, actor: system_actor(), not_found_error?: false)

    result =
      Repo.query!(
        """
        SELECT actor_id FROM platform.ansible_controller_versions
        WHERE version_source_id = $1 AND version_action_type = 'destroy'
        """,
        [Ecto.UUID.dump!(controller.id)]
      )

    assert result.rows == [[user.id]]
  end

  test "an administrator's save brings the two sync token columns in line", %{conn: conn, user: user} do
    controller = clear_sync_column!(controller!())
    {:ok, lv, _html} = conn |> log_in_user(user) |> live(~p"/settings/ansible")

    edit_controller(lv, controller, %{"name" => unique_name()})

    assert reload(controller).sync_credential_secret_id == controller.credential_secret_id
  end

  test "an administrator can rename an older controller whose token is not for AWX", %{conn: conn, user: user} do
    token = secret!("unifi").id
    controller = store_deprecated_token!(controller!(), token)
    name = unique_name()
    {:ok, lv, _html} = conn |> log_in_user(user) |> live(~p"/settings/ansible")

    edit_controller(lv, controller, %{"name" => name})

    assert flash_message(lv, "info") == ~s(Controller "#{name}" updated.)

    assert %{name: ^name, sync_credential_secret_id: ^token, credential_secret_id: ^token} =
             reload(controller)
  end

  test "a controller manager cannot add a controller with a stored token", %{conn: conn, user: user} do
    name = unique_name()
    token = secret!("awx").id
    lv = open(conn, user, ["ansible.controllers.manage"])

    add_controller(lv, name, %{"sync_credential_secret_id" => token})

    assert flash_message(lv, "error") == @refusal
    refute named?(Controller, name)
  end

  test "a controller manager's pasted token is refused and not stored", %{conn: conn, user: user} do
    name = unique_name()
    lv = open(conn, user, ["ansible.controllers.manage"])

    add_controller(lv, name)

    assert flash_message(lv, "error") == @refusal
    assert secrets_for(name) == []
  end

  test "a repository manager cannot add a repository with a stored token", %{conn: conn, user: user} do
    name = unique_name()
    token = secret!("git").id
    lv = open(conn, user, ["ansible.repositories.manage"])

    lv |> element("button", "+ Add repository") |> render_click()

    lv
    |> form("#ansible-repository-form", %{
      "repository" => %{
        "name" => name,
        "git_url" => "https://git.example.com/playbooks.git",
        "credential_secret_id" => token
      }
    })
    |> render_submit()

    assert flash_message(lv, "error") == @refusal
    refute named?(PlaybookRepository, name)
  end

  test "a repository manager cannot change the address of a repository with a token", %{conn: conn, user: user} do
    repository = repository!()
    lv = open(conn, user, ["ansible.repositories.manage"])

    lv
    |> element(~s(button[phx-click="edit_repository"][phx-value-id="#{repository.id}"]))
    |> render_click()

    lv
    |> form("#ansible-repository-form", %{"repository" => %{"git_url" => "https://git.example.com/other.git"}})
    |> render_submit()

    assert flash_message(lv, "error") == @refusal
    assert Ash.get!(PlaybookRepository, repository.id, actor: system_actor()).git_url == repository.git_url
  end

  test "an administrator can paste a token and then move the controller", %{conn: conn, user: user} do
    name = unique_name()
    {:ok, lv, _html} = conn |> log_in_user(user) |> live(~p"/settings/ansible")

    add_controller(lv, name)

    assert flash_message(lv, "info") == ~s(Controller "#{name}" created.)
    assert [secret] = secrets_for(name)

    controller =
      Controller
      |> Ash.read!(actor: system_actor())
      |> Enum.find(&(&1.name == name))

    assert controller.sync_credential_secret_id == secret.id

    edit_controller(lv, controller, %{"base_url" => "https://awx2.example.com"})

    assert flash_message(lv, "info") == ~s(Controller "#{name}" updated.)
    assert reload(controller).base_url == "https://awx2.example.com"
  end

  defp open(conn, user, permissions) do
    user = grant_permissions(user, permissions)
    {:ok, lv, _html} = conn |> log_in_user(user) |> live(~p"/settings/ansible")
    lv
  end

  defp add_controller(lv, name, credential \\ %{"sync_awx_api_token" => "example-token"}) do
    lv |> element("button", "+ Add controller") |> render_click()

    controller =
      Map.merge(
        %{"name" => name, "agent_id" => "agent-a", "base_url" => "https://awx.example.com"},
        credential
      )

    lv
    |> form("#ansible-controller-form", %{"controller" => controller})
    |> render_submit()
  end

  defp edit_controller(lv, controller, changes) do
    lv
    |> element(~s(button[phx-click="edit_controller"][phx-value-id="#{controller.id}"]))
    |> render_click()

    lv
    |> form("#ansible-controller-form", %{"controller" => changes})
    |> render_submit()
  end

  defp flash_message(lv, kind) do
    [message] =
      lv
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#flash-#{kind}")
      |> LazyHTML.attribute("data-toast-message")

    message
  end

  defp controller! do
    {:ok, controller} =
      Controller.create_controller(
        %{
          name: unique_name(),
          agent_id: "agent-a",
          base_url: "https://awx.example.com",
          sync_credential_secret_id: secret!("awx").id
        },
        actor: system_actor()
      )

    controller
  end

  defp controller_in_state!(:current) do
    controller = controller!()
    assert controller.sync_credential_secret_id
    assert controller.credential_secret_id
    controller
  end

  defp controller_in_state!(:legacy) do
    controller = clear_sync_column!(controller!())
    assert controller.sync_credential_secret_id == nil
    assert controller.credential_secret_id
    controller
  end

  defp controller_in_state!(:differing) do
    controller = controller!()
    deprecated_id = secret!("awx").id

    Repo.query!(
      "UPDATE platform.ansible_controllers SET credential_secret_id = $1 WHERE id = $2",
      [Ecto.UUID.dump!(deprecated_id), Ecto.UUID.dump!(controller.id)]
    )

    controller = reload(controller)
    assert controller.sync_credential_secret_id
    assert controller.credential_secret_id == deprecated_id
    controller
  end

  defp clear_sync_column!(controller), do: store_deprecated_token!(controller, controller.credential_secret_id)

  # A row from an older release, which writes only the deprecated column and does
  # not check the credential's provider.
  defp store_deprecated_token!(controller, secret_id) do
    Repo.query!(
      """
      UPDATE platform.ansible_controllers
      SET sync_credential_secret_id = NULL, credential_secret_id = $1
      WHERE id = $2
      """,
      [Ecto.UUID.dump!(secret_id), Ecto.UUID.dump!(controller.id)]
    )

    reload(controller)
  end

  defp repository! do
    {:ok, repository} =
      PlaybookRepository.create_repository(
        %{
          name: unique_name(),
          git_url: "https://git.example.com/#{System.unique_integer([:positive])}.git",
          credential_secret_id: secret!("git").id
        },
        actor: system_actor()
      )

    repository
  end

  defp secret!(provider) do
    {:ok, secret} =
      NetworkCredentialSecret.create_secret(
        %{
          name: unique_name(),
          provider: provider,
          credential_kind: :api_token,
          secret_payload: "example-token"
        },
        actor: system_actor()
      )

    secret
  end

  defp reload(controller), do: Controller.get_by_id!(controller.id, actor: system_actor())

  defp named?(resource, name) do
    resource
    |> Ash.read!(actor: system_actor())
    |> Enum.any?(&(&1.name == name))
  end

  # The page puts the controller's name in the name of a pasted token.
  defp secrets_for(controller_name) do
    "awx"
    |> NetworkCredentialSecret.list_by_provider!(actor: system_actor())
    |> Enum.filter(&String.contains?(&1.name, controller_name))
  end

  defp unique_name, do: "Example #{System.unique_integer([:positive])}"

  defp grant_permissions(user, permissions) do
    profile =
      RoleProfile
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Ansible credential permission #{System.unique_integer([:positive])}",
          description: "Test profile for the Ansible settings page",
          permissions: permissions
        },
        actor: system_actor(),
        context: %{privilege_boundary_owned: true}
      )
      |> Ash.create!()

    updated =
      Ash.update!(user, %{role_profile_id: profile.id}, action: :update_role_profile, actor: system_actor())

    RBAC.clear_process_cache()
    RBAC.Cache.put(updated.id, %RBAC.AuthorizationContext{permissions: MapSet.new(permissions)})

    updated
  end
end
