defmodule ServiceRadar.NetworkDiscovery.MapperJobValidationTest do
  use ServiceRadar.DataCase, async: false

  alias Ash.Error.Invalid
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Credentials.NetworkCredentialSecret
  alias ServiceRadar.Infrastructure.Agent
  alias ServiceRadar.NetworkDiscovery.MapperJob
  alias ServiceRadar.NetworkDiscovery.MapperSeed
  alias ServiceRadar.NetworkDiscovery.MapperTargets

  @tag :integration
  setup do
    ServiceRadar.TestSupport.start_core!()
    :ok
  end

  @tag :integration
  test "accepts mapper jobs with known agent ids" do
    actor = SystemActor.system(:test)

    {:ok, _agent} =
      Agent
      |> Ash.Changeset.for_create(:register, %{uid: "agent-known"}, actor: actor)
      |> Ash.create(actor: actor)

    {:ok, job} =
      MapperJob
      |> Ash.Changeset.for_create(:create, %{name: "job-known", agent_id: "agent-known"},
        actor: actor
      )
      |> Ash.create(actor: actor)

    assert job.agent_id == "agent-known"
  end

  @tag :integration
  test "rejects unknown agent ids" do
    actor = SystemActor.system(:test)

    {:error, %Invalid{errors: errors}} =
      MapperJob
      |> Ash.Changeset.for_create(:create, %{name: "job-bad", agent_id: "missing-agent"},
        actor: actor
      )
      |> Ash.create(actor: actor)

    assert Enum.any?(errors, &(&1.field == :agent_id))
  end

  @tag :integration
  test "rejects agent ids outside the selected partition" do
    actor = SystemActor.system(:test)

    {:ok, _agent} =
      Agent
      |> Ash.Changeset.for_create(
        :register,
        %{uid: "agent-partition", metadata: %{"partition_id" => "lab"}},
        actor: actor
      )
      |> Ash.create(actor: actor)

    {:error, %Invalid{errors: errors}} =
      MapperJob
      |> Ash.Changeset.for_create(
        :create,
        %{name: "job-partition", agent_id: "agent-partition", partition: "default"},
        actor: actor
      )
      |> Ash.create(actor: actor)

    assert Enum.any?(errors, &(&1.field == :agent_id))
  end

  @tag :integration
  test "rejects updates to unknown agent ids" do
    actor = SystemActor.system(:test)

    {:ok, _agent} =
      Agent
      |> Ash.Changeset.for_create(:register, %{uid: "agent-existing"}, actor: actor)
      |> Ash.create(actor: actor)

    {:ok, job} =
      MapperJob
      |> Ash.Changeset.for_create(:create, %{name: "job-update", agent_id: "agent-existing"},
        actor: actor
      )
      |> Ash.create(actor: actor)

    {:error, %Invalid{errors: errors}} =
      job
      |> Ash.Changeset.for_update(:update, %{agent_id: "missing-agent"}, actor: actor)
      |> Ash.update(actor: actor)

    assert Enum.any?(errors, &(&1.field == :agent_id))
  end

  @tag :integration
  test "accepts SNMP credentials and rejects any other credential as the job's SNMP credential" do
    actor = SystemActor.system(:test)
    suffix = System.unique_integer([:positive])

    snmp = credential_fixture("SNMP #{suffix}", "snmp", :snmp, actor)
    legacy_rule_secret = credential_fixture("Rule #{suffix}", "snmp", :opaque, actor)
    api_token = credential_fixture("Token #{suffix}", "example-api", :api_token, actor)

    for secret <- [snmp, legacy_rule_secret] do
      assert {:ok, job} = create_job("job-#{secret.name}", secret.id, actor)
      assert job.snmp_credential_secret_id == secret.id
    end

    assert {:error, %Invalid{errors: errors}} =
             create_job("job-token-#{suffix}", api_token.id, actor)

    assert Enum.any?(errors, &(&1.field == :snmp_credential_secret_id))

    {:ok, job} = create_job("job-unbound-#{suffix}", nil, actor)

    assert {:error, %Invalid{errors: errors}} =
             job
             |> Ash.Changeset.for_update(:update, %{snmp_credential_secret_id: api_token.id},
               actor: actor
             )
             |> Ash.update(actor: actor)

    assert Enum.any?(errors, &(&1.field == :snmp_credential_secret_id))
  end

  defp create_job(name, secret_id, actor) do
    MapperJob
    |> Ash.Changeset.for_create(
      :create,
      %{name: name, discovery_mode: :snmp, snmp_credential_secret_id: secret_id},
      actor: actor
    )
    |> Ash.create(actor: actor)
  end

  defp credential_fixture(name, provider, kind, actor) do
    NetworkCredentialSecret
    |> Ash.Changeset.for_create(
      :create,
      %{name: name, provider: provider, credential_kind: kind, secret_payload: "example-payload"},
      actor: actor
    )
    |> Ash.create!(actor: actor)
  end

  @tag :integration
  @tag :mapper_seeds
  test "validates SRQL on creation and update and preserves ordinary options when cleared" do
    actor = SystemActor.system(:test)

    attrs = %{
      name: "Selector #{Ash.UUID.generate()}",
      interval: "1h30m",
      options: %{"seed_query" => "  hostname:edge.example.org ", "recursive" => "true"}
    }

    job = Ash.create!(MapperJob, attrs, action: :create, actor: actor)
    assert MapperTargets.query(job) == "in:devices hostname:edge.example.org"
    assert job.options["recursive"] == "true"

    for query <- [
          "in:flows",
          "in:devices in:agents",
          "in:devices in:agents in:devices",
          ~s(in:devices hostname:"edge one" IN:devices),
          "in:agents nonexistent_field:example",
          "in:devices nonexistent_field:example",
          "in:agents limit:1",
          "in:devices stats:count()",
          "in:devices bucket:5m",
          44
        ] do
      invalid = Map.put(attrs, :options, %{"seed_query" => query})

      assert {:error, %Invalid{errors: errors}} =
               Ash.create(MapperJob, %{invalid | name: "Invalid #{Ash.UUID.generate()}"},
                 action: :create,
                 actor: actor
               )

      assert Enum.any?(errors, &(&1.field == :options))

      assert {:error, %Invalid{}} =
               Ash.update(job, %{options: invalid.options}, action: :update, actor: actor)
    end

    for interval <- ["0s", "12.5s", "1d", "1d12h", "bad"] do
      assert {:error, %Invalid{errors: errors}} =
               Ash.update(job, %{interval: interval}, action: :update, actor: actor)

      assert Enum.any?(errors, &(&1.field == :interval))
    end

    assert Ash.get!(MapperJob, job.id, actor: actor).options == job.options

    quoted = ~s(in:devices hostname:"edge in:agents")
    options = %{job.options | "seed_query" => quoted}
    job = Ash.update!(job, %{options: options}, action: :update, actor: actor)
    assert MapperTargets.query(job) == quoted

    cleared =
      Ash.update!(
        job,
        %{enabled: false, options: Map.put(job.options, "seed_query", "   ")},
        action: :update,
        actor: actor
      )

    assert cleared.options == %{"recursive" => "true"}
    refute MapperTargets.dynamic?(cleared)
  end

  @tag :integration
  @tag :mapper_seeds
  test "a paused job whose query was cleared needs a usable list and interval to run again" do
    actor = SystemActor.system(:test)

    attrs = %{
      name: "Paused #{Ash.UUID.generate()}",
      interval: "15m",
      options: %{"seed_query" => "in:devices"}
    }

    update = fn job, changes -> Ash.update(job, changes, action: :update, actor: actor) end

    rejected_field = fn job, changes ->
      assert {:error, %Invalid{errors: errors}} = update.(job, changes)
      Enum.map(errors, & &1.field)
    end

    add_seed = fn job, seed ->
      Ash.create!(MapperSeed, %{mapper_job_id: job.id, seed: seed}, action: :create, actor: actor)
    end

    job = Ash.create!(MapperJob, attrs, action: :create, actor: actor)
    {:ok, job} = update.(job, %{enabled: false})
    {:ok, job} = update.(job, %{options: %{}})
    assert rejected_field.(job, %{enabled: true}) == [:options]

    add_seed.(job, "edge.example.org")
    assert rejected_field.(job, %{enabled: true}) == [:options]

    add_seed.(job, "192.0.2.64/28")
    {:ok, job} = update.(job, %{interval: "1d"})
    assert rejected_field.(job, %{enabled: true}) == [:interval]

    assert {:ok, %{enabled: true} = running} = update.(job, %{enabled: true, interval: "1.5h"})
    assert {:ok, _} = update.(running, %{description: "Example note"})
  end

  @tag :mapper_seeds
  test "manual preview keeps CIDRs and names separate and collapses equivalent IPv6 and mapped IPv4 literals" do
    manual = [
      "192.0.2.41",
      "2001:db8:3::4",
      "edge.example.org",
      "2001:0db8:3:0::4",
      "::ffff:192.0.2.41",
      "192.0.2.0/26",
      ""
    ]

    assert {:ok, preview} = MapperTargets.resolve("   ", manual, "example", [])
    assert preview.seeds == ["192.0.2.41", "2001:db8:3::4", "edge.example.org", "192.0.2.0/26"]
    assert %{duplicates: 2, matched: 0, manual: 4} = preview

    assert {:error, reason} =
             MapperTargets.resolve(nil, [String.duplicate("a", 1_000_000)], "example", [])

    assert reason =~ "Narrow"
  end
end
