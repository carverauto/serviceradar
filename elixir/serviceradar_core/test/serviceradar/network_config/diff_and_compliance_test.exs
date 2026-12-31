defmodule ServiceRadar.NetworkConfig.DiffAndComplianceTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Credentials.NetworkCredentialRule
  alias ServiceRadar.Identity.RBAC.Catalog
  alias ServiceRadar.NetworkConfig.Compliance
  alias ServiceRadar.NetworkConfig.CredentialResolver
  alias ServiceRadar.NetworkConfig.Diff
  alias ServiceRadar.NetworkConfig.NcmExecution
  alias ServiceRadar.NetworkConfig.NcmExecutionTarget
  alias ServiceRadar.NetworkConfig.Orchestrator
  alias ServiceRadar.NetworkConfig.ProfileScheduler
  alias ServiceRadar.NetworkConfig.Search

  if System.get_env("SERVICERADAR_SKIP_NIF_COMPILATION") == "1" do
    @tag skip: "network_config_nif compilation is disabled"
  end

  test "diff_configs computes line counts, word spans, and unified patch via NIF" do
    rev1 = "no ip http server\ninterface Eth1\n description Old\n"
    rev2 = "ip http server\ninterface Eth1\n description New\n"

    assert {:ok, diff} = Diff.diff_configs(rev1, rev2, context_lines: 2)
    assert diff["lines_added"] == 2
    assert diff["lines_removed"] == 2
    assert diff["unified_patch"] =~ "-no ip http server"
    assert diff["unified_patch"] =~ "+ip http server"
    assert [%{"lines" => lines} | _] = diff["hunks"]
    assert Enum.any?(lines, &(length(&1["word_spans"]) > 0))
  end

  if System.get_env("SERVICERADAR_SKIP_NIF_COMPILATION") == "1" do
    @tag skip: "network_config_nif compilation is disabled"
  end

  test "diff_stanzas tracks nested parent_stanza_key and removals via NIF" do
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

  if System.get_env("SERVICERADAR_SKIP_NIF_COMPILATION") == "1" do
    @tag skip: "network_config_nif compilation is disabled"
  end

  test "compliance pack rejects negated ntp/syslog and invalid rules via NIF" do
    pack = Enum.find(Compliance.builtin_packs(), &(&1.name == "cisco-eos-mgmt-hardening"))

    ok_cfg = "no ip http server\nntp server 192.0.2.123\nlogging host 198.51.100.10\n"
    negated_cfg = "no ip http server\nno ntp server 192.0.2.123\nno logging console\n"

    assert {:ok, ok_eval} = Compliance.evaluate(ok_cfg, [], pack.rules)
    assert ok_eval["status"] == "compliant"

    assert {:ok, neg_eval} = Compliance.evaluate(negated_cfg, [], pack.rules)
    assert neg_eval["status"] == "non_compliant"
    assert neg_eval["failed_count"] == 2

    invalid_rule = [
      %{
        "id" => "bad-regex",
        "title" => "Bad",
        "severity" => "high",
        "scope" => "full",
        "requirement" => "forbidden",
        "mode" => "any",
        "match_kind" => "regex",
        "patterns" => ["[unclosed"]
      }
    ]

    assert {:error, _} = Compliance.evaluate(ok_cfg, [], invalid_rule)
  end

  test "orchestrator deterministic return_id, canary gating, and canary failure halt" do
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

    failed_canary = [
      %NcmExecutionTarget{id: "t1", device_uid: "sr:1", is_canary: true, state: :failed},
      %NcmExecutionTarget{id: "t2", device_uid: "sr:2", is_canary: false, state: :pending}
    ]

    assert [] = Orchestrator.eligible_targets(failed_canary, exec)
  end

  test "CredentialResolver selects scoped rule per device group and fails closed when unmatched" do
    rule_a = %NetworkCredentialRule{
      id: Ecto.UUID.generate(),
      enabled: true,
      priority: 10,
      provider: "ncm",
      auth_method: :username_password,
      scope_type: :agent,
      scope_value: "agent-west",
      secret_id: "sec-west",
      ssh_host_key_policy: :known_hosts
    }

    rule_b = %NetworkCredentialRule{
      id: Ecto.UUID.generate(),
      enabled: true,
      priority: 10,
      provider: "ncm",
      auth_method: :username_password,
      scope_type: :agent,
      scope_value: "agent-east",
      secret_id: "sec-east",
      ssh_host_key_policy: :known_hosts
    }

    opts = [
      rules_loader: fn _actor -> {:ok, [rule_a, rule_b]} end,
      target_matcher: fn _rule, _ctx -> true end,
      secret_resolver: fn sid, _opts ->
        {:ok, %{secret: %{username: "user-" <> sid}, value: "pw-" <> sid}}
      end
    ]

    assert {:ok, %{rule_id: id_b, username: "user-sec-east", password: returned}} =
             CredentialResolver.resolve_for_target(
               %{device_uid: "sr:east-1", agent_id: "agent-east"},
               opts
             )

    assert id_b == rule_b.id
    assert returned == "pw-" <> rule_b.secret_id

    assert {:error, :no_matching_credential_rule} =
             CredentialResolver.resolve_for_target(
               %{device_uid: "sr:north-1", agent_id: "agent-north"},
               opts
             )
  end

  test "ProfileScheduler.due?/2 honors enabled flag and cron window" do
    now = ~U[2026-12-31 12:05:00Z]

    assert ProfileScheduler.due?(%{enabled: true, schedule_cron: "0 * * * *", last_run_at: nil}, now)

    assert ProfileScheduler.due?(
             %{enabled: true, schedule_cron: "0 * * * *", last_run_at: ~U[2026-12-31 11:30:00Z]},
             now
           )

    refute ProfileScheduler.due?(
             %{enabled: true, schedule_cron: "0 * * * *", last_run_at: ~U[2026-12-31 12:01:00Z]},
             now
           )

    refute ProfileScheduler.due?(%{enabled: false, schedule_cron: "* * * * *", last_run_at: nil}, now)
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
