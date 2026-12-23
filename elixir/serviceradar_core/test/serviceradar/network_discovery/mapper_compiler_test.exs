defmodule ServiceRadar.AgentConfig.Compilers.MapperCompilerTest do
  @moduledoc """
  Integration tests for MapperCompiler credential resolution.
  """

  use ServiceRadar.DataCase, async: false

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.AgentConfig.Compilers.MapperCompiler
  alias ServiceRadar.AgentConfig.ConfigCache
  alias ServiceRadar.AgentConfig.DependencyDispatcher
  alias ServiceRadar.Credentials.NetworkCredentialRule
  alias ServiceRadar.Credentials.NetworkCredentialSecret
  alias ServiceRadar.Identity.AliasPolicy
  alias ServiceRadar.Identity.DeviceAliasState
  alias ServiceRadar.Infrastructure.Agent
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceSNMPCredential
  alias ServiceRadar.NetworkDiscovery.MapperJob
  alias ServiceRadar.NetworkDiscovery.MapperMikrotikController
  alias ServiceRadar.NetworkDiscovery.MapperRun
  alias ServiceRadar.NetworkDiscovery.MapperSeed
  alias ServiceRadar.NetworkDiscovery.MapperTargets
  alias ServiceRadar.NetworkDiscovery.MapperUnifiController
  alias ServiceRadar.Repo
  alias ServiceRadar.SNMPProfiles.ReusableCredential
  alias ServiceRadar.SNMPProfiles.SNMPProfile

  @tag :integration
  setup do
    ServiceRadar.TestSupport.start_core!()
    :ok
  end

  @tag :integration
  test "compiles scoped switch credentials alongside the job's own SNMP credential" do
    actor = SystemActor.system(:test)
    suffix = System.unique_integer([:positive])
    partition = "example-partition-#{suffix}"
    agent_id = "example-agent-#{suffix}"
    agent_hostname = "collector-#{suffix}.example.com"
    switch_vendor = "Example Switch Vendor #{suffix}"

    [agent_device, switch, _, legacy] =
      Enum.map(
        [
          {agent_hostname, "192.0.2.10", "Example Collector"},
          {"switch-a-#{suffix}.example.com", "192.0.2.40", switch_vendor},
          {"switch-b-#{suffix}.example.com", "192.0.2.41", switch_vendor},
          {"legacy-#{suffix}.example.com", "192.0.2.42", "Example Legacy Vendor"}
        ],
        fn {hostname, ip, vendor} ->
          Device
          |> Ash.Changeset.for_create(
            :create,
            %{
              uid: "sr:" <> Ash.UUID.generate(),
              partition: partition,
              hostname: hostname,
              ip: ip,
              vendor_name: vendor,
              type_id: 10,
              created_time: DateTime.utc_now(),
              modified_time: DateTime.utc_now()
            },
            actor: actor
          )
          |> Ash.create!(actor: actor)
        end
      )

    SNMPProfile
    |> Ash.Changeset.for_create(
      :create,
      %{
        name: "Example collector profile #{suffix}",
        enabled: true,
        target_query: ~s(in:devices hostname:"#{agent_hostname}"),
        community: "example-fallback"
      },
      actor: actor
    )
    |> Ash.create!(actor: actor)

    {:ok, secret} =
      create_mapper_secret(
        "snmp",
        "Example switch credential #{suffix}",
        Jason.encode!(%{
          "username" => "example-reader",
          "security_level" => "authPriv",
          "auth_protocol" => "SHA",
          "auth_password" => "example-auth-password",
          "priv_protocol" => "AES",
          "priv_password" => "example-privacy-password"
        }),
        actor
      )

    NetworkCredentialRule
    |> Ash.Changeset.for_create(
      :create,
      %{
        name: "Example switches #{suffix}",
        provider: "snmp",
        auth_method: :v3,
        purpose: "snmp_monitoring",
        target_query: ~s(in:devices vendor_name:"#{switch_vendor}"),
        scope_type: :agent,
        scope_value: agent_id,
        secret_id: secret.id
      },
      actor: actor
    )
    |> Ash.create!(actor: actor)

    {:ok, job_secret} =
      create_mapper_secret("snmp", "Example job credential #{suffix}", "example-job", actor)

    job =
      MapperJob
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Example mixed discovery #{suffix}",
          partition: partition,
          discovery_mode: :snmp_api,
          discovery_type: :full,
          snmp_credential_secret_id: job_secret.id
        },
        actor: actor
      )
      |> Ash.create!(actor: actor)

    for {device, ip} <- [
          {switch, "198.51.100.17"},
          {legacy, "198.51.100.17"},
          {legacy, switch.ip}
        ] do
      confirmed = confirm_ip_alias(device, ip, actor)

      if device.uid == legacy.uid do
        {:ok, _} =
          DeviceAliasState.record_sighting(confirmed, %{confirm_threshold: 1}, actor: actor)
      end
    end

    DeviceSNMPCredential
    |> Ash.Changeset.for_create(
      :create,
      %{device_id: legacy.uid, version: :v2c, credential_secret_id: job_secret.id},
      actor: actor
    )
    |> Ash.create!(actor: actor)

    for ip <- ["192.0.2.40", "192.0.2.42", "198.51.100.17"] do
      MapperSeed
      |> Ash.Changeset.for_create(:create, %{mapper_job_id: job.id, seed: ip}, actor: actor)
      |> Ash.create!(actor: actor)
    end

    assert {:ok, before_delete} = MapperCompiler.compile(partition, agent_id, actor: actor)
    targets = compiled_job(before_delete, job.name)["credentials"]["target_specific"]
    assert targets[switch.ip]["community"] == "example-job"
    assert targets["198.51.100.17"]["community"] == "example-job"

    legacy
    |> Ash.Changeset.for_update(:soft_delete, %{deleted_reason: "merged"}, actor: actor)
    |> Ash.update!(actor: actor)

    {:ok, config} =
      MapperCompiler.compile(partition, agent_id, actor: actor, device_uid: agent_device.uid)

    compiled = compiled_job(config, job.name)
    assert compiled["discovery_mode"] == "snmp_api"
    # The collector's own polling credential ("example-fallback") is not the
    # fallback: addresses without a device credential use the job's.
    assert compiled["credentials"]["version"] == "v2c"
    assert compiled["credentials"]["community"] == "example-job"

    # Both the seed and a known neighbour discovered later need the scoped rule.
    for ip <- ["192.0.2.40", "192.0.2.41", "198.51.100.17"] do
      target = compiled["credentials"]["target_specific"][ip]
      assert target["version"] == "v3"
      assert target["username"] == "example-reader"
      assert target["security_level"] == "authPriv"
      assert target["auth_password"] == "example-auth-password"
      assert target["privacy_password"] == "example-privacy-password"
    end

    {:ok, other_config} =
      MapperCompiler.compile(partition, "other-#{agent_id}",
        actor: actor,
        device_uid: agent_device.uid
      )

    other_targets = compiled_job(other_config, job.name)["credentials"]["target_specific"]
    refute get_in(other_targets, ["192.0.2.40", "version"]) == "v3"
    refute get_in(other_targets, ["198.51.100.17", "version"]) == "v3"
    refute Map.has_key?(other_targets, "192.0.2.41")
  end

  # Target credentials are resolved a batch of devices at a time. Resolving them
  # one device at a time costs several queries for each of the 200 devices.
  @tag :integration
  @tag timeout: 300_000
  test "resolves a rule's target credentials in a fixed number of queries" do
    actor = SystemActor.system(:test)
    suffix = System.unique_integer([:positive])
    partition = "example-partition-#{suffix}"
    agent_id = "example-agent-#{suffix}"
    vendor = "Example Batch Vendor #{suffix}"

    ips =
      for index <- 1..200 do
        ip = ServiceRadar.TestSupport.unique_device_ip()

        Device
        |> Ash.Changeset.for_create(
          :create,
          %{
            uid: "sr:" <> Ash.UUID.generate(),
            hostname: "batch-#{index}-#{suffix}.example.com",
            ip: ip,
            vendor_name: vendor
          },
          actor: actor
        )
        |> Ash.create!(actor: actor)

        ip
      end

    {:ok, secret} =
      create_mapper_secret("snmp", "Example batch credential #{suffix}", "batch-community", actor)

    NetworkCredentialRule
    |> Ash.Changeset.for_create(
      :create,
      %{
        name: "Example batch rule #{suffix}",
        provider: "snmp",
        auth_method: :community,
        purpose: "snmp_monitoring",
        target_query: ~s(in:devices vendor_name:"#{vendor}"),
        scope_type: :agent,
        scope_value: agent_id,
        secret_id: secret.id
      },
      actor: actor
    )
    |> Ash.create!(actor: actor)

    job =
      MapperJob
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Example batch discovery #{suffix}",
          partition: partition,
          discovery_mode: :snmp,
          discovery_type: :full
        },
        actor: actor
      )
      |> Ash.create!(actor: actor)

    handler = "mapper-compiler-queries-#{suffix}"
    test_pid = self()

    :ok =
      :telemetry.attach(
        handler,
        [:service_radar, :repo, :query],
        fn _event, _measurements, _metadata, _config ->
          if self() == test_pid, do: send(test_pid, :repo_query)
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    {:ok, config} = MapperCompiler.compile(partition, agent_id, actor: actor)
    :telemetry.detach(handler)
    queries = drain_repo_queries(0)

    targets = compiled_job(config, job.name)["credentials"]["target_specific"]
    assert targets |> Map.keys() |> Enum.sort() == Enum.sort(ips)
    assert Enum.all?(targets, fn {_ip, target} -> target["community"] == "batch-community" end)

    # Measured 27 for the whole compile.
    assert queries <= 30,
           "compiling target credentials for 200 devices took #{queries} queries"
  end

  defp drain_repo_queries(count) do
    receive do
      :repo_query -> drain_repo_queries(count + 1)
    after
      0 -> count
    end
  end

  @tag :integration
  test "the default profile and unmatched monitoring rules never select a job's SNMP credential" do
    actor = SystemActor.system(:test)
    suffix = System.unique_integer([:positive])
    partition = "fallback-partition-#{suffix}"
    agent_id = "fallback-agent-#{suffix}"

    {:ok, site_a} = create_mapper_secret("snmp", "Site A #{suffix}", "site-a-community", actor)
    {:ok, site_b} = create_mapper_secret("snmp", "Site B #{suffix}", "site-b-community", actor)
    {:ok, rule_secret} = create_mapper_secret("snmp", "Rule #{suffix}", "rule-community", actor)

    # Before jobs had their own credential, this agent-scoped rule was the
    # fallback for every unknown address on the agent, its target query ignored.
    NetworkCredentialRule
    |> Ash.Changeset.for_create(
      :create,
      %{
        name: "One host #{suffix}",
        provider: "snmp",
        auth_method: :community,
        purpose: "snmp_monitoring",
        target_query: ~s(in:devices hostname:"host01-#{suffix}.example.com"),
        scope_type: :agent,
        scope_value: agent_id,
        secret_id: rule_secret.id
      },
      actor: actor
    )
    |> Ash.create!(actor: actor)

    default_profile = default_profile_fixture("Default #{suffix}", "default-community", actor)

    jobs =
      for {name, secret} <- [{"Site A #{suffix}", site_a}, {"Site B #{suffix}", site_b}] do
        mapper_job_fixture(name, partition, :snmp, secret.id, ["192.0.2.60"], actor)
      end

    assert base_communities(partition, agent_id, jobs, actor) == [
             "site-a-community",
             "site-b-community"
           ]

    default_profile
    |> Ash.Changeset.for_update(:unset_default, %{}, actor: actor)
    |> Ash.update!(actor: actor)

    assert base_communities(partition, agent_id, jobs, actor) == [
             "site-a-community",
             "site-b-community"
           ]
  end

  @tag :integration
  test "a job's community credential delivers its stored SNMP version, v2c when it has none" do
    actor = SystemActor.system(:test)
    suffix = System.unique_integer([:positive])
    partition = "version-partition-#{suffix}"

    {:ok, versionless} =
      create_mapper_secret("snmp", "Versionless #{suffix}", "versionless-community", actor)

    {:ok, v1} =
      ReusableCredential.create(:v1, "SNMPv1 #{suffix}", %{community: "v1-community"},
        actor: actor
      )

    jobs =
      for {name, secret} <- [{"Versionless #{suffix}", versionless}, {"V1 #{suffix}", v1}] do
        mapper_job_fixture(name, partition, :snmp, secret.id, ["192.0.2.80"], actor)
      end

    {:ok, config} = MapperCompiler.compile(partition, nil, actor: actor)

    assert [
             %{"version" => "v2c", "community" => "versionless-community"},
             %{"version" => "v1", "community" => "v1-community"}
           ] = Enum.map(jobs, &compiled_job(config, &1.name)["credentials"])
  end

  @tag :integration
  test "a job without its own SNMP credential compiles an empty base credential, never v2c" do
    actor = SystemActor.system(:test)
    suffix = System.unique_integer([:positive])
    partition = "unbound-partition-#{suffix}"
    agent_id = "unbound-agent-#{suffix}"

    {:ok, rule_secret} =
      create_mapper_secret("snmp", "Agent rule #{suffix}", "rule-community", actor)

    NetworkCredentialRule
    |> Ash.Changeset.for_create(
      :create,
      %{
        name: "Every device #{suffix}",
        provider: "snmp",
        auth_method: :community,
        purpose: "snmp_monitoring",
        target_query: "in:devices",
        scope_type: :agent,
        scope_value: agent_id,
        secret_id: rule_secret.id
      },
      actor: actor
    )
    |> Ash.create!(actor: actor)

    default_profile_fixture("Default #{suffix}", "default-community", actor)

    snmp_job = mapper_job_fixture("SNMP #{suffix}", partition, :snmp, nil, ["192.0.2.70"], actor)
    api_job = mapper_job_fixture("API #{suffix}", partition, :api, nil, [], actor)

    {:ok, config} = MapperCompiler.compile(partition, agent_id, actor: actor)

    for job <- [snmp_job, api_job] do
      credentials = compiled_job(config, job.name)["credentials"]
      assert Map.delete(credentials, "target_specific") == %{}
      refute Map.has_key?(credentials["target_specific"], "192.0.2.70")
    end

    assert [true, false] =
             Enum.map([snmp_job, api_job], fn job ->
               job
               |> Ash.load!(:snmp_credential_missing, actor: actor)
               |> Map.fetch!(:snmp_credential_missing)
             end)
  end

  @tag :integration
  test "compiles mikrotik controllers into mapper config and job selectors" do
    actor = SystemActor.system(:test)
    unique_id = System.unique_integer([:positive])
    job_name = "Mapper Job MikroTik #{unique_id}"
    controller_name = "chr-demo-#{unique_id}"

    {:ok, job} =
      MapperJob
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: job_name,
          discovery_mode: :api,
          discovery_type: :full
        },
        actor: actor
      )
      |> Ash.create(actor: actor)

    {:ok, _controller} =
      MapperMikrotikController
      |> Ash.Changeset.for_create(
        :create,
        %{
          mapper_job_id: job.id,
          name: controller_name,
          base_url: "https://192.168.88.1",
          username: "admin",
          password: "secret"
        },
        actor: actor
      )
      |> Ash.create(actor: actor)

    {:ok, config} = MapperCompiler.compile("default", nil, actor: actor)

    assert Enum.any?(config["mikrotik_apis"], fn controller ->
             controller["name"] == controller_name and
               controller["base_url"] == "https://192.168.88.1/rest"
           end)

    compiled_job =
      Enum.find(config["scheduled_jobs"], fn scheduled_job ->
        scheduled_job["name"] == job_name
      end)

    assert compiled_job
    assert compiled_job["options"]["mikrotik_api_names"] == controller_name
    assert compiled_job["options"]["mikrotik_api_urls"] == "https://192.168.88.1/rest"
  end

  @tag :integration
  test "normalizes nil API secrets to empty strings in mapper config" do
    actor = SystemActor.system(:test)
    unique_id = System.unique_integer([:positive])
    job_name = "Mapper Job API Nil Secret #{unique_id}"

    {:ok, job} =
      MapperJob
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: job_name,
          discovery_mode: :api,
          discovery_type: :full
        },
        actor: actor
      )
      |> Ash.create(actor: actor)

    {:ok, _mikrotik_controller} =
      MapperMikrotikController
      |> Ash.Changeset.for_create(
        :create,
        %{
          mapper_job_id: job.id,
          name: "chr-demo-#{unique_id}",
          base_url: "https://192.168.88.1",
          username: "admin",
          password: nil
        },
        actor: actor
      )
      |> Ash.create(actor: actor)

    {:ok, _unifi_controller} =
      MapperUnifiController
      |> Ash.Changeset.for_create(
        :create,
        %{
          mapper_job_id: job.id,
          name: "unifi-demo-#{unique_id}",
          base_url: "https://192.168.10.1",
          api_key: nil
        },
        actor: actor
      )
      |> Ash.create(actor: actor)

    {:ok, config} = MapperCompiler.compile("default", nil, actor: actor)

    assert Enum.any?(config["mikrotik_apis"], fn controller ->
             controller["name"] == "chr-demo-#{unique_id}" and controller["password"] == ""
           end)

    assert Enum.any?(config["unifi_apis"], fn controller ->
             controller["name"] == "unifi-demo-#{unique_id}" and controller["api_key"] == ""
           end)
  end

  @tag :integration
  test "UniFi rule selects only the controller in its device query and agent scope" do
    actor = SystemActor.system(:test)
    suffix = System.unique_integer([:positive])
    partition = "example-site-#{suffix}"
    agent = "example-collector-#{suffix}"
    host = "controller-#{suffix}.example.test"
    other = "spare-#{suffix}.example.test"

    create = fn resource, attrs ->
      resource
      |> Ash.Changeset.for_create(:create, attrs, actor: actor)
      |> Ash.create!(actor: actor)
    end

    job =
      create.(MapperJob, %{
        name: partition,
        partition: partition,
        discovery_mode: :api,
        discovery_type: :basic
      })

    display = "console-#{suffix}.example.test"

    device = fn hostname, ip, attrs ->
      defaults = %{
        uid: "sr:" <> Ash.UUID.generate(),
        partition: partition,
        hostname: hostname,
        ip: ip,
        type_id: 10,
        created_time: DateTime.utc_now(),
        modified_time: DateTime.utc_now()
      }

      create.(Device, Map.merge(defaults, attrs))
    end

    [lower, higher] = Enum.sort(["sr:" <> Ash.UUID.generate(), "sr:" <> Ash.UUID.generate()])
    vendor = "Example Network #{suffix}"
    alternate = "Example Alternate #{suffix}"

    local =
      device.(host, "192.0.2.121", %{
        uid: higher,
        name: String.capitalize(display),
        vendor_name: vendor
      })

    device.(host, "192.0.2.126", %{uid: lower, vendor_name: alternate})
    device.(other, "192.0.2.122", %{})

    foreign =
      device.(display, "192.0.2.123", %{partition: "other-#{partition}", vendor_name: alternate})

    confirm_ip_alias(foreign, local.ip, actor)
    retired = device.(display, "192.0.2.124", %{vendor_name: alternate})
    confirm_ip_alias(retired, local.ip, actor)

    retired
    |> Ash.Changeset.for_update(:soft_delete, %{deleted_reason: "merged"}, actor: actor)
    |> Ash.update!(actor: actor)

    device.(display, "192.0.2.125", %{
      metadata: %{"_merged_into" => local.uid},
      vendor_name: alternate
    })

    for name <- [host, other, display] do
      create.(MapperUnifiController, %{
        mapper_job_id: job.id,
        name: name,
        base_url: "https://#{String.upcase(name)}",
        api_key: "example-legacy"
      })
    end

    secret =
      create.(NetworkCredentialSecret, %{
        name: "Example token #{suffix}",
        provider: "unifi",
        credential_kind: :api_token,
        secret_payload: "example-central"
      })

    rule = %{
      name: "Example rule #{suffix}",
      provider: "unifi",
      auth_method: "api_token",
      purpose: "mapper_discovery",
      target_query: ~s(in:devices vendor_name:"#{vendor}"),
      scope_type: :agent,
      scope_value: agent,
      secret_id: secret.id
    }

    create.(NetworkCredentialRule, rule)

    {:ok, direct} = create_mapper_secret("unifi", "Direct #{suffix}", "example-direct", actor)

    create.(MapperUnifiController, %{
      mapper_job_id: job.id,
      name: "bound",
      base_url: "https://#{host}:8443",
      credential_secret_id: direct.id
    })

    keys = fn agent_id ->
      assert {:ok, config} = MapperCompiler.compile(partition, agent_id, actor: actor)
      Map.new(config["unifi_apis"], &{&1["name"], &1["api_key"]})
    end

    assert %{
             ^host => "example-central",
             ^display => "example-central",
             ^other => "example-legacy"
           } =
             keys.(agent)

    assert %{^host => "example-legacy", ^other => "example-legacy"} = keys.("other-#{suffix}")

    assert %{num_rows: 1} =
             Repo.query!(
               "UPDATE platform.mapper_unifi_controllers SET base_url = '/' WHERE name = $1",
               [other]
             )

    assert %{^host => "example-central", ^other => "example-legacy", "bound" => "example-direct"} =
             keys.(agent)

    alternate_secret =
      create.(NetworkCredentialSecret, %{
        name: "Alternate token #{suffix}",
        provider: "unifi",
        credential_kind: :api_token,
        secret_payload: "example-alternate"
      })

    alternate_rule = %{
      rule
      | name: "Alternate #{suffix}",
        target_query: ~s(in:devices vendor_name:"#{alternate}"),
        secret_id: alternate_secret.id
    }

    create.(NetworkCredentialRule, Map.put(alternate_rule, :priority, 200))
    assert %{^host => "example-central"} = keys.(agent)

    first_rule = Map.merge(alternate_rule, %{name: "First #{suffix}", priority: 1})
    first = create.(NetworkCredentialRule, first_rule)

    assert %{
             ^host => "example-alternate",
             ^display => "example-central",
             "bound" => "example-direct"
           } = keys.(agent)

    assert %{num_rows: 1} =
             Repo.query!(
               "UPDATE platform.network_credential_rules SET target_query = '' WHERE id = $1",
               [Ecto.UUID.dump!(first.id)]
             )

    assert %{^host => "example-central", "bound" => "example-direct"} = keys.(agent)

    create.(MapperUnifiController, %{
      mapper_job_id: job.id,
      name: "by-ip",
      base_url: "https://192.0.2.121",
      api_key: "example-legacy"
    })

    create.(MapperUnifiController, %{
      mapper_job_id: job.id,
      name: "by-mapped-ip",
      base_url: "https://[::ffff:192.0.2.121]",
      api_key: "example-legacy"
    })

    assert %{"by-ip" => "example-central", "by-mapped-ip" => "example-legacy"} = keys.(agent)

    with_hidden_table("device_alias_states", fn ->
      assert {:error, _} = MapperCompiler.compile(partition, agent, actor: actor)
    end)

    assert %{num_rows: 1} =
             Repo.query!(
               "UPDATE platform.network_credential_secrets SET encrypted_secret_payload = NULL WHERE id = $1",
               [Ecto.UUID.dump!(secret.id)]
             )

    assert {:error, {:credential_resolution_failed, :missing_internal_secret_payload}} =
             MapperCompiler.compile(partition, agent, actor: actor)
  end

  @tag :integration
  test "resolves mapper API controller secrets through credential broker references" do
    actor = SystemActor.system(:test)
    unique_id = System.unique_integer([:positive])
    job_name = "Mapper Job API Broker Secret #{unique_id}"

    {:ok, job} =
      MapperJob
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: job_name,
          discovery_mode: :api,
          discovery_type: :full
        },
        actor: actor
      )
      |> Ash.create(actor: actor)

    {:ok, mikrotik_secret} =
      create_mapper_secret(
        "mikrotik",
        "RouterOS Password #{unique_id}",
        Jason.encode!(%{"password" => "routeros-broker-secret"}),
        actor
      )

    {:ok, unifi_secret} =
      create_mapper_secret(
        "unifi",
        "UniFi API Key #{unique_id}",
        "unifi-broker-api-key",
        actor
      )

    {:ok, _mikrotik_controller} =
      MapperMikrotikController
      |> Ash.Changeset.for_create(
        :create,
        %{
          mapper_job_id: job.id,
          name: "chr-broker-#{unique_id}",
          base_url: "https://192.168.88.1",
          username: "admin",
          credential_secret_id: mikrotik_secret.id
        },
        actor: actor
      )
      |> Ash.create(actor: actor)

    {:ok, _unifi_controller} =
      MapperUnifiController
      |> Ash.Changeset.for_create(
        :create,
        %{
          mapper_job_id: job.id,
          name: "unifi-broker-#{unique_id}",
          base_url: "https://192.168.10.1",
          credential_secret_id: unifi_secret.id
        },
        actor: actor
      )
      |> Ash.create(actor: actor)

    {:ok, config} = MapperCompiler.compile("default", nil, actor: actor)

    assert Enum.any?(config["mikrotik_apis"], fn controller ->
             controller["name"] == "chr-broker-#{unique_id}" and
               controller["password"] == "routeros-broker-secret"
           end)

    assert Enum.any?(config["unifi_apis"], fn controller ->
             controller["name"] == "unifi-broker-#{unique_id}" and
               controller["api_key"] == "unifi-broker-api-key"
           end)
  end

  @tag :integration
  test "does not compile external mapper controller secrets into plaintext without broker grants" do
    actor = SystemActor.system(:test)
    unique_id = System.unique_integer([:positive])
    job_name = "Mapper Job External API Broker Secret #{unique_id}"
    external_password = "external-routeros-secret-#{unique_id}"
    external_api_key = "external-unifi-secret-#{unique_id}"

    {:ok, job} =
      MapperJob
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: job_name,
          discovery_mode: :api,
          discovery_type: :full
        },
        actor: actor
      )
      |> Ash.create(actor: actor)

    {:ok, mikrotik_secret} =
      create_external_mapper_secret(
        "mikrotik",
        "External RouterOS Password #{unique_id}",
        "secret/data/mapper/mikrotik/#{unique_id}",
        external_password,
        actor
      )

    {:ok, unifi_secret} =
      create_external_mapper_secret(
        "unifi",
        "External UniFi API Key #{unique_id}",
        "secret/data/mapper/unifi/#{unique_id}",
        external_api_key,
        actor
      )

    {:ok, _mikrotik_controller} =
      MapperMikrotikController
      |> Ash.Changeset.for_create(
        :create,
        %{
          mapper_job_id: job.id,
          name: "chr-external-broker-#{unique_id}",
          base_url: "https://192.0.2.88",
          username: "admin",
          credential_secret_id: mikrotik_secret.id
        },
        actor: actor
      )
      |> Ash.create(actor: actor)

    {:ok, _unifi_controller} =
      MapperUnifiController
      |> Ash.Changeset.for_create(
        :create,
        %{
          mapper_job_id: job.id,
          name: "unifi-external-broker-#{unique_id}",
          base_url: "https://192.0.2.10",
          credential_secret_id: unifi_secret.id
        },
        actor: actor
      )
      |> Ash.create(actor: actor)

    {:ok, config} = MapperCompiler.compile("default", nil, actor: actor)

    refute inspect(config) =~ external_password
    refute inspect(config) =~ external_api_key

    assert Enum.any?(config["mikrotik_apis"], fn controller ->
             controller["name"] == "chr-external-broker-#{unique_id}" and
               controller["password"] == ""
           end)

    assert Enum.any?(config["unifi_apis"], fn controller ->
             controller["name"] == "unifi-external-broker-#{unique_id}" and
               controller["api_key"] == ""
           end)
  end

  @tag :integration
  test "suppresses SNMP for a target whose credential fails to resolve without failing the compile" do
    actor = SystemActor.system(:test)
    suffix = System.unique_integer([:positive])
    partition = "example-partition-#{suffix}"
    agent_id = "example-agent-#{suffix}"
    good_vendor = "Example Good Vendor #{suffix}"
    bad_vendor = "Example Unresolvable Vendor #{suffix}"
    collector = create_mapper_collector(suffix, actor)

    [good_device, bad_device] =
      Enum.map(
        [
          {"good-#{suffix}.example.com", "192.0.2.50", good_vendor},
          {"bad-#{suffix}.example.com", "192.0.2.51", bad_vendor}
        ],
        fn {hostname, ip, vendor} ->
          Device
          |> Ash.Changeset.for_create(
            :create,
            %{
              uid: "sr:" <> Ash.UUID.generate(),
              partition: partition,
              hostname: hostname,
              ip: ip,
              vendor_name: vendor,
              type_id: 10,
              created_time: DateTime.utc_now(),
              modified_time: DateTime.utc_now()
            },
            actor: actor
          )
          |> Ash.create!(actor: actor)
        end
      )

    {:ok, good_secret} =
      create_mapper_secret(
        "snmp",
        "Example good credential #{suffix}",
        Jason.encode!(%{"community" => "example-good"}),
        actor
      )

    {:ok, bad_secret} =
      create_external_mapper_secret(
        "snmp",
        "Example unresolvable credential #{suffix}",
        "secret/data/snmp/#{suffix}",
        "unused",
        actor
      )

    NetworkCredentialRule
    |> Ash.Changeset.for_create(
      :create,
      %{
        name: "Example good rule #{suffix}",
        provider: "snmp",
        auth_method: :community,
        purpose: "snmp_monitoring",
        target_query: ~s(in:devices vendor_name:"#{good_vendor}"),
        scope_type: :agent,
        scope_value: agent_id,
        secret_id: good_secret.id
      },
      actor: actor
    )
    |> Ash.create!(actor: actor)

    NetworkCredentialRule
    |> Ash.Changeset.for_create(
      :create,
      %{
        name: "Example bad rule #{suffix}",
        provider: "snmp",
        auth_method: :community,
        purpose: "snmp_monitoring",
        target_query: ~s(in:devices vendor_name:"#{bad_vendor}"),
        scope_type: :agent,
        scope_value: agent_id,
        secret_id: bad_secret.id
      },
      actor: actor
    )
    |> Ash.create!(actor: actor)

    job =
      MapperJob
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Example failure isolation discovery #{suffix}",
          partition: partition,
          discovery_mode: :snmp_api,
          discovery_type: :full
        },
        actor: actor
      )
      |> Ash.create!(actor: actor)

    for device <- [good_device, bad_device] do
      MapperSeed
      |> Ash.Changeset.for_create(:create, %{mapper_job_id: job.id, seed: device.ip},
        actor: actor
      )
      |> Ash.create!(actor: actor)
    end

    assert {:ok, config} =
             MapperCompiler.compile(partition, agent_id, actor: actor, device_uid: collector.uid)

    compiled = compiled_job(config, job.name)
    target_specific = compiled["credentials"]["target_specific"]

    assert target_specific["192.0.2.50"]["community"] == "example-good"
    assert target_specific["192.0.2.51"] == %{}
  end

  @tag :integration
  test "an explicit IP resolves a shared address that conflicts across hostname seeds" do
    actor = SystemActor.system(:test)
    suffix = System.unique_integer([:positive])
    partition = "example-partition-#{suffix}"
    agent_id = "example-agent-#{suffix}"
    shared_ip = "192.0.2.70"
    vendor_a = "Example Conflict Vendor A #{suffix}"
    vendor_b = "Example Conflict Vendor B #{suffix}"
    collector = create_mapper_collector(suffix, actor)

    _device_a =
      Device
      |> Ash.Changeset.for_create(
        :create,
        %{
          uid: "sr:" <> Ash.UUID.generate(),
          hostname: "conflict-a-#{suffix}.example.com",
          ip: shared_ip,
          partition: partition,
          vendor_name: vendor_a,
          type_id: 10,
          created_time: DateTime.utc_now(),
          modified_time: DateTime.utc_now()
        },
        actor: actor
      )
      |> Ash.create!(actor: actor)

    _device_b =
      Device
      |> Ash.Changeset.for_create(
        :create,
        %{
          uid: "sr:" <> Ash.UUID.generate(),
          hostname: "conflict-b-#{suffix}.example.com",
          ip: shared_ip,
          partition: "example-other-partition-#{suffix}",
          vendor_name: vendor_b,
          type_id: 10,
          created_time: DateTime.utc_now(),
          modified_time: DateTime.utc_now()
        },
        actor: actor
      )
      |> Ash.create!(actor: actor)

    for {vendor, community} <- [
          {vendor_a, "example-conflict-a"},
          {vendor_b, "example-conflict-b"}
        ] do
      SNMPProfile
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Example conflict profile #{vendor}",
          enabled: true,
          target_query: ~s(in:devices vendor_name:"#{vendor}"),
          community: community
        },
        actor: actor
      )
      |> Ash.create!(actor: actor)
    end

    job =
      MapperJob
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Example conflict discovery #{suffix}",
          partition: partition,
          discovery_mode: :snmp_api,
          discovery_type: :full
        },
        actor: actor
      )
      |> Ash.create!(actor: actor)

    for seed <- ["conflict-a-#{suffix}.example.com", "conflict-b-#{suffix}.example.com"] do
      MapperSeed
      |> Ash.Changeset.for_create(:create, %{mapper_job_id: job.id, seed: seed}, actor: actor)
      |> Ash.create!(actor: actor)
    end

    assert {:ok, config} =
             MapperCompiler.compile(partition, agent_id, actor: actor, device_uid: collector.uid)

    assert compiled_job(config, job.name)["credentials"]["target_specific"][shared_ip] == %{}

    MapperSeed
    |> Ash.Changeset.for_create(:create, %{mapper_job_id: job.id, seed: shared_ip}, actor: actor)
    |> Ash.create!(actor: actor)

    assert {:ok, config} =
             MapperCompiler.compile(partition, agent_id, actor: actor, device_uid: collector.uid)

    target = compiled_job(config, job.name)["credentials"]["target_specific"][shared_ip]
    assert target["community"] == "example-conflict-a"
  end

  @tag :integration
  test "skips target-specific SNMP credential resolution when no selected job performs SNMP discovery" do
    actor = SystemActor.system(:test)
    suffix = System.unique_integer([:positive])
    partition = "example-partition-#{suffix}"
    agent_id = "example-agent-#{suffix}"
    vendor = "Example Api Only Vendor #{suffix}"
    collector = create_mapper_collector(suffix, actor)

    device =
      Device
      |> Ash.Changeset.for_create(
        :create,
        %{
          uid: "sr:" <> Ash.UUID.generate(),
          hostname: "api-only-#{suffix}.example.com",
          ip: "192.0.2.80",
          vendor_name: vendor,
          type_id: 10,
          created_time: DateTime.utc_now(),
          modified_time: DateTime.utc_now()
        },
        actor: actor
      )
      |> Ash.create!(actor: actor)

    {:ok, bad_secret} =
      create_external_mapper_secret(
        "snmp",
        "Example api-only unresolvable credential #{suffix}",
        "secret/data/snmp/#{suffix}",
        "unused",
        actor
      )

    NetworkCredentialRule
    |> Ash.Changeset.for_create(
      :create,
      %{
        name: "Example api-only rule #{suffix}",
        provider: "snmp",
        auth_method: :community,
        purpose: "snmp_monitoring",
        target_query: ~s(in:devices vendor_name:"#{vendor}"),
        scope_type: :agent,
        scope_value: agent_id,
        secret_id: bad_secret.id
      },
      actor: actor
    )
    |> Ash.create!(actor: actor)

    job =
      MapperJob
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Example api-only discovery #{suffix}",
          partition: partition,
          discovery_mode: :api,
          discovery_type: :full
        },
        actor: actor
      )
      |> Ash.create!(actor: actor)

    MapperSeed
    |> Ash.Changeset.for_create(:create, %{mapper_job_id: job.id, seed: device.ip}, actor: actor)
    |> Ash.create!(actor: actor)

    assert {:ok, config} =
             MapperCompiler.compile(partition, agent_id, actor: actor, device_uid: collector.uid)

    compiled = compiled_job(config, job.name)
    assert compiled["credentials"]["target_specific"] == %{}
  end

  @tag :integration
  test "enables Proxmox candidate probing on API mapper jobs when scoped credential rule opts in" do
    actor = SystemActor.system(:test)
    unique_id = System.unique_integer([:positive])
    partition = "pve-partition-#{unique_id}"
    agent_id = "agent-pve-#{unique_id}"
    job_name = "Mapper Job Proxmox API #{unique_id}"

    {:ok, _job} =
      MapperJob
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: job_name,
          partition: partition,
          discovery_mode: :api,
          discovery_type: :basic
        },
        actor: actor
      )
      |> Ash.create(actor: actor)

    {:ok, secret} = create_proxmox_secret(unique_id, actor)

    {:ok, _rule} =
      NetworkCredentialRule
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "PVE Auto Discovery #{unique_id}",
          provider: "proxmox",
          auth_method: :proxmox_api_token,
          purpose: :inventory_enrichment,
          target_query: "in:devices metadata.proxmox_candidate:true",
          scope_type: :agent,
          scope_value: agent_id,
          secret_id: secret.id,
          metadata: %{"auto_discovery_enabled" => true}
        },
        actor: actor
      )
      |> Ash.create(actor: actor)

    {:ok, config} = MapperCompiler.compile(partition, agent_id, actor: actor)

    compiled_job = compiled_job(config, job_name)

    assert compiled_job
    assert compiled_job["options"]["proxmox_candidate_probe_enabled"] == "true"
  end

  @tag :integration
  test "does not enable Proxmox candidate probing for scoped rules without explicit opt in" do
    actor = SystemActor.system(:test)
    unique_id = System.unique_integer([:positive])
    partition = "pve-partition-manual-#{unique_id}"
    agent_id = "agent-pve-manual-#{unique_id}"
    job_name = "Mapper Job Proxmox Manual #{unique_id}"

    {:ok, _job} =
      MapperJob
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: job_name,
          partition: partition,
          discovery_mode: :api,
          discovery_type: :basic
        },
        actor: actor
      )
      |> Ash.create(actor: actor)

    {:ok, secret} = create_proxmox_secret(unique_id, actor)

    {:ok, _rule} =
      NetworkCredentialRule
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "PVE SRQL Scoped #{unique_id}",
          provider: "proxmox",
          auth_method: :proxmox_api_token,
          purpose: :inventory_enrichment,
          target_query: "in:devices metadata.proxmox_candidate:true",
          scope_type: :agent,
          scope_value: agent_id,
          secret_id: secret.id,
          metadata: %{"auto_discovery_enabled" => false}
        },
        actor: actor
      )
      |> Ash.create(actor: actor)

    {:ok, config} = MapperCompiler.compile(partition, agent_id, actor: actor)

    compiled_job = compiled_job(config, job_name)

    assert compiled_job
    refute Map.has_key?(compiled_job["options"], "proxmox_candidate_probe_enabled")
  end

  @tag :integration
  test "does not enable Proxmox candidate probing on SNMP-only mapper jobs" do
    actor = SystemActor.system(:test)
    unique_id = System.unique_integer([:positive])
    partition = "pve-partition-snmp-#{unique_id}"
    agent_id = "agent-pve-snmp-#{unique_id}"
    job_name = "Mapper Job Proxmox SNMP #{unique_id}"

    {:ok, _job} =
      MapperJob
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: job_name,
          partition: partition,
          discovery_mode: :snmp,
          discovery_type: :basic
        },
        actor: actor
      )
      |> Ash.create(actor: actor)

    {:ok, secret} = create_proxmox_secret(unique_id, actor)

    {:ok, _rule} =
      NetworkCredentialRule
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "PVE SNMP Scoped #{unique_id}",
          provider: "proxmox",
          auth_method: :proxmox_api_token,
          purpose: :inventory_enrichment,
          target_query: "in:devices metadata.proxmox_candidate:true",
          scope_type: :agent,
          scope_value: agent_id,
          secret_id: secret.id,
          metadata: %{"auto_discovery_enabled" => true}
        },
        actor: actor
      )
      |> Ash.create(actor: actor)

    {:ok, config} = MapperCompiler.compile(partition, agent_id, actor: actor)

    compiled_job = compiled_job(config, job_name)

    assert compiled_job
    refute Map.has_key?(compiled_job["options"], "proxmox_candidate_probe_enabled")
  end

  @tag :integration
  test "a failed job credential read fails the compile instead of compiling an empty credential" do
    actor = SystemActor.system(:test)
    unique = System.unique_integer([:positive])
    partition = "job-credential-read-#{unique}"
    agent_id = "agent-job-credential-read-#{unique}"

    {:ok, secret} = create_mapper_secret("snmp", "Job read #{unique}", "job-community", actor)
    job = mapper_job_fixture("Job read #{unique}", partition, :snmp, secret.id, [], actor)

    Repo.query!(
      "ALTER TABLE platform.network_credential_secrets RENAME TO _network_credential_secrets_hidden"
    )

    try do
      assert {:error, {:credential_resolution_failed, _}} =
               MapperCompiler.compile(partition, agent_id, actor: actor)
    after
      Repo.query!(
        "ALTER TABLE platform._network_credential_secrets_hidden RENAME TO network_credential_secrets"
      )
    end

    assert {:ok, config} = MapperCompiler.compile(partition, agent_id, actor: actor)
    assert compiled_job(config, job.name)["credentials"]["community"] == "job-community"
  end

  @tag :integration
  test "a failed seed identity or credential read fails the compile" do
    actor = SystemActor.system(:test)
    unique = System.unique_integer([:positive])
    partition = "seed-read-#{unique}"
    agent_id = "agent-seed-read-#{unique}"
    collector = create_mapper_collector(unique, actor)
    seed_ip = "192.0.2.#{rem(unique, 200) + 20}"

    {:ok, seed_device} =
      Device
      |> Ash.Changeset.for_create(
        :create,
        %{
          uid: "sr:" <> Ash.UUID.generate(),
          hostname: "seed-#{unique}.example.com",
          ip: seed_ip,
          partition: partition,
          type_id: 10,
          created_time: DateTime.utc_now(),
          modified_time: DateTime.utc_now()
        },
        actor: actor
      )
      |> Ash.create(actor: actor)

    {:ok, secret} = create_mapper_secret("snmp", "Seed secret #{unique}", "seed-community", actor)

    {:ok, _override} =
      DeviceSNMPCredential
      |> Ash.Changeset.for_create(
        :create,
        %{device_id: seed_device.uid, version: :v2c, credential_secret_id: secret.id},
        actor: actor
      )
      |> Ash.create(actor: actor)

    job =
      MapperJob
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Seed read #{unique}",
          partition: partition,
          discovery_mode: :snmp,
          discovery_type: :basic
        },
        actor: actor
      )
      |> Ash.create!(actor: actor)

    MapperSeed
    |> Ash.Changeset.for_create(:create, %{mapper_job_id: job.id, seed: seed_ip}, actor: actor)
    |> Ash.create!(actor: actor)

    for table <- ["device_alias_states", "ocsf_devices"] do
      with_hidden_table(table, fn ->
        assert {:error, _} = MapperCompiler.compile(partition, agent_id, actor: actor)
      end)
    end

    with_hidden_table("network_credential_secrets", fn ->
      assert {:error, {:credential_resolution_failed, _}} =
               MapperCompiler.compile(partition, agent_id,
                 actor: actor,
                 device_uid: collector.uid
               )
    end)

    assert {:ok, config} =
             MapperCompiler.compile(partition, agent_id, actor: actor, device_uid: collector.uid)

    compiled = compiled_job(config, job.name)
    assert compiled["credentials"]["target_specific"][seed_ip]["community"] == "seed-community"
  end

  @tag :integration
  test "a failed mapper controller secret read does not compile an empty password" do
    actor = SystemActor.system(:test)
    unique = System.unique_integer([:positive])
    job_name = "Mapper controller outage #{unique}"

    {:ok, job} =
      MapperJob
      |> Ash.Changeset.for_create(
        :create,
        %{name: job_name, discovery_mode: :api, discovery_type: :full},
        actor: actor
      )
      |> Ash.create(actor: actor)

    {:ok, secret} =
      create_mapper_secret(
        "mikrotik",
        "RouterOS outage #{unique}",
        Jason.encode!(%{"password" => "routeros-broker-secret"}),
        actor
      )

    {:ok, _controller} =
      MapperMikrotikController
      |> Ash.Changeset.for_create(
        :create,
        %{
          mapper_job_id: job.id,
          name: "chr-outage-#{unique}",
          base_url: "https://192.0.2.88",
          username: "admin",
          credential_secret_id: secret.id
        },
        actor: actor
      )
      |> Ash.create(actor: actor)

    assert {:ok, before_config} = MapperCompiler.compile("default", nil, actor: actor)

    assert Enum.any?(before_config["mikrotik_apis"], fn controller ->
             controller["name"] == "chr-outage-#{unique}" and
               controller["password"] == "routeros-broker-secret"
           end)

    Repo.query!(
      "ALTER TABLE platform.network_credential_secrets RENAME TO _network_credential_secrets_hidden"
    )

    try do
      assert {:error, {:credential_resolution_failed, _}} =
               MapperCompiler.compile("default", nil, actor: actor)
    after
      Repo.query!(
        "ALTER TABLE platform._network_credential_secrets_hidden RENAME TO network_credential_secrets"
      )
    end

    assert {:ok, after_config} = MapperCompiler.compile("default", nil, actor: actor)

    assert Enum.any?(after_config["mikrotik_apis"], fn controller ->
             controller["name"] == "chr-outage-#{unique}" and
               controller["password"] == "routeros-broker-secret"
           end)
  end

  @tag :integration
  test "a failed Proxmox rule read fails the compile instead of disabling the probe" do
    actor = SystemActor.system(:test)
    unique = System.unique_integer([:positive])
    partition = "pve-read-#{unique}"
    agent_id = "agent-pve-read-#{unique}"
    job_name = "Mapper Job Proxmox Read #{unique}"

    {:ok, _job} =
      MapperJob
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: job_name,
          partition: partition,
          discovery_mode: :api,
          discovery_type: :basic
        },
        actor: actor
      )
      |> Ash.create(actor: actor)

    {:ok, secret} = create_proxmox_secret(unique, actor)

    {:ok, _rule} =
      NetworkCredentialRule
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "PVE Read #{unique}",
          provider: "proxmox",
          auth_method: :proxmox_api_token,
          purpose: :inventory_enrichment,
          target_query: "in:devices metadata.proxmox_candidate:true",
          scope_type: :agent,
          scope_value: agent_id,
          secret_id: secret.id,
          metadata: %{"auto_discovery_enabled" => true}
        },
        actor: actor
      )
      |> Ash.create(actor: actor)

    assert {:ok, before_config} = MapperCompiler.compile(partition, agent_id, actor: actor)
    before_job = compiled_job(before_config, job_name)
    assert before_job["options"]["proxmox_candidate_probe_enabled"] == "true"

    Repo.query!(
      "ALTER TABLE platform.network_credential_rules RENAME TO _network_credential_rules_hidden"
    )

    try do
      assert {:error, _} = MapperCompiler.compile(partition, agent_id, actor: actor)
    after
      Repo.query!(
        "ALTER TABLE platform._network_credential_rules_hidden RENAME TO network_credential_rules"
      )
    end

    assert {:ok, after_config} = MapperCompiler.compile(partition, agent_id, actor: actor)
    after_job = compiled_job(after_config, job_name)
    assert after_job["options"]["proxmox_candidate_probe_enabled"] == "true"
  end

  @tag :integration
  test "mapper cache follows material changes to an explicit seed alias" do
    actor = SystemActor.system(:test)
    partition = "alias-cache-#{System.unique_integer([:positive])}"
    other_partition = partition <> "-other"
    address = "192.0.2.52"
    opts = [actor: actor, return_notifications?: true]

    [old_holder, new_holder] =
      for ip <- ["192.0.2.53", "192.0.2.54"] do
        {:ok, device, _notifications} =
          Device
          |> Ash.Changeset.for_create(:create, %{
            uid: "sr:" <> Ash.UUID.generate(),
            ip: ip,
            partition: partition,
            type_id: 10,
            created_time: DateTime.utc_now(),
            modified_time: DateTime.utc_now()
          })
          |> Ash.create(opts)

        device
      end

    {:ok, job, _notifications} =
      MapperJob
      |> Ash.Changeset.for_create(:create, %{
        name: partition,
        partition: partition,
        discovery_mode: :snmp,
        discovery_type: :basic
      })
      |> Ash.create(opts)

    assert {:ok, _, _} =
             MapperSeed
             |> Ash.Changeset.for_create(:create, %{mapper_job_id: job.id, seed: address})
             |> Ash.create(opts)

    on_exit(fn ->
      ConfigCache.invalidate_key(:mapper, partition, nil)
      ConfigCache.invalidate_key(:mapper, other_partition, nil)
    end)

    ConfigCache.put(:mapper, other_partition, nil, %{hash: "other-partition"})

    create_alias = fn type, value ->
      DeviceAliasState.create_detected(
        %{device_id: old_holder.uid, partition: partition, alias_type: type, alias_value: value},
        opts
      )
    end

    assert {:ok, detected, notifications} = create_alias.(:ip, address)
    assert_mapper_cache_effect(partition, notifications, {:ok, %{hash: "original"}})

    for {type, value} <- [ip: "192.0.2.55", interface_ip: address] do
      assert {:ok, unrelated, _} = create_alias.(type, value)

      assert {:ok, _, notifications} =
               DeviceAliasState.record_sighting(unrelated, %{confirm_threshold: 1}, opts)

      assert_mapper_cache_effect(partition, notifications, {:ok, %{hash: "original"}})
    end

    assert {:ok, confirmed, notifications} =
             DeviceAliasState.record_sighting(detected, %{confirm_threshold: 1}, opts)

    assert_mapper_cache_effect(partition, notifications, :miss)

    assert {:ok, refreshed, notifications} =
             DeviceAliasState.record_sighting(confirmed, %{confirm_threshold: 1}, opts)

    assert_mapper_cache_effect(partition, notifications, {:ok, %{hash: "original"}})

    assert %Ash.BulkResult{status: :success, records: [reassigned], notifications: notifications} =
             Ash.bulk_update([refreshed], :reassign_device, %{device_id: new_holder.uid},
               actor: actor,
               notify?: true,
               return_records?: true,
               return_notifications?: true
             )

    assert_mapper_cache_effect(partition, notifications, :miss)

    assert {:ok, stale, notifications} = DeviceAliasState.mark_stale(reassigned, opts)
    assert_mapper_cache_effect(partition, notifications, :miss)

    assert {:ok, reactivated, notifications} =
             stale |> Ash.Changeset.for_update(:reactivate, %{}) |> Ash.update(opts)

    assert_mapper_cache_effect(partition, notifications, :miss)

    assert {:ok, notifications} = Ash.destroy(reactivated, [authorize?: false] ++ opts)
    assert_mapper_cache_effect(partition, notifications, :miss)

    assert {:ok, %{hash: "other-partition"}} = ConfigCache.get(:mapper, other_partition)
  end

  @tag :integration
  @tag :mapper_seeds
  test "query-driven discovery uses the linked device, its scoped override and the named command template" do
    actor = SystemActor.system(:test)
    suffix = Ash.UUID.generate()
    partition = "example-#{suffix}"
    device = seed_device(partition, "192.0.2.57", actor)

    agent =
      Ash.create!(
        Agent,
        %{
          uid: "reporter-#{suffix}",
          ip: "198.51.100.93",
          device_uid: device.uid,
          metadata: %{"partition_id" => partition}
        },
        action: :register,
        actor: actor
      )

    query = ~s(in:agents uid:"#{agent.uid}")
    assert {:ok, result} = MapperTargets.resolve(query, [], partition, actor: actor)
    assert result.seeds == [device.ip]
    assert result.matched == 1

    {:ok, base} = create_mapper_secret("snmp", "Example base #{suffix}", "example-default", actor)

    {:ok, target} =
      create_mapper_secret("snmp", "Example override #{suffix}", "example-selected", actor)

    Ash.create!(
      DeviceSNMPCredential,
      %{device_id: device.uid, version: :v2c, credential_secret_id: target.id},
      action: :create,
      actor: actor
    )

    manual =
      mapper_job_fixture("Manual #{suffix}", partition, :snmp, base.id, ["192.0.2.10"], actor)

    job = mapper_job_fixture("Dynamic #{suffix}", partition, :snmp, base.id, [], actor)

    job =
      Ash.update!(job, %{options: %{"seed_query" => query, "recursive" => "true"}},
        action: :update,
        actor: actor
      )

    assert {:ok, config} = MapperCompiler.compile(partition, "collector-#{suffix}", actor: actor)
    compiled = compiled_job(config, job.name)
    manual_config = compiled_job(config, manual.name)

    assert manual_config["enabled"]
    assert manual_config["seeds"] == ["192.0.2.10"]
    refute compiled["enabled"]
    assert compiled["seeds"] == []
    assert compiled["options"]["recursive"] == "true"
    assert compiled["credentials"]["community"] == "example-default"
    targets = compiled["credentials"]["target_specific"]
    assert targets[device.ip]["community"] == "example-selected"
    refute Map.has_key?(targets, agent.ip)
    refute Jason.encode!(config) =~ "seed_query"
    refute Jason.encode!(config) =~ query

    for seed <- ["switch.example.com", "192.0.2.64/33"] do
      add_seed(job, seed, actor)

      assert {:error, %Ash.Error.Invalid{}} =
               Ash.update(job, %{options: %{}}, action: :update, actor: actor)
    end

    assert MapperTargets.query(Ash.get!(MapperJob, job.id, actor: actor)) == query

    add_seed(job, "192.0.2.64/28", actor)
    Ash.update!(job, %{options: %{}}, action: :update, actor: actor)

    assert {:ok, restored} =
             MapperCompiler.compile(partition, "collector-#{suffix}", actor: actor)

    restored_job = compiled_job(restored, job.name)
    assert restored_job["enabled"]
    assert "192.0.2.64/28" in restored_job["seeds"]
  end

  @tag :integration
  @tag :mapper_seeds
  test "a selected device keeps its credential when an operator spelled its address differently" do
    actor = SystemActor.system(:test)
    suffix = Ash.UUID.generate()
    partition = "example-#{suffix}"
    v4 = seed_device(partition, "192.0.2.41", actor)
    v6 = seed_device(partition, "2001:0db8:3::4", actor)

    {:ok, secret} =
      create_mapper_secret("snmp", "Example override #{suffix}", "example-selected", actor)

    for device <- [v4, v6] do
      Ash.create!(
        DeviceSNMPCredential,
        %{device_id: device.uid, version: :v2c, credential_secret_id: secret.id},
        action: :create,
        actor: actor
      )
    end

    manual = ["::ffff:c000:0229", "2001:db8:3::4"]
    job = mapper_job_fixture("Spelling #{suffix}", partition, :snmp, nil, manual, actor)

    overrides = fn opts ->
      assert {:ok, config} =
               MapperCompiler.compile(partition, "collector-#{suffix}", [actor: actor] ++ opts)

      for {ip, credential} <- compiled_job(config, job.name)["credentials"]["target_specific"],
          into: %{},
          do: {ip, credential["community"]}
    end

    expected = %{"192.0.2.41" => "example-selected", "2001:db8:3::4" => "example-selected"}
    assert overrides.([]) == expected

    job =
      Ash.update!(job, %{options: %{"seed_query" => partition_query(partition)}},
        action: :update,
        actor: actor
      )

    assert {:ok, selection} = MapperTargets.for_job(job, actor: actor)
    assert Enum.sort(selection.seeds) == Enum.sort(manual)
    assert selection.duplicates == 2
    assert overrides.(mapper_selection: selection) == expected
  end

  @tag :integration
  @tag :mapper_seeds
  test "each job sharing a selector is bounded by its own distinct seeds on polls and runs" do
    actor = SystemActor.system(:test)
    suffix = Ash.UUID.generate()
    partition = "example-#{suffix}"

    [fitting, oversized, flooded] =
      for name <- ["Fitting", "Oversized", "Flooded"] do
        Ash.create!(
          MapperJob,
          %{
            name: "#{name} #{suffix}",
            partition: partition,
            discovery_mode: :snmp,
            options: %{"seed_query" => partition_query(partition)}
          },
          action: :create,
          actor: actor
        )
      end

    %{rows: rows} =
      Repo.query!(
        """
        INSERT INTO platform.ocsf_devices (uid, partition, ip)
        SELECT 'sr:' || gen_random_uuid(), $1,
          '2001:0db8:0001:0002:0003:0004:0005:' || lpad(to_hex(n), 4, '0')
        FROM generate_series(1, 1600) n
        RETURNING uid, ip
        """,
        [partition]
      )

    target = "2001:db8:1:2:3:4:5:640"
    uids = Map.new(rows, fn [uid, ip] -> {ip, uid} end)
    target_uid = Map.fetch!(uids, "2001:0db8:0001:0002:0003:0004:0005:0640")

    {:ok, secret} =
      create_mapper_secret("snmp", "Example override #{suffix}", "example-selected", actor)

    Ash.create!(
      DeviceSNMPCredential,
      %{device_id: target_uid, version: :v2c, credential_secret_id: secret.id},
      action: :create,
      actor: actor
    )

    Repo.query!(
      """
      INSERT INTO platform.mapper_job_seeds (mapper_job_id, seed)
      SELECT $1, '2001:db8:1:2:3:4:5:' || to_hex(n) FROM generate_series(1, 1500) n
      """,
      [Ecto.UUID.dump!(fitting.id)]
    )

    Repo.query!(
      """
      INSERT INTO platform.mapper_job_seeds (mapper_job_id, seed)
      SELECT $1, 'host' || n || '.' || repeat('a', 1700) FROM generate_series(1, 40) n
      """,
      [Ecto.UUID.dump!(flooded.id)]
    )

    enable = fn jobs ->
      Repo.query!(
        "UPDATE platform.mapper_jobs SET enabled = (id = ANY($2)) WHERE partition = $1",
        [partition, Enum.map(jobs, &Ecto.UUID.dump!(&1.id))]
      )
    end

    compile = fn opts ->
      assert {:ok, config} =
               MapperCompiler.compile(partition, "collector-#{suffix}", [actor: actor] ++ opts)

      config
    end

    credentials = fn config, job ->
      for {ip, credential} <- compiled_job(config, job.name)["credentials"]["target_specific"],
          into: %{},
          do: {ip, credential["community"]}
    end

    resolve = fn job ->
      job = Ash.get!(MapperJob, job.id, actor: actor)
      MapperTargets.for_job(job, actor: actor)
    end

    enable.([oversized])
    assert {:error, message} = resolve.(oversized)
    assert message =~ "size limit"
    assert credentials.(compile.([]), oversized) == %{}

    enable.([fitting, oversized])
    assert {:ok, selection} = resolve.(fitting)
    assert length(selection.seeds) == 1_600
    assert "2001:db8:1:2:3:4:5:1" in selection.seeds
    assert "2001:0db8:0001:0002:0003:0004:0005:0640" in selection.seeds

    pages = on_query(&(srql_page?(&1, "ocsf_devices") and partition in &1.params))
    polled = compile.([])
    assert :atomics.exchange(pages, 1, 0) == 2

    assert credentials.(polled, fitting) == %{target => "example-selected"}
    assert compile.(mapper_selection: selection) == polled
    assert :atomics.get(pages, 1) == 0

    Repo.query!(
      "UPDATE platform.ocsf_devices SET is_active = false WHERE partition = $1 AND uid <> $2",
      [partition, target_uid]
    )

    enable.([flooded])
    assert {:error, _} = resolve.(flooded)
    assert credentials.(compile.([]), flooded) == %{}

    enable.([oversized])
    assert {:ok, %{seeds: [_]}} = resolve.(oversized)
    assert credentials.(compile.([]), oversized) == %{target => "example-selected"}
  end

  defp partition_query(partition), do: ~s(in:devices partition:"#{partition}")

  defp uid_query(entity, records) do
    uids = Enum.map_join(records, ",", &~s("#{&1.uid}"))
    ~s(in:#{entity} uid:(#{uids}\) include_deleted:true)
  end

  # SRQL reads its table without the alias that Ecto adds.
  defp srql_page?(%{query: query}, table), do: query =~ ~r/FROM "#{table}"(?! AS)/

  defp on_query(matches, on_first \\ fn -> :ok end) do
    seen = :atomics.new(1, [])
    handler = "mapper-selection-#{System.unique_integer([:positive])}"
    test_pid = self()

    :ok =
      :telemetry.attach(
        handler,
        [:service_radar, :repo, :query],
        fn _event, _measurements, metadata, _config ->
          if test_pid in [self() | Process.get(:"$callers", [])] and matches.(metadata) and
               :atomics.add_get(seen, 1, 1) == 1 do
            on_first.()
          end
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)
    seen
  end

  @tag :integration
  @tag :mapper_seeds
  test "a selection is refused once the operator's list or an execution setting changes" do
    actor = SystemActor.system(:test)
    suffix = Ash.UUID.generate()
    partition = "example-#{suffix}"
    job = mapper_job_fixture("Stale #{suffix}", partition, :api, nil, ["192.0.2.21"], actor)

    job =
      Ash.update!(job, %{options: %{"seed_query" => partition_query(partition)}},
        action: :update,
        actor: actor
      )

    compile = fn selection ->
      MapperCompiler.compile(partition, "collector-#{suffix}",
        actor: actor,
        mapper_selection: selection
      )
    end

    select = fn job ->
      {:ok, selection} = MapperTargets.for_job(job, actor: actor)
      selection
    end

    before_seed = select.(job)
    assert {:ok, _} = compile.(before_seed)
    add_seed(job, "192.0.2.22", actor)
    assert {:error, :mapper_job_changed} = compile.(before_seed)

    {:ok, secret} = create_mapper_secret("snmp", "Example base #{suffix}", "example", actor)

    for change <- [
          %{interval: "45m"},
          %{options: Map.put(job.options, "recursive", "true")},
          %{discovery_type: :topology},
          %{concurrency: 3},
          %{timeout: "20s"},
          %{retries: 5},
          %{discovery_mode: :snmp},
          %{snmp_credential_secret_id: secret.id}
        ],
        reduce: job do
      job ->
        selection = select.(job)
        assert {:ok, _} = compile.(selection)
        changed = Ash.update!(job, change, action: :update, actor: actor)
        assert {:error, :mapper_job_changed} = compile.(selection)
        changed
    end

    job = Ash.get!(MapperJob, job.id, actor: actor)

    for {resource, secret, change} <- [
          {MapperUnifiController, %{api_key: "example-key"}, %{api_key: "example-new-key"}},
          {MapperMikrotikController, %{username: "example", password: "example-password"},
           %{username: "example-new"}}
        ] do
      selection = select.(job)
      attrs = %{mapper_job_id: job.id, name: "Example", base_url: "https://192.0.2.23"}

      controller =
        Ash.create!(resource, Map.merge(attrs, secret), action: :create, actor: actor)

      assert {:error, :mapper_job_changed} = MapperTargets.recheck(selection)

      selection = select.(job)
      assert :ok = MapperTargets.recheck(selection)
      refute inspect(selection, limit: :infinity) =~ "example-key"
      refute inspect(selection, limit: :infinity) =~ "example-password"
      Ash.update!(controller, change, action: :update, actor: actor)
      assert {:error, :mapper_job_changed} = MapperTargets.recheck(selection)
    end
  end

  @tag :integration
  @tag :mapper_seeds
  test "the run limit counts the distinct manual and matched addresses" do
    actor = SystemActor.system(:test)
    partition = "example-#{Ash.UUID.generate()}"
    device = seed_device(partition, "192.0.2.24", actor)
    job = %{id: nil, name: "Example", options: %{"seed_query" => partition_query(partition)}}

    repeated = List.duplicate(device.ip, 2_500) ++ List.duplicate("::ffff:#{device.ip}", 2_500)

    assert {:ok, %{seeds: ["192.0.2.24"]}} =
             MapperTargets.resolve_run(job, repeated, partition, actor: actor)
  end

  @tag :integration
  @tag :mapper_seeds
  test "manual seeds compile in the submitted order and never bring back a removed one" do
    actor = SystemActor.system(:test)
    partition = "example-#{Ash.UUID.generate()}"
    stored = ["192.0.2.31", "192.0.2.32", "192.0.2.33"]
    job = mapper_job_fixture("Submitted #{partition}", partition, :api, nil, stored, actor)

    submitted = ["192.0.2.33", "192.0.2.39", "192.0.2.31"]
    options = MapperTargets.put_seed_order(%{"recursive" => "true"}, submitted)
    Ash.update!(job, %{options: options}, action: :update, actor: actor)

    assert {:ok, config} = MapperCompiler.compile(partition, nil, actor: actor)
    compiled = compiled_job(config, job.name)
    assert compiled["seeds"] == ["192.0.2.33", "192.0.2.31", "192.0.2.32"]
    assert compiled["options"]["recursive"] == "true"
    refute Map.has_key?(compiled["options"], "seed_order")
  end

  @tag :integration
  @tag :mapper_seeds
  test "an alias invalidates jobs that hold its address by value or select it by query" do
    actor = SystemActor.system(:test)
    opts = [actor: actor, return_notifications?: true]

    confirm = fn partition, address ->
      device = seed_device(partition, "192.0.2.81", actor)

      {:ok, detected, _} =
        DeviceAliasState.create_detected(
          %{device_id: device.uid, partition: partition, alias_type: :ip, alias_value: address},
          opts
        )

      {:ok, _, notifications} =
        DeviceAliasState.record_sighting(detected, %{confirm_threshold: 1}, opts)

      notifications
    end

    cases = [
      {:snmp, ["2001:db8:5::1"], nil, "2001:0db8:5::1", :miss},
      {:snmp, ["192.0.2.82"], nil, "::ffff:c000:0252", :miss},
      {:snmp, [], &partition_query/1, "192.0.2.85", :miss},
      {:api, [], &partition_query/1, "192.0.2.84", {:ok, %{hash: "original"}}}
    ]

    for {mode, seeds, query, address, expected} <- cases do
      partition = "example-#{Ash.UUID.generate()}"
      job = mapper_job_fixture("Alias #{partition}", partition, mode, nil, seeds, actor)

      if query do
        options = %{"seed_query" => query.(partition)}
        Ash.update!(job, %{options: options}, action: :update, actor: actor)
      end

      on_exit(fn -> ConfigCache.invalidate_key(:mapper, partition, nil) end)
      assert_mapper_cache_effect(partition, confirm.(partition, address), expected)
    end
  end

  @tag :integration
  @tag :mapper_seeds
  test "a device is ambiguous when another device holds an equivalent address" do
    actor = SystemActor.system(:test)
    partition = "example-#{Ash.UUID.generate()}"
    v4 = seed_device(partition, "192.0.2.91", actor)
    v6 = seed_device(partition, "2001:db8:7::9", actor)
    other = seed_device(partition, "192.0.2.92", actor)
    seed_device(partition, "::ffff:c000:025b", actor)
    confirm_ip_alias(other, "2001:0db8:7::9", actor)
    malformed = seed_device(partition, nil, actor)

    assert %{num_rows: 1} =
             Repo.query!("UPDATE platform.ocsf_devices SET ip = $1 WHERE uid = $2", [
               "192.0.2.92:161",
               malformed.uid
             ])

    query = uid_query("devices", [v4, v6, other])
    assert {:ok, result} = MapperTargets.resolve(query, [], partition, actor: actor)

    assert result.seeds == [other.ip]
    assert result.skipped == %{ambiguous_ip: 2}
  end

  @tag :integration
  @tag :mapper_seeds
  test "an API-only run adds no SNMP credentials for its selected devices" do
    actor = SystemActor.system(:test)
    suffix = Ash.UUID.generate()
    partition = "example-#{suffix}"
    device = seed_device(partition, "192.0.2.61", actor)

    {:ok, secret} =
      create_mapper_secret("snmp", "Example override #{suffix}", "example-selected", actor)

    Ash.create!(
      DeviceSNMPCredential,
      %{device_id: device.uid, version: :v2c, credential_secret_id: secret.id},
      action: :create,
      actor: actor
    )

    snmp = mapper_job_fixture("SNMP #{suffix}", partition, :snmp, nil, ["192.0.2.62"], actor)
    api = mapper_job_fixture("API #{suffix}", partition, :api, nil, [], actor)
    options = %{"seed_query" => partition_query(partition)}

    targets = fn mode ->
      job =
        MapperJob
        |> Ash.get!(api.id, actor: actor)
        |> Ash.update!(%{discovery_mode: mode, options: options}, action: :update, actor: actor)

      assert {:ok, %{seeds: ["192.0.2.61"]} = selection} =
               MapperTargets.for_job(job, actor: actor)

      assert {:ok, config} =
               MapperCompiler.compile(partition, "collector-#{suffix}",
                 actor: actor,
                 mapper_selection: selection
               )

      Map.keys(compiled_job(config, snmp.name)["credentials"]["target_specific"])
    end

    assert targets.(:api) == []
    assert targets.(:snmp_api) == ["192.0.2.61"]
  end

  @tag :integration
  @tag :mapper_seeds
  test "rewriting unchanged rows does not reorder the compiled configuration" do
    actor = SystemActor.system(:test)
    suffix = Ash.UUID.generate()
    partition = "example-#{suffix}"
    seeds = ["192.0.2.33", "192.0.2.31", "192.0.2.32"]

    controllers = [
      {MapperUnifiController, %{api_key: "example-key"}},
      {MapperMikrotikController, %{username: "example-reader", password: "example-password"}}
    ]

    job_ids =
      for n <- 1..3 do
        job = mapper_job_fixture("Order #{n} #{suffix}", partition, :api, nil, seeds, actor)

        for {resource, login} <- controllers, name <- ["b-#{n}", "a-#{n}", "c-#{n}"] do
          attrs = %{mapper_job_id: job.id, name: name, base_url: "https://#{name}.example.com"}
          Ash.create!(resource, Map.merge(attrs, login), action: :create, actor: actor)
        end

        Ecto.UUID.dump!(job.id)
      end

    compile = fn ->
      {:ok, config} = MapperCompiler.compile(partition, "collector-#{suffix}", actor: actor)
      config
    end

    before = compile.()
    assert hd(before["scheduled_jobs"])["seeds"] == seeds

    # A rewritten row moves to the end of an unsorted read.
    for {table, key} <- [
          {"mapper_jobs", "id"},
          {"mapper_job_seeds", "mapper_job_id"},
          {"mapper_unifi_controllers", "mapper_job_id"},
          {"mapper_mikrotik_controllers", "mapper_job_id"}
        ] do
      assert %{num_rows: 1} =
               Repo.query!(
                 """
                 UPDATE platform.#{table} SET updated_at = updated_at
                 WHERE id = (SELECT id FROM platform.#{table} WHERE #{key} = ANY($1) LIMIT 1)
                 """,
                 [job_ids]
               )
    end

    assert compile.() == before
  end

  defp add_seed(job, seed, actor) do
    Ash.create!(MapperSeed, %{mapper_job_id: job.id, seed: seed}, action: :create, actor: actor)
  end

  @tag :integration
  @tag :mapper_seeds
  test "a page failure never returns a manual-only or partial selection" do
    actor = SystemActor.system(:test)
    partition = "example-#{Ash.UUID.generate()}"
    device = seed_device(partition, "192.0.2.11", actor)
    query = ~s(in:agents host:"#{partition}")

    Repo.query!(
      """
      INSERT INTO platform.ocsf_agents (uid, host, device_uid, status)
      SELECT $1 || '-' || lpad(n::text, 4, '0'), $1, $2, 'connected'
      FROM generate_series(1, 1001) n
      """,
      [partition, device.uid]
    )

    job =
      Ash.create!(
        MapperJob,
        %{name: "Example #{partition}", partition: partition, options: %{"seed_query" => query}},
        action: :create,
        actor: actor
      )

    add_seed(job, "192.0.2.13", actor)

    assert {:ok, %{seeds: ["192.0.2.13", "192.0.2.11"], matched: 1_001}} =
             MapperTargets.for_job(job, actor: actor)

    on_query(&(&1.query =~ ~s("ocsf_devices" AS)), fn ->
      Repo.query!("ALTER TABLE platform.ocsf_agents RENAME TO _ocsf_agents_hidden")
    end)

    assert {:error, {:seed_selection, message}} = MapperRun.dispatch(job, actor: actor)
    assert message =~ "complete SRQL selection"
    Repo.query!("ALTER TABLE platform._ocsf_agents_hidden RENAME TO ocsf_agents")

    Repo.query!("UPDATE platform.ocsf_agents SET host = NULL WHERE host = $1", [partition])
    assert {:ok, %{seeds: []}} = MapperTargets.resolve(query, [], partition, actor: actor)

    assert {:ok, %{seeds: ["192.0.2.13"], matched: 0}} =
             MapperTargets.for_job(job, actor: actor)
  end

  @tag :integration
  @tag :mapper_seeds
  test "excludes ambiguous, deleted, out-of-partition and non-unicast devices" do
    actor = SystemActor.system(:test)
    partition = "example-#{Ash.UUID.generate()}"
    a = seed_device(partition, "192.0.2.71", actor)
    b = seed_device(partition, "192.0.2.72", actor)
    other = seed_device("#{partition}-other", "192.0.2.73", actor)
    ambiguous = seed_device(partition, "192.0.2.74", actor)
    confirm_ip_alias(a, ambiguous.ip, actor)
    no_ip = seed_device(partition, nil, actor)
    multicast = seed_device(partition, "224.0.0.17", actor)
    deleted = seed_device(partition, "192.0.2.76", actor)
    Ash.update!(deleted, %{deleted_reason: "example"}, action: :soft_delete, actor: actor)
    query = uid_query("devices", [a, b, other, ambiguous, no_ip, multicast, deleted])

    assert {:ok, preview} =
             MapperTargets.resolve(query, ["example.org", a.ip], partition, actor: actor)

    assert preview.seeds == ["example.org", a.ip, b.ip]
    assert preview.matched == 7
    assert preview.duplicates == 1

    assert preview.skipped == %{
             missing_device: 1,
             other_partition: 1,
             unusable_ip: 2,
             ambiguous_ip: 1
           }
  end

  @tag :integration
  @tag :mapper_seeds
  test "a large selection of conflicting addresses still runs its manual seeds" do
    actor = SystemActor.system(:test)
    partition = "example-#{Ash.UUID.generate()}"
    other = seed_device(partition, "192.0.2.75", actor)

    # 2,000 addresses of 39 bytes exceed the 64 KiB seed limit, so counting them would refuse the run.
    address = "'2001:0db8:0001:0002:0003:0004:0005:' || lpad(to_hex(n), 4, '0')"

    hostname = "#{partition}.example.com"

    Repo.query!(
      """
      INSERT INTO platform.ocsf_devices (uid, partition, hostname, ip)
      SELECT 'sr:' || gen_random_uuid(), $1, $2, #{address} FROM generate_series(1, 2000) n
      """,
      [partition, hostname]
    )

    Repo.query!(
      """
      INSERT INTO platform.device_alias_states
        (device_id, partition, alias_type, alias_value, state, first_seen_at, last_seen_at)
      SELECT $1, $2, 'ip', #{address}, 'confirmed', now(), now() FROM generate_series(1, 2000) n
      """,
      [other.uid, partition]
    )

    query = ~s(in:devices hostname:"#{hostname}")
    job = %{id: nil, name: "Example", options: %{"seed_query" => query}}

    assert {:ok, result} =
             MapperTargets.resolve_run(job, ["192.0.2.13"], partition, actor: actor)

    assert %{seeds: ["192.0.2.13"], devices: [], matched: 2_000} = result
    assert %{manual: 1, duplicates: 0} = result
    assert result.skipped == %{ambiguous_ip: 2_000}
  end

  @tag :integration
  @tag :mapper_seeds
  test "agent identity changes never turn the transport address into a discovery target" do
    actor = SystemActor.system(:test)
    suffix = Ash.UUID.generate()
    partition = "example-#{suffix}"
    device = seed_device(partition, "192.0.2.42", actor)

    register = fn uid, host ->
      Ash.create!(
        Agent,
        %{
          uid: "#{uid}-#{suffix}",
          ip: "198.51.100.15",
          device_uid: host,
          metadata: %{"partition_id" => partition}
        },
        action: :register,
        actor: actor
      )
    end

    old = register.("old", device.uid)
    current = register.("new", device.uid)
    second = register.("second", device.uid)
    unlinked = register.("nohost", nil)
    removed = register.("removed", device.uid)
    Ash.update!(old, %{superseded_by: current.uid}, action: :supersede, actor: actor)
    query = uid_query("agents", [old, current, second, unlinked, removed])

    on_query(&srql_page?(&1, "ocsf_agents"), fn ->
      Repo.query!("DELETE FROM platform.ocsf_agents WHERE uid = $1", [removed.uid])
    end)

    assert {:ok, result} = MapperTargets.resolve(query, [], partition, actor: actor)

    assert result.seeds == [device.ip]
    assert %{matched: 5, duplicates: 1} = result
    assert result.skipped == %{superseded: 1, unlinked: 1, missing_agent: 1}
  end

  @tag :integration
  @tag :mapper_seeds
  test "an inactive device is never selected, by its own query or through a connected agent" do
    actor = SystemActor.system(:test)
    suffix = Ash.UUID.generate()
    partition = "example-#{suffix}"
    active = seed_device(partition, "192.0.2.43", actor)
    inactive = seed_device(partition, "192.0.2.44", actor)

    {:ok, secret} =
      create_mapper_secret("snmp", "Example override #{suffix}", "example-selected", actor)

    for device <- [active, inactive] do
      Ash.create!(
        DeviceSNMPCredential,
        %{device_id: device.uid, version: :v2c, credential_secret_id: secret.id},
        action: :create,
        actor: actor
      )

      Ash.create!(
        Agent,
        %{
          uid: "reporter-#{device.ip}-#{suffix}",
          host: partition,
          device_uid: device.uid,
          metadata: %{"partition_id" => partition}
        },
        action: :register_connected,
        actor: actor
      )
    end

    queries = [
      partition_query(partition) <> " include_inactive:true",
      ~s(in:agents host:"#{partition}" status:connected)
    ]

    both = Enum.sort([active.ip, inactive.ip])

    for query <- queries do
      assert {:ok, result} = MapperTargets.resolve(query, [], partition, actor: actor)
      assert Enum.sort(result.seeds) == both
      assert result.skipped == %{}
    end

    Device.mark_inactive!(inactive, actor: actor)

    for query <- queries do
      assert {:ok, result} = MapperTargets.resolve(query, [], partition, actor: actor)
      assert %{seeds: [seed], matched: 2, skipped: %{inactive_device: 1}} = result
      assert seed == active.ip

      assert {:ok, %{seeds: seeds}} =
               MapperTargets.resolve(query, [inactive.ip], partition, actor: actor)

      assert seeds == [inactive.ip, active.ip]

      job =
        Ash.create!(
          MapperJob,
          %{
            name: "Example #{Ash.UUID.generate()}",
            partition: partition,
            discovery_mode: :snmp,
            options: %{"seed_query" => query}
          },
          action: :create,
          actor: actor
        )

      assert {:ok, config} =
               MapperCompiler.compile(partition, "collector-#{suffix}", actor: actor)

      targets = compiled_job(config, job.name)["credentials"]["target_specific"]
      assert Map.keys(targets) == [active.ip]

      retired = Device.mark_inactive!(active, actor: actor)
      assert {:error, {:seed_selection, message}} = MapperRun.dispatch(job, actor: actor)
      assert message =~ "No eligible seed targets"
      Device.mark_active!(retired, actor: actor)
    end
  end

  @tag :integration
  @tag :mapper_seeds
  test "a broadcast address of the device's own subnet is never selected" do
    actor = SystemActor.system(:test)
    partition = "example-#{Ash.UUID.generate()}"
    broadcast = seed_device(partition, "192.0.2.255", actor)
    virtual_broadcast = seed_device(partition, "198.51.100.127", actor)
    point_to_point = seed_device(partition, "192.0.2.3", actor)
    wide_host = seed_device(partition, "198.18.0.255", actor)
    unknown_subnet = seed_device(partition, "203.0.113.255", actor)

    for {device, cidr} <- [
          {broadcast, "192.0.2.1/24"},
          {point_to_point, "192.0.2.3/31"},
          {wide_host, "198.18.0.255/15"}
        ] do
      Repo.query!(
        """
        INSERT INTO platform.discovered_interfaces
          (timestamp, device_id, interface_uid, if_name, ip_addresses, metadata, created_at)
        VALUES
          (timezone('utc', now()), $1, 'ifindex:1', 'eth0', ARRAY[]::text[],
           jsonb_build_object('ip_cidrs', $2::text), timezone('utc', now()))
        """,
        [device.uid, cidr]
      )
    end

    Repo.query!(
      """
      WITH host AS (
        INSERT INTO platform.virtualization_hosts (id, provider, provider_ref, device_uid, name)
        VALUES (gen_random_uuid(), 'synthetic', 'synthetic:host:' || $1, $1, 'example-node')
        RETURNING id
      )
      INSERT INTO platform.virtualization_network_interfaces
        (id, provider, provider_ref, host_id, device_uid, name, cidr)
      SELECT gen_random_uuid(), 'synthetic', 'synthetic:vnic:' || $1, host.id, $1, 'vmbr0',
             '198.51.100.1/25'
      FROM host
      """,
      [virtual_broadcast.uid]
    )

    hosts = [point_to_point, wide_host, unknown_subnet]

    for device <- [broadcast, virtual_broadcast | hosts] do
      Ash.create!(
        Agent,
        %{
          uid: "reporter-#{device.uid}",
          host: partition,
          device_uid: device.uid,
          metadata: %{"partition_id" => partition}
        },
        action: :register_connected,
        actor: actor
      )
    end

    queries = [partition_query(partition), ~s(in:agents host:"#{partition}")]

    for query <- queries do
      assert {:ok, result} =
               MapperTargets.resolve(query, [broadcast.ip], partition, actor: actor)

      assert [manual | selected] = result.seeds
      assert manual == broadcast.ip
      assert Enum.sort(selected) == hosts |> Enum.map(& &1.ip) |> Enum.sort()
      assert %{matched: 5, duplicates: 0, skipped: %{unusable_ip: 2}} = result
    end

    Repo.query!("ALTER TABLE platform.discovered_interfaces RENAME TO _interfaces_hidden")

    for query <- queries do
      assert {:error, _} = MapperTargets.resolve(query, ["192.0.2.13"], partition, actor: actor)
    end

    assert AliasPolicy.known_cidrs_by_device_ids([broadcast.uid, virtual_broadcast.uid]) ==
             %{virtual_broadcast.uid => ["198.51.100.1/25"]}
  end

  defp seed_device(partition, ip, actor) do
    now = DateTime.utc_now()

    Ash.create!(
      Device,
      %{
        uid: "sr:" <> Ash.UUID.generate(),
        partition: partition,
        ip: ip,
        hostname: "edge-#{Ash.UUID.generate()}.example.com",
        type_id: 10,
        created_time: now,
        modified_time: now
      },
      action: :create,
      actor: actor
    )
  end

  defp assert_mapper_cache_effect(partition, notifications, expected) do
    ConfigCache.put(:mapper, partition, nil, %{hash: "original"})

    for notification <- notifications do
      assert {:ok, _} = DependencyDispatcher.dispatch(notification)
    end

    assert ConfigCache.get(:mapper, partition) == expected
  end

  defp confirm_ip_alias(device, ip, actor) do
    {:ok, detected} =
      DeviceAliasState.create_detected(
        %{
          device_id: device.uid,
          partition: device.partition,
          alias_type: :ip,
          alias_value: ip,
          metadata: %{}
        },
        actor: actor
      )

    {:ok, confirmed} =
      DeviceAliasState.record_sighting(detected, %{confirm_threshold: 1}, actor: actor)

    confirmed
  end

  defp with_hidden_table(table, fun) do
    Repo.query!("ALTER TABLE platform.#{table} RENAME TO _#{table}_hidden")

    try do
      fun.()
    after
      Repo.query!("ALTER TABLE platform._#{table}_hidden RENAME TO #{table}")
    end
  end

  defp create_mapper_collector(suffix, actor) do
    hostname = "collector-#{suffix}.example.com"

    device =
      Device
      |> Ash.Changeset.for_create(
        :create,
        %{
          uid: "sr:" <> Ash.UUID.generate(),
          hostname: hostname,
          ip: "192.0.2.10",
          type_id: 10,
          created_time: DateTime.utc_now(),
          modified_time: DateTime.utc_now()
        },
        actor: actor
      )
      |> Ash.create!(actor: actor)

    SNMPProfile
    |> Ash.Changeset.for_create(
      :create,
      %{
        name: "Example collector profile #{suffix}",
        enabled: true,
        target_query: ~s(in:devices hostname:"#{hostname}"),
        community: "example-fallback"
      },
      actor: actor
    )
    |> Ash.create!(actor: actor)

    device
  end

  defp create_proxmox_secret(unique_id, actor) do
    NetworkCredentialSecret
    |> Ash.Changeset.for_create(
      :create,
      %{
        name: "PVE Token #{unique_id}",
        provider: "proxmox",
        credential_kind: :api_token,
        username: "root@pam!serviceradar",
        secret_payload: "token-secret",
        metadata: %{"secret_payload_format" => "proxmox_api_token.v1"}
      },
      actor: actor
    )
    |> Ash.create(actor: actor)
  end

  defp create_mapper_secret(provider, name, secret_payload, actor) do
    NetworkCredentialSecret
    |> Ash.Changeset.for_create(
      :create,
      %{
        name: name,
        provider: provider,
        credential_kind: :opaque,
        secret_payload: secret_payload
      },
      actor: actor
    )
    |> Ash.create(actor: actor)
  end

  defp create_external_mapper_secret(provider, name, external_secret_ref, stub_value, actor) do
    NetworkCredentialSecret
    |> Ash.Changeset.for_create(
      :create,
      %{
        name: name,
        provider: provider,
        credential_kind: :opaque,
        source_type: :external_reference,
        external_secret_ref: external_secret_ref,
        metadata: %{"stub_secret_value" => stub_value},
        resolution_location: :agent
      },
      actor: actor
    )
    |> Ash.create(actor: actor)
  end

  defp mapper_job_fixture(name, partition, mode, secret_id, seeds, actor) do
    job =
      MapperJob
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: name,
          partition: partition,
          discovery_mode: mode,
          discovery_type: :full,
          snmp_credential_secret_id: secret_id
        },
        actor: actor
      )
      |> Ash.create!(actor: actor)

    for seed <- seeds do
      MapperSeed
      |> Ash.Changeset.for_create(:create, %{mapper_job_id: job.id, seed: seed}, actor: actor)
      |> Ash.create!(actor: actor)
    end

    job
  end

  defp default_profile_fixture(name, community, actor) do
    SNMPProfile
    |> Ash.Changeset.for_create(
      :create,
      %{name: name, enabled: true, version: :v2c, community: community},
      actor: actor
    )
    |> Ash.create!(actor: actor)
    |> Ash.Changeset.for_update(:set_as_default, %{}, actor: actor)
    |> Ash.update!(actor: actor)
  end

  defp base_communities(partition, agent_id, jobs, actor) do
    {:ok, config} = MapperCompiler.compile(partition, agent_id, actor: actor)
    Enum.map(jobs, &compiled_job(config, &1.name)["credentials"]["community"])
  end

  defp compiled_job(config, job_name) do
    Enum.find(config["scheduled_jobs"], fn scheduled_job ->
      scheduled_job["name"] == job_name
    end)
  end
end
