defmodule ServiceRadar.NetworkConfig.DiffAndComplianceTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Credentials.NativeDescriptors
  alias ServiceRadar.Credentials.NetworkCredentialRule
  alias ServiceRadar.Credentials.NetworkCredentialSecret
  alias ServiceRadar.Identity.RBAC.Catalog
  alias ServiceRadar.NetworkConfig.Checks.ExecutionKindPermission
  alias ServiceRadar.NetworkConfig.Compliance
  alias ServiceRadar.NetworkConfig.CredentialResolver
  alias ServiceRadar.NetworkConfig.Diff
  alias ServiceRadar.NetworkConfig.Downparser
  alias ServiceRadar.NetworkConfig.EnvelopeKey
  alias ServiceRadar.NetworkConfig.NcmExecution
  alias ServiceRadar.NetworkConfig.NcmExecutionTarget
  alias ServiceRadar.NetworkConfig.Orchestrator
  alias ServiceRadar.NetworkConfig.ProfileScheduler
  alias ServiceRadar.NetworkConfig.Search
  alias ServiceRadar.NetworkConfig.TargetResolver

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
    assert Enum.any?(lines, &(&1["word_spans"] != []))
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

  test "compliance pack rejects negated directives, checks AAA/secrets/SNMP, and validates wire types via NIF" do
    pack = Enum.find(Compliance.builtin_packs(), &(&1.name == "cisco-eos-mgmt-hardening"))

    ok_cfg =
      Enum.join(
        [
          "no ip http server",
          "aaa new-model",
          "service password-encryption",
          "ntp server 192.0.2.123",
          "logging host 198.51.100.10"
        ],
        "\n"
      ) <> "\n"

    negated_cfg =
      Enum.join(
        [
          "no ip http server",
          "aaa new-model",
          "service password-encryption",
          "no ntp server 192.0.2.123",
          "no logging console",
          "snmp-server community public RO"
        ],
        "\n"
      ) <> "\n"

    assert {:ok, ok_eval} = Compliance.evaluate(ok_cfg, [], pack.rules)
    assert ok_eval["status"] == "compliant"

    assert {:ok, neg_eval} = Compliance.evaluate(negated_cfg, [], pack.rules)
    assert neg_eval["status"] == "non_compliant"
    assert neg_eval["failed_count"] == 3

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

    bad_title = [%{hd(pack.rules) | "title" => 42}]
    assert {:error, _} = Compliance.validate_rules(bad_title)
  end

  if System.get_env("SERVICERADAR_SKIP_NIF_COMPILATION") == "1" do
    @tag skip: "network_config_nif compilation is disabled"
  end

  test "junos and routeros compliance packs scope NTP and SNMP rules to their sections" do
    junos_pack = Enum.find(Compliance.builtin_packs(), &(&1.name == "junos-vyos-mgmt-hardening"))
    routeros_pack = Enum.find(Compliance.builtin_packs(), &(&1.name == "routeros-mgmt-hardening"))

    junos_brace_ok = """
    system {
      services {
        ssh;
      }
      ntp {
        server 192.0.2.123;
      }
    }
    """

    junos_brace_unrelated_server = """
    system {
      services {
        ssh;
      }
      radius-server {
        server 192.0.2.55;
      }
    }
    """

    junos_brace_bad = """
    system {
      services {
        telnet;
      }
      ntp {
      }
    }
    snmp {
      community public {
        authorization read-only;
      }
    }
    """

    junos_set_ok = """
    set system services ssh
    set system ntp server 192.0.2.123
    """

    junos_set_bad = """
    set system services telnet
    set system ntp server 192.0.2.123
    set snmp community private authorization read-only
    """

    {:ok, ok_parsed} = Downparser.parse_v2(junos_brace_ok, "juniper_junos")
    {:ok, unrelated_parsed} = Downparser.parse_v2(junos_brace_unrelated_server, "juniper_junos")
    {:ok, bad_parsed} = Downparser.parse_v2(junos_brace_bad, "juniper_junos")
    {:ok, set_ok_parsed} = Downparser.parse_v2(junos_set_ok, "juniper_junos")
    {:ok, set_bad_parsed} = Downparser.parse_v2(junos_set_bad, "juniper_junos")

    assert {:ok, %{"status" => "compliant"}} =
             Compliance.evaluate(junos_brace_ok, ok_parsed.stanzas, junos_pack.rules)

    assert {:ok, %{"status" => "non_compliant", "failed_count" => 1}} =
             Compliance.evaluate(
               junos_brace_unrelated_server,
               unrelated_parsed.stanzas,
               junos_pack.rules
             )

    assert {:ok, %{"status" => "non_compliant", "failed_count" => 3}} =
             Compliance.evaluate(junos_brace_bad, bad_parsed.stanzas, junos_pack.rules)

    assert {:ok, %{"status" => "compliant"}} =
             Compliance.evaluate(junos_set_ok, set_ok_parsed.stanzas, junos_pack.rules)

    assert {:ok, %{"status" => "non_compliant", "failed_count" => 2}} =
             Compliance.evaluate(junos_set_bad, set_bad_parsed.stanzas, junos_pack.rules)

    routeros_multiline_bad = """
    /snmp community
    set [ find default=yes ] name=public
    """

    routeros_other_section_ok = """
    /interface bridge
    add name=public
    """

    {:ok, ros_bad} = Downparser.parse_v2(routeros_multiline_bad, "mikrotik_routeros")
    {:ok, ros_ok} = Downparser.parse_v2(routeros_other_section_ok, "mikrotik_routeros")

    assert {:ok, %{"status" => "non_compliant", "failed_count" => 1}} =
             Compliance.evaluate(routeros_multiline_bad, ros_bad.stanzas, routeros_pack.rules)

    assert {:ok, %{"status" => "compliant"}} =
             Compliance.evaluate(routeros_other_section_ok, ros_ok.stanzas, routeros_pack.rules)

    routeros_telnet_reordered_bad = """
    /ip service
    set telnet address=192.0.2.0/24 disabled=no
    """

    routeros_www_reordered_bad = """
    /ip service
    set disabled=no address=192.0.2.0/24 www
    """

    routeros_services_hardened_ok = """
    /ip service
    set telnet disabled=yes
    set www disabled=yes
    set www-ssl address=192.0.2.0/24 certificate=www disabled=no
    set disabled=no certificate=www www-ssl
    set [ find name=www-ssl ] certificate=www disabled=no
    /ip dns static
    set www disabled=no
    """

    routeros_find_www_bad = """
    /ip service
    set [ find default-name=www port=80 ] address=192.0.2.0/24 disabled=no
    """

    routeros_numbers_telnet_bad = """
    /ip service
    set disabled=no numbers=telnet
    """

    {:ok, ros_telnet_bad} =
      Downparser.parse_v2(routeros_telnet_reordered_bad, "mikrotik_routeros")

    {:ok, ros_www_bad} = Downparser.parse_v2(routeros_www_reordered_bad, "mikrotik_routeros")

    {:ok, ros_services_ok} =
      Downparser.parse_v2(routeros_services_hardened_ok, "mikrotik_routeros")

    {:ok, ros_find_bad} = Downparser.parse_v2(routeros_find_www_bad, "mikrotik_routeros")

    {:ok, ros_numbers_bad} =
      Downparser.parse_v2(routeros_numbers_telnet_bad, "mikrotik_routeros")

    assert {:ok, %{"status" => "non_compliant", "failed_count" => 1}} =
             Compliance.evaluate(
               routeros_telnet_reordered_bad,
               ros_telnet_bad.stanzas,
               routeros_pack.rules
             )

    assert {:ok, %{"status" => "non_compliant", "failed_count" => 1}} =
             Compliance.evaluate(
               routeros_www_reordered_bad,
               ros_www_bad.stanzas,
               routeros_pack.rules
             )

    assert {:ok, %{"status" => "non_compliant", "failed_count" => 1}} =
             Compliance.evaluate(
               routeros_find_www_bad,
               ros_find_bad.stanzas,
               routeros_pack.rules
             )

    assert {:ok, %{"status" => "non_compliant", "failed_count" => 1}} =
             Compliance.evaluate(
               routeros_numbers_telnet_bad,
               ros_numbers_bad.stanzas,
               routeros_pack.rules
             )

    routeros_continued_telnet_bad =
      "/ip service\nset telnet address=192.0.2.0/24 \\\n    disabled=no\n"

    {:ok, ros_cont_bad} =
      Downparser.parse_v2(routeros_continued_telnet_bad, "mikrotik_routeros")

    assert Enum.any?(ros_cont_bad.stanzas, &String.contains?(&1.body, "\\\n    disabled=no"))

    assert {:ok,
            %{
              "status" => "non_compliant",
              "failed_count" => 1,
              "findings" => [%{"line_start" => 2, "line_end" => 3} | _]
            }} =
             Compliance.evaluate(
               routeros_continued_telnet_bad,
               ros_cont_bad.stanzas,
               routeros_pack.rules
             )

    assert {:ok, %{"status" => "compliant"}} =
             Compliance.evaluate(
               routeros_services_hardened_ok,
               ros_services_ok.stanzas,
               routeros_pack.rules
             )
  end

  test "orchestrator deterministic return_id matches independent SHA-256 vector and varies across every identity component" do
    # Independent oracle: "ncm-" <> first 24 lowercase hex chars of SHA-256("exec-1:sr:dev-1:executing:1")
    expected_vector = "ncm-b3d204c6e44e8ade2d2f824f"

    base = Orchestrator.deterministic_return_id("exec-1", "sr:dev-1", :executing, 1)
    assert base == expected_vector

    different_exec = Orchestrator.deterministic_return_id("exec-2", "sr:dev-1", :executing, 1)
    different_device = Orchestrator.deterministic_return_id("exec-1", "sr:dev-2", :executing, 1)
    different_phase = Orchestrator.deterministic_return_id("exec-1", "sr:dev-1", :post_backup, 1)
    different_attempt = Orchestrator.deterministic_return_id("exec-1", "sr:dev-1", :executing, 2)

    all_ids = [base, different_exec, different_device, different_phase, different_attempt]
    assert length(Enum.uniq(all_ids)) == 5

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

  test "CredentialResolver enforces canonical ncm provider, purpose-to-operation policy, and explicit-rule eligibility" do
    rule_backup = %NetworkCredentialRule{
      id: Ecto.UUID.generate(),
      enabled: true,
      priority: 5,
      provider: "ncm",
      auth_method: "username_password",
      purpose: "ncm_backup",
      allowed_ports: [22],
      scope_type: :agent,
      scope_value: "agent-east",
      secret_id: "sec-backup",
      ssh_host_key_policy: :known_hosts
    }

    rule_config = %NetworkCredentialRule{
      id: Ecto.UUID.generate(),
      enabled: true,
      priority: 10,
      provider: "ncm",
      auth_method: "ssh_private_key",
      purpose: "ncm_config",
      allowed_ports: [22],
      scope_type: :agent,
      scope_value: "agent-east",
      secret_id: "sec-east",
      ssh_host_key_policy: :known_hosts
    }

    legacy_ssh_rule = %NetworkCredentialRule{
      id: Ecto.UUID.generate(),
      enabled: true,
      priority: 1,
      provider: "ssh",
      auth_method: "username_password",
      purpose: "ssh",
      allowed_ports: [22],
      scope_type: :agent,
      scope_value: "agent-east",
      secret_id: "sec-ssh",
      ssh_host_key_policy: :known_hosts
    }

    opts = [
      rules_loader: fn _actor -> {:ok, [legacy_ssh_rule, rule_backup, rule_config]} end,
      target_matcher: fn _rule, _ctx -> true end,
      secret_resolver: fn
        "sec-east", _opts ->
          {:ok,
           %{
             secret: %NetworkCredentialSecret{username: "netops-east"},
             value:
               Jason.encode!(%{
                 "private_key" =>
                   "-----BEGIN OPENSSH PRIVATE KEY-----\nsynth\n-----END OPENSSH PRIVATE KEY-----"
               })
           }}

        sid, _opts ->
          {:ok,
           %{
             secret: %NetworkCredentialSecret{username: "user-" <> sid},
             value: Jason.encode!(%{"password" => "pw-" <> sid})
           }}
      end
    ]

    # Read-only operations may select the higher-priority ncm_backup rule (ignoring non-canonical provider "ssh").
    assert {:ok, %{rule_id: backup_id, username: "user-sec-backup"}} =
             CredentialResolver.resolve_for_target(
               %{device_uid: "sr:east-1", agent_id: "agent-east", port: 22, operation: "backup"},
               opts
             )

    assert backup_id == rule_backup.id

    assert {:ok, %{rule_id: ^backup_id}} =
             CredentialResolver.resolve_for_target(
               %{
                 device_uid: "sr:east-1",
                 agent_id: "agent-east",
                 port: 22,
                 operation: "diagnostic"
               },
               opts
             )

    # Mutating operations (script, rollback) skip ncm_backup and require ncm_config.
    for op <- ["script", "rollback"] do
      assert {:ok,
              %{
                rule_id: id_cfg,
                username: "netops-east",
                password: "",
                private_key_pem: pem
              }} =
               CredentialResolver.resolve_for_target(
                 %{device_uid: "sr:east-1", agent_id: "agent-east", port: 22, operation: op},
                 opts
               )

      assert id_cfg == rule_config.id
      assert pem =~ "BEGIN OPENSSH PRIVATE KEY"
    end

    # Missing or unknown operation fails closed instead of falling back to mutation credentials.
    for bad_ctx <- [
          %{device_uid: "sr:east-1", agent_id: "agent-east", port: 22, operation: nil},
          %{device_uid: "sr:east-1", agent_id: "agent-east", port: 22},
          %{device_uid: "sr:east-1", agent_id: "agent-east", port: 22, operation: "reboot"}
        ] do
      assert {:error, :no_matching_credential_rule} =
               CredentialResolver.resolve_for_target(bad_ctx, opts)

      assert {:error, {:credential_rule_purpose_mismatch, "ncm_config"}} =
               CredentialResolver.resolve_for_target(
                 Map.put(bad_ctx, :credential_rule_id, rule_config.id),
                 Keyword.put(opts, :rule_loader, fn _id, _opts -> {:ok, rule_config} end)
               )
    end

    # Explicit ncm_backup rule or purpose cannot authorize script or rollback mutations.
    for op <- ["script", "rollback"] do
      assert {:error, {:credential_rule_purpose_mismatch, "ncm_backup"}} =
               CredentialResolver.resolve_for_target(
                 %{
                   device_uid: "sr:east-1",
                   agent_id: "agent-east",
                   port: 22,
                   operation: op,
                   credential_rule_id: rule_backup.id
                 },
                 Keyword.put(opts, :rule_loader, fn _id, _opts -> {:ok, rule_backup} end)
               )

      assert {:error, :no_matching_credential_rule} =
               CredentialResolver.resolve_for_target(
                 %{
                   device_uid: "sr:east-1",
                   agent_id: "agent-east",
                   port: 22,
                   operation: op,
                   purpose: "ncm_backup"
                 },
                 opts
               )
    end

    # Explicit rule still enforces provider, target_query, purpose, and allowed_ports.
    assert {:error, {:credential_rule_port_not_allowed, 2222}} =
             CredentialResolver.resolve_for_target(
               %{
                 device_uid: "sr:east-1",
                 agent_id: "agent-east",
                 port: 2222,
                 operation: "script",
                 credential_rule_id: rule_config.id
               },
               Keyword.put(opts, :rule_loader, fn _id, _opts -> {:ok, rule_config} end)
             )

    assert {:error, :credential_rule_target_mismatch} =
             CredentialResolver.resolve_for_target(
               %{
                 device_uid: "sr:east-1",
                 agent_id: "agent-east",
                 port: 22,
                 operation: "script",
                 credential_rule_id: rule_config.id
               },
               opts
               |> Keyword.put(:rule_loader, fn _id, _opts -> {:ok, rule_config} end)
               |> Keyword.put(:target_matcher, fn _r, _c -> false end)
             )

    assert {:error, {:unsupported_credential_provider, "ssh"}} =
             CredentialResolver.resolve_for_target(
               %{
                 device_uid: "sr:east-1",
                 agent_id: "agent-east",
                 port: 22,
                 operation: "backup",
                 credential_rule_id: legacy_ssh_rule.id
               },
               Keyword.put(opts, :rule_loader, fn _id, _opts -> {:ok, legacy_ssh_rule} end)
             )

    assert {:error, :no_matching_credential_rule} =
             CredentialResolver.resolve_for_target(
               %{device_uid: "sr:north-1", agent_id: "agent-north", operation: "backup"},
               opts
             )

    # Without a custom target_matcher, CredentialResolver scopes SRQL queries to the target device_uid.
    defmodule ScopedQueryStubResolver do
      @moduledoc false
      def resolve([%{query: q}], _opts) do
        send(self(), {:srql_query, q})

        {:ok,
         [
           %{
             entity: "devices",
             rows: [%{"uid" => "sr:east-1", "agent_id" => "agent-east"}]
           }
         ]}
      end
    end

    scoped_rule = %{rule_config | target_query: "in:devices partition:lab"}

    assert {:ok, %{rule_id: scoped_id}} =
             CredentialResolver.resolve_for_target(
               %{device_uid: "sr:east-1", agent_id: "agent-east", port: 22, operation: "script"},
               rules_loader: fn _ -> {:ok, [scoped_rule]} end,
               secret_resolver: Keyword.fetch!(opts, :secret_resolver),
               resolver: ScopedQueryStubResolver
             )

    assert scoped_id == scoped_rule.id
    assert_received {:srql_query, "in:devices uid:\"sr:east-1\" partition:lab limit:1"}
  end

  test "ProfileScheduler.due?/2 honors enabled flag and cron window" do
    now = ~U[2026-12-31 12:05:00Z]

    assert ProfileScheduler.due?(
             %{enabled: true, schedule_cron: "0 * * * *", last_run_at: nil},
             now
           )

    assert ProfileScheduler.due?(
             %{enabled: true, schedule_cron: "0 * * * *", last_run_at: ~U[2026-12-31 11:30:00Z]},
             now
           )

    refute ProfileScheduler.due?(
             %{enabled: true, schedule_cron: "0 * * * *", last_run_at: ~U[2026-12-31 12:01:00Z]},
             now
           )

    refute ProfileScheduler.due?(
             %{enabled: false, schedule_cron: "* * * * *", last_run_at: nil},
             now
           )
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
    assert Search.escape_like("EDGE_A%100\\x") == "EDGE\\_A\\%100\\\\x"
  end

  test "NativeDescriptors publishes canonical ncm descriptor only and EnvelopeKey rotates across epochs" do
    assert {:ok, descriptor} = NativeDescriptors.fetch("ncm")
    assert descriptor["supports_rules"] == true
    assert descriptor["purposes"] == ["ncm_config", "ncm_backup"]
    method_ids = Enum.map(descriptor["auth_methods"], & &1["id"])
    assert "username_password" in method_ids
    assert "ssh_private_key" in method_ids
    assert :error = NativeDescriptors.fetch("ssh")

    t0 = 1_800_000_000
    {curr, prev} = EnvelopeKey.active_keys_b64("agent-01", "inst-01", t0)
    assert byte_size(Base.decode64!(curr)) == 32
    assert byte_size(Base.decode64!(prev)) == 32
    assert curr != prev

    {next_curr, next_prev} =
      EnvelopeKey.active_keys_b64("agent-01", "inst-01", t0 + EnvelopeKey.rotation_seconds())

    assert next_prev == curr
    assert next_curr != curr

    configured =
      EnvelopeKey.configure_params(
        "agent-01",
        "inst-01",
        %{"envelope_key_b64" => Base.encode64(:binary.copy(<<0xAA>>, 32))},
        t0
      )

    assert configured["envelope_key_b64"] == curr
    assert configured["previous_envelope_key_b64"] == prev
  end

  if System.get_env("SERVICERADAR_SKIP_NIF_COMPILATION") == "1" do
    @tag skip: "network_config_nif compilation is disabled"
  end

  test "junos-vyos-mgmt-hardening matches VyOS service ntp and snmp rules in set and brace syntax" do
    pack = Enum.find(Compliance.builtin_packs(), &(&1.name == "junos-vyos-mgmt-hardening"))
    assert pack

    vyos_set = """
    set service ntp server '192.0.2.123'
    set service snmp community 'public' authorization ro
    """

    {:ok, parsed_set} = Downparser.parse_v2(vyos_set, "vyos")

    assert {:ok, eval_set} =
             Compliance.evaluate(vyos_set, parsed_set.stanzas, pack.rules)

    set_by_id = Map.new(eval_set["findings"], &{&1["rule_id"], &1["passed"]})
    assert set_by_id["junos-ntp-present"] == true
    assert set_by_id["junos-forbid-default-snmp-community"] == false

    vyos_brace = """
    service {
        ntp {
            server 192.0.2.123 {
            }
        }
        snmp {
            community 'private' {
                authorization ro
            }
        }
    }
    """

    {:ok, parsed_brace} = Downparser.parse_v2(vyos_brace, "vyos")

    assert {:ok, eval_brace} =
             Compliance.evaluate(vyos_brace, parsed_brace.stanzas, pack.rules)

    brace_by_id = Map.new(eval_brace["findings"], &{&1["rule_id"], &1["passed"]})
    assert brace_by_id["junos-ntp-present"] == true
    assert brace_by_id["junos-forbid-default-snmp-community"] == false
  end

  test "TargetResolver normalizes vendor_syntax and pool_id identically and rejects invalid rows or unassigned agents" do
    row = %{
      "uid" => "sr:edge-09",
      "ip" => "192.0.2.9",
      "agent_id" => "agent-west",
      "pool_id" => "pool-core-01",
      "metadata" => %{"vendor_syntax" => "arista_eos"}
    }

    assert {:ok,
            %{
              device_uid: "sr:edge-09",
              host: "192.0.2.9",
              vendor_syntax: "arista_eos",
              agent_id: "agent-west",
              pool_id: "pool-core-01"
            }} = TargetResolver.normalize_inventory_row(row)

    assert {:error, {:missing_device_host, "sr:edge-10"}} =
             TargetResolver.normalize_inventory_row(%{"uid" => "sr:edge-10"}, "cisco_ios")

    assert {:error, :missing_target_agent} = TargetResolver.resolve_addon_assignment(%{})
  end

  test "Orchestrator scales dispatch windows with effective timeout and ExecutionKindPermission gates rollback scripts" do
    script_exec = %NcmExecution{
      kind: :script,
      metadata: %{"timeout_seconds" => 600, "template_snapshot" => %{"timeout_seconds" => 600}}
    }

    script_target = %NcmExecutionTarget{
      state: :executing,
      metadata: %{"expected_operation" => "script"}
    }

    assert Orchestrator.effective_timeout_seconds(script_exec, script_target) == 600
    assert Orchestrator.dispatch_window_seconds(600) == 660
    assert Orchestrator.dispatch_window_seconds(30) == 120

    assert ExecutionKindPermission.required_permissions(:script, false) == ["ncm.scripts.execute"]

    assert ExecutionKindPermission.required_permissions(:script, true) == [
             "ncm.scripts.execute",
             "ncm.configs.restore"
           ]

    assert ExecutionKindPermission.required_permissions(:backup, false) == ["ncm.diagnostics.run"]

    assert ExecutionKindPermission.required_permissions(:restore, false) == [
             "ncm.configs.restore"
           ]
  end

  test "CredentialResolver ranks device overrides above network rules, decrypts enable_password, and redacts summary" do
    partition_rule = %NetworkCredentialRule{
      id: Ash.UUIDv7.generate(),
      name: "partition-default",
      enabled: true,
      priority: 1,
      provider: "ncm",
      auth_method: "username_password",
      purpose: "ncm_config",
      allowed_ports: [22],
      scope_type: :partition,
      scope_value: "lab",
      target_query: "in:devices partition:lab",
      secret_id: "sec-part",
      ssh_host_key_policy: :known_hosts
    }

    pool_rule = %NetworkCredentialRule{
      id: Ash.UUIDv7.generate(),
      name: "pool-default",
      enabled: true,
      priority: 2,
      provider: "ncm",
      auth_method: "username_password",
      purpose: "ncm_config",
      allowed_ports: [22],
      scope_type: :pool,
      scope_value: "pool-core-01",
      target_query: "in:devices",
      secret_id: "sec-pool",
      ssh_host_key_policy: :skip_verify
    }

    agent_quoted_uid_rule = %NetworkCredentialRule{
      id: Ash.UUIDv7.generate(),
      name: "agent-quoted-uid-override",
      enabled: true,
      priority: 200,
      provider: "ncm",
      auth_method: "username_password",
      purpose: "ncm_config",
      allowed_ports: [22, 2222],
      scope_type: :agent,
      scope_value: "agent-west",
      target_query: ~s(in:devices uid:"sr:edge-9"),
      secret_id: "sec-dev",
      ssh_host_key_policy: :known_hosts
    }

    login_password = Ash.UUIDv7.generate()
    enable_password = Ash.UUIDv7.generate()
    {:ok, secret_calls} = Agent.start_link(fn -> 0 end)
    on_exit(fn -> if Process.alive?(secret_calls), do: Agent.stop(secret_calls) end)

    opts = [
      rules_loader: fn _ -> {:ok, [partition_rule, pool_rule, agent_quoted_uid_rule]} end,
      target_matcher: fn _rule, _ctx -> true end,
      secret_resolver: fn
        "sec-dev", _ ->
          Agent.update(secret_calls, &(&1 + 1))

          {:ok,
           %{
             secret: %NetworkCredentialSecret{username: "override-user"},
             value:
               Jason.encode!(%{
                 "password" => login_password,
                 "enable_password" => enable_password
               })
           }}

        sid, _ ->
          Agent.update(secret_calls, &(&1 + 1))

          {:ok,
           %{
             secret: %NetworkCredentialSecret{username: "u-" <> sid},
             value: Jason.encode!(%{"password" => "pw-" <> sid})
           }}
      end
    ]

    ctx = %{
      device_uid: "sr:edge-9",
      agent_id: "agent-west",
      pool_id: "pool-core-01",
      partition: "lab",
      port: 22,
      operation: "backup"
    }

    # Default summary omits targeting/trust config and does not decrypt secrets for enable status.
    assert {:ok, redacted_summary} = CredentialResolver.describe_effective_rule(ctx, opts)
    assert Agent.get(secret_calls, & &1) == 0
    assert redacted_summary.effective_rule["rule_id"] == agent_quoted_uid_rule.id
    assert redacted_summary.effective_rule["specificity"] == "device_override"
    refute Map.has_key?(redacted_summary.effective_rule, "target_query")
    refute Map.has_key?(redacted_summary.effective_rule, "scope_value")
    refute Map.has_key?(redacted_summary.effective_rule, "allowed_ports")
    refute Map.has_key?(redacted_summary.effective_rule, "ssh_host_key_policy")
    refute Map.has_key?(redacted_summary.effective_rule, "has_enable_password")

    assert Enum.map(redacted_summary.fallback_rules, & &1["rule_id"]) == [
             pool_rule.id,
             partition_rule.id
           ]

    # Authorized summary exposes enable_password presence while still omitting targeting/trust fields and secrets.
    assert {:ok, manager_summary} =
             CredentialResolver.describe_effective_rule(
               ctx,
               Keyword.put(opts, :include_enable_password_status?, true)
             )

    assert manager_summary.effective_rule["has_enable_password"] == true
    refute Map.has_key?(manager_summary.effective_rule, "target_query")
    refute Map.has_key?(manager_summary.effective_rule, "scope_value")
    refute Map.has_key?(manager_summary.effective_rule, "allowed_ports")
    refute Map.has_key?(manager_summary.effective_rule, "ssh_host_key_policy")

    encoded = Jason.encode!(manager_summary)
    refute encoded =~ login_password
    refute encoded =~ enable_password

    assert {:ok, resolved} = CredentialResolver.resolve_for_target(ctx, opts)
    assert resolved.rule_id == agent_quoted_uid_rule.id
    assert resolved.enable_password == enable_password

    # Lazy filtering stops evaluating candidates as soon as the needed match count is reached.
    many_rules =
      for idx <- 1..8 do
        %NetworkCredentialRule{
          id: Ash.UUIDv7.generate(),
          name: "rule-#{idx}",
          enabled: true,
          priority: idx,
          provider: "ncm",
          auth_method: "username_password",
          purpose: "ncm_config",
          allowed_ports: [22],
          scope_type: :agent,
          scope_value: "agent-west",
          target_query: "in:devices",
          secret_id: "sec-#{idx}",
          ssh_host_key_policy: :known_hosts
        }
      end

    {:ok, match_calls} = Agent.start_link(fn -> 0 end)
    on_exit(fn -> if Process.alive?(match_calls), do: Agent.stop(match_calls) end)

    lazy_opts = [
      rules_loader: fn _ -> {:ok, many_rules} end,
      target_matcher: fn _rule, _ctx ->
        Agent.update(match_calls, &(&1 + 1))
        true
      end,
      secret_resolver: fn sid, _ ->
        {:ok,
         %{
           secret: %NetworkCredentialSecret{username: "u-" <> sid},
           value: Jason.encode!(%{"password" => "pw-" <> sid})
         }}
      end
    ]

    assert {:ok, _} = CredentialResolver.resolve_for_target(ctx, lazy_opts)
    assert Agent.get(match_calls, & &1) == 1

    Agent.update(match_calls, fn _ -> 0 end)
    assert {:ok, listed} = CredentialResolver.list_matching_rules(ctx, lazy_opts)
    assert length(listed) == CredentialResolver.max_candidates()
    assert Agent.get(match_calls, & &1) == CredentialResolver.max_candidates()

    # EnablePassword is reserved case-insensitively and plaintext enable_password is rejected on wire dispatch.
    assert {:error, [msg]} =
             ServiceRadar.NetworkConfig.ChasmCompiler.validate_variable_definitions([
               %{"name" => "EnablePassword", "type" => "string", "secret" => true}
             ])

    assert msg =~ "reserved"

    assert {:error, :plaintext_secrets_forbidden} =
             ServiceRadar.NetworkConfig.ReturnDispatcher.dispatch(
               "agent-west",
               "ncm-1",
               %{return_id: "ncm-plain-enable", enable_password: Ash.UUIDv7.generate()}
             )
  end

  if System.get_env("SERVICERADAR_SKIP_NIF_COMPILATION") == "1" do
    @tag skip: "network_config_nif compilation is disabled"
  end

  test "Compliance validates and evaluates all 5 YANG match kinds through the Elixir NIF boundary" do
    body =
      Jason.encode!(%{
        "system" => %{"config" => %{"hostname" => "edge01.example.net"}},
        "interfaces" => %{
          "interface" => [
            %{"name" => "Ethernet1", "config" => %{"mtu" => 9216, "prefix" => "192.0.2.1/30"}}
          ]
        }
      })

    rules = [
      %{
        "id" => "host-exists",
        "title" => "Hostname present",
        "severity" => "high",
        "scope" => "full",
        "requirement" => "required",
        "mode" => "all",
        "match_kind" => "yang_path_exists",
        "yang_path" => "/system/config/hostname"
      },
      %{
        "id" => "telnet-absent",
        "title" => "Telnet disabled",
        "severity" => "high",
        "scope" => "full",
        "requirement" => "required",
        "mode" => "all",
        "match_kind" => "yang_path_absent",
        "yang_path" => "/system/telnet-server"
      },
      %{
        "id" => "mtu-exact",
        "title" => "MTU 9216",
        "severity" => "medium",
        "scope" => "full",
        "requirement" => "required",
        "mode" => "all",
        "match_kind" => "yang_path_equals",
        "yang_path" => "/interfaces/interface[name=Ethernet1]/config/mtu",
        "value" => 9216
      },
      %{
        "id" => "host-regex",
        "title" => "Hostname naming",
        "severity" => "low",
        "scope" => "full",
        "requirement" => "required",
        "mode" => "all",
        "match_kind" => "yang_path_regex",
        "yang_path" => "/system/config/hostname",
        "patterns" => ["^edge\\d+\\.example\\.net$"]
      },
      %{
        "id" => "prefix-cidr",
        "title" => "Prefix in 192.0.2.0/24",
        "severity" => "medium",
        "scope" => "full",
        "requirement" => "required",
        "mode" => "all",
        "match_kind" => "yang_path_cidr",
        "yang_path" => "/interfaces/interface[name=Ethernet1]/config/prefix",
        "patterns" => ["192.0.2.0/24"]
      }
    ]

    assert :ok = Compliance.validate_rules(rules)
    assert {:ok, eval} = Compliance.evaluate(body, [], rules)
    assert eval["status"] == "compliant"
    assert eval["passed_count"] == 5

    mtu_finding = Enum.find(eval["findings"], &(&1["rule_id"] == "mtu-exact"))
    assert mtu_finding["yang_path"] == "/interfaces/interface[name=Ethernet1]/config/mtu"
    assert mtu_finding["actual_value"] == 9216

    bad_path = [
      %{
        "id" => "bad-path",
        "title" => "Unclosed selector",
        "severity" => "high",
        "scope" => "full",
        "requirement" => "required",
        "mode" => "all",
        "match_kind" => "yang_path_absent",
        "yang_path" => "/interfaces/interface[name=Ethernet1"
      }
    ]

    assert {:error, _} = Compliance.validate_rules(bad_path)
  end

  test "CapabilitiesProbe rejects all raw credential keys and normalizes NCM relay probe output" do
    alias ServiceRadar.NetworkConfig.CapabilitiesProbe
    alias ServiceRadar.NetworkConfig.Revision

    for key <- [
          "password",
          "client_cert_pem",
          "client_key_pem",
          "ca_cert_pem",
          "private_key_pem"
        ] do
      assert {:error, :raw_credentials_not_allowed} =
               CapabilitiesProbe.probe(%{"device_uid" => "sr:leaf-01", key => "synth"})
    end

    # Relay probe result normalizes read_verified & verified_paths from CapabilitiesJSON.
    target = %NcmExecutionTarget{
      device_uid: "sr:leaf-01",
      host: "192.0.2.10",
      vendor_syntax: "arista_eos",
      return_id: "ncm-cap-1",
      metadata: %{"gnmi_origin" => "openconfig", "resolved_port" => 6030}
    }

    relay_payload = %{
      "status" => "succeeded",
      "body" =>
        Jason.encode!(%{
          "gnmi_version" => "0.10.0",
          "supported_encodings" => ["JSON_IETF"],
          "supported_models" => [
            %{
              "name" => "openconfig-interfaces",
              "organization" => "OpenConfig",
              "version" => "3.0.0"
            }
          ],
          "read_verified" => true,
          "verified_paths" => ["/"]
        })
    }

    assert {:ok, report} =
             CapabilitiesProbe.record_relay_probe_result(target, relay_payload, nil,
               persist_capability: fn _ -> :ok end
             )

    assert report["supported"] == true
    assert report["read_verified"] == true
    assert report["config_eligibility"] == "read_verified"
    assert report["verified_paths"] == ["/"]

    # Compliance.applicable_rules_for_revision filters by representation and scoped_gnmi coverage.
    cli_pack = Enum.find(Compliance.builtin_packs(), &(&1.name == "cisco-eos-mgmt-hardening"))

    yang_scoped_rev = %Revision{
      config_format: "yang_json_ietf",
      config_kind: :scoped_gnmi,
      scope_paths: [
        %{"origin" => "openconfig", "path" => "/interfaces/interface[name=Ethernet1]/config"}
      ]
    }

    assert Compliance.applicable_rules_for_revision(cli_pack.rules, yang_scoped_rev) == []

    mixed_yang_rules = [
      %{
        "id" => "in-scope",
        "match_kind" => "yang_path_exists",
        "yang_path" => "/interfaces/interface[name=Ethernet1]/config/mtu"
      },
      %{
        "id" => "out-of-scope",
        "match_kind" => "yang_path_exists",
        "yang_path" => "/system/config/hostname"
      }
    ]

    assert [%{"id" => "in-scope"}] =
             Compliance.applicable_rules_for_revision(mixed_yang_rules, yang_scoped_rev)

    stanza_rules = [
      %{
        "id" => "stanza-mtu",
        "scope" => "stanza",
        "stanza_kind" => "interface",
        "match_kind" => "yang_path_equals",
        "yang_path" => "/config/mtu",
        "value" => 9216
      },
      %{
        "id" => "stanza-subif",
        "scope" => "stanza",
        "stanza_kind" => "interface",
        "match_kind" => "yang_path_exists",
        "yang_path" => "/subinterfaces/subinterface[index=0]/config"
      }
    ]

    interface_stanzas = [
      %{stanza_kind: "interface", yang_path: "/interfaces/interface[name=Ethernet1]"}
    ]

    assert [
             %{
               "id" => "stanza-mtu",
               "target_stanza_paths" => ["/interfaces/interface[name=Ethernet1]"]
             }
           ] =
             Compliance.applicable_rules_for_revision(
               stanza_rules,
               yang_scoped_rev,
               interface_stanzas
             )

    mixed_scope_rev = %Revision{
      config_format: "yang_json_ietf",
      config_kind: :scoped_gnmi,
      scope_paths: [
        %{"origin" => "openconfig", "path" => "/interfaces/interface[name=Ethernet1]/config/mtu"},
        %{
          "origin" => "openconfig",
          "path" => "/interfaces/interface[name=Ethernet2]/config/description"
        }
      ]
    }

    two_if_stanzas = [
      %{
        stanza_kind: "interface",
        stanza_key: "Ethernet1",
        yang_path: "/interfaces/interface[name=Ethernet1]",
        body: Jason.encode!(%{"name" => "Ethernet1", "config" => %{"mtu" => 9216}})
      },
      %{
        stanza_kind: "interface",
        stanza_key: "Ethernet2",
        yang_path: "/interfaces/interface[name=Ethernet2]",
        body: Jason.encode!(%{"name" => "Ethernet2", "config" => %{"description" => "uplink"}})
      }
    ]

    full_stanza_rule = [
      %{
        "id" => "stanza-mtu",
        "title" => "Interface MTU 9216",
        "severity" => "high",
        "scope" => "stanza",
        "stanza_kind" => "interface",
        "requirement" => "required",
        "mode" => "all",
        "match_kind" => "yang_path_equals",
        "yang_path" => "/config/mtu",
        "value" => 9216
      }
    ]

    scoped_rules =
      Compliance.applicable_rules_for_revision(full_stanza_rule, mixed_scope_rev, two_if_stanzas)

    assert [%{"target_stanza_paths" => ["/interfaces/interface[name=Ethernet1]"]}] = scoped_rules

    assert {:ok, %{"status" => "compliant", "failed_count" => 0}} =
             Compliance.evaluate("{}", two_if_stanzas, scoped_rules)
  end
end
