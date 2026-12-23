defmodule ServiceRadar.Credentials.PluginAssignmentMaterializerTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Credentials.PluginAssignmentMaterializer
  alias ServiceRadar.Credentials.PluginCredentialRuleReconcileWorker
  alias ServiceRadar.TestSupport.CredentialIntegrationFixtures

  defmodule FakeReconciler do
    @moduledoc false

    def reconcile(policy, input_defs, opts) do
      send(opts[:test_pid], {:reconcile, policy, input_defs, opts})

      {:ok,
       Keyword.get(opts, :reconcile_result, %{
         resolved_inputs: 1,
         desired_assignments: 2,
         upserted: 1,
         unchanged: 1,
         disabled: 0
       })}
    end
  end

  defmodule FleetFixture do
    @moduledoc false

    def resolve([input], opts), do: {:ok, [Map.put(input, :rows, Keyword.fetch!(opts, :rows))]}

    def list_policy_assignments(_policy_id, _actor, _opts), do: {:ok, []}

    def create_assignment(spec, _actor) do
      send(self(), {:created, spec})
      {:ok, spec}
    end
  end

  test "materializes an arbitrary package-declared provider without a core registry" do
    updated_at = ~U[2026-05-06 19:30:00Z]

    rule =
      credential_rule(%{
        updated_at: updated_at,
        metadata: %{
          "timeout_ms" => 45_000,
          "interval_seconds" => 600,
          "timeout_seconds" => 45,
          "chunk_size" => 25,
          "credential_broker_ttl_seconds" => 45
        }
      })

    assert {:ok, summary} = materialize([rule])

    assert summary == %{
             rules: 1,
             resolved_inputs: 1,
             desired_assignments: 2,
             upserted: 1,
             unchanged: 1,
             disabled: 0,
             skips: %{}
           }

    assert_receive {:reconcile, policy, input_defs, opts}
    assert policy.policy_id == "network-credential-rule:rule-1:device_inventory"
    assert policy.policy_version == DateTime.to_unix(updated_at, :second)
    assert policy.plugin_package_id == "pkg-example"
    assert policy.interval_seconds == 600
    assert policy.timeout_seconds == 45
    assert opts[:chunk_size] == 25
    assert opts[:target_agent_uid] == "agent-a"
    assert opts[:single_assignment] == false
    # Stale-row retraction is per agent: a policy id is shared by every agent a
    # rule covers, so a wider scope would disable other agents' assignments.
    assert opts[:agent_scope] == ["agent-a"]

    assert input_defs == [
             %{name: "targets", entity: "devices", query: "in:devices vendor:Example"}
           ]

    assert %{
             "credential_broker" => %{
               "credential_secret_ref" => ref,
               "credential_rule_id" => "rule-1",
               "grant_type" => "example_api",
               "consumer" => %{
                 "kind" => "plugin",
                 "id" => "example-network-inventory",
                 "purpose" => "device_inventory"
               },
               "target" => %{"agent_id" => "agent-a"},
               "resolution_location" => "agent",
               "ttl_seconds" => 45,
               "inject" => %{
                 "type" => "http_header",
                 "name" => "Authorization",
                 "scheme" => "Bearer"
               },
               "allow" => %{
                 "methods" => ["GET"],
                 "paths" => ["/api/devices"],
                 "ports" => [443]
               }
             },
             "credential_secret_ref" => ref,
             "credential_rule_id" => "rule-1",
             "timeout_ms" => 45_000
           } = policy.params_template

    assert ref == "credentialref:network-credential-secret:018f3f56-1111-7222-8333-123456789abc"

    # The template carries scope only: the grant is issued when the credential
    # is delivered or resolved, never by the reconcile.
    refute Map.has_key?(policy.params_template["credential_broker"], "grant_id")
    refute Map.has_key?(policy.params_template["credential_broker"], "expires_at")
  end

  # An agent that resolves by binding never sees the issued grant: it caches
  # material only as far as this scope allows.
  test "the template scope carries the cache policy of its consumer and secret" do
    no_cache = %{cache_policy: :no_cache, cache_ttl_seconds: nil}
    short = %{cache_policy: :memory_ttl, cache_ttl_seconds: 30}
    long = %{cache_policy: :memory_ttl, cache_ttl_seconds: 3_600}
    encrypted = %{cache_policy: :encrypted_ttl, cache_ttl_seconds: 60}

    cases = [
      # The agent host injects a Proxmox credential, so it caches by default,
      # bounded by the grant's TTL, the secret's TTL and 300 seconds.
      {"proxmox-inventory", no_cache, 45, 45},
      {"proxmox-inventory", short, 120, 30},
      {"proxmox-inventory", nil, 900, 300},
      # Every other consumer caches only when its secret allows memory caching.
      {"example-network-inventory", short, 120, 30},
      {"example-network-inventory", long, 900, 300},
      {"example-network-inventory", no_cache, 120, nil},
      {"example-network-inventory", encrypted, 120, nil}
    ]

    for {plugin_id, secret, grant_ttl, expected_ttl} <- cases do
      rule =
        credential_rule(%{
          secret: secret,
          metadata: %{"credential_broker_ttl_seconds" => grant_ttl}
        })

      profile = CredentialIntegrationFixtures.target_policy_profile(plugin_id: plugin_id)
      assert {:ok, _summary} = materialize([rule], profile: profile)
      assert_receive {:reconcile, policy, _input_defs, _opts}

      cache = policy.params_template["credential_broker"]["cache"]
      label = inspect({plugin_id, secret, grant_ttl})

      case expected_ttl do
        nil -> assert cache == nil, label
        ttl -> assert cache == %{"mode" => "memory_ttl", "ttl_seconds" => ttl}, label
      end
    end
  end

  test "renders public credential metadata only when the manifest requests it" do
    rule =
      credential_rule(%{
        auth_method: "username_password",
        purpose: "configuration_read",
        metadata: %{"purposes" => ["configuration_read"]}
      })

    resolver = fn _secret_id, _actor -> {:ok, "operator"} end

    assert {:ok, _summary} =
             materialize([rule], purpose: "configuration_read", username_resolver: resolver)

    assert_receive {:reconcile, policy, _input_defs, _opts}
    assert policy.params_template["username"] == "operator"
    assert policy.params_template["password_secret_ref"] =~ "credentialref:"
    assert policy.params_template["credential_broker"]["resolution_location"] == "control_plane"
  end

  test "a rule whose targets resolved empty is reported as targets_unresolved" do
    held = %{
      resolved_inputs: 1,
      desired_assignments: 0,
      upserted: 0,
      unchanged: 0,
      disabled: 0,
      held: 2,
      hold_reason: :targets_unresolved
    }

    assert {:ok, summary} = materialize([credential_rule(%{})], reconcile_result: held)

    assert summary.skips == %{targets_unresolved: 1}
    assert summary.disabled == 0
  end

  test "manifest transport constraints fail closed before materialization" do
    rule = credential_rule(%{tls_policy: :skip_verify})

    assert {:ok, summary} = materialize([rule])
    assert summary.rules == 1
    assert summary.skips == %{credential_tls_policy_not_allowed: 1}
    refute_receive {:reconcile, _policy, _inputs, _opts}
  end

  test "priority and agent scope select one authoritative rule" do
    rules = [
      credential_rule(%{id: "winner", priority: 10}),
      credential_rule(%{id: "lower", priority: 50}),
      credential_rule(%{
        id: "disabled",
        enabled: false,
        target_query: "in:devices disabled:true"
      }),
      credential_rule(%{
        id: "other-agent",
        scope_value: "agent-b",
        target_query: "in:devices other:true"
      })
    ]

    assert {:ok, %{rules: 1}} = materialize(rules)

    assert_receive {:reconcile, %{policy_id: "network-credential-rule:winner:device_inventory"},
                    _, _}

    refute_receive {:reconcile, _, _, _}
  end

  test "equal-priority rules for the same query fail closed" do
    rules = [credential_rule(%{id: "one"}), credential_rule(%{id: "two"})]

    assert {:error, {:equal_priority_credential_rule_conflict, "in:devices vendor:Example", 100}} =
             materialize(rules)

    refute_receive {:reconcile, _, _, _}
  end

  test "a single-cardinality consumer is delivered as one assignment regardless of chunk_size" do
    # The manifest, not the rule, decides this: a consumer whose run covers a
    # whole instance would otherwise run once per chunk against the same
    # endpoint, and rule metadata must not be able to reintroduce that.
    rule = credential_rule(%{metadata: %{"chunk_size" => 25}})

    assert {:ok, _summary} = materialize([rule], profile: single_cardinality_profile())

    assert_receive {:reconcile, _policy, _input_defs, opts}
    assert opts[:single_assignment] == true
    assert opts[:chunk_size] == 25
  end

  test "a single-cardinality rule is delivered only to the agent its scope names" do
    # `single` means one run covers the whole instance, and this reconcile runs
    # once per agent. A gateway scope is in scope for every agent under the
    # gateway, so without the owner check the same instance is synced once per
    # agent -- each run emitting another complete snapshot under one
    # source_instance. Chunk collapsing does not help: those are separate
    # (rule, agent) pairs, and per-agent retraction leaves every one enabled.
    rule = credential_rule(%{scope_type: :gateway, scope_value: "gateway-1"})

    assert {:ok, summary} = materialize([rule], profile: single_cardinality_profile())

    assert summary.skips == %{single_target_rule_not_agent_scoped: 1}
    assert summary.desired_assignments == 0
    refute_receive {:reconcile, _policy, _input_defs, _opts}
  end

  test "a per_target rule still fans out across the agents its scope covers" do
    rule = credential_rule(%{scope_type: :gateway, scope_value: "gateway-1"})

    assert {:ok, summary} = materialize([rule], connected_agents: [])

    assert summary.skips == %{}
    assert_receive {:reconcile, _policy, _input_defs, opts}
    assert opts[:target_agent_uid] == "agent-a"
    assert opts[:paginated_targets] == false
    assert opts[:chunk_size] == 100
  end

  test "a package declaring get_target_page enables paginated targets and elevates default chunk size" do
    rule = credential_rule(%{})

    paginated_package = %{
      id: "pkg-axis-paginated",
      approved_capabilities: [
        "get_config",
        "get_target_page",
        "http_request_batch",
        "submit_result"
      ],
      manifest: %{"capabilities" => ["get_config", "get_target_page", "submit_result"]}
    }

    assert {:ok, _summary} = materialize([rule], plugin_package: paginated_package)

    assert_receive {:reconcile, _policy, _input_defs, opts}
    assert opts[:paginated_targets] == true
    assert opts[:paginated_chunk_size] == 5_000
    assert opts[:chunk_size] == 100
    assert opts[:target_agent_uid] == "agent-a"
  end

  test "scheduled reconciliation delivers one paginated shard per recording subnet" do
    agents = [
      %{uid: "agent-a", metadata: %{"recording_subnets" => ["192.0.2.0/24"]}},
      %{uid: "agent-b", metadata: %{"recording_subnets" => ["198.51.100.0/24"]}}
    ]

    # Each subnet exceeds the legacy 100-item chunk size.
    rows =
      for prefix <- ["192.0.2", "198.51.100"], n <- 1..101 do
        %{"uid" => "sr:device:#{prefix}:#{n}", "ip" => "#{prefix}.#{n}"}
      end

    assert %{failed_agents: 0, upserted: 2} =
             PluginCredentialRuleReconcileWorker.reconcile_agents(agents,
               integration_catalog: [profile()],
               rules: [credential_rule(%{scope_type: :partition, scope_value: "site-west"})],
               plugin_package: %{
                 id: "pkg-example",
                 approved_capabilities: ["get_target_page"],
                 manifest: %{"capabilities" => ["get_target_page"]}
               },
               partition_resolver: partition_resolver(),
               paginated_agent?: fn _uid -> {:ok, true} end,
               resolver: FleetFixture,
               rows: rows,
               store: FleetFixture
             )

    for {uid, prefix} <- [{"agent-a", "192.0.2"}, {"agent-b", "198.51.100"}] do
      assert_receive {:created, %{agent_uid: ^uid, params: params, metadata: metadata}}
      assert metadata["target_delivery"] == "paginated"
      [%{"items" => items}] = params["inputs"]
      expected = for n <- 1..101, do: "#{prefix}.#{n}"
      assert Enum.sort(Enum.map(items, & &1["ip"])) == Enum.sort(expected)
    end
  end

  test "a partition-scoped rule derives its sharding pool from connected agents in that partition" do
    rule = credential_rule(%{scope_type: :partition, scope_value: "site-west"})

    connected_agents = [
      %{uid: "agent-a", metadata: %{"recording_subnets" => ["192.0.2.0/24"]}},
      %{uid: "agent-b", metadata: %{"recording_subnets" => ["198.51.100.0/24"]}},
      %{uid: "agent-other-partition", metadata: %{"recording_subnets" => ["203.0.113.0/24"]}}
    ]

    assert {:ok, _summary} =
             materialize([rule],
               connected_agents: connected_agents,
               partition_resolver: partition_resolver()
             )

    assert_receive {:reconcile, _policy, _input_defs, opts}
    assert Enum.map(opts[:eligible_agents], & &1.uid) == ["agent-a", "agent-b"]
    assert opts[:restrict_agent_uid] == "agent-a"
    refute Keyword.has_key?(opts, :target_agent_uid)
  end

  test "an agent whose higher-priority rule wins the same query is left out of the pool" do
    partition_rule = credential_rule(%{scope_type: :partition, scope_value: "site-west"})

    agent_b_rule =
      credential_rule(%{
        id: "rule-agent-b",
        priority: 10,
        scope_type: :agent,
        scope_value: "agent-b"
      })

    connected_agents = [%{uid: "agent-a"}, %{uid: "agent-b"}, %{uid: "agent-c"}]

    assert {:ok, _summary} =
             materialize([partition_rule, agent_b_rule],
               connected_agents: connected_agents,
               partition_resolver: fn _uid -> {:ok, "site-west"} end
             )

    assert_receive {:reconcile, policy, _input_defs, opts}
    assert policy.policy_id == "network-credential-rule:rule-1:device_inventory"
    assert Enum.map(opts[:eligible_agents], & &1.uid) == ["agent-a", "agent-c"]
    refute_receive {:reconcile, _policy, _input_defs, _opts}
  end

  test "an unreadable partition registry fails the reconcile instead of collapsing the pool" do
    rule = credential_rule(%{scope_type: :partition, scope_value: "site-west"})

    assert {:error, :registry_unavailable} =
             materialize([rule],
               connected_agents: [%{uid: "agent-a"}, %{uid: "agent-b"}],
               partition_resolver: fn _uid -> {:error, :registry_unavailable} end
             )

    refute_receive {:reconcile, _policy, _input_defs, _opts}
  end

  test "a partition rule with no other connected agent in scope keeps the whole target set" do
    rule = credential_rule(%{scope_type: :partition, scope_value: "site-west"})

    assert {:ok, _summary} =
             materialize([rule],
               connected_agents: [%{uid: "agent-a"}, %{uid: "agent-other-partition"}],
               partition_resolver: partition_resolver()
             )

    assert_receive {:reconcile, _policy, _input_defs, opts}
    assert opts[:target_agent_uid] == "agent-a"
    refute Keyword.has_key?(opts, :eligible_agents)
  end

  test "a gateway-scoped rule derives its sharding pool from Agent structs matching gateway_id" do
    rule = credential_rule(%{scope_type: :gateway, scope_value: "gw-1"})

    connected_agents = [
      struct(ServiceRadar.Infrastructure.Agent, uid: "agent-a", gateway_id: "gw-1"),
      struct(ServiceRadar.Infrastructure.Agent, uid: "agent-b", gateway_id: "gw-1"),
      struct(ServiceRadar.Infrastructure.Agent, uid: "agent-c", gateway_id: "gw-2")
    ]

    assert {:ok, _summary} =
             materialize([rule],
               connected_agents: connected_agents,
               partition_resolver: partition_resolver()
             )

    assert_receive {:reconcile, _policy, _input_defs, opts}
    assert Enum.map(opts[:eligible_agents], & &1.uid) == ["agent-a", "agent-b"]
    assert opts[:restrict_agent_uid] == "agent-a"
    refute Keyword.has_key?(opts, :target_agent_uid)
  end

  test "a gateway-scoped rule leaves out a connected agent without a live control session" do
    rule = credential_rule(%{scope_type: :gateway, scope_value: "gw-1"})

    connected_agents = [
      struct(ServiceRadar.Infrastructure.Agent, uid: "agent-a", gateway_id: "gw-1"),
      struct(ServiceRadar.Infrastructure.Agent, uid: "agent-b", gateway_id: "gw-1"),
      struct(ServiceRadar.Infrastructure.Agent, uid: "agent-offline", gateway_id: "gw-1")
    ]

    sessions = %{"agent-a" => "site-west", "agent-b" => "site-west"}

    assert {:ok, _summary} =
             materialize([rule],
               connected_agents: connected_agents,
               partition_resolver: fn uid -> {:ok, Map.get(sessions, uid)} end
             )

    assert_receive {:reconcile, _policy, _input_defs, opts}
    assert Enum.map(opts[:eligible_agents], & &1.uid) == ["agent-a", "agent-b"]
  end

  # Enters through reconcile_provider_for_agent/4, the function the reconcile
  # worker reaches through reconcile_all_for_agent/2. Injected rules are
  # filtered by provider and purpose exactly as the loaded path is.
  defp materialize(rules, opts \\ []) do
    {profile, opts} = Keyword.pop(opts, :profile, profile())
    {purpose, opts} = Keyword.pop(opts, :purpose, "device_inventory")

    PluginAssignmentMaterializer.reconcile_provider_for_agent(
      profile,
      "agent-a",
      purpose,
      Keyword.merge(
        [
          rules: rules,
          plugin_package: %{id: "pkg-example"},
          reconciler: FakeReconciler,
          test_pid: self()
        ],
        opts
      )
    )
  end

  defp credential_rule(attrs) do
    Map.merge(
      %{
        id: "rule-1",
        secret_id: "018f3f56-1111-7222-8333-123456789abc",
        enabled: true,
        priority: 100,
        provider: "example-network",
        auth_method: "api_token",
        purpose: "device_inventory",
        target_query: "in:devices vendor:Example",
        tls_policy: :verify,
        ssh_host_key_policy: :known_hosts,
        scope_type: :agent,
        scope_value: "agent-a",
        metadata: %{}
      },
      attrs
    )
  end

  defp partition_resolver do
    partitions = %{"agent-a" => "site-west", "agent-b" => "site-west"}
    fn uid -> {:ok, Map.get(partitions, uid, "site-east")} end
  end

  defp profile, do: CredentialIntegrationFixtures.target_policy_profile()

  defp single_cardinality_profile do
    profile = profile()

    consumers =
      Enum.map(
        profile["provisioning"]["consumers"],
        &Map.put(&1, "target_cardinality", "single")
      )

    put_in(profile, ["provisioning", "consumers"], consumers)
  end

  defp consolidated_profile do
    profile = profile()

    consumers =
      Enum.map(
        profile["provisioning"]["consumers"],
        &Map.put(&1, "consolidate_rules", true)
      )

    put_in(profile, ["provisioning", "consumers"], consumers)
  end

  defmodule MultiRuleFixture do
    @moduledoc false
    def resolve([%{query: query}], opts) do
      rows_by_query = Keyword.fetch!(opts, :rows_by_query)

      {:ok,
       [
         %{
           name: "targets",
           entity: "devices",
           query: query,
           rows: Map.get(rows_by_query, query, [])
         }
       ]}
    end

    def list_policy_assignments(policy_id, _actor, _opts) do
      case Map.get(Process.get(:legacy_assignments, %{}), policy_id, []) do
        {:error, _reason} = error -> error
        rows -> {:ok, rows}
      end
    end

    def create_assignment(attrs, _actor) do
      send(self(), {:created_consolidated, attrs})
      {:ok, Map.put(attrs, :id, "consolidated-1")}
    end

    def update_assignment(existing, attrs, _actor) do
      {:ok, Map.merge(existing, attrs)}
    end

    def disable_assignment(existing, _actor) do
      send(self(), {:disabled_legacy, existing.id})
      {:ok, Map.put(existing, :enabled, false)}
    end

    def list_enabled_assignments(_agent_uid, _plugin_id, _exclude_id, _actor), do: {:ok, []}
  end

  test "consolidates multiple distinct credential rules into one assignment, resolves overlaps by priority, and retracts legacy per-rule rows" do
    rule_a =
      credential_rule(%{
        id: "rule-a",
        priority: 10,
        secret_id: "00000000-0000-0000-0000-000000000001",
        target_query: "in:devices ip:192.0.2.10"
      })

    rule_b =
      credential_rule(%{
        id: "rule-b",
        priority: 20,
        secret_id: "00000000-0000-0000-0000-000000000002",
        target_query: "in:devices ip:192.0.2.11"
      })

    rule_c =
      credential_rule(%{
        id: "rule-c",
        priority: 20,
        secret_id: "00000000-0000-0000-0000-000000000003",
        target_query: "in:devices ip:192.0.2.12"
      })

    rule_empty =
      credential_rule(%{
        id: "rule-empty",
        priority: 30,
        secret_id: "00000000-0000-0000-0000-000000000004",
        target_query: "in:devices ip:192.0.2.99"
      })

    rows_by_query = %{
      "in:devices ip:192.0.2.10" => [
        %{"uid" => "sr:dev:1", "ip" => "192.0.2.10"},
        %{"uid" => "sr:dev:overlap-prio", "ip" => "192.0.2.20"}
      ],
      "in:devices ip:192.0.2.11" => [
        %{"uid" => "sr:dev:2", "ip" => "192.0.2.11"},
        %{"uid" => "sr:dev:overlap-prio", "ip" => "192.0.2.20"},
        %{"uid" => "sr:dev:overlap-equal", "ip" => "192.0.2.30"}
      ],
      "in:devices ip:192.0.2.12" => [
        %{"uid" => "sr:dev:3", "ip" => "192.0.2.12"},
        %{"uid" => "sr:dev:overlap-equal", "ip" => "192.0.2.30"}
      ],
      "in:devices ip:192.0.2.99" => []
    }

    Process.put(:legacy_assignments, %{
      "network-credential-rule:rule-a:device_inventory" => [
        %{id: "legacy-a", agent_uid: "agent-a", enabled: true}
      ],
      "network-credential-rule:rule-b:device_inventory" => [
        %{id: "legacy-b", agent_uid: "agent-a", enabled: true}
      ]
    })

    on_exit(fn -> Process.delete(:legacy_assignments) end)

    assert {:ok, summary} =
             PluginAssignmentMaterializer.reconcile_provider_for_agent(
               consolidated_profile(),
               "agent-a",
               "device_inventory",
               rules: [rule_a, rule_b, rule_c, rule_empty],
               plugin_package: consolidated_package(),
               resolver: MultiRuleFixture,
               rows_by_query: rows_by_query,
               store: MultiRuleFixture,
               partition_resolver: partition_resolver(),
               paginated_agent?: fn _uid -> {:ok, true} end
             )

    assert summary.desired_assignments == 1
    assert summary.upserted == 1
    assert summary.disabled == 2
    assert summary.skips == %{conflicting_target_credential_rules: 1}

    assert_receive {:created_consolidated, attrs}

    assert attrs.params["policy_id"] ==
             "network-credential-plugin:example-network-inventory:device_inventory"

    bindings = get_in(attrs.params, ["template", "rule_bindings"])
    assert Enum.sort(Map.keys(bindings)) == ["rule-a", "rule-b", "rule-c"]
    refute Map.has_key?(bindings, "rule-empty")

    [%{"items" => items}] = attrs.params["inputs"]
    items_by_uid = Map.new(items, &{&1["uid"], &1["credential_rule_id"]})

    assert items_by_uid == %{
             "sr:dev:1" => "rule-a",
             "sr:dev:2" => "rule-b",
             "sr:dev:3" => "rule-c",
             "sr:dev:overlap-prio" => "rule-a"
           }

    assert_receive {:disabled_legacy, "legacy-a"}
    assert_receive {:disabled_legacy, "legacy-b"}
  end

  test "mixed-fleet fallback keeps per-rule assignments when the selected package manifest does not opt into consolidate_rules" do
    rule_a = credential_rule(%{id: "rule-a", target_query: "in:devices ip:192.0.2.10"})
    rule_b = credential_rule(%{id: "rule-b", target_query: "in:devices ip:192.0.2.11"})

    legacy_package = %{
      id: "pkg-legacy",
      manifest: %{
        "integrations" => %{
          "credential_profiles" => [profile()]
        }
      }
    }

    assert {:ok, _summary} =
             materialize([rule_a, rule_b],
               profile: consolidated_profile(),
               plugin_package: legacy_package
             )

    assert_receive {:reconcile, %{policy_id: "network-credential-rule:rule-a:device_inventory"},
                    _, _}

    assert_receive {:reconcile, %{policy_id: "network-credential-rule:rule-b:device_inventory"},
                    _, _}
  end

  defp consolidated_package(manifest \\ nil) do
    %{
      id: "pkg-consolidated",
      approved_capabilities: ["get_config", "get_target_page", "submit_result"],
      manifest:
        manifest ||
          %{
            "capabilities" => ["get_config", "get_target_page", "submit_result"],
            "integrations" => %{"credential_profiles" => [consolidated_profile()]}
          }
    }
  end

  defp reconcile_consolidated(rules, rows_by_query) do
    PluginAssignmentMaterializer.reconcile_provider_for_agent(
      consolidated_profile(),
      "agent-a",
      "device_inventory",
      rules: rules,
      plugin_package: consolidated_package(),
      resolver: MultiRuleFixture,
      rows_by_query: rows_by_query,
      store: MultiRuleFixture,
      partition_resolver: partition_resolver(),
      paginated_agent?: fn _uid -> {:ok, true} end
    )
  end

  test "a target goes to the lowest priority value rule even when two higher-value rules tie on it" do
    rules = [
      credential_rule(%{id: "rule-x", priority: 20, target_query: "in:devices ip:192.0.2.40"}),
      credential_rule(%{id: "rule-y", priority: 20, target_query: "in:devices ip:192.0.2.41"}),
      credential_rule(%{id: "rule-z", priority: 10, target_query: "in:devices ip:192.0.2.42"})
    ]

    shared = %{"uid" => "sr:dev:shared", "ip" => "192.0.2.40"}

    rows_by_query = %{
      "in:devices ip:192.0.2.40" => [shared],
      "in:devices ip:192.0.2.41" => [shared],
      "in:devices ip:192.0.2.42" => [shared]
    }

    assert {:ok, summary} = reconcile_consolidated(rules, rows_by_query)
    assert summary.skips == %{}

    assert_receive {:created_consolidated, attrs}
    [%{"items" => [item]}] = attrs.params["inputs"]
    assert item["credential_rule_id"] == "rule-z"
    assert Map.keys(get_in(attrs.params, ["template", "rule_bindings"])) == ["rule-z"]
  end

  test "resolved targets that all conflict retract the consolidated assignment instead of holding it" do
    rules = [
      credential_rule(%{id: "rule-a", priority: 20, target_query: "in:devices ip:192.0.2.50"}),
      credential_rule(%{id: "rule-b", priority: 20, target_query: "in:devices ip:192.0.2.51"})
    ]

    camera = %{"uid" => "sr:dev:only", "ip" => "192.0.2.50"}

    Process.put(:legacy_assignments, %{
      "network-credential-plugin:example-network-inventory:device_inventory" => [
        %{
          id: "consolidated-old",
          agent_uid: "agent-a",
          partition_id: "site-west",
          source_key: "stale-key",
          enabled: true
        }
      ]
    })

    on_exit(fn -> Process.delete(:legacy_assignments) end)

    assert {:ok, summary} =
             reconcile_consolidated(rules, %{
               "in:devices ip:192.0.2.50" => [camera],
               "in:devices ip:192.0.2.51" => [camera]
             })

    assert summary.desired_assignments == 0
    assert summary.disabled == 1
    assert summary.skips == %{conflicting_target_credential_rules: 1}
    assert_receive {:disabled_legacy, "consolidated-old"}
  end

  test "target queries that resolve no rows hold the consolidated and legacy assignments" do
    rules = [credential_rule(%{id: "rule-a", target_query: "in:devices ip:192.0.2.60"})]

    Process.put(:legacy_assignments, %{
      "network-credential-plugin:example-network-inventory:device_inventory" => [
        %{
          id: "consolidated-old",
          agent_uid: "agent-a",
          partition_id: "site-west",
          source_key: "held-key",
          enabled: true
        }
      ],
      "network-credential-rule:rule-a:device_inventory" => [
        %{id: "legacy-a", agent_uid: "agent-a", enabled: true}
      ]
    })

    on_exit(fn -> Process.delete(:legacy_assignments) end)

    assert {:ok, summary} = reconcile_consolidated(rules, %{})
    assert summary.disabled == 0
    assert summary.skips == %{targets_unresolved: 1}
    refute_received {:disabled_legacy, _id}
  end

  test "a legacy assignment lookup failure fails the consolidated reconcile before any write" do
    rules = [credential_rule(%{id: "rule-a", target_query: "in:devices ip:192.0.2.70"})]

    Process.put(:legacy_assignments, %{
      "network-credential-rule:rule-a:device_inventory" => {:error, :lookup_failed}
    })

    on_exit(fn -> Process.delete(:legacy_assignments) end)

    assert {:error, :lookup_failed} =
             reconcile_consolidated(rules, %{
               "in:devices ip:192.0.2.70" => [%{"uid" => "sr:dev:70", "ip" => "192.0.2.70"}]
             })

    refute_received {:created_consolidated, _attrs}
  end

  test "consolidation retracts the legacy row of an in-scope rule that selection superseded" do
    superseded =
      credential_rule(%{id: "rule-old", priority: 20, target_query: "in:devices ip:192.0.2.80"})

    winner =
      credential_rule(%{id: "rule-new", priority: 10, target_query: "in:devices ip:192.0.2.80"})

    Process.put(:legacy_assignments, %{
      "network-credential-rule:rule-old:device_inventory" => [
        %{id: "legacy-old", agent_uid: "agent-a", enabled: true}
      ]
    })

    on_exit(fn -> Process.delete(:legacy_assignments) end)

    assert {:ok, summary} =
             reconcile_consolidated([superseded, winner], %{
               "in:devices ip:192.0.2.80" => [%{"uid" => "sr:dev:80", "ip" => "192.0.2.80"}]
             })

    assert summary.disabled == 1
    assert_receive {:disabled_legacy, "legacy-old"}
    assert_receive {:created_consolidated, attrs}
    assert Map.keys(get_in(attrs.params, ["template", "rule_bindings"])) == ["rule-new"]
  end

  test "falling back to per-rule assignments retracts an earlier consolidated assignment" do
    Process.put(:legacy_assignments, %{
      "network-credential-plugin:example-network-inventory:device_inventory" => [
        %{id: "consolidated-old", agent_uid: "agent-a", enabled: true}
      ]
    })

    on_exit(fn -> Process.delete(:legacy_assignments) end)

    assert {:ok, summary} =
             fallback_materialize(%{
               "in:devices ip:192.0.2.10" => [%{"uid" => "sr:dev:10", "ip" => "192.0.2.10"}]
             })

    assert summary.disabled == 1
    assert_receive {:disabled_legacy, "consolidated-old"}

    assert_receive {:reconcile, %{policy_id: "network-credential-rule:rule-a:device_inventory"},
                    _, _}
  end

  test "falling back to per-rule assignments holds the consolidated assignment while targets are unresolved" do
    Process.put(:legacy_assignments, %{
      "network-credential-plugin:example-network-inventory:device_inventory" => [
        %{id: "consolidated-old", agent_uid: "agent-a", enabled: true}
      ]
    })

    on_exit(fn -> Process.delete(:legacy_assignments) end)

    assert {:ok, summary} = fallback_materialize(%{})
    assert summary.disabled == 0
    assert summary.skips == %{targets_unresolved: 1}
    refute_received {:disabled_legacy, _id}
    refute_received {:reconcile, _policy, _input_defs, _opts}
  end

  defp fallback_materialize(rows_by_query) do
    materialize(
      [credential_rule(%{id: "rule-a", target_query: "in:devices ip:192.0.2.10"})],
      profile: consolidated_profile(),
      plugin_package: %{
        id: "pkg-legacy",
        manifest: %{"integrations" => %{"credential_profiles" => [profile()]}}
      },
      resolver: MultiRuleFixture,
      rows_by_query: rows_by_query,
      store: MultiRuleFixture
    )
  end

  test "a selected package that only declares paginated targets keeps per-rule assignments" do
    rule_a = credential_rule(%{id: "rule-a", target_query: "in:devices ip:192.0.2.10"})
    rule_b = credential_rule(%{id: "rule-b", target_query: "in:devices ip:192.0.2.11"})

    assert {:ok, _summary} =
             materialize([rule_a, rule_b],
               profile: consolidated_profile(),
               plugin_package:
                 consolidated_package(%{
                   "capabilities" => ["get_config", "get_target_page", "submit_result"]
                 })
             )

    assert_receive {:reconcile, %{policy_id: "network-credential-rule:rule-a:device_inventory"},
                    _, _}

    assert_receive {:reconcile, %{policy_id: "network-credential-rule:rule-b:device_inventory"},
                    _, _}
  end

  test "a companion package declaring the purpose under consolidated_rule_purposes consolidates" do
    rule_a = credential_rule(%{id: "rule-a", target_query: "in:devices ip:192.0.2.10"})
    rule_b = credential_rule(%{id: "rule-b", target_query: "in:devices ip:192.0.2.11"})

    assert {:ok, _summary} =
             materialize([rule_a, rule_b],
               profile: consolidated_profile(),
               plugin_package:
                 consolidated_package(%{
                   "capabilities" => ["get_config", "get_target_page"],
                   "integrations" => %{"consolidated_rule_purposes" => ["device_inventory"]}
                 }),
               resolver: MultiRuleFixture,
               rows_by_query: %{
                 "in:devices ip:192.0.2.10" => [%{"uid" => "sr:dev:10", "ip" => "192.0.2.10"}],
                 "in:devices ip:192.0.2.11" => [%{"uid" => "sr:dev:11", "ip" => "192.0.2.11"}]
               }
             )

    assert_receive {:reconcile,
                    %{
                      policy_id:
                        "network-credential-plugin:example-network-inventory:device_inventory"
                    }, _, _}

    refute_received {:reconcile, %{policy_id: "network-credential-rule:" <> _}, _, _}
  end
end
