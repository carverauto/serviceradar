defmodule ServiceRadar.Plugins.PolicyAssignmentPlannerTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Infrastructure.Agent
  alias ServiceRadar.Plugins.PluginInputs
  alias ServiceRadar.Plugins.PluginTargetPolicy
  alias ServiceRadar.Plugins.PluginTargetPolicyOps
  alias ServiceRadar.Plugins.PolicyAssignmentPlanner

  defmodule FakeResolver do
    @moduledoc false
    def resolve(_defs, opts), do: {:ok, Keyword.fetch!(opts, :resolved_inputs)}
  end

  defmodule CapturingPlanner do
    @moduledoc false
    def plan(policy, resolved_inputs, opts) do
      send(opts[:test_pid], {:planned, policy, opts})
      PolicyAssignmentPlanner.plan(policy, resolved_inputs, opts)
    end
  end

  defmodule MemoryStore do
    @moduledoc false
    def list_policy_assignments(_policy_id, _actor, _opts), do: {:ok, []}
    def create_assignment(spec, _actor), do: {:ok, spec}
    def update_assignment(_existing, spec, _actor), do: {:ok, spec}
    def disable_assignment(existing, _actor), do: {:ok, existing}
    def list_enabled_assignments(_p, _a, _pkg, _actor), do: {:ok, []}
  end

  test "plan generates deterministic per-agent assignment specs" do
    policy = %{
      policy_id: "policy-1",
      policy_version: 2,
      plugin_package_id: "pkg-1",
      params_template: %{"collect_events" => true},
      interval_seconds: 30,
      timeout_seconds: 8,
      enabled: true
    }

    resolved_inputs = [
      %{
        name: "devices",
        entity: "devices",
        query: "in:devices vendor:AXIS",
        rows: [
          %{"uid" => "sr:device:1", "agent_id" => "agent-a", "ip" => "10.0.0.1"},
          %{"uid" => "sr:device:2", "agent_id" => "agent-a", "ip" => "10.0.0.2"},
          %{"uid" => "sr:device:3", "agent_id" => "agent-b", "ip" => "10.0.0.3"}
        ]
      },
      %{
        name: "interfaces",
        entity: "interfaces",
        query: "in:interfaces if_name:eth*",
        rows: [
          %{
            "interface_uid" => "if:1",
            "device_id" => "sr:device:1",
            "agent_id" => "agent-a",
            "if_name" => "eth0"
          }
        ]
      }
    ]

    assert {:ok, %{assignments: assignments_a, summary: summary}} =
             PolicyAssignmentPlanner.plan(policy, resolved_inputs,
               chunk_size: 2,
               generated_at: "2026-02-21T23:00:00Z"
             )

    assert summary.matched_rows == 4
    assert summary.agents == 2
    assert summary.generated_assignments == length(assignments_a)

    assert Enum.all?(assignments_a, fn assignment ->
             :ok == PluginInputs.validate(assignment.params)
           end)

    assert {:ok, %{assignments: assignments_b}} =
             PolicyAssignmentPlanner.plan(policy, resolved_inputs,
               chunk_size: 2,
               generated_at: "2026-02-21T23:00:00Z"
             )

    assert Enum.map(assignments_a, & &1.assignment_key) ==
             Enum.map(assignments_b, & &1.assignment_key)
  end

  test "assignment key stays stable when target metadata changes" do
    policy = %{
      policy_id: "camera-policy-1",
      policy_version: 1,
      plugin_package_id: "camera-package-1"
    }

    input = fn hostname, vendor ->
      [
        %{
          name: "targets",
          entity: "devices",
          query: "in:devices ip:192.168.1.62",
          rows: [
            %{
              "uid" => "sr:device:1",
              "agent_id" => "agent-a",
              "ip" => "192.168.1.62",
              "hostname" => hostname,
              "vendor" => vendor
            }
          ]
        }
      ]
    end

    assert {:ok, %{assignments: [before_refresh]}} =
             PolicyAssignmentPlanner.plan(policy, input.("sr-test-01", "Proxmox"),
               generated_at: "2026-07-11T06:00:00Z"
             )

    assert {:ok, %{assignments: [after_refresh]}} =
             PolicyAssignmentPlanner.plan(policy, input.("sr-test-pve04", "Ansible"),
               generated_at: "2026-07-11T06:01:00Z"
             )

    assert before_refresh.assignment_key == after_refresh.assignment_key
    refute before_refresh.params == after_refresh.params
    refute before_refresh.metadata["chunk_hash"] == after_refresh.metadata["chunk_hash"]
  end

  test "plan skips rows without agent ownership and returns policy field errors" do
    invalid_policy = %{
      policy_version: 1,
      plugin_package_id: "pkg-1"
    }

    assert {:error, errors} = PolicyAssignmentPlanner.plan(invalid_policy, [])
    assert Enum.any?(errors, &String.contains?(&1, "policy_id"))

    valid_policy = %{
      policy_id: "policy-1",
      policy_version: 1,
      plugin_package_id: "pkg-1"
    }

    resolved_inputs = [
      %{
        name: "devices",
        entity: "devices",
        query: "in:devices",
        rows: [
          %{"uid" => "sr:device:1", "ip" => "10.0.0.1"},
          %{"uid" => "sr:device:2", "agent_uid" => "agent-a", "ip" => "10.0.0.2"}
        ]
      }
    ]

    assert {:ok, %{summary: summary, assignments: assignments}} =
             PolicyAssignmentPlanner.plan(valid_policy, resolved_inputs,
               generated_at: "2026-02-21T23:10:00Z"
             )

    assert summary.matched_rows == 1
    assert length(assignments) == 1
    assert hd(assignments).agent_uid == "agent-a"
  end

  test "plan can force all resolved rows to a scoped target agent" do
    policy = %{
      policy_id: "policy-1",
      policy_version: 1,
      plugin_package_id: "pkg-1"
    }

    resolved_inputs = [
      %{
        name: "devices",
        entity: "devices",
        query: "in:devices metadata.proxmox_candidate:true",
        rows: [
          %{"uid" => "sr:device:1", "ip" => "10.0.0.1"},
          %{"uid" => "sr:device:2", "agent_id" => "other-agent", "ip" => "10.0.0.2"}
        ]
      }
    ]

    assert {:ok, %{summary: summary, assignments: assignments}} =
             PolicyAssignmentPlanner.plan(policy, resolved_inputs,
               generated_at: "2026-02-21T23:20:00Z",
               target_agent_uid: "scoped-agent"
             )

    assert summary.matched_rows == 2
    assert summary.agents == 1
    assert length(assignments) == 1
    assert hd(assignments).agent_uid == "scoped-agent"

    [%{"items" => items}] = hd(assignments).params["inputs"]
    assert Enum.map(items, & &1["uid"]) == ["sr:device:1", "sr:device:2"]
  end

  test "recovery restriction retains only the target agent's native rows" do
    policy = %{
      policy_id: "policy-1",
      policy_version: 1,
      plugin_package_id: "pkg-1"
    }

    resolved_inputs = [
      %{
        name: "devices",
        entity: "devices",
        query: "in:devices",
        rows: [
          %{"uid" => "sr:device:1", "agent_id" => "recovered-agent", "ip" => "10.0.0.1"},
          %{"uid" => "sr:device:2", "agent_id" => "other-agent", "ip" => "10.0.0.2"},
          %{"uid" => "sr:device:3", "ip" => "10.0.0.3"}
        ]
      }
    ]

    assert {:ok, %{summary: summary, assignments: [assignment]}} =
             PolicyAssignmentPlanner.plan(policy, resolved_inputs,
               generated_at: "2026-07-15T00:00:00Z",
               restrict_agent_uid: "recovered-agent"
             )

    assert summary.matched_rows == 1
    assert summary.agents == 1
    assert assignment.agent_uid == "recovered-agent"

    [%{"items" => items}] = assignment.params["inputs"]
    assert Enum.map(items, & &1["uid"]) == ["sr:device:1"]
  end

  test "single_assignment collapses a chunked target set into one assignment" do
    policy = %{
      policy_id: "network-credential-rule:r1:inventory_sync",
      policy_version: 1,
      plugin_package_id: "pkg-netbox",
      params_template: %{"base_url" => "https://netbox.example.com"}
    }

    rows =
      Enum.map(1..250, fn index ->
        %{
          "uid" => "sr:device:#{String.pad_leading(to_string(index), 4, "0")}",
          "ip" => "10.0.0.1"
        }
      end)

    resolved_inputs = [
      %{name: "targets", entity: "devices", query: "in:devices", rows: rows}
    ]

    opts = [
      chunk_size: 100,
      generated_at: "2026-08-28T00:00:00Z",
      target_agent_uid: "agent-a"
    ]

    # Without the declaration this is the defect: one rule, one agent, one
    # NetBox instance, three assignments -- three complete inventory syncs.
    assert {:ok, %{assignments: chunked}} =
             PolicyAssignmentPlanner.plan(policy, resolved_inputs, opts)

    assert length(chunked) == 3

    assert {:ok, %{assignments: [assignment], summary: summary}} =
             PolicyAssignmentPlanner.plan(
               policy,
               resolved_inputs,
               Keyword.put(opts, :single_assignment, true)
             )

    assert summary.generated_assignments == 1
    assert :ok == PluginInputs.validate(assignment.params)
    assert assignment.metadata["chunk_index"] == 0
    assert assignment.metadata["chunk_total"] == 1

    [%{"items" => items}] = assignment.params["inputs"]
    assert length(items) == 250
  end

  test "single_assignment ignores a chunk_size that would otherwise split the plan" do
    policy = %{
      policy_id: "network-credential-rule:r1:inventory_sync",
      policy_version: 1,
      plugin_package_id: "pkg-netbox"
    }

    rows = Enum.map(1..25, &%{"uid" => "sr:device:#{&1}"})

    resolved_inputs = [
      %{name: "targets", entity: "devices", query: "in:devices", rows: rows}
    ]

    assert {:ok, %{assignments: [_only_one]}} =
             PolicyAssignmentPlanner.plan(policy, resolved_inputs,
               chunk_size: 5,
               single_assignment: true,
               generated_at: "2026-08-28T00:00:00Z",
               target_agent_uid: "agent-a"
             )
  end

  test "single_assignment fails loudly instead of splitting an oversized target set" do
    policy = %{
      policy_id: "network-credential-rule:r1:inventory_sync",
      policy_version: 1,
      plugin_package_id: "pkg-netbox"
    }

    rows = Enum.map(1..600, &%{"uid" => "sr:device:#{&1}"})

    resolved_inputs = [
      %{name: "targets", entity: "devices", query: "in:devices", rows: rows}
    ]

    assert {:error, [message]} =
             PolicyAssignmentPlanner.plan(policy, resolved_inputs,
               single_assignment: true,
               generated_at: "2026-08-28T00:00:00Z",
               target_agent_uid: "agent-a"
             )

    assert message =~ "600 targets"
    assert message =~ "narrow the target query"
  end

  test "paginated_targets plans 2,200 synthetic targets into one assignment per agent" do
    policy = %{
      policy_id: "policy-axis-fleet",
      policy_version: 1,
      plugin_package_id: "pkg-axis"
    }

    rows =
      Enum.map(1..2_200, fn idx ->
        octet = rem(idx - 1, 250) + 1
        prefix = Enum.at(["192.0.2", "198.51.100", "203.0.113"], rem(div(idx - 1, 250), 3))

        %{
          "uid" => "sr:device:cam-#{String.pad_leading(to_string(idx), 4, "0")}",
          "ip" => "#{prefix}.#{octet}",
          "vendor" => "AXIS"
        }
      end)

    resolved_inputs = [
      %{name: "targets", entity: "devices", query: "in:devices vendor:AXIS", rows: rows}
    ]

    # Legacy plugin spawns 22 chunked assignments of 100 targets each.
    assert {:ok, %{assignments: legacy}} =
             PolicyAssignmentPlanner.plan(policy, resolved_inputs,
               generated_at: "2026-12-21T16:00:00Z",
               target_agent_uid: "agent-site-1"
             )

    assert length(legacy) == 22

    # Paginated plugin collapses all 2,200 targets into 1 assignment.
    assert {:ok, %{assignments: [assignment], summary: summary}} =
             PolicyAssignmentPlanner.plan(policy, resolved_inputs,
               generated_at: "2026-12-21T16:00:00Z",
               target_agent_uid: "agent-site-1",
               paginated_targets: true
             )

    assert summary.generated_assignments == 1
    assert assignment.metadata["target_delivery"] == "paginated"
    assert assignment.metadata["item_count"] == 2_200
    assert :ok == PluginInputs.validate(assignment.params)
  end

  test "a paginated policy shards unowned rows across the agents that natively own its rows" do
    policy = %{policy_id: "policy-unowned", policy_version: 1, plugin_package_id: "pkg-axis"}

    unowned =
      Enum.map(1..40, fn idx ->
        %{"uid" => "sr:device:unowned-#{idx}", "ip" => "203.0.113.#{idx}"}
      end)

    rows =
      [
        %{"uid" => "sr:device:owned-a", "agent_uid" => "agent-a", "ip" => "192.0.2.10"},
        %{"uid" => "sr:device:owned-b", "agent_uid" => "agent-b", "ip" => "198.51.100.10"}
      ] ++ unowned

    resolved_inputs = [
      %{name: "targets", entity: "devices", query: "in:devices vendor:AXIS", rows: rows}
    ]

    opts = [generated_at: "2026-12-21T16:00:00Z", paginated_targets: true]

    assert {:ok, %{summary: summary, assignments: assignments}} =
             PolicyAssignmentPlanner.plan(policy, resolved_inputs, opts)

    owner_by_uid =
      for assignment <- assignments,
          %{"items" => items} <- assignment.params["inputs"],
          item <- items,
          into: %{},
          do: {item["uid"], assignment.agent_uid}

    assert summary.matched_rows == 42
    assert owner_by_uid["sr:device:owned-a"] == "agent-a"
    assert owner_by_uid["sr:device:owned-b"] == "agent-b"

    unowned_owners = MapSet.new(unowned, &owner_by_uid[&1["uid"]])
    assert unowned_owners == MapSet.new(["agent-a", "agent-b"])

    covered = PolicyAssignmentPlanner.resolved_agent_uids(resolved_inputs)
    assert Enum.all?(assignments, &MapSet.member?(covered, &1.agent_uid))

    # Recovery of one agent keeps exactly the rows the full plan gave that agent.
    assert {:ok, %{assignments: [recovered]}} =
             PolicyAssignmentPlanner.plan(
               policy,
               resolved_inputs,
               Keyword.put(opts, :restrict_agent_uid, "agent-a")
             )

    [%{"items" => recovered_items}] = recovered.params["inputs"]

    assert recovered_items |> Enum.map(& &1["uid"]) |> Enum.sort() ==
             owner_by_uid
             |> Enum.filter(fn {_uid, agent} -> agent == "agent-a" end)
             |> Enum.map(&elem(&1, 0))
             |> Enum.sort()

    # A legacy (inline) policy still drops rows without native ownership.
    assert {:ok, %{summary: legacy_summary}} =
             PolicyAssignmentPlanner.plan(policy, resolved_inputs,
               generated_at: "2026-12-21T16:00:00Z"
             )

    assert legacy_summary.matched_rows == 2
  end

  test "affinity sharding prefers recording agent, longest subnet prefix, site/zone, then consistent hash" do
    policy = %{
      policy_id: "policy-camera-shard",
      policy_version: 1,
      plugin_package_id: "pkg-axis"
    }

    eligible_agents = [
      %{
        uid: "agent-west-a",
        site: "site-west",
        zone: "zone-a",
        recording_subnets: ["192.0.2.0/24"]
      },
      %{
        uid: "agent-west-high",
        site: "site-west",
        zone: "zone-b",
        recording_subnets: ["192.0.2.128/25"]
      },
      %{
        uid: "agent-east-a",
        site: "site-east",
        zone: "zone-a",
        recording_subnets: ["198.51.100.0/24"]
      }
    ]

    rows = [
      # Explicit recording_agent_uid overrides subnet and site.
      %{
        "uid" => "sr:device:explicit-rec",
        "ip" => "192.0.2.10",
        "site" => "site-west",
        "recording_agent_uid" => "agent-east-a"
      },
      # 192.0.2.200 matches both /24 and /25; longest prefix /25 selects agent-west-high.
      %{
        "uid" => "sr:device:subnet-25",
        "ip" => "192.0.2.200",
        "site" => "site-east"
      },
      # 192.0.2.20 matches only 192.0.2.0/24 -> agent-west-a.
      %{
        "uid" => "sr:device:subnet-24",
        "ip" => "192.0.2.20"
      },
      # No subnet match, exact site+zone affinity -> agent-east-a.
      %{
        "uid" => "sr:device:site-zone",
        "ip" => "203.0.113.10",
        "site" => "site-east",
        "zone" => "zone-a"
      }
    ]

    resolved_inputs = [
      %{name: "targets", entity: "devices", query: "in:devices vendor:AXIS", rows: rows}
    ]

    assert {:ok, %{assignments: assignments}} =
             PolicyAssignmentPlanner.plan(policy, resolved_inputs,
               eligible_agents: eligible_agents,
               paginated_targets: true,
               generated_at: "2026-12-21T16:00:00Z"
             )

    owner_by_uid =
      for assignment <- assignments,
          %{"items" => items} <- assignment.params["inputs"],
          item <- items,
          into: %{} do
        {item["uid"], assignment.agent_uid}
      end

    assert owner_by_uid["sr:device:explicit-rec"] == "agent-east-a"
    assert owner_by_uid["sr:device:subnet-25"] == "agent-west-high"
    assert owner_by_uid["sr:device:subnet-24"] == "agent-west-a"
    assert owner_by_uid["sr:device:site-zone"] == "agent-east-a"
  end

  test "consistent hashing across eligible agents is deterministic and minimally disruptive on scale-out" do
    policy = %{
      policy_id: "policy-hrw-shard",
      policy_version: 1,
      plugin_package_id: "pkg-axis"
    }

    rows =
      Enum.map(1..600, fn idx ->
        %{
          "uid" => "sr:device:cam-#{String.pad_leading(to_string(idx), 4, "0")}",
          "ip" => "203.0.113.#{rem(idx - 1, 250) + 1}"
        }
      end)

    inputs = [%{name: "targets", entity: "devices", query: "in:devices", rows: rows}]
    agents_3 = ["agent-1", "agent-2", "agent-3"]

    assert {:ok, %{assignments: first}} =
             PolicyAssignmentPlanner.plan(policy, inputs,
               eligible_agents: agents_3,
               paginated_targets: true,
               generated_at: "2026-12-21T16:00:00Z"
             )

    # Reversing input row order and eligible_agents order produces identical ownership.
    reversed_inputs = [
      %{name: "targets", entity: "devices", query: "in:devices", rows: Enum.reverse(rows)}
    ]

    assert {:ok, %{assignments: second}} =
             PolicyAssignmentPlanner.plan(policy, reversed_inputs,
               eligible_agents: Enum.reverse(agents_3),
               paginated_targets: true,
               generated_at: "2026-12-21T16:00:00Z"
             )

    owners = fn assignments ->
      for assignment <- assignments,
          %{"items" => items} <- assignment.params["inputs"],
          item <- items,
          into: %{} do
        {item["uid"], assignment.agent_uid}
      end
    end

    owners_3a = owners.(first)
    owners_3b = owners.(second)
    assert owners_3a == owners_3b
    assert map_size(owners_3a) == 600

    # Every agent receives a balanced share of the 600 targets.
    counts_3 = Enum.frequencies(Map.values(owners_3a))
    assert Enum.all?(agents_3, fn uid -> Map.get(counts_3, uid, 0) > 100 end)

    # Adding a 4th agent only moves targets onto agent-4; targets staying on
    # agent-1/2/3 never jump between existing agents (Rendezvous HRW guarantee).
    assert {:ok, %{assignments: scaled}} =
             PolicyAssignmentPlanner.plan(policy, inputs,
               eligible_agents: agents_3 ++ ["agent-4"],
               paginated_targets: true,
               generated_at: "2026-12-21T16:00:00Z"
             )

    owners_4 = owners.(scaled)

    displaced_between_existing =
      Enum.count(owners_3a, fn {uid, old_agent} ->
        new_agent = Map.fetch!(owners_4, uid)
        new_agent != old_agent and new_agent != "agent-4"
      end)

    assert displaced_between_existing == 0
    moved_to_new = Enum.count(owners_4, fn {_uid, agent} -> agent == "agent-4" end)
    assert moved_to_new > 80 and moved_to_new < 250
  end

  test "affinity sharding supports Agent structs and ignores generic subnets/cidrs metadata" do
    policy = %{
      policy_id: "policy-struct-agents",
      policy_version: 1,
      plugin_package_id: "pkg-axis"
    }

    eligible_agents = [
      struct(Agent,
        uid: "agent-generic-cidr",
        metadata: %{
          "site" => "site-other",
          "subnets" => ["192.0.2.0/24"],
          "cidrs" => ["192.0.2.0/24"]
        }
      ),
      struct(Agent,
        uid: "agent-site-owner",
        metadata: %{"site" => "site-west", "zone" => "zone-a"}
      ),
      struct(Agent,
        uid: "agent-rec-subnet",
        metadata: %{"site" => "site-other", "recording_subnets" => ["198.51.100.0/24"]}
      )
    ]

    rows = [
      # Generic "subnets"/"cidrs" on agent-generic-cidr must NOT override site-west affinity.
      %{
        "uid" => "sr:device:cam-site",
        "ip" => "192.0.2.10",
        "site" => "site-west",
        "zone" => "zone-a"
      },
      # Explicit "recording_subnets" on agent-rec-subnet overrides site-west affinity.
      %{
        "uid" => "sr:device:cam-rec",
        "ip" => "198.51.100.10",
        "site" => "site-west",
        "zone" => "zone-a"
      }
    ]

    inputs = [%{name: "targets", entity: "devices", query: "in:devices", rows: rows}]

    assert {:ok, %{assignments: assignments}} =
             PolicyAssignmentPlanner.plan(policy, inputs,
               eligible_agents: eligible_agents,
               paginated_targets: true,
               generated_at: "2026-12-21T16:00:00Z"
             )

    owner_by_uid =
      for assignment <- assignments,
          %{"items" => items} <- assignment.params["inputs"],
          item <- items,
          into: %{} do
        {item["uid"], assignment.agent_uid}
      end

    assert owner_by_uid["sr:device:cam-site"] == "agent-site-owner"
    assert owner_by_uid["sr:device:cam-rec"] == "agent-rec-subnet"
  end

  test "PluginTargetPolicyOps derives paginated targets and chunk size from package capabilities" do
    rows =
      Enum.map(1..600, fn idx ->
        %{
          "uid" => "sr:device:cam-#{String.pad_leading(to_string(idx), 4, "0")}",
          "agent_uid" => "agent-site-1",
          "ip" => "192.0.2.#{rem(idx - 1, 250) + 1}"
        }
      end)

    resolved_inputs = [
      %{name: "targets", entity: "devices", query: "in:devices vendor:AXIS", rows: rows}
    ]

    policy =
      struct(PluginTargetPolicy,
        id: "policy-target-1",
        plugin_package_id: "pkg-axis-1",
        input_definitions: [
          %{name: "targets", entity: "devices", query: "in:devices vendor:AXIS"}
        ],
        params_template: %{},
        enabled: true,
        interval_seconds: 60,
        timeout_seconds: 10,
        chunk_size: 100
      )

    base_opts = [
      resolver: FakeResolver,
      planner: CapturingPlanner,
      store: MemoryStore,
      partition_resolver: fn _agent_uid -> {:ok, "site-west"} end,
      paginated_agent?: fn "agent-site-1" -> {:ok, true} end,
      resolved_inputs: resolved_inputs,
      generated_at: "2026-12-21T16:00:00Z",
      test_pid: self()
    ]

    # Package granting get_target_page automatically enables pagination and collapses 600 targets to 1 assignment.
    paginated_pkg = %{
      id: "pkg-axis-1",
      approved_capabilities: ["get_config", "get_target_page", "submit_result"],
      manifest: %{"capabilities" => ["get_config", "get_target_page", "submit_result"]}
    }

    assert {:ok, %{desired_assignments: 1}} =
             PluginTargetPolicyOps.reconcile_policy(
               policy,
               Keyword.put(base_opts, :plugin_package, paginated_pkg)
             )

    assert_receive {:planned, _policy, paginated_opts}
    assert paginated_opts[:paginated_targets] == true
    assert paginated_opts[:paginated_chunk_size] == PluginInputs.paginated_default_chunk_size()

    # An agent whose runtime does not advertise get_target_page keeps the
    # legacy 100-target inline chunks for an opted-in package: 600 -> 6.
    assert {:ok, %{desired_assignments: 6}} =
             PluginTargetPolicyOps.reconcile_policy(
               policy,
               base_opts
               |> Keyword.put(:plugin_package, paginated_pkg)
               |> Keyword.put(:paginated_agent?, fn "agent-site-1" -> {:ok, false} end)
             )

    assert_receive {:planned, _policy, _older_agent_opts}

    # An unreadable agent capability fails planning instead of guessing.
    assert {:error, _reason} =
             PluginTargetPolicyOps.reconcile_policy(
               policy,
               base_opts
               |> Keyword.put(:plugin_package, paginated_pkg)
               |> Keyword.put(:paginated_agent?, fn _uid -> {:error, :agent_read_failed} end)
             )

    assert_receive {:planned, _policy, _failed_opts}

    # Legacy package without get_target_page preserves legacy chunk_size (100) -> 6 assignments.
    legacy_pkg = %{
      id: "pkg-axis-1",
      approved_capabilities: ["get_config", "submit_result"]
    }

    assert {:ok, %{desired_assignments: 6}} =
             PluginTargetPolicyOps.reconcile_policy(
               policy,
               Keyword.put(base_opts, :plugin_package, legacy_pkg)
             )

    assert_receive {:planned, _policy, legacy_opts}
    assert legacy_opts[:paginated_targets] == false
    assert legacy_opts[:chunk_size] == 100

    # An approval carried over from a version that declared get_target_page does
    # not opt a version whose manifest no longer declares it into pagination.
    stale_approval_pkg = %{
      id: "pkg-axis-1",
      approved_capabilities: ["get_config", "get_target_page", "submit_result"],
      manifest: %{"capabilities" => ["get_config", "submit_result"]}
    }

    assert {:ok, %{desired_assignments: 6}} =
             PluginTargetPolicyOps.reconcile_policy(
               policy,
               Keyword.put(base_opts, :plugin_package, stale_approval_pkg)
             )

    assert_receive {:planned, _policy, stale_opts}
    assert stale_opts[:paginated_targets] == false
    assert stale_opts[:chunk_size] == 100
  end

  test "PluginTargetPolicyOps ignores a caller-supplied paginated_targets override" do
    policy =
      struct(PluginTargetPolicy,
        id: "policy-target-2",
        plugin_package_id: "pkg-axis-2",
        input_definitions: [%{name: "targets", entity: "devices", query: "in:devices"}],
        params_template: %{},
        enabled: true,
        interval_seconds: 60,
        timeout_seconds: 10,
        chunk_size: 100
      )

    rows = [%{"uid" => "sr:device:cam-1", "agent_uid" => "agent-site-1", "ip" => "192.0.2.1"}]

    assert {:ok, _result} =
             PluginTargetPolicyOps.reconcile_policy(policy,
               resolver: FakeResolver,
               planner: CapturingPlanner,
               store: MemoryStore,
               partition_resolver: fn _agent_uid -> {:ok, "site-west"} end,
               resolved_inputs: [
                 %{name: "targets", entity: "devices", query: "in:devices", rows: rows}
               ],
               plugin_package: %{id: "pkg-axis-2", approved_capabilities: ["get_config"]},
               paginated_targets: true,
               test_pid: self()
             )

    assert_receive {:planned, _policy, opts}
    assert opts[:paginated_targets] == false
  end

  test "PluginTargetPolicyOps fails before planning when the policy package cannot be resolved" do
    policy =
      struct(PluginTargetPolicy,
        id: "policy-target-3",
        plugin_package_id: nil,
        input_definitions: [%{name: "targets", entity: "devices", query: "in:devices"}],
        params_template: %{},
        enabled: true,
        chunk_size: 100
      )

    assert {:error, :plugin_package_not_found} =
             PluginTargetPolicyOps.reconcile_policy(policy,
               resolver: FakeResolver,
               planner: CapturingPlanner,
               store: MemoryStore,
               resolved_inputs: [],
               test_pid: self()
             )

    refute_receive {:planned, _policy, _opts}
  end
end
