defmodule ServiceRadarWebNGWeb.Settings.RepositoryCredentialPermissionLiveTest do
  @moduledoc """
  The catalog and plugin pages save repositories and pasted tokens as the
  signed-in user, so moving a stored credential needs
  `settings.credentials.manage`. Core tests cover the rule itself.
  """

  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  import Phoenix.LiveViewTest

  alias ServiceRadar.Catalog.CatalogRepository
  alias ServiceRadar.Catalog.RepositoryCredentials, as: CatalogCredentials
  alias ServiceRadar.Credentials.NetworkCredentialSecret
  alias ServiceRadar.Identity.RBAC
  alias ServiceRadar.Identity.RoleProfile
  alias ServiceRadar.Plugins.PluginRepository
  alias ServiceRadar.Plugins.RepositoryCredentials, as: PluginCredentials
  alias ServiceRadar.Repo
  alias ServiceRadarWebNG.AccountsFixtures

  @moduletag :web_ng_shared_fixture_db

  @refusal "Changing where a stored credential is used needs permission to manage credentials. Ask an administrator."

  defmodule EmptyReleaseClient do
    @moduledoc false
    # The plugin page lists the selected repository's releases.
    def fetch_body(_url, _opts), do: {:ok, %Req.Response{status: 404, body: ""}}
  end

  setup do
    key = :first_party_plugin_import_http_client
    previous = Application.fetch_env(:serviceradar_web_ng, key)
    Application.put_env(:serviceradar_web_ng, key, EmptyReleaseClient)

    on_exit(fn ->
      case previous do
        {:ok, client} -> Application.put_env(:serviceradar_web_ng, key, client)
        :error -> Application.delete_env(:serviceradar_web_ng, key)
      end
    end)

    %{user: AccountsFixtures.user_fixture(%{role: :admin})}
  end

  test "the catalog API returns only the credential refusal for binding or moving", %{conn: conn, user: user} do
    repo = catalog_repository!()
    user = grant_permissions(user, ["catalog.repositories.manage"])
    path = "/api/v2/catalog/repositories"

    for id <- [repo.credential_secret_id, Ash.UUID.generate()] do
      attrs = %{
        "name" => unique_name(),
        "repo_url" => catalog_url(),
        "credential_secret_id" => id,
        "provider_type" => "gitea",
        "mode" => "release_catalog",
        "signing_key_id" => "example",
        "signing_public_key" => public_key()
      }

      result = conn |> log_in_api_user(user) |> post(path, %{"repository" => attrs})
      assert json_response(result, 422) == %{"error" => @refusal}
    end

    result =
      conn
      |> log_in_api_user(user)
      |> put(path <> "/" <> repo.id, %{"repository" => %{"repo_url" => catalog_url()}})

    assert json_response(result, 422) == %{"error" => @refusal}
    assert reload(repo).repo_url == repo.repo_url
  end

  describe "the catalog page" do
    test "a repository manager cannot change the address of a repository with a token", %{conn: conn, user: user} do
      repository = catalog_repository!()
      lv = open_catalog(conn, grant_permissions(user, ["catalog.repositories.manage"]))

      html = edit_catalog(lv, repository, %{"repo_url" => catalog_url()})

      assert html =~ @refusal
      assert reload(repository).repo_url == repository.repo_url
      assert stored_token(repository) == {:ok, "example-token"}
    end

    test "a repository manager can rename a repository, which keeps its token", %{conn: conn, user: user} do
      repository = catalog_repository!()
      name = unique_name()
      lv = open_catalog(conn, grant_permissions(user, ["catalog.repositories.manage"]))

      edit_catalog(lv, repository, %{"name" => name})

      assert %{name: ^name, credential_secret_id: kept} = reload(repository)
      assert kept == repository.credential_secret_id
      assert stored_token(repository) == {:ok, "example-token"}
    end

    test "an administrator can move and rename a repository with a token", %{conn: conn, user: user} do
      repository = catalog_repository!()
      changes = %{"name" => unique_name(), "repo_url" => catalog_url()}
      lv = open_catalog(conn, user)

      edit_catalog(lv, repository, changes)

      stored = reload(repository)
      assert %{"name" => stored.name, "repo_url" => stored.repo_url} == changes
      assert stored.credential_secret_id == repository.credential_secret_id
      assert stored_token(repository) == {:ok, "example-token"}
    end
  end

  describe "the plugin page" do
    test "a repository manager cannot change the address of a repository with a token", %{conn: conn, user: user} do
      repository = plugin_repository!()
      lv = open_plugins(conn, plugin_repository_manager(user))

      edit_plugin(lv, repository, %{"repo_url" => plugin_url()})

      assert plugin_form_errors(lv) == [@refusal]
      assert reload(repository).repo_url == repository.repo_url
      assert stored_token(repository) == {:ok, "example-token"}
    end

    test "a repository manager can rename a repository and remove its token", %{conn: conn, user: user} do
      repository = plugin_repository!()
      name = unique_name()
      lv = open_plugins(conn, plugin_repository_manager(user))

      edit_plugin(lv, repository, %{"name" => name})

      assert %{name: ^name, credential_secret_id: kept} = reload(repository)
      assert kept == repository.credential_secret_id
      assert stored_token(repository) == {:ok, "example-token"}

      open_plugin_form(lv, repository)
      lv |> element(~s(button[phx-click="clear_repository_token"])) |> render_click()

      assert reload(repository).credential_secret_id == nil
      assert stored_token(repository) == {:ok, nil}
    end

    test "a repository manager's pasted token is refused and nothing is saved", %{conn: conn, user: user} do
      repository = plugin_repository!()
      lv = open_plugins(conn, plugin_repository_manager(user))

      edit_plugin(lv, repository, %{"name" => unique_name(), "github_token" => "example-token-refused"})

      assert plugin_form_errors(lv) == [@refusal]
      stored = reload(repository)
      assert stored.name == repository.name
      assert stored.credential_secret_id == repository.credential_secret_id
      assert stored_token(repository) == {:ok, "example-token"}
      assert pasted_secrets(repository.repo_url) == []

      url = plugin_url()
      add_plugin(lv, url)

      assert plugin_form_errors(lv) == [@refusal]
      refute Enum.any?(Ash.read!(PluginRepository, actor: system_actor()), &(&1.repo_url == url))
      assert pasted_secrets(url) == []
    end

    test "an administrator can paste a token and then move the repository", %{conn: conn, user: user} do
      url = plugin_url()
      lv = open_plugins(conn, user)

      add_plugin(lv, url)

      assert [secret] = pasted_secrets(url)

      repository =
        PluginRepository
        |> Ash.read!(actor: system_actor())
        |> Enum.find(&(&1.repo_url == url))

      assert repository.credential_secret_id == secret.id
      assert stored_token(repository) == {:ok, "example-token"}

      moved = plugin_url()
      edit_plugin(lv, repository, %{"repo_url" => moved})

      assert %{repo_url: ^moved, credential_secret_id: kept} = reload(repository)
      assert kept == secret.id
      assert stored_token(repository) == {:ok, "example-token"}
    end

    test "an administrator's move with a new token stores both together", %{conn: conn, user: user} do
      repository = plugin_repository!()
      moved = plugin_url()
      lv = open_plugins(conn, user)

      edit_plugin(lv, repository, %{"repo_url" => moved, "github_token" => "example-token-2"})

      assert [secret] = pasted_secrets(moved)
      assert %{repo_url: ^moved, credential_secret_id: stored} = reload(repository)
      assert stored == secret.id
      assert stored_token(repository) == {:ok, "example-token-2"}
    end

    test "an administrator's move with a new token stores neither when the usage lookup fails", %{
      conn: conn,
      user: user
    } do
      repository = plugin_repository!()
      moved = plugin_url()
      lv = open_plugins(conn, user)

      with_usage_source_unavailable(fn ->
        edit_plugin(lv, repository, %{"repo_url" => moved, "github_token" => "example-token-2"})
      end)

      assert [error] = plugin_form_errors(lv)
      assert error =~ "credential_usage_unavailable"
      stored = reload(repository)
      assert stored.repo_url == repository.repo_url
      assert stored.credential_secret_id == repository.credential_secret_id
      assert stored_token(repository) == {:ok, "example-token"}
      assert pasted_secrets(moved) == []
    end
  end

  # Hides one credential usage source inside this test's sandbox transaction, so
  # the inventory lookup fails the way a broken source would.
  defp with_usage_source_unavailable(fun) do
    Repo.query!("ALTER TABLE platform.horizon_integrations RENAME TO _horizon_integrations_hidden")

    try do
      fun.()
    after
      Repo.query!("ALTER TABLE platform._horizon_integrations_hidden RENAME TO horizon_integrations")
    end
  end

  defp open_catalog(conn, user) do
    {:ok, lv, _html} = conn |> log_in_user(user) |> live(~p"/settings/catalog?modal=repositories")
    lv
  end

  defp edit_catalog(lv, repository, changes) do
    lv
    |> element(~s(button[phx-click="edit_repository"][phx-value-id="#{repository.id}"]))
    |> render_click()

    lv |> form("#catalog-repository-form", %{"repo" => changes}) |> render_submit()
  end

  defp open_plugins(conn, user) do
    {:ok, lv, _html} = conn |> log_in_user(user) |> live(~p"/settings/agents/plugins/catalog")
    lv
  end

  defp open_plugin_form(lv, repository) do
    select_plugin(lv, repository.id)

    lv
    |> element(~s(button[phx-click="open_repository_modal"][phx-value-id="#{repository.id}"]))
    |> render_click()
  end

  defp edit_plugin(lv, repository, changes) do
    open_plugin_form(lv, repository)
    lv |> form("#plugin-repository-form", %{"repository" => changes}) |> render_submit()
  end

  defp add_plugin(lv, url) do
    select_plugin(lv, "__add_new__")

    lv
    |> form("#plugin-repository-form", %{
      "repository" => %{
        "name" => unique_name(),
        "repo_url" => url,
        "signing_key_id" => "example-v1",
        "signing_public_key" => public_key(),
        "github_token" => "example-token"
      }
    })
    |> render_submit()
  end

  defp select_plugin(lv, value) do
    lv
    |> element("#select-first-party-repository-form")
    |> render_change(%{"repository_id" => value})
  end

  defp plugin_form_errors(lv) do
    lv
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#plugin-repository-form li")
    |> Enum.map(&String.trim(LazyHTML.text(&1)))
  end

  defp catalog_repository! do
    create!(CatalogRepository, %{
      provider_type: :gitea,
      repo_url: catalog_url(),
      credential_secret_id: secret!().id
    })
  end

  defp plugin_repository! do
    create!(PluginRepository, %{repo_url: plugin_url(), credential_secret_id: secret!().id})
  end

  defp create!(resource, attrs) do
    signing = %{name: unique_name(), signing_key_id: "example-v1", signing_public_key: public_key()}
    Ash.create!(resource, Map.merge(signing, attrs), action: :create, actor: system_actor())
  end

  defp secret! do
    {:ok, secret} =
      NetworkCredentialSecret.create_secret(
        %{
          name: unique_name(),
          provider: "github",
          credential_kind: :api_token,
          secret_payload: "example-token"
        },
        actor: system_actor()
      )

    secret
  end

  # The page puts the repository URL in the description of a pasted token.
  defp pasted_secrets(repo_url) do
    "github"
    |> NetworkCredentialSecret.list_by_provider!(actor: system_actor())
    |> Enum.filter(&String.contains?(&1.description || "", repo_url))
  end

  defp reload(%resource{id: id}), do: Ash.get!(resource, id, actor: system_actor())

  defp stored_token(%CatalogRepository{} = repository),
    do: CatalogCredentials.fetch_token(reload(repository), actor: system_actor())

  defp stored_token(%PluginRepository{} = repository),
    do: PluginCredentials.fetch_token(reload(repository), actor: system_actor())

  defp catalog_url, do: "https://git.example.com/example/packs-#{System.unique_integer([:positive])}"
  defp plugin_url, do: "https://github.com/example/plugins-#{System.unique_integer([:positive])}"
  defp public_key, do: Base.encode64(:crypto.strong_rand_bytes(32))
  defp unique_name, do: "Example #{System.unique_integer([:positive])}"

  defp plugin_repository_manager(user), do: grant_permissions(user, ["plugins.view", "plugins.repositories.manage"])

  defp grant_permissions(user, permissions) do
    profile =
      RoleProfile
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Repository credential permission #{System.unique_integer([:positive])}",
          description: "Test profile for the repository settings pages",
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
