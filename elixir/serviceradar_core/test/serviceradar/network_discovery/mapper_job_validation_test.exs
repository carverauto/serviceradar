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
  test "an update clears the collector only when it is submitted as nil" do
    actor = SystemActor.system(:test)
    suffix = Ash.UUID.generate()
    uid = "agent-#{suffix}"
    partition = "example-#{suffix}"

    Ash.create!(Agent, %{uid: uid, metadata: %{"partition_id" => partition}},
      action: :register,
      actor: actor
    )

    job =
      Ash.create!(MapperJob, %{name: "job-#{suffix}", agent_id: uid, partition: partition},
        action: :create,
        actor: actor
      )

    kept = Ash.update!(job, %{description: "Example"}, action: :update, actor: actor)
    assert kept.agent_id == uid

    assert {:error, %Invalid{}} =
             Ash.update(kept, %{partition: "default"}, action: :update, actor: actor)

    cleared =
      Ash.update!(kept, %{agent_id: nil, partition: "default"}, action: :update, actor: actor)

    assert is_nil(cleared.agent_id)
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

  defp unmatched_query do
    %{"seed_query" => ~s(in:devices hostname:"unused-#{Ash.UUID.generate()}.example.com")}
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
    hostname = "edge#{System.unique_integer([:positive])}.example.org"

    attrs = %{
      name: "Selector #{Ash.UUID.generate()}",
      interval: "1h30m",
      options: %{"seed_query" => "  hostname:#{hostname} ", "recursive" => "true"}
    }

    job = Ash.create!(MapperJob, attrs, action: :create, actor: actor)
    assert MapperTargets.query(job) == "in:devices hostname:#{hostname}"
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

    quoted = ~s(in:devices hostname:"#{hostname} in:agents")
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
      options: unmatched_query()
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

  @tag :integration
  @tag :mapper_seeds
  test "a local timer accepts the collector's durations while a query needs whole seconds" do
    actor = SystemActor.system(:test)
    attrs = %{name: "Timer #{Ash.UUID.generate()}", interval: "1500ms"}
    job = Ash.create!(MapperJob, attrs, action: :create, actor: actor)

    Ash.create!(MapperSeed, %{mapper_job_id: job.id, seed: "192.0.2.65"},
      action: :create,
      actor: actor
    )

    update = fn job, changes -> Ash.update(job, changes, action: :update, actor: actor) end

    job =
      for interval <- ["1500ms", ".5s", "1h0.5s", "+90s", "2\u03BCs"], reduce: job do
        job ->
          {:ok, paused} = update.(job, %{enabled: false, interval: interval})

          assert {:ok, %{enabled: true, interval: ^interval} = running} =
                   update.(paused, %{enabled: true})

          running
      end

    {:ok, paused} = update.(job, %{enabled: false})

    for interval <- ["0", "-15m", "15", "1d", "1h 30m", "2562048h"] do
      assert {:error, %Invalid{errors: errors}} =
               update.(paused, %{enabled: true, interval: interval})

      assert Enum.map(errors, & &1.field) == [:interval]
    end

    query = %{options: unmatched_query()}
    assert {:error, %Invalid{errors: errors}} = update.(paused, query)
    assert Enum.map(errors, & &1.field) == [:interval]
    assert {:ok, _} = update.(paused, Map.put(query, :interval, "90s"))
  end

  @tag :integration
  @tag :mapper_seeds
  test "a stale record cannot overwrite an execution change, but a run status is no conflict" do
    actor = SystemActor.system(:test)
    attrs = %{name: "Stale #{Ash.UUID.generate()}", enabled: false, options: unmatched_query()}
    opened = Ash.create!(MapperJob, attrs, action: :create, actor: actor)
    update = fn job, changes -> Ash.update(job, changes, action: :update, actor: actor) end
    stored = fn -> Ash.get!(MapperJob, opened.id, actor: actor) end

    Ash.update!(stored.(), %{last_run_status: :error, last_run_error: "Example"},
      action: :record_run,
      actor: actor
    )

    assert {:ok, _} = update.(opened, %{enabled: true})

    for changes <- [%{options: %{}}, %{interval: "30m"}] do
      assert {:error, %Invalid{errors: [%{field: :options, message: message}]}} =
               update.(opened, changes)

      assert message =~ "Reload it"
    end

    unchanged = stored.()
    assert unchanged.enabled
    assert unchanged.options == opened.options
    assert unchanged.interval == opened.interval
    assert {:ok, %{interval: "30m"}} = update.(unchanged, %{interval: "30m"})
  end

  @tag :integration
  @tag :mapper_seeds
  test "a direct update is refused when the manual list changed after its selection was checked" do
    actor = SystemActor.system(:test)
    suffix = Ash.UUID.generate()
    attrs = %{name: "Checked #{suffix}", enabled: false, options: unmatched_query()}
    id = Ash.create!(MapperJob, attrs, action: :create, actor: actor).id
    stored = fn -> Ash.get!(MapperJob, id, actor: actor, load: [:seeds]) end
    prepare = &Ash.Changeset.for_update(stored.(), :update, &1, actor: actor)

    replace = fn seed ->
      for old <- stored.().seeds, do: Ash.destroy!(old, actor: actor)
      Ash.create!(MapperSeed, %{mapper_job_id: id, seed: seed}, action: :create, actor: actor)
    end

    replace.("192.0.2.71")

    for {changes, n} <-
          Enum.with_index([
            %{name: "Renamed #{suffix}"},
            %{partition: "example-#{suffix}"},
            %{enabled: true},
            %{options: unmatched_query()}
          ]) do
      changeset = prepare.(changes)
      assert changeset.valid?
      replace.("host#{n}.example.com")
      before = stored.()

      assert {:error, %Invalid{errors: [%{field: :options, message: message}]}} =
               Ash.update(changeset, actor: actor)

      assert message =~ "Reload it"
      assert MapperTargets.settings(stored.()) == MapperTargets.settings(before)
      assert {:ok, _} = Ash.update(prepare.(changes), actor: actor)
    end

    described = prepare.(%{description: "Example"})
    replace.("192.0.2.72")
    assert {:ok, %{description: "Example"}} = Ash.update(described, actor: actor)
  end

  @tag :integration
  @tag :mapper_seeds
  test "query jobs and restored local jobs reject settings the collector refuses" do
    actor = SystemActor.system(:test)

    create = fn attrs ->
      Ash.create(MapperJob, Map.put(attrs, :name, "Settings #{Ash.UUID.generate()}"),
        action: :create,
        actor: actor
      )
    end

    update = fn job, changes -> Ash.update(job, changes, action: :update, actor: actor) end
    query = %{options: unmatched_query()}
    {:ok, dynamic} = create.(query)
    {:ok, paused} = create.(%{enabled: false})

    for job <- [dynamic, paused] do
      Ash.create!(MapperSeed, %{mapper_job_id: job.id, seed: "192.0.2.66"},
        action: :create,
        actor: actor
      )
    end

    for {field, value} <- [timeout: "45seconds", concurrency: -1, retries: -2] do
      invalid = %{field => value}

      for result <- [
            create.(Map.merge(query, invalid)),
            update.(dynamic, invalid),
            update.(dynamic, Map.put(invalid, :options, %{})),
            update.(paused, Map.put(invalid, :enabled, true))
          ] do
        assert {:error, %Invalid{errors: errors}} = result
        assert Enum.map(errors, & &1.field) == [field]
      end
    end

    accepted = %{timeout: "1m0.5s", concurrency: 0, retries: 0}
    assert {:ok, _} = update.(dynamic, accepted)
    assert {:ok, _} = update.(paused, Map.put(accepted, :enabled, true))
  end

  @tag :integration
  @tag :mapper_seeds
  test "saving a query and enabling its job check the stored list with the selection" do
    actor = SystemActor.system(:test)
    suffix = Ash.UUID.generate()

    query = fn name ->
      %{"seed_query" => ~s(in:devices hostname:"#{name}-#{suffix}.example.com")}
    end

    update = fn job, changes -> Ash.update(job, changes, action: :update, actor: actor) end

    [paused, manual] =
      for {kind, options} <- [{"paused", query.("first")}, {"manual", %{}}] do
        attrs = %{name: "#{kind} #{suffix}", enabled: false, options: options}
        job = Ash.create!(MapperJob, attrs, action: :create, actor: actor)

        for n <- 1..40 do
          seed = "host#{n}." <> String.duplicate("a", 1_700)

          Ash.create!(MapperSeed, %{mapper_job_id: job.id, seed: seed},
            action: :create,
            actor: actor
          )
        end

        job
      end

    for {job, changes} <- [
          {paused, %{enabled: true}},
          {paused, %{options: query.("second")}},
          {paused, %{partition: "example-#{suffix}"}},
          {manual, %{options: query.("first")}}
        ] do
      assert {:error, %Invalid{errors: errors}} = update.(job, changes)
      assert [%{field: :options, message: message}] = errors
      assert message =~ "size limit"
    end

    assert {:ok, %{enabled: false}} = update.(paused, %{description: "Example", enabled: false})
  end

  @tag :integration
  @tag :mapper_seeds
  test "a rename is refused when the longer name pushes the encoded result past 64 KiB" do
    actor = SystemActor.system(:test)
    name = "Rename #{Ash.UUID.generate()}"
    attrs = %{name: name, options: unmatched_query()}
    job = Ash.create!(MapperJob, attrs, action: :create, actor: actor)
    rename = fn name -> Ash.update(job, %{name: name}, action: :update, actor: actor) end

    hosts = for n <- 1..40, do: "host#{n}." <> String.duplicate("a", 1_550)

    encoded =
      ~s({"discovery_id":"#{Ash.UUID.generate()}","job_id":"#{job.id}","job_name":"#{name}","seeds":[) <>
        Enum.map_join(hosts ++ [""], ",", &~s("#{&1}")) <> "]}"

    padding = String.duplicate("b", 65_536 - byte_size(encoded))

    for seed <- hosts ++ [padding] do
      Ash.create!(MapperSeed, %{mapper_job_id: job.id, seed: seed}, action: :create, actor: actor)
    end

    assert {:error, %Invalid{errors: [%{field: :options, message: message}]}} =
             rename.(name <> "x")

    assert message =~ "size limit"
    assert Ash.get!(MapperJob, job.id, actor: actor).name == name
    same_length = String.replace_prefix(name, "Rename", "Edited")
    assert {:ok, %{name: ^same_length}} = rename.(same_length)
  end

  @tag :mapper_seeds
  test "a query run is bounded by the collector's encoded result at exactly 64 KiB" do
    id = "00000000-0000-4000-8000-000000000001"
    query = %{"seed_query" => "in:devices"}

    frame = fn name ->
      ~s({"discovery_id":"#{id}","job_id":"#{id}","job_name":"#{name}","seeds":["192.0.2.0/24",""]})
    end

    fits = fn name, encoded_name, extra ->
      padding = String.duplicate("a", 65_536 - byte_size(frame.(encoded_name)) + extra)
      job = %{id: id, name: name, options: query}
      MapperTargets.check_run_size(job, ["192.0.2.0/24", padding])
    end

    for {name, encoded} <- [
          {"Example", "Example"},
          {"A & B <c>", ~S(A \u0026 B \u003cc\u003e)},
          {~s(say "x"), ~S(say \"x\")},
          {"caf\u00E9", "caf\u00E9"}
        ] do
      assert fits.(name, encoded, 0) == :ok
      assert {:error, message} = fits.(name, encoded, 1)
      assert message =~ "size limit"
    end

    addresses = for a <- 0..19, b <- 0..249, do: "198.18.#{a}.#{b}"

    assert {:error, _} =
             MapperTargets.check_run_size(%{id: nil, name: "x", options: query}, addresses)

    assert :ok = MapperTargets.check_run_size(%{id: nil, name: "x", options: %{}}, addresses)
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

    names = for n <- 1..40_000, do: "host#{n}.example.com"

    assert {:ok, %{seeds: ^names, manual: 40_000}} =
             MapperTargets.resolve(nil, names, "example", [])
  end
end
