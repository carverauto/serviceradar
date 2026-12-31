defmodule ServiceRadar.NetworkConfig.DiffAndComplianceTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Identity.RBAC.Catalog
  alias ServiceRadar.NetworkConfig.Compliance
  alias ServiceRadar.NetworkConfig.Diff
  alias ServiceRadar.NetworkConfig.NcmExecution
  alias ServiceRadar.NetworkConfig.NcmExecutionTarget
  alias ServiceRadar.NetworkConfig.Orchestrator
  alias ServiceRadar.NetworkConfig.Search

  test "diff_configs computes line counts and unified patch" do
    rev1 = "no ip http server\ninterface Eth1\n description Old\n"
    rev2 = "ip http server\ninterface Eth1\n description New\n"

    assert {:ok, diff} = Diff.diff_configs(rev1, rev2, context_lines: 2)
    assert diff["lines_added"] == 2
    assert diff["lines_removed"] == 2
    assert diff["unified_patch"] =~ "-no ip http server"
    assert diff["unified_patch"] =~ "+ip http server"
  end

  test "diff_stanzas tracks nested parent_stanza_key and removals" do
    prev = [
      %{
        stanza_kind: "address_family",
        parent_stanza_key: "router_bgp:64496",
        stanza_key: "ipv4 unicast",
        body_hash: "h1"
      },
      %{
        stanza_kind: "address_family",
        parent_stanza_key: "router_bgp:64497",
        stanza_key: "ipv4 unicast",
        body_hash: "h2"
      }
    ]

    next = [
      %{
        stanza_kind: "address_family",
        parent_stanza_key: "router_bgp:64497",
        stanza_key: "ipv4 unicast",
        body_hash: "h2"
      }
    ]

    assert {:ok, drift} = Diff.diff_stanzas(prev, next)
    removed = Enum.find(drift, &(&1["parent_stanza_key"] == "router_bgp:64496"))
    unchanged = Enum.find(drift, &(&1["parent_stanza_key"] == "router_bgp:64497"))

    assert removed["change_type"] == "removed"
    assert removed["changed"] == true
    assert removed["previous_body_hash"] == "h1"
    assert unchanged["change_type"] == "unchanged"
    assert unchanged["changed"] == false
  end

  test "compliance pack uses whole_line matching for negated vs enabled http server" do
    pack = Enum.find(Compliance.builtin_packs(), &(&1.name == "cisco-eos-mgmt-hardening"))

    ok_cfg = "no ip http server\nntp server 192.0.2.123\nlogging host 198.51.100.10\n"
    bad_cfg = "ip http server\nntp server 192.0.2.123\nlogging host 198.51.100.10\n"

    assert {:ok, ok_eval} = Compliance.evaluate(ok_cfg, [], pack.rules)
    assert ok_eval["status"] == "compliant"

    assert {:ok, bad_eval} = Compliance.evaluate(bad_cfg, [], pack.rules)
    assert bad_eval["status"] == "non_compliant"
    assert bad_eval["failed_count"] >= 1
  end

  test "orchestrator deterministic return_id and canary gating with bounded concurrency" do
    r1 = Orchestrator.deterministic_return_id("exec-1", "sr:dev-1", :executing, 1)
    r2 = Orchestrator.deterministic_return_id("exec-1", "sr:dev-1", :executing, 1)
    r3 = Orchestrator.deterministic_return_id("exec-1", "sr:dev-1", :post_backup, 1)

    assert r1 == r2
    assert r1 != r3
    assert String.starts_with?(r1, "ncm-")

    exec = %NcmExecution{id: "e1", max_concurrency: 2, canary_count: 1}

    targets = [
      %NcmExecutionTarget{id: "t1", device_uid: "sr:1", is_canary: true, state: :pending},
      %NcmExecutionTarget{id: "t2", device_uid: "sr:2", is_canary: false, state: :pending},
      %NcmExecutionTarget{id: "t3", device_uid: "sr:3", is_canary: false, state: :pending}
    ]

    assert [%NcmExecutionTarget{id: "t1"}] = Orchestrator.eligible_targets(targets, exec)

    after_canary = [
      %NcmExecutionTarget{id: "t1", device_uid: "sr:1", is_canary: true, state: :completed},
      %NcmExecutionTarget{id: "t2", device_uid: "sr:2", is_canary: false, state: :pending},
      %NcmExecutionTarget{id: "t3", device_uid: "sr:3", is_canary: false, state: :pending}
    ]

    assert [%NcmExecutionTarget{id: "t2"}, %NcmExecutionTarget{id: "t3"}] =
             Orchestrator.eligible_targets(after_canary, exec)
  end

  test "RBAC catalog defines explicit NCM keys and denies viewers verbatim config reads" do
    keys = Catalog.permission_keys()
    assert "ncm.configs.view" in keys
    assert "ncm.diagnostics.run" in keys
    assert "ncm.scripts.execute" in keys
    assert "ncm.configs.restore" in keys

    viewer_perms = Catalog.permissions_for_role(:viewer)
    refute MapSet.member?(viewer_perms, "ncm.configs.view")
    assert MapSet.member?(Catalog.permissions_for_role(:operator), "ncm.configs.view")
    assert MapSet.member?(Catalog.permissions_for_role(:admin), "ncm.configs.restore")

    assert {:error, :forbidden} = Search.authorize_view(%{role: :viewer})
    assert :ok = Search.authorize_view(%{role: :system})
  end
end
