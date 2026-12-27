defmodule ServiceRadar.Plugins.PluginRepositoryPolicyDbTest do
  @moduledoc """
  The authorization boundary around plugin repositories, and the guarantee that
  an attached access token never escapes through a read.

  The separation being tested is the point of the permission: staging a package
  imports from a source the platform already trusts, while adding a repository
  decides *which sources are trusted*. If `plugins.stage` were enough to do the
  second, anyone who could import a plugin could also declare what counts as a
  verified one.
  """

  use ServiceRadar.DataCase, async: true

  alias Ash.Error.Forbidden
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Catalog.CatalogRepository
  alias ServiceRadar.Credentials.CredentialBrokerGrant
  alias ServiceRadar.Credentials.NetworkCredentialSecret
  alias ServiceRadar.Plugins.PluginRepository
  alias ServiceRadar.Plugins.PluginRepositoryNotifier
  alias ServiceRadar.Plugins.RepositoryCredentials
  alias ServiceRadar.Repo

  require Ash.Query

  @moduletag :integration

  # `ActorHasPermission` short-circuits on an actor carrying a MapSet of
  # permissions (checks.ex:288-291), so these actors exercise the policy without
  # needing a persisted user and role profile.
  defp actor_with(permissions) do
    %{
      id: Ecto.UUID.generate(),
      role: :operator,
      permissions: MapSet.new(permissions)
    }
  end

  defp stager, do: actor_with(["plugins.view", "plugins.stage", "plugins.approve"])
  defp repo_admin, do: actor_with(["plugins.view", "plugins.repositories.manage"])
  defp viewer, do: actor_with(["plugins.view"])

  defp attrs(overrides \\ %{}) do
    Map.merge(
      %{
        name: "Acme Plugins",
        repo_url: "https://github.com/acme/policy-#{System.unique_integer([:positive])}",
        index_asset_name: "serviceradar-wasm-plugin-index.json",
        signing_key_id: "acme-v1",
        signing_public_key: Base.encode64(:crypto.strong_rand_bytes(32))
      },
      overrides
    )
  end

  defp create_as(actor, overrides \\ %{}) do
    PluginRepository
    |> Ash.Changeset.for_create(:create, attrs(overrides), actor: actor)
    |> Ash.create()
  end

  defp issue_live_grant(secret_id) do
    unique = System.unique_integer([:positive])

    {:ok, _grant} =
      CredentialBrokerGrant.issue_grant(
        CredentialBrokerGrant.issue_attrs(%{
          secret_id: secret_id,
          grant_type: "integration_test",
          consumer_kind: :device_task,
          consumer_id: "task-#{unique}",
          purpose: "device-task-api-call",
          target_kind: "device",
          target_id: "device-#{unique}",
          agent_id: "agent-#{unique}",
          resolution_location: :agent,
          inject: %{"type" => "http_header", "name" => "Authorization", "scheme" => "Bearer"},
          ttl_seconds: 600
        }),
        actor: SystemActor.system(:test)
      )

    :ok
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

  describe "create" do
    test "plugins.stage alone cannot add a repository" do
      assert {:error, %Forbidden{}} = create_as(stager())
    end

    test "plugins.repositories.manage can add a repository" do
      assert {:ok, repository} = create_as(repo_admin())
      assert repository.name == "Acme Plugins"
    end

    test "a viewer cannot add a repository" do
      assert {:error, %Forbidden{}} = create_as(viewer())
    end
  end

  describe "update and destroy" do
    setup do
      {:ok, repository} = create_as(repo_admin())
      %{repository: repository}
    end

    test "plugins.stage cannot edit a repository", %{repository: repository} do
      assert {:error, %Forbidden{}} =
               repository
               |> Ash.Changeset.for_update(:update, %{name: "Renamed"}, actor: stager())
               |> Ash.update()
    end

    test "plugins.stage cannot remove a repository", %{repository: repository} do
      assert {:error, %Forbidden{}} = Ash.destroy(repository, actor: stager())
    end

    test "plugins.stage cannot disable a repository", %{repository: repository} do
      # Disabling a source stops imports for everyone, so it belongs behind the
      # same permission as adding one.
      assert {:error, %Forbidden{}} =
               repository
               |> Ash.Changeset.for_update(:disable, %{}, actor: stager())
               |> Ash.update()
    end

    test "the repository manager can edit, disable and remove", %{repository: repository} do
      assert {:ok, renamed} =
               repository
               |> Ash.Changeset.for_update(:update, %{name: "Renamed"}, actor: repo_admin())
               |> Ash.update()

      assert renamed.name == "Renamed"

      assert {:ok, disabled} =
               renamed
               |> Ash.Changeset.for_update(:disable, %{}, actor: repo_admin())
               |> Ash.update()

      refute disabled.enabled
      assert :ok = Ash.destroy(disabled, actor: repo_admin())
    end
  end

  describe "reads" do
    test "a viewer can list repositories" do
      # Switching which catalog you are looking at is a read; only managing
      # sources is gated.
      {:ok, _repository} = create_as(repo_admin())

      assert {:ok, repositories} =
               PluginRepository |> Ash.Query.for_read(:read) |> Ash.read(actor: viewer())

      assert repositories != []
    end
  end

  describe "audit details" do
    test "record what changed without carrying credential material" do
      {:ok, repository} = create_as(repo_admin())
      token = "ghp_" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

      {:ok, repository} =
        RepositoryCredentials.put_token(repository, token, actor: SystemActor.system(:test))

      details = PluginRepositoryNotifier.audit_details(repository)

      assert details.repo_url == repository.repo_url
      assert details.signing_key_id == "acme-v1"
      assert details.enabled
      refute details.builtin

      # The whole point: an auditor learns a token is attached, never its value
      # or which secret holds it.
      assert details.credential_attached == true
      refute details |> inspect() |> String.contains?(token)
      refute details |> inspect() |> String.contains?(repository.credential_secret_id)
    end

    test "report no credential on a public repository" do
      {:ok, repository} = create_as(repo_admin())

      assert PluginRepositoryNotifier.audit_details(repository).credential_attached == false
    end
  end

  describe "attached credentials" do
    setup do
      {:ok, repository} = create_as(repo_admin())
      %{repository: repository}
    end

    test "the token is stored, encrypted, and never returned by a read", %{repository: repository} do
      token = "ghp_" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

      assert {:ok, repository} =
               RepositoryCredentials.put_token(repository, token,
                 actor: SystemActor.system(:test)
               )

      assert repository.credential_secret_id

      # A plain read of the repository must not carry the token in any field.
      {:ok, reloaded} =
        PluginRepository
        |> Ash.Query.for_read(:by_id, %{id: repository.id})
        |> Ash.read_one(actor: viewer())

      refute reloaded |> Map.from_struct() |> inspect() |> String.contains?(token)

      # Nor may a read of the credential secret itself: `read` selects only the
      # public fields, which exclude the encrypted payload.
      {:ok, secret} =
        NetworkCredentialSecret
        |> Ash.Query.for_read(:by_id, %{id: repository.credential_secret_id})
        |> Ash.read_one(actor: SystemActor.system(:test))

      refute secret |> Map.from_struct() |> inspect() |> String.contains?(token)
      assert secret.credential_kind == :api_token
    end

    test "fetch_token returns the token only at the point of use", %{repository: repository} do
      token = "ghp_fetchable"

      {:ok, repository} =
        RepositoryCredentials.put_token(repository, token, actor: SystemActor.system(:test))

      assert {:ok, ^token} =
               RepositoryCredentials.fetch_token(repository, actor: SystemActor.system(:test))
    end

    test "a repository with no credential resolves to nil rather than an error", %{
      repository: repository
    } do
      # A public repository is not a failure.
      assert {:ok, nil} =
               RepositoryCredentials.fetch_token(repository, actor: SystemActor.system(:test))
    end

    test "replacing a token retires the old secret and leaves none active but unreferenced", %{
      repository: repository
    } do
      # In-place payload updates are impossible on this resource: AshCloak's
      # encryption is non-atomic and there is no primary read to upgrade
      # through, so Ash raises MustBeAtomic. Replacement therefore creates a new
      # secret and disables the old one.
      {:ok, repository} =
        RepositoryCredentials.put_token(repository, "ghp_first", actor: SystemActor.system(:test))

      first_secret_id = repository.credential_secret_id

      {:ok, repository} =
        RepositoryCredentials.put_token(repository, "ghp_second",
          actor: SystemActor.system(:test)
        )

      assert repository.credential_secret_id != first_secret_id

      assert {:ok, "ghp_second"} =
               RepositoryCredentials.fetch_token(repository, actor: SystemActor.system(:test))

      {:ok, retired} =
        NetworkCredentialSecret
        |> Ash.Query.for_read(:by_id, %{id: first_secret_id})
        |> Ash.read_one(actor: SystemActor.system(:test))

      assert retired.rotation_state == :disabled
    end

    test "clearing detaches the link and retires the secret", %{repository: repository} do
      {:ok, repository} =
        RepositoryCredentials.put_token(repository, "ghp_gone", actor: SystemActor.system(:test))

      secret_id = repository.credential_secret_id

      assert {:ok, cleared} =
               RepositoryCredentials.clear_token(repository, actor: SystemActor.system(:test))

      assert is_nil(cleared.credential_secret_id)

      # The resource has no destroy action -- credentials retire through the
      # rotation state machine -- so "removed" means disabled, not absent. What
      # matters is that nothing is left active and unreferenced.
      {:ok, retired} =
        NetworkCredentialSecret
        |> Ash.Query.for_read(:by_id, %{id: secret_id})
        |> Ash.read_one(actor: SystemActor.system(:test))

      assert retired.rotation_state == :disabled
    end

    test "the repository manager can remove a token without access to credentials", %{
      repository: repository
    } do
      {:ok, repository} =
        RepositoryCredentials.put_token(repository, "ghp_gone", actor: SystemActor.system(:test))

      secret_id = repository.credential_secret_id

      assert {:ok, %{credential_secret_id: nil}} =
               RepositoryCredentials.clear_token(repository, actor: repo_admin())

      {:ok, retired} =
        NetworkCredentialSecret.get_by_id(secret_id, actor: SystemActor.system(:test))

      assert retired.rotation_state == :disabled
    end

    test "clearing leaves a secret active while another record uses it", %{repository: repository} do
      system = SystemActor.system(:test)
      {:ok, repository} = RepositoryCredentials.put_token(repository, "ghp_shared", actor: system)
      secret_id = repository.credential_secret_id

      {:ok, catalog} =
        CatalogRepository
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Example Packs #{Ash.UUID.generate()}",
            repo_url: "https://github.com/example/packs-#{Ash.UUID.generate()}",
            signing_key_id: "example-v1",
            signing_public_key: Base.encode64(:crypto.strong_rand_bytes(32)),
            credential_secret_id: secret_id
          },
          actor: system
        )
        |> Ash.create()

      assert {:ok, %{credential_secret_id: nil}} =
               RepositoryCredentials.clear_token(repository, actor: repo_admin())

      assert catalog.credential_secret_id == secret_id
      assert {:ok, secret} = NetworkCredentialSecret.get_by_id(secret_id, actor: system)
      assert secret.rotation_state == :active
    end

    test "a secret shared by two plugin repositories is retired when the last one drops it", %{
      repository: repository
    } do
      system = SystemActor.system(:test)
      {:ok, first} = RepositoryCredentials.put_token(repository, "ghp_shared", actor: system)
      secret_id = first.credential_secret_id
      {:ok, second} = create_as(system, %{credential_secret_id: secret_id})

      assert {:ok, %{credential_secret_id: nil}} =
               RepositoryCredentials.clear_token(first, actor: repo_admin())

      assert rotation_state(secret_id) == :active

      assert {:ok, %{credential_secret_id: nil}} =
               RepositoryCredentials.clear_token(second, actor: repo_admin())

      assert rotation_state(secret_id) == :disabled
    end

    test "clearing leaves a secret active while a live broker grant uses it", %{
      repository: repository
    } do
      {:ok, repository} =
        RepositoryCredentials.put_token(repository, "ghp_granted",
          actor: SystemActor.system(:test)
        )

      secret_id = repository.credential_secret_id
      :ok = issue_live_grant(secret_id)

      assert {:ok, %{credential_secret_id: nil}} =
               RepositoryCredentials.clear_token(repository, actor: repo_admin())

      assert reload(repository).credential_secret_id == nil
      assert rotation_state(secret_id) == :active
    end

    test "replacing leaves the previous secret active while a live broker grant uses it", %{
      repository: repository
    } do
      {:ok, repository} =
        RepositoryCredentials.put_token(repository, "ghp_granted",
          actor: SystemActor.system(:test)
        )

      previous_id = repository.credential_secret_id
      :ok = issue_live_grant(previous_id)

      assert {:ok, replaced} =
               RepositoryCredentials.put_token(repository, "ghp_next",
                 actor: SystemActor.system(:test)
               )

      assert replaced.credential_secret_id != previous_id
      assert reload(repository).credential_secret_id == replaced.credential_secret_id
      assert rotation_state(previous_id) == :active
    end

    test "removing from a stale record detaches and retires the stored token", %{
      repository: repository
    } do
      system = SystemActor.system(:test)
      {:ok, with_first} = RepositoryCredentials.put_token(repository, "ghp_first", actor: system)
      first_id = with_first.credential_secret_id
      :ok = issue_live_grant(first_id)

      {:ok, with_second} =
        RepositoryCredentials.put_token(with_first, "ghp_second", actor: system)

      second_id = with_second.credential_secret_id

      assert {:ok, %{credential_secret_id: nil}} =
               RepositoryCredentials.clear_token(with_first, actor: repo_admin())

      assert reload(repository).credential_secret_id == nil
      assert rotation_state(second_id) == :disabled
      assert rotation_state(first_id) == :active
    end

    test "replacing from a stale record replaces and retires the stored token", %{
      repository: repository
    } do
      system = SystemActor.system(:test)
      {:ok, with_first} = RepositoryCredentials.put_token(repository, "ghp_first", actor: system)
      first_id = with_first.credential_secret_id
      :ok = issue_live_grant(first_id)

      {:ok, with_second} =
        RepositoryCredentials.put_token(with_first, "ghp_second", actor: system)

      second_id = with_second.credential_secret_id

      assert {:ok, with_third} =
               RepositoryCredentials.put_token(with_first, "ghp_third", actor: system)

      assert reload(repository).credential_secret_id == with_third.credential_secret_id
      assert rotation_state(second_id) == :disabled
      assert rotation_state(first_id) == :active
    end

    test "token writes without an actor are refused and change nothing", %{
      repository: repository
    } do
      {:ok, repository} =
        RepositoryCredentials.put_token(repository, "ghp_kept", actor: SystemActor.system(:test))

      previous_id = repository.credential_secret_id

      for opts <- [[], [actor: nil]] do
        assert {:error, :actor_required} =
                 RepositoryCredentials.put_token(repository, "ghp_refused", opts)

        assert {:error, :actor_required} = RepositoryCredentials.clear_token(repository, opts)
      end

      assert {:error, :actor_required} =
               RepositoryCredentials.put_token(repository, "ghp_refused")

      assert {:error, :actor_required} = RepositoryCredentials.clear_token(repository)

      assert reload(repository).credential_secret_id == previous_id
      assert rotation_state(previous_id) == :active
      assert repository_secret_ids(repository) == [previous_id]
    end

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
      assert repository_secret_ids(repository) == [previous_id]

      assert {:ok, saved} =
               RepositoryCredentials.save(repository.id, attrs, change, actor: system)

      stored = reload(repository)
      assert stored.repo_url == moved
      assert stored.credential_secret_id == saved.credential_secret_id
      assert saved.credential_secret_id != previous_id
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
      assert rotation_state(previous_id) == :active
      assert repository_secret_ids(repository) == [previous_id]
    end
  end
end
