defmodule ServiceRadar.Identity.AccessCredentialChangesTest do
  use ExUnit.Case, async: true

  alias Ash.Filter.Runtime
  alias Ash.Resource.Info
  alias ServiceRadar.Identity.AccessCredentialChanges
  alias ServiceRadar.Identity.ApiToken
  alias ServiceRadar.Identity.OAuthClient

  test "api token and oauth client record_use actions remain atomic" do
    api_token_action = Info.action(ApiToken, :record_use)
    oauth_client_action = Info.action(OAuthClient, :record_use)

    refute api_token_action.require_atomic? == false
    refute oauth_client_action.require_atomic? == false
  end

  test "init_secret hashes the raw secret and sets shared credential fields" do
    changeset =
      ApiToken
      |> Ash.Changeset.new()
      |> Ash.Changeset.change_attribute(:name, "token")
      |> Ash.Changeset.change_attribute(:user_id, Ecto.UUID.generate())
      |> Ash.Changeset.set_argument(:token, "abcdefgh12345678")

    updated =
      AccessCredentialChanges.init_secret(changeset,
        argument: :token,
        hash_attribute: :token_hash,
        prefix_attribute: :token_prefix,
        timestamp_attribute: :created_at,
        hash_fun: fn raw_token ->
          :sha256 |> :crypto.hash(raw_token) |> Base.encode16(case: :lower)
        end
      )

    assert updated.attributes.token_prefix == "abcdefgh"
    assert updated.attributes.enabled == true
    assert updated.attributes.use_count == 0
    assert %DateTime{} = updated.attributes.created_at
    assert is_binary(updated.attributes.token_hash)
  end

  test "revoke disables the credential and sets revocation fields" do
    changeset =
      ApiToken
      |> Ash.Changeset.new()
      |> Ash.Changeset.change_attribute(:name, "token")
      |> Ash.Changeset.change_attribute(:token_hash, String.duplicate("a", 64))
      |> Ash.Changeset.change_attribute(:token_prefix, "prefix123")
      |> Ash.Changeset.change_attribute(:user_id, Ecto.UUID.generate())

    updated = AccessCredentialChanges.revoke(changeset, revoked_by: "admin")

    assert updated.attributes.enabled == false
    assert updated.attributes.revoked_by == "admin"
    assert %DateTime{} = updated.attributes.revoked_at
  end

  test "personal management reaches only unbound oauth clients, even for the creator or an admin" do
    user_id = Ecto.UUID.generate()
    personal = %OAuthClient{id: Ecto.UUID.generate(), user_id: user_id, scopes: ["read"]}

    bound = %{
      personal
      | web_property_id: Ecto.UUID.generate(),
        scopes: ["rum.session_summary"]
    }

    docs_search = %{personal | scopes: ["docs.search"]}

    for role <- [:viewer, :admin],
        action <- [:update, :revoke, :disable, :enable, :destroy] do
      owner = oauth_actor(user_id, role, ["settings.api_credentials.manage"])

      assert Ash.can?({personal, action}, owner, run_queries?: false)
      refute Ash.can?({bound, action}, owner, run_queries?: false)
      refute Ash.can?({docs_search, action}, owner, run_queries?: false)
    end
  end

  test "only settings.api_credentials.manage reaches docs.search oauth client actions and personal create rejects docs.search" do
    user_id = Ecto.UUID.generate()

    docs_search = %OAuthClient{
      id: Ecto.UUID.generate(),
      user_id: user_id,
      web_property_id: nil,
      scopes: ["docs.search"]
    }

    manager = oauth_actor(user_id, :viewer, ["settings.api_credentials.manage"])
    viewer = oauth_actor(user_id, :admin, ["devices.view", "settings.networks.manage"])

    list = Ash.Query.for_read(OAuthClient, :docs_search_clients, %{})
    by_user = Ash.Query.for_read(OAuthClient, :by_user, %{user_id: user_id})
    by_id = Ash.Query.for_read(OAuthClient, :by_id, %{id: docs_search.id})

    assert visible(list, manager, docs_search) == [docs_search]
    assert visible(list, viewer, docs_search) == []
    assert visible(by_user, manager, docs_search) == []
    assert visible(by_id, manager, docs_search) == []

    assert Ash.can?({OAuthClient, :create_docs_search_client}, manager, run_queries?: false)
    refute Ash.can?({OAuthClient, :create_docs_search_client}, viewer, run_queries?: false)
    assert Ash.can?({docs_search, :rotate_docs_search_client}, manager, run_queries?: false)
    refute Ash.can?({docs_search, :rotate_docs_search_client}, viewer, run_queries?: false)
    assert Ash.can?({docs_search, :revoke_docs_search_client}, manager, run_queries?: false)
    refute Ash.can?({docs_search, :revoke_docs_search_client}, viewer, run_queries?: false)

    forbid_create_changeset =
      Ash.Changeset.for_create(OAuthClient, :create, %{
        name: "Invalid Personal Docs Client",
        user_id: user_id,
        scopes: ["docs.search"],
        client_secret: "sr_synthetic_secret_value"
      })

    refute Ash.can?(forbid_create_changeset, manager, run_queries?: false)
  end

  test "only settings.networks.manage reaches the web-property-bound oauth client actions" do
    user_id = Ecto.UUID.generate()

    bound = %OAuthClient{
      id: Ecto.UUID.generate(),
      user_id: user_id,
      web_property_id: Ecto.UUID.generate(),
      scopes: ["rum.session_summary"]
    }

    manager = oauth_actor(user_id, :viewer, ["settings.networks.manage"])
    viewer = oauth_actor(user_id, :viewer, ["devices.view", "settings.api_credentials.manage"])

    list =
      Ash.Query.for_read(OAuthClient, :by_web_property, %{web_property_id: bound.web_property_id})

    by_id = Ash.Query.for_read(OAuthClient, :by_id, %{id: bound.id})

    assert visible(list, manager, bound) == [bound]
    assert visible(list, viewer, bound) == []
    assert visible(by_id, viewer, bound) == []
    assert Ash.can?({bound, :revoke_for_web_property}, manager, run_queries?: false)
    refute Ash.can?({bound, :revoke_for_web_property}, viewer, run_queries?: false)
  end

  defp visible(query, actor, record) do
    {:ok, true, authorized} = Ash.can(query, actor, alter_source?: true, run_queries?: false)
    {:ok, records} = Runtime.filter_matches(ServiceRadar.Identity, [record], authorized.filter)
    records
  end

  defp oauth_actor(id, role, permissions) do
    %{id: id, role: role, email: "owner@example.com", permissions: MapSet.new(permissions)}
  end
end
