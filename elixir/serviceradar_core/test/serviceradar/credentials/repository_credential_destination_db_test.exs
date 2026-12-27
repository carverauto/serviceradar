defmodule ServiceRadar.Credentials.RepositoryCredentialDestinationDbTest do
  @moduledoc """
  Catalog and plugin repositories: choosing the access token, or changing where a
  repository that has one points, requires the credential permission.
  """

  use ServiceRadar.DataCase, async: true

  import ServiceRadar.CredentialDestinationTestHelpers

  alias Ash.Error.Changes.StaleRecord
  alias Ash.Error.Invalid
  alias ServiceRadar.Catalog.CatalogRepository
  alias ServiceRadar.Credentials.Validations.CredentialDestinationAuthorized
  alias ServiceRadar.Plugins.PluginRepository

  @moduletag :integration

  @resources [CatalogRepository, PluginRepository]
  @repository_permissions ["catalog.repositories.manage", "plugins.repositories.manage"]

  @repository_manager %{
    id: "00000000-0000-4000-8000-000000000001",
    role: :operator,
    permissions: MapSet.new(@repository_permissions)
  }
  @credential_manager %{
    id: "00000000-0000-4000-8000-000000000002",
    role: :operator,
    permissions: MapSet.new(["settings.credentials.manage" | @repository_permissions])
  }

  test "only a credential manager can choose a repository's token" do
    for resource <- @resources do
      choice = %{credential_secret_id: token!().id}

      refused = create(resource, Map.merge(attrs(resource), choice), @repository_manager)
      assert_refused(refused, :credential_secret_id)

      assert {:ok, repository} = create(resource, attrs(resource), @repository_manager)
      assert_refused(update(repository, choice, @repository_manager), :credential_secret_id)
      assert reload(repository).credential_secret_id == nil

      assert {:ok, bound} = update(repository, choice, @credential_manager)
      other = %{credential_secret_id: token!().id}
      assert_refused(update(bound, other, @repository_manager), :credential_secret_id)
      assert reload(bound).credential_secret_id == choice.credential_secret_id

      assert {:ok, _} = update(bound, other, @credential_manager)
      assert reload(bound).credential_secret_id == other.credential_secret_id
    end
  end

  test "only a credential manager can move a repository that has a token" do
    for resource <- @resources, {field, value} <- moves(resource) do
      repository = bound!(resource)

      assert_refused(update(repository, %{field => value}, @repository_manager), field)
      assert Map.fetch!(reload(repository), field) == Map.fetch!(repository, field)

      assert {:ok, _} = update(repository, %{field => value}, @credential_manager)
      assert Map.fetch!(reload(repository), field) == value
    end
  end

  test "every other setting of a repository with a token stays editable" do
    for {resource, edit} <- [
          {CatalogRepository,
           %{
             name: unique_name(),
             index_asset_name: "example-index.json",
             signing_key_id: "example-v2",
             signing_public_key: public_key(),
             enabled: false,
             auto_reconcile: true
           }},
          {PluginRepository,
           %{
             name: unique_name(),
             index_asset_name: "example-index.json",
             signing_key_id: "example-v2",
             signing_public_key: public_key(),
             enabled: false
           }}
        ] do
      repository = bound!(resource)

      assert {:ok, _} = update(repository, edit, @repository_manager)
      stored = reload(repository)
      assert Map.take(stored, Map.keys(edit)) == edit
      assert stored.credential_secret_id == repository.credential_secret_id
    end
  end

  test "resubmitting the current values in another spelling is not a move" do
    for {resource, respelled} <- [
          {CatalogRepository,
           &%{
             repo_url: String.replace(&1.repo_url, "//git.", "//GIT.") <> ".git/",
             branch: " #{&1.branch} ",
             base_path: "/#{&1.base_path}/"
           }},
          {PluginRepository, &%{repo_url: &1.repo_url <> ".git/"}}
        ] do
      repository = bound!(resource)
      current = Map.take(repository, [:credential_secret_id | Keyword.keys(moves(resource))])

      for submitted <- [Map.merge(current, respelled.(repository)), current] do
        edit = Map.put(submitted, :name, unique_name())
        assert {:ok, _} = update(reload(repository), edit, @repository_manager)
        assert reload(repository).name == edit.name
      end
    end
  end

  test "a move decided on a copy loaded before a token was bound is not stored" do
    for resource <- @resources do
      {:ok, unbound} = create(resource, attrs(resource), @repository_manager)
      choice = %{credential_secret_id: token!().id}
      assert {:ok, _bound} = update(unbound, choice, @credential_manager)
      moved = Map.take(attrs(resource), [:repo_url])

      assert {:error, %Invalid{errors: errors}} = update(unbound, moved, @repository_manager)
      assert Enum.any?(errors, &match?(%StaleRecord{}, &1))

      stored = reload(unbound)
      assert stored.repo_url == unbound.repo_url
      assert stored.credential_secret_id == choice.credential_secret_id

      assert {:ok, _} = update(unbound, moved, @credential_manager)
      stored = reload(unbound)
      assert stored.repo_url == moved.repo_url
      assert stored.credential_secret_id == choice.credential_secret_id
    end
  end

  test "a repository can be detached from its token, and moved without one" do
    for resource <- @resources do
      repository = bound!(resource)

      assert {:ok, detached} =
               update(repository, %{credential_secret_id: nil}, @repository_manager)

      assert reload(repository).credential_secret_id == nil

      moved = Map.take(attrs(resource), [:repo_url])
      assert {:ok, _} = update(detached, moved, @repository_manager)
      assert reload(repository).repo_url == moved.repo_url
    end
  end

  test "a refused caller does not learn whether a credential exists or what it is" do
    missing = Ash.UUID.generate()
    login = secret!("github", :username_password).id

    for resource <- @resources do
      {:ok, repository} = create(resource, attrs(resource), @repository_manager)

      for {secret_id, answer} <- [
            {missing, "references a credential that does not exist"},
            {login, "must reference an api_token credential, got :username_password"}
          ] do
        choice = %{credential_secret_id: secret_id}
        with_choice = Map.merge(attrs(resource), choice)

        for submit <- [&create(resource, with_choice, &1), &update(repository, choice, &1)] do
          assert {:error, %{errors: errors}} = submit.(@repository_manager)

          assert Enum.map(errors, & &1.message) ==
                   [CredentialDestinationAuthorized.refusal_message()]

          assert message(submit.(@credential_manager), :credential_secret_id) == answer
        end
      end
    end
  end

  test "a refused submission reports only the rule, whatever else is wrong with it" do
    refusal = CredentialDestinationAuthorized.refusal_message()

    for resource <- @resources,
        {write, fault, field} <- [
          {:create, %{repo_url: "not a repository address"}, :repo_url},
          {:create, %{signing_public_key: "not-a-key"}, :signing_public_key},
          {:create, %{name: nil}, :name},
          {:update, %{repo_url: "not a repository address"}, :repo_url},
          {:update, %{signing_public_key: "not-a-key"}, :signing_public_key},
          {:update, %{name: nil}, :name},
          {:builtin, %{name: unique_name()}, :builtin}
        ] do
      submit = submission(resource, write, Map.put(fault, :credential_secret_id, token!().id))

      assert {:error, %Invalid{errors: refused}} = submit.(@repository_manager)
      assert Enum.map(refused, & &1.message) == [refusal]

      assert {:error, %Invalid{errors: invalid}} = submit.(@credential_manager)
      assert field in Enum.flat_map(invalid, &error_fields/1)
      refute refusal in Enum.map(invalid, &Map.get(&1, :message))
    end
  end

  test "the current address in another spelling with another fault reports only that fault" do
    for {resource, respell} <- [
          {CatalogRepository, &(String.replace(&1, "//git.", "//GIT.") <> ".git/")},
          {PluginRepository, &(&1 <> ".git/")}
        ] do
      repository = bound!(resource)
      edit = %{repo_url: respell.(repository.repo_url), signing_public_key: "not-a-key"}

      assert {:error, %Invalid{errors: errors}} = update(repository, edit, @repository_manager)
      assert Enum.map(errors, & &1.field) == [:signing_public_key]
    end
  end

  test "a plugin repository accepts only a GitHub token" do
    {:ok, repository} = create(PluginRepository, attrs(PluginRepository), @repository_manager)
    choice = %{credential_secret_id: secret!("gitlab", :api_token).id}

    assert message(update(repository, choice, @credential_manager), :credential_secret_id) ==
             ~s(must reference a github credential, got "gitlab")
  end

  # Every attribute the rule treats as part of the destination, with a new value.
  defp moves(CatalogRepository) do
    [
      repo_url: attrs(CatalogRepository).repo_url,
      provider_type: :gitlab,
      mode: :gitops_tree,
      branch: "release",
      base_path: "other-packs",
      push_strategy: :direct_commit
    ]
  end

  defp moves(PluginRepository), do: [repo_url: attrs(PluginRepository).repo_url]

  defp error_fields(error), do: List.wrap(Map.get(error, :field)) ++ Map.get(error, :fields, [])

  defp submission(resource, :create, fault),
    do: &create(resource, Map.merge(attrs(resource), fault), &1)

  defp submission(resource, :update, fault) do
    {:ok, repository} = create(resource, attrs(resource), @repository_manager)
    &update(repository, fault, &1)
  end

  defp submission(resource, :builtin, fault) do
    {:ok, repository} = create(resource, attrs(resource), @repository_manager)
    builtin = Ash.Seed.update!(repository, %{builtin: true})
    &update(builtin, fault, &1)
  end

  defp bound!(resource) do
    attrs = Map.put(attrs(resource), :credential_secret_id, token!().id)
    {:ok, repository} = create(resource, attrs, @credential_manager)
    reload(repository)
  end

  defp attrs(CatalogRepository) do
    Map.merge(signing_attrs(), %{
      mode: :release_catalog,
      provider_type: :gitea,
      repo_url: "https://git.example.com/example/packs-#{Ash.UUID.generate()}"
    })
  end

  defp attrs(PluginRepository) do
    Map.put(
      signing_attrs(),
      :repo_url,
      "https://github.com/example/plugins-#{Ash.UUID.generate()}"
    )
  end

  defp signing_attrs,
    do: %{name: unique_name(), signing_key_id: "example-v1", signing_public_key: public_key()}

  defp public_key, do: Base.encode64(:crypto.strong_rand_bytes(32))

  defp token!, do: secret!("github", :api_token)
end
