defmodule ServiceRadar.Plugins.PluginRepositoryCredentialRetirementDbTest do
  @moduledoc """
  A plugin repository token change and the retirement of the secret it drops
  commit together: when the credential usage lookup fails, nothing is stored.

  The cases hide a usage source with ALTER TABLE inside the test's own
  transaction, which holds an exclusive lock on that table until the
  transaction ends, so this module runs serially.
  """

  use ServiceRadar.DataCase, async: false

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Credentials.NetworkCredentialSecret
  alias ServiceRadar.Plugins.PluginRepository
  alias ServiceRadar.Plugins.RepositoryCredentials
  alias ServiceRadar.Repo

  require Ash.Query

  @moduletag :integration

  defp repo_admin do
    %{
      id: Ecto.UUID.generate(),
      role: :operator,
      permissions: MapSet.new(["plugins.view", "plugins.repositories.manage"])
    }
  end

  defp rotation_state(secret_id) do
    {:ok, secret} = NetworkCredentialSecret.get_by_id(secret_id, actor: SystemActor.system(:test))
    secret.rotation_state
  end

  defp repository_secret_ids(repository) do
    prefix = "plugin-repository-#{repository.id}-"

    NetworkCredentialSecret
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(contains(name, ^prefix))
    |> Ash.read!(actor: SystemActor.system(:test))
    |> Enum.map(& &1.id)
  end

  defp stored_token(repository) do
    RepositoryCredentials.fetch_token(reload(repository), actor: SystemActor.system(:test))
  end

  defp reload(repository) do
    {:ok, reloaded} = PluginRepository.get_by_id(repository.id, actor: SystemActor.system(:test))
    reloaded
  end

  # Hides one credential usage source inside this test's sandbox transaction, so
  # the inventory lookup fails the way a broken source would.
  defp with_usage_source_unavailable(fun) do
    Repo.query!(
      "ALTER TABLE platform.horizon_integrations RENAME TO _horizon_integrations_hidden"
    )

    try do
      fun.()
    after
      Repo.query!(
        "ALTER TABLE platform._horizon_integrations_hidden RENAME TO horizon_integrations"
      )
    end
  end

  setup do
    {:ok, repository} =
      PluginRepository
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Acme Plugins",
          repo_url: "https://github.com/acme/retire-#{System.unique_integer([:positive])}",
          index_asset_name: "serviceradar-wasm-plugin-index.json",
          signing_key_id: "acme-v1",
          signing_public_key: Base.encode64(:crypto.strong_rand_bytes(32))
        },
        actor: repo_admin()
      )
      |> Ash.create()

    %{repository: repository}
  end

  describe "token changes" do
    test "a save that moves the repository and replaces its token stores both or neither", %{
      repository: repository
    } do
      system = SystemActor.system(:test)
      {:ok, repository} = RepositoryCredentials.put_token(repository, "ghp_kept", actor: system)
      previous_id = repository.credential_secret_id
      moved = "https://github.com/acme/moved-#{System.unique_integer([:positive])}"
      attrs = %{repo_url: moved}
      change = {:replace, "ghp_new"}

      result =
        with_usage_source_unavailable(fn ->
          RepositoryCredentials.save(repository.id, attrs, change, actor: system)
        end)

      assert {:error, {:credential_usage_unavailable, :horizon_integrations}} = result
      stored = reload(repository)
      assert stored.repo_url == repository.repo_url
      assert stored.credential_secret_id == previous_id
      assert {:ok, "ghp_kept"} = stored_token(repository)
      assert repository_secret_ids(repository) == [previous_id]

      assert {:ok, saved} =
               RepositoryCredentials.save(repository.id, attrs, change, actor: system)

      stored = reload(repository)
      assert stored.repo_url == moved
      assert stored.credential_secret_id == saved.credential_secret_id
      assert saved.credential_secret_id != previous_id
      assert {:ok, "ghp_new"} = stored_token(repository)
      assert rotation_state(previous_id) == :disabled
    end

    test "a failed usage lookup refuses the removal and changes nothing", %{
      repository: repository
    } do
      {:ok, repository} =
        RepositoryCredentials.put_token(repository, "ghp_kept", actor: SystemActor.system(:test))

      secret_id = repository.credential_secret_id

      result =
        with_usage_source_unavailable(fn ->
          RepositoryCredentials.clear_token(repository, actor: repo_admin())
        end)

      assert {:error, {:credential_usage_unavailable, :horizon_integrations}} = result
      assert reload(repository).credential_secret_id == secret_id
      assert {:ok, "ghp_kept"} = stored_token(repository)
      assert rotation_state(secret_id) == :active
    end

    test "a failed usage lookup refuses the replacement and leaves no new secret behind", %{
      repository: repository
    } do
      {:ok, repository} =
        RepositoryCredentials.put_token(repository, "ghp_kept", actor: SystemActor.system(:test))

      previous_id = repository.credential_secret_id

      result =
        with_usage_source_unavailable(fn ->
          RepositoryCredentials.put_token(repository, "ghp_refused",
            actor: SystemActor.system(:test)
          )
        end)

      assert {:error, {:credential_usage_unavailable, :horizon_integrations}} = result
      assert reload(repository).credential_secret_id == previous_id
      assert {:ok, "ghp_kept"} = stored_token(repository)
      assert rotation_state(previous_id) == :active
      assert repository_secret_ids(repository) == [previous_id]
    end
  end
end
