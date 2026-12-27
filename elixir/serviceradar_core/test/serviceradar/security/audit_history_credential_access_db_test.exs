defmodule ServiceRadar.Security.AuditHistoryCredentialAccessDbTest do
  @moduledoc """
  Audit history shows credential secret and rule versions only to actors who
  may manage credentials. For everyone else those rows are absent and the rest
  of the timeline is unaffected. Secret versions store no action inputs and rule
  versions do, so the two also cover the actor filter for both kinds of version.
  """

  use ServiceRadar.DataCase, async: true

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Credentials.NetworkCredentialRule
  alias ServiceRadar.Credentials.NetworkCredentialSecret
  alias ServiceRadar.Security.AuditHistory
  alias ServiceRadar.Security.AuthLockout
  alias ServiceRadar.TestSupport.CredentialIntegrationFixtures

  @moduletag :integration

  @system SystemActor.system(:audit_history_credential_access_test)
  @auditor %{
    id: "audit-history-auditor",
    role: :operator,
    permissions: MapSet.new(["settings.audit.view"])
  }
  @credential_manager %{
    id: "audit-history-credential-manager",
    role: :admin,
    permissions: MapSet.new(["settings.audit.view", "settings.credentials.manage"])
  }

  setup do
    secret = CredentialIntegrationFixtures.secret!(actor: @system)

    rule = rule!(secret, @system)

    lockout =
      AuthLockout
      |> Ash.Changeset.for_create(:lock, %{actor_id: Ecto.UUID.generate()}, actor: @system)
      |> Ash.create!()

    {:ok, secret: secret, rule: rule, lockout: lockout}
  end

  test "an auditor without credential management sees the timeline without credential rows", %{
    lockout: lockout
  } do
    entries = history(@auditor)

    assert {AuthLockout, lockout.id} in sources(entries)
    assert Enum.all?(entries, &(&1.resource == AuthLockout))

    # `list_recent/1` turns a failed read into no rows, so read the versions
    # directly as well: the policy filters them, it does not raise.
    for resource <- [NetworkCredentialSecret, NetworkCredentialRule] do
      assert {:ok, []} = resource |> Module.concat(Version) |> Ash.read(actor: @auditor)
    end
  end

  test "a credential manager and a system actor see credential rows", %{
    secret: secret,
    rule: rule
  } do
    for actor <- [@credential_manager, @system] do
      sources = actor |> history() |> sources()

      assert {NetworkCredentialSecret, secret.id} in sources
      assert {NetworkCredentialRule, rule.id} in sources
    end
  end

  describe "actor filter" do
    test "returns an actor's rows behind newer ones, with and without stored inputs" do
      id = Ecto.UUID.generate()
      email = "credential-manager-#{System.unique_integer([:positive])}@example.com"
      actor = Map.merge(@credential_manager, %{id: id, email: email})

      secret = CredentialIntegrationFixtures.secret!(actor: actor)
      rule = rule!(secret, actor)

      # Newer rows of another actor fill a one-row page read without the filter.
      rule!(CredentialIntegrationFixtures.secret!(actor: @system), @system)

      written = [{NetworkCredentialSecret, secret}, {NetworkCredentialRule, rule}]

      for {resource, source} <- written, actor_id <- [id, email] do
        assert [entry] =
                 AuditHistory.list_recent(
                   actor: @system,
                   actor_id: actor_id,
                   resource_types: [resource],
                   limit: 1
                 )

        assert entry.version.version_source_id == source.id
      end
    end

    test "does not take an account named in the action inputs for the actor" do
      lockout =
        AuthLockout
        |> Ash.Changeset.for_create(:lock, %{actor_id: Ecto.UUID.generate()})
        |> Ash.create!(authorize?: false)

      opts = [actor: @system, resource_types: [AuthLockout]]
      assert {AuthLockout, lockout.id} in sources(AuditHistory.list_recent(opts))

      assert AuditHistory.list_recent([actor_id: lockout.actor_id] ++ opts) == []
    end
  end

  defp rule!(secret, actor) do
    NetworkCredentialRule.create_rule!(
      %{
        name: "audit-history-rule-#{System.unique_integer([:positive])}",
        provider: "example-network",
        auth_method: "api_token",
        purpose: "inventory",
        target_query: "in:devices",
        scope_type: :agent,
        scope_value: "example-agent",
        secret_id: secret.id
      },
      actor: actor
    )
  end

  defp history(actor) do
    AuditHistory.list_recent(
      actor: actor,
      resource_types: [NetworkCredentialSecret, NetworkCredentialRule, AuthLockout]
    )
  end

  defp sources(entries), do: Enum.map(entries, &{&1.resource, &1.version.version_source_id})
end
