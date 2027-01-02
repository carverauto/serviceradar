defmodule ServiceRadar.NetworkConfig.CuePacksValidationTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.NetworkConfig.CueEvalPool
  alias ServiceRadar.NetworkConfig.CuePack
  alias ServiceRadar.NetworkConfig.CuePackSeeder
  alias ServiceRadar.NetworkConfig.DeviceIrSnapshot
  alias ServiceRadar.NetworkConfig.Downparser

  require Record

  Record.defrecordp(
    :xml_element,
    Record.extract(:xmlElement, from_lib: "xmerl/include/xmerl.hrl")
  )

  Record.defrecordp(
    :xml_attribute,
    Record.extract(:xmlAttribute, from_lib: "xmerl/include/xmerl.hrl")
  )

  Record.defrecordp(:xml_text, Record.extract(:xmlText, from_lib: "xmerl/include/xmerl.hrl"))

  defp parse_xml!(xml) when is_binary(xml) do
    {doc, []} = :xmerl_scan.string(String.to_charlist(xml), quiet: true)
    doc
  end

  defp xml_children(node, tag) when is_atom(tag) do
    if Record.is_record(node, :xmlElement) do
      node
      |> xml_element(:content)
      |> Enum.filter(&(Record.is_record(&1, :xmlElement) and xml_element(&1, :name) == tag))
    else
      []
    end
  end

  defp xml_path(node, []), do: [node]

  defp xml_path(node, [tag | rest]) when is_atom(tag) do
    node
    |> xml_children(tag)
    |> Enum.flat_map(&xml_path(&1, rest))
  end

  defp xml_find_by_child_text(nodes, child_tag, expected)
       when is_list(nodes) and is_atom(child_tag) and is_binary(expected) do
    Enum.find(nodes, fn node ->
      Enum.any?(xml_children(node, child_tag), &(xml_text_value(&1) == expected))
    end)
  end

  defp xml_attr(node, attr_name) when is_atom(attr_name) do
    node
    |> xml_element(:attributes)
    |> Enum.find_value(fn attr ->
      if Record.is_record(attr, :xmlAttribute) and xml_attribute(attr, :name) == attr_name do
        List.to_string(xml_attribute(attr, :value))
      end
    end)
  end

  defp xml_text_value(node) do
    node
    |> xml_element(:content)
    |> Enum.filter(&Record.is_record(&1, :xmlText))
    |> Enum.map_join("", &List.to_string(xml_text(&1, :value)))
  end

  setup do
    pool = start_supervised!({CueEvalPool, name: nil, advertise: false, pool_size: 2})
    {:ok, defs} = CuePackSeeder.builtin_pack_definitions()
    packs_by_key = Map.new(defs, fn d -> {{d.vendor_syntax, d.syntax_family}, d} end)
    {:ok, pool: pool, definitions: defs, packs_by_key: packs_by_key}
  end

  test "all 8 vendor packs (9 pack dirs) validate against schema.#PackContract with full manifest identity",
       %{pool: pool, definitions: defs} do
    assert length(defs) == 9

    for defn <- defs do
      bundle = CuePack.bundle_files(defn.cue_sources)

      assert {:ok, %{"valid" => true, "pack_id" => pack_id}} =
               CueEvalPool.validate_pack(bundle,
                 pool: pool,
                 pack_id: defn.pack_id,
                 version: defn.version,
                 vendor_syntax: defn.vendor_syntax,
                 syntax_family: defn.syntax_family,
                 egress_format: defn.egress_format
               )

      assert pack_id == defn.pack_id
    end
  end

  test "cisco_ios pack preserves 10-entry ordered ACLs, lossless unmodeled children, and #SecretMeta redaction",
       %{pool: pool, packs_by_key: packs} do
    pack = Map.fetch!(packs, {"cisco_ios", "indent"})
    bundle = CuePack.bundle_files(pack.cue_sources)

    raw_secret = "SynthTestCommunity2027"

    acl_lines =
      for idx <- 1..10 do
        seq = idx * 10
        action = if rem(idx, 2) == 1, do: "deny", else: "permit"
        " #{seq} #{action} ip 192.0.2.#{idx} 0.0.0.0 198.51.100.0 0.0.0.255"
      end

    cfg =
      Enum.join(
        [
          "hostname leaf01.example.net",
          "ip http server",
          "ip ssh version 2",
          "snmp-server community #{raw_secret} RO",
          "ntp server 198.51.100.10",
          "interface GigabitEthernet0/1",
          " description Uplink-Old",
          " ip address 192.0.2.1 255.255.255.252",
          " service-policy input QOS_EDGE",
          "!",
          "ip access-list extended EDGE_IN"
        ] ++
          acl_lines ++
          [
            "!",
            "telemetry ietf subscription 101",
            " encoding encode-kvgpb",
            " stream yang-push",
            "!",
            "banner motd ^Synthetic Banner^",
            "!"
          ],
        "\n"
      ) <> "\n"

    {:ok, ast} = Downparser.parse_to_ast(cfg, :indent)

    ctx = %{
      "device_uid" => "sr:leaf01",
      "vendor_syntax" => "cisco_ios",
      "config_kind" => "running",
      "includes_implicit_defaults" => true
    }

    assert {:ok, projected} = CueEvalPool.project_ast(bundle, ast, ctx, pool: pool)
    ir = projected["ir"]
    assert :ok = DeviceIrSnapshot.validate_redacted_ir(ir)
    refute Jason.encode!(ir) =~ raw_secret

    [acl] = ir["acls"]
    assert length(acl["entries"]) == 10
    assert Enum.map(acl["entries"], & &1["seq"]) == Enum.map(1..10, &(&1 * 10))

    assert Enum.map(acl["entries"], & &1["action"]) ==
             Enum.map(1..10, fn i -> if rem(i, 2) == 1, do: "deny", else: "permit" end)

    assert Enum.any?(projected["unmodeled_stanzas"], &(&1["tag"] == "telemetry"))
    assert Enum.any?(projected["unmodeled_stanzas"], &(&1["tag"] == "banner"))

    assert Enum.any?(
             projected["unmodeled_stanzas"],
             &(&1["raw"] =~ "service-policy input QOS_EDGE")
           )

    desired_iface_change = %{
      "schema_version" => "1",
      "metadata" => ir["metadata"],
      "interfaces" => [
        %{
          "name" => "GigabitEthernet0/1",
          "description" => "Uplink-New",
          "ipv4_addresses" => ["192.0.2.1 255.255.255.252"],
          "enabled" => true
        }
      ]
    }

    assert {:ok, %{"target_format" => "cli", "commands" => cmds, "payload_text" => rendered}} =
             CueEvalPool.render_egress(bundle, desired_iface_change, ir,
               pool: pool,
               target_format: "cli"
             )

    assert cmds == [
             "interface GigabitEthernet0/1",
             " description Uplink-New",
             " ip address 192.0.2.1 255.255.255.252",
             " no shutdown",
             " exit"
           ]

    assert rendered == Enum.join(cmds, "\n")

    # Unsupported alternate format must fail closed.
    assert {:error, _} =
             CueEvalPool.render_egress(bundle, desired_iface_change, ir,
               pool: pool,
               target_format: "xml"
             )

    assert {:ok, %{"passed" => false, "findings" => findings, "cve_evaluations" => []}} =
             CueEvalPool.evaluate_policy(bundle, ir, %{"includes_implicit_defaults" => true},
               pool: pool
             )

    assert Enum.any?(
             findings,
             &(&1["rule_id"] == "ncm.hygiene.http_server_disabled" and &1["status"] == "fail")
           )
  end

  test "all remaining 8 vendor packs pass ingest, compliance, supported egress mutation, and unsupported format rejection",
       %{pool: pool, packs_by_key: packs} do
    cases = [
      %{
        key: {"cisco_nxos", "indent"},
        family: :indent,
        cfg: """
        hostname nx01.example.net
        feature telnet
        snmp-server community SynthNxosComm ro
        interface Ethernet1/1
         description OldLink
         switchport mode trunk
        """,
        expect_passed: false,
        expect_rule: {"ncm.hygiene.nxos_telnet_disabled", "fail"},
        expect_unmodeled: "switchport mode trunk",
        mutation: %{
          "schema_version" => "1",
          "metadata" => %{"vendor_syntax" => "cisco_nxos", "syntax_family" => "indent"},
          "services" => %{"telnet" => %{"enabled" => false}},
          "interfaces" => [%{"name" => "Ethernet1/1", "description" => "HardenedLink"}]
        },
        expect_rendered: [
          "no feature telnet",
          "interface Ethernet1/1",
          "  description HardenedLink"
        ],
        bad_format: "xml"
      },
      %{
        key: {"arista_eos", "indent"},
        family: :indent,
        cfg: """
        hostname eos01.example.net
        management api http-commands
         protocol http
         no shutdown
        snmp-server community SynthEosComm ro
        ntp server 198.51.100.20
        """,
        expect_passed: false,
        expect_rule: {"ncm.hygiene.eos_eapi_plaintext_http_disabled", "fail"},
        expect_unmodeled: nil,
        mutation: %{
          "schema_version" => "1",
          "metadata" => %{"vendor_syntax" => "arista_eos", "syntax_family" => "indent"},
          "services" => %{"http_server" => %{"enabled" => false}}
        },
        expect_rendered: ["management api http-commands", "   no protocol http"],
        bad_format: "xml"
      },
      %{
        key: {"aruba_aoscx", "indent"},
        family: :indent,
        cfg: """
        hostname cx01.example.net
        https-server vrf mgmt
        snmp-server community SynthCxComm
        """,
        expect_passed: false,
        expect_rule: {"ncm.hygiene.aoscx_ssh_enabled", "fail"},
        expect_unmodeled: nil,
        mutation: %{
          "schema_version" => "1",
          "metadata" => %{"vendor_syntax" => "aruba_aoscx", "syntax_family" => "indent"},
          "services" => %{"ssh" => %{"enabled" => true}}
        },
        expect_rendered: ["ssh server vrf mgmt"],
        bad_format: "xml"
      },
      %{
        key: {"juniper_junos", "set"},
        family: :set,
        cfg: """
        set system host-name j01.example.net
        set system services web-management https
        delete system services telnet
        set interfaces ge-0/0/1 unit 100 description "Core-100"
        set interfaces ge-0/0/1 unit 100 family inet address 192.0.2.10/30
        set snmp community SynthJunosSet authorization read-only
        """,
        expect_passed: false,
        expect_rule: {"ncm.hygiene.junos_jweb_restricted", "fail"},
        expect_unmodeled: nil,
        mutation: %{
          "schema_version" => "1",
          "metadata" => %{
            "hostname" => "j01.example.net",
            "vendor_syntax" => "juniper_junos",
            "syntax_family" => "set"
          },
          "interfaces" => [
            %{
              "name" => "ge-0/0/1.100",
              "description" => "Core-100-New",
              "ipv4_addresses" => ["192.0.2.10/30"]
            }
          ],
          "services" => %{"https_server" => %{"enabled" => false}}
        },
        expect_rendered: [
          "set system host-name j01.example.net",
          "delete system services web-management https",
          "set interfaces ge-0/0/1 unit 100 description \"Core-100-New\"",
          "set interfaces ge-0/0/1 unit 100 family inet address 192.0.2.10/30"
        ],
        bad_format: "xml"
      },
      %{
        key: {"juniper_junos", "xml"},
        family: :xml,
        cfg: """
        <configuration>
          <system>
            <host-name>j02.example.net</host-name>
            <services>
              <telnet/>
              <web-management inactive="inactive"/>
            </services>
          </system>
          <interfaces>
            <interface>
              <name>ge-0/0/1</name>
              <unit>
                <name>200</name>
                <description>VLAN-200</description>
              </unit>
            </interface>
          </interfaces>
        </configuration>
        """,
        expect_passed: false,
        expect_rule: {"ncm.hygiene.junos_telnet_disabled", "fail"},
        expect_unmodeled: "web-management",
        mutation: %{
          "schema_version" => "1",
          "metadata" => %{
            "hostname" => "j02.example.net",
            "vendor_syntax" => "juniper_junos",
            "syntax_family" => "xml"
          },
          "interfaces" => [%{"name" => "ge-0/0/1.200", "description" => "VLAN-200-Updated"}],
          "services" => %{"telnet" => %{"enabled" => false}}
        },
        expect_rendered: fn rendered ->
          doc = parse_xml!(rendered["payload_text"])
          assert xml_element(doc, :name) == :configuration

          assert [host_node] = xml_path(doc, [:system, :"host-name"])
          assert xml_text_value(host_node) == "j02.example.net"

          assert [telnet_node] = xml_path(doc, [:system, :services, :telnet])
          assert xml_attr(telnet_node, :operation) == "delete"

          iface_node =
            doc
            |> xml_path([:interfaces, :interface])
            |> xml_find_by_child_text(:name, "ge-0/0/1")

          assert iface_node

          unit_node =
            iface_node
            |> xml_children(:unit)
            |> xml_find_by_child_text(:name, "200")

          assert unit_node
          assert [desc_node] = xml_children(unit_node, :description)
          assert xml_text_value(desc_node) == "VLAN-200-Updated"
        end,
        bad_format: "cli"
      },
      %{
        key: {"paloalto_panos", "xml"},
        family: :xml,
        cfg: """
        <config>
          <devices>
            <entry name="pa01">
              <deviceconfig>
                <system>
                  <hostname>pa01.example.net</hostname>
                  <service><disable-http>no</disable-http></service>
                </system>
              </deviceconfig>
              <vsys>
                <entry name="vsys2">
                  <rulebase>
                    <security>
                      <rules>
                        <entry name="allow-https">
                          <from><member>trust</member></from>
                          <to><member>untrust</member></to>
                          <source><member>192.0.2.0/24</member></source>
                          <destination><member>any</member></destination>
                          <service><member>service-https</member></service>
                          <action>allow</action>
                          <disabled>yes</disabled>
                        </entry>
                        <entry name="reset-ssh">
                          <action>reset-client</action>
                        </entry>
                      </rules>
                    </security>
                  </rulebase>
                </entry>
              </vsys>
            </entry>
          </devices>
        </config>
        """,
        expect_passed: false,
        expect_rule: {"ncm.hygiene.panos_http_disabled", "fail"},
        expect_unmodeled: "reset-client",
        mutation: %{
          "schema_version" => "1",
          "metadata" => %{
            "hostname" => "pa01.example.net",
            "vendor_syntax" => "paloalto_panos",
            "syntax_family" => "xml"
          },
          "firewall_policies" => [
            %{
              "name" => "panos/pa01/vsys2/security",
              "rules" => [
                %{
                  "name" => "allow-https",
                  "action" => "allow",
                  "src_zones" => ["trust"],
                  "dst_zones" => ["untrust"],
                  "disabled" => true
                }
              ]
            }
          ],
          "services" => %{"http_server" => %{"enabled" => false}}
        },
        expect_rendered: fn rendered ->
          doc = parse_xml!(rendered["payload_text"])
          assert xml_element(doc, :name) == :config

          assert [dev_entry] = xml_path(doc, [:devices, :entry])
          assert xml_attr(dev_entry, :name) == "pa01"

          assert [host_node] = xml_path(dev_entry, [:deviceconfig, :system, :hostname])
          assert xml_text_value(host_node) == "pa01.example.net"

          assert [disable_http] =
                   xml_path(dev_entry, [:deviceconfig, :system, :service, :"disable-http"])

          assert xml_text_value(disable_http) == "yes"

          assert [vsys_entry] = xml_path(dev_entry, [:vsys, :entry])
          assert xml_attr(vsys_entry, :name) == "vsys2"

          assert [rule_entry] = xml_path(vsys_entry, [:rulebase, :security, :rules, :entry])
          assert xml_attr(rule_entry, :name) == "allow-https"

          assert [from_member] = xml_path(rule_entry, [:from, :member])
          assert xml_text_value(from_member) == "trust"

          assert [to_member] = xml_path(rule_entry, [:to, :member])
          assert xml_text_value(to_member) == "untrust"

          assert [action_node] = xml_children(rule_entry, :action)
          assert xml_text_value(action_node) == "allow"

          assert [disabled_node] = xml_children(rule_entry, :disabled)
          assert xml_text_value(disabled_node) == "yes"
        end,
        bad_format: "cli"
      },
      %{
        key: {"fortinet_fortios", "brace"},
        family: :brace,
        cfg: """
        config system global
         set hostname "fg01.example.net"
         set admintimeout 15
        end
        config system interface
         edit "port1"
          set allowaccess ping http https ssh
         next
        end
        config firewall policy
         edit 10
          set action ipsec
         next
         edit 20
          set action accept
         next
        end
        config system snmp community
         edit "1"
          set name "SynthFgComm"
         next
        end
        """,
        expect_passed: false,
        expect_rule: {"ncm.hygiene.fortios_http_disabled", "fail"},
        expect_unmodeled: "admintimeout",
        mutation: %{
          "schema_version" => "1",
          "metadata" => %{
            "hostname" => "fg01-new.example.net",
            "vendor_syntax" => "fortinet_fortios",
            "syntax_family" => "brace"
          },
          "interfaces" => [%{"name" => "port1", "description" => "WAN-1"}]
        },
        expect_rendered: [
          "config system global",
          "    set hostname \"fg01-new.example.net\"",
          "end",
          "config system interface",
          "    edit \"port1\"",
          "        set alias \"WAN-1\"",
          "    next",
          "end"
        ],
        bad_format: "xml"
      },
      %{
        key: {"openconfig_gnmi", "json_ietf"},
        family: :json_ietf,
        cfg:
          ~s({"openconfig-system:system":{"config":{"hostname":"oc01.example.net"},"ssh-server":{"config":{"enable":false}}}}),
        expect_passed: false,
        expect_rule: {"ncm.hygiene.openconfig_ssh_enabled", "fail"},
        expect_unmodeled: nil,
        mutation: %{
          "schema_version" => "1",
          "metadata" => %{
            "hostname" => "oc01.example.net",
            "vendor_syntax" => "openconfig_gnmi",
            "syntax_family" => "json_ietf"
          },
          "services" => %{"ssh" => %{"enabled" => true}}
        },
        expect_rendered: fn rendered ->
          decoded = Jason.decode!(rendered["payload_text"])
          assert decoded == rendered["payload_json"]
          sys = Map.fetch!(decoded, "openconfig-system:system")
          assert get_in(sys, ["config", "hostname"]) == "oc01.example.net"
          assert get_in(sys, ["ssh-server", "config", "enable"]) == true
        end,
        bad_format: "cli"
      }
    ]

    for tc <- cases do
      pack = Map.fetch!(packs, tc.key)
      bundle = CuePack.bundle_files(pack.cue_sources)
      {:ok, ast} = Downparser.parse_to_ast(tc.cfg, tc.family)

      ctx = %{
        "device_uid" => "sr:test",
        "vendor_syntax" => pack.vendor_syntax,
        "config_kind" => "running",
        "includes_implicit_defaults" => false
      }

      assert {:ok, projected} = CueEvalPool.project_ast(bundle, ast, ctx, pool: pool)
      ir = projected["ir"]
      assert :ok = DeviceIrSnapshot.validate_redacted_ir(ir)
      assert ir["metadata"]["vendor_syntax"] == pack.vendor_syntax
      refute Jason.encode!(ir) =~ "Synth"

      if tc.expect_unmodeled do
        assert Enum.any?(projected["unmodeled_stanzas"], &(&1["raw"] =~ tc.expect_unmodeled)),
               "expected #{inspect(tc.key)} unmodeled_stanzas to contain #{tc.expect_unmodeled}"
      end

      assert {:ok, policy} =
               CueEvalPool.evaluate_policy(bundle, ir, %{"includes_implicit_defaults" => false},
                 pool: pool
               )

      assert policy["passed"] == tc.expect_passed
      assert policy["cve_evaluations"] == []
      {rule_id, rule_status} = tc.expect_rule

      assert Enum.any?(
               policy["findings"],
               &(&1["rule_id"] == rule_id and &1["status"] == rule_status)
             )

      assert {:ok, rendered} =
               CueEvalPool.render_egress(bundle, tc.mutation, ir,
                 pool: pool,
                 target_format: pack.egress_format
               )

      assert rendered["target_format"] == pack.egress_format
      assert rendered["payload_text"] != ""

      case tc.expect_rendered do
        fun when is_function(fun, 1) ->
          fun.(rendered)

        expected_cmds when is_list(expected_cmds) ->
          assert rendered["commands"] == expected_cmds
          assert rendered["payload_text"] == Enum.join(expected_cmds, "\n")
      end

      assert {:error, _} =
               CueEvalPool.render_egress(bundle, tc.mutation, ir,
                 pool: pool,
                 target_format: tc.bad_format
               )
    end
  end

  test "cisco_ios preserves standard ACLs, grouped numbered ACLs, trailing qualifiers, grouped prefix-lists with ge/le, and strict SSH/telnet compliance",
       %{pool: pool, packs_by_key: packs} do
    pack = Map.fetch!(packs, {"cisco_ios", "indent"})
    bundle = CuePack.bundle_files(pack.cue_sources)

    cfg = """
    hostname acl01.example.net
    ip ssh version 1
    line vty 0 4
     transport input all
    !
    ip access-list extended WEB_IN
     10 permit tcp 198.51.100.0/24 203.0.113.0/24 eq 443
     20 permit tcp any eq 443 any established
    !
    ip access-list standard MGMT
     10 permit 192.0.2.0/24
    !
    access-list 101 deny ip 192.0.2.0 0.0.0.255 any
    access-list 101 permit tcp 198.51.100.0 0.0.0.255 203.0.113.0 0.0.0.255 eq 443
    ip prefix-list EDGE_OUT seq 10 permit 192.0.2.0/24 ge 25 le 28
    ip prefix-list EDGE_OUT seq 20 deny 0.0.0.0/0 le 32
    tacacs-server host 198.51.100.5 key SynthTacacsKey2027
    snmp-server user netops netopsgrp v3 auth sha SynthAuthPass2027 priv aes SynthPrivPass2027
    """

    {:ok, ast} = Downparser.parse_to_ast(cfg, :indent)

    ctx = %{
      "device_uid" => "sr:acl01",
      "vendor_syntax" => "cisco_ios",
      "config_kind" => "running",
      "includes_implicit_defaults" => true
    }

    assert {:ok, projected} = CueEvalPool.project_ast(bundle, ast, ctx, pool: pool)
    ir = projected["ir"]
    assert :ok = DeviceIrSnapshot.validate_redacted_ir(ir)
    refute Jason.encode!(ir) =~ "Synth"

    assert ir["services"]["ssh"]["version"] == 1
    assert ir["services"]["telnet"]["enabled"] == true

    # Numbered ACL 101 grouped into a single ACL with 2 ordered entries.
    acl101 = Enum.find(ir["acls"], &(&1["name"] == "101"))
    assert length(acl101["entries"]) == 2

    # Prefix-list EDGE_OUT grouped into a single list with ge/le preserved.
    [pl] = ir["prefix_lists"]
    assert pl["name"] == "EDGE_OUT"
    assert [e1, e2] = pl["entries"]
    assert e1["seq"] == 10 and e1["ge"] == 25 and e1["le"] == 28
    assert e2["seq"] == 20 and e2["le"] == 32

    assert {:ok, %{"passed" => false, "findings" => findings}} =
             CueEvalPool.evaluate_policy(bundle, ir, %{"includes_implicit_defaults" => true},
               pool: pool
             )

    assert Enum.any?(
             findings,
             &(&1["rule_id"] == "ncm.hygiene.ssh_v2" and &1["status"] == "fail")
           )

    assert Enum.any?(
             findings,
             &(&1["rule_id"] == "ncm.hygiene.telnet_disabled" and &1["status"] == "fail")
           )

    assert {:ok, %{"commands" => cmds, "payload_text" => rendered}} =
             CueEvalPool.render_egress(bundle, ir, ir, pool: pool, target_format: "cli")

    assert " 10 permit tcp 198.51.100.0/24 203.0.113.0/24 eq 443" in cmds
    assert " 20 permit tcp any eq 443 any established" in cmds
    assert "ip access-list standard MGMT" in cmds
    assert " 10 permit 192.0.2.0/24" in cmds
    refute rendered =~ "10 permit ip 192.0.2.0/24 any"
    assert "access-list 101 deny ip 192.0.2.0 0.0.0.255 any" in cmds

    assert "access-list 101 permit tcp 198.51.100.0 0.0.0.255 203.0.113.0 0.0.0.255 eq 443" in cmds

    assert "ip prefix-list EDGE_OUT seq 10 permit 192.0.2.0/24 ge 25 le 28" in cmds
    assert "ip prefix-list EDGE_OUT seq 20 deny 0.0.0.0/0 le 32" in cmds
  end

  test "juniper_junos set traverses depth > 10, preserves unrecognized firewall terms as unmodeled, and rejects unitless IP render",
       %{pool: pool, packs_by_key: packs} do
    pack = Map.fetch!(packs, {"juniper_junos", "set"})
    bundle = CuePack.bundle_files(pack.cue_sources)

    deep_line =
      "set routing-instances ri1 protocols bgp group g1 family inet unicast loops 2 neighbor 198.51.100.2 peer-as 65001"

    cfg = """
    set system host-name j04.example.net
    #{deep_line}
    set firewall family inet filter EDGE term count-only then count pkt-counter
    """

    {:ok, ast} = Downparser.parse_to_ast(cfg, :set)

    ctx = %{
      "device_uid" => "sr:j04",
      "vendor_syntax" => "juniper_junos",
      "config_kind" => "running"
    }

    assert {:ok, projected} = CueEvalPool.project_ast(bundle, ast, ctx, pool: pool)

    assert Enum.any?(projected["unmodeled_stanzas"], &(&1["raw"] == deep_line))
    assert Enum.any?(projected["unmodeled_stanzas"], &(&1["raw"] =~ "count pkt-counter"))
    refute Map.has_key?(projected["ir"], "acls")

    bad_unitless = %{
      "schema_version" => "1",
      "metadata" => %{"vendor_syntax" => "juniper_junos", "syntax_family" => "set"},
      "interfaces" => [%{"name" => "ge-0/0/1", "ipv4_addresses" => ["192.0.2.10/30"]}]
    }

    assert {:error, _} =
             CueEvalPool.render_egress(bundle, bad_unitless, %{},
               pool: pool,
               target_format: "cli"
             )
  end

  test "wildcard-src + any-dst + port and dual-wildcard + port ACL entries round-trip across 4 CLI vendors",
       %{pool: pool, packs_by_key: packs} do
    cases = [
      {"cisco_ios", "ip access-list extended MIXED_ACL", " ", [" exit"]},
      {"cisco_nxos", "ip access-list MIXED_ACL", "  ", []},
      {"arista_eos", "ip access-list MIXED_ACL", "   ", []},
      {"aruba_aoscx", "access-list ip MIXED_ACL", "    ", []}
    ]

    for {vendor, header, indent, trailer} <- cases do
      pack = Map.fetch!(packs, {vendor, "indent"})
      bundle = CuePack.bundle_files(pack.cue_sources)

      cfg = """
      #{header}
       10 permit tcp 198.51.100.0 0.0.0.255 203.0.113.0 0.0.0.255 eq 443
       40 permit udp 198.51.100.0 0.0.0.255 any eq 123
      """

      {:ok, ast} = Downparser.parse_to_ast(cfg, :indent)
      ctx = %{"device_uid" => "sr:acl-mix", "vendor_syntax" => vendor, "config_kind" => "running"}

      assert {:ok, %{"ir" => ir}} = CueEvalPool.project_ast(bundle, ast, ctx, pool: pool)
      acl_desired = Map.take(ir, ["schema_version", "metadata", "acls"])

      assert {:ok, %{"commands" => cmds, "payload_text" => rendered}} =
               CueEvalPool.render_egress(bundle, acl_desired, ir,
                 pool: pool,
                 target_format: "cli"
               )

      expected_cmds =
        [
          header,
          "#{indent}10 permit tcp 198.51.100.0 0.0.0.255 203.0.113.0 0.0.0.255 eq 443",
          "#{indent}40 permit udp 198.51.100.0 0.0.0.255 any eq 123"
        ] ++ trailer

      assert cmds == expected_cmds
      assert rendered == Enum.join(expected_cmds, "\n")
    end
  end

  test "IOS preserves vrf forwarding and CLI packs keep qualified NTP lines lossless",
       %{pool: pool, packs_by_key: packs} do
    ios_pack = Map.fetch!(packs, {"cisco_ios", "indent"})
    ios_bundle = CuePack.bundle_files(ios_pack.cue_sources)

    ios_cfg = """
    hostname ios-vrf.example.net
    interface GigabitEthernet0/1
     vrf forwarding BLUE
     ip address 192.0.2.1 255.255.255.252
    interface GigabitEthernet0/2
     ip vrf forwarding RED
    ntp server vrf BLUE 192.0.2.10 prefer
    ntp server 198.51.100.10
    """

    {:ok, ast} = Downparser.parse_to_ast(ios_cfg, :indent)

    ctx = %{
      "device_uid" => "sr:ios-vrf",
      "vendor_syntax" => "cisco_ios",
      "config_kind" => "running"
    }

    assert {:ok, projected} = CueEvalPool.project_ast(ios_bundle, ast, ctx, pool: pool)

    ifaces = Map.new(projected["ir"]["interfaces"], &{&1["name"], &1})
    assert ifaces["GigabitEthernet0/1"]["vrf"] == "BLUE"
    assert ifaces["GigabitEthernet0/2"]["vrf"] == "RED"
    assert projected["ir"]["services"]["ntp"]["servers"] == ["198.51.100.10"]

    assert Enum.any?(
             projected["unmodeled_stanzas"],
             &(&1["raw"] =~ "ntp server vrf BLUE 192.0.2.10 prefer")
           )

    refute Enum.any?(projected["external_dependencies"], &(&1["target"] == "vrf"))
  end

  test "Junos separates physical and unit admin state and PAN-OS targets observed device and bounds NTP",
       %{pool: pool, packs_by_key: packs} do
    jset_bundle =
      packs |> Map.fetch!({"juniper_junos", "set"}) |> then(&CuePack.bundle_files(&1.cue_sources))

    jset_cfg = """
    set interfaces ge-0/0/0 disable
    set interfaces ge-0/0/0 unit 100 family inet address 192.0.2.1/24
    """

    {:ok, jast} = Downparser.parse_to_ast(jset_cfg, :set)

    jctx = %{
      "device_uid" => "sr:j-ifd",
      "vendor_syntax" => "juniper_junos",
      "config_kind" => "running"
    }

    assert {:ok, %{"ir" => jir}} = CueEvalPool.project_ast(jset_bundle, jast, jctx, pool: pool)

    jifaces = Map.new(jir["interfaces"], &{&1["name"], &1})
    assert jifaces["ge-0/0/0"]["enabled"] == false
    assert jifaces["ge-0/0/0.100"]["enabled"] == true

    ambiguous_unit_enable = %{
      "schema_version" => "1",
      "metadata" => %{"vendor_syntax" => "juniper_junos", "syntax_family" => "set"},
      "interfaces" => [%{"name" => "ge-0/0/0.100", "enabled" => true}]
    }

    assert {:error, _} =
             CueEvalPool.render_egress(jset_bundle, ambiguous_unit_enable, jir,
               pool: pool,
               target_format: "cli"
             )

    pan_bundle =
      packs
      |> Map.fetch!({"paloalto_panos", "xml"})
      |> then(&CuePack.bundle_files(&1.cue_sources))

    pan_cfg = """
    <config><devices><entry name="pa01"><deviceconfig><system><hostname>pa01.example.net</hostname><service><disable-http>no</disable-http></service></system></deviceconfig></entry></devices></config>
    """

    {:ok, past} = Downparser.parse_to_ast(pan_cfg, :xml)

    pctx = %{
      "device_uid" => "sr:pa01",
      "vendor_syntax" => "paloalto_panos",
      "config_kind" => "running"
    }

    assert {:ok, %{"ir" => pir}} = CueEvalPool.project_ast(pan_bundle, past, pctx, pool: pool)

    svc_only = %{
      "schema_version" => "1",
      "metadata" => %{"vendor_syntax" => "paloalto_panos", "syntax_family" => "xml"},
      "services" => %{"http_server" => %{"enabled" => false}}
    }

    assert {:ok, %{"payload_text" => xml}} =
             CueEvalPool.render_egress(pan_bundle, svc_only, pir,
               pool: pool,
               target_format: "xml"
             )

    pan_doc = parse_xml!(xml)
    assert xml_element(pan_doc, :name) == :config
    assert [dev_entry] = xml_path(pan_doc, [:devices, :entry])
    assert xml_attr(dev_entry, :name) == "pa01"

    assert [disable_http] =
             xml_path(dev_entry, [:deviceconfig, :system, :service, :"disable-http"])

    assert xml_text_value(disable_http) == "yes"

    too_many_ntp = %{
      "schema_version" => "1",
      "metadata" => %{"vendor_syntax" => "paloalto_panos", "syntax_family" => "xml"},
      "services" => %{"ntp" => %{"servers" => ["192.0.2.1", "192.0.2.2", "192.0.2.3"]}}
    }

    assert {:error, _} =
             CueEvalPool.render_egress(pan_bundle, too_many_ntp, pir,
               pool: pool,
               target_format: "xml"
             )
  end

  test "opaque ACL edits fail closed across all 4 CLI packs when action or seq conflicts with raw",
       %{pool: pool, packs_by_key: packs} do
    cases = [
      {"cisco_ios", "ip access-list extended WEB_IN"},
      {"cisco_nxos", "ip access-list WEB_IN"},
      {"arista_eos", "ip access-list WEB_IN"},
      {"aruba_aoscx", "access-list ip WEB_IN"}
    ]

    for {vendor, header} <- cases do
      bundle =
        packs |> Map.fetch!({vendor, "indent"}) |> then(&CuePack.bundle_files(&1.cue_sources))

      cfg = """
      #{header}
       20 permit tcp any eq 443 any established
      """

      {:ok, ast} = Downparser.parse_to_ast(cfg, :indent)
      ctx = %{"device_uid" => "sr:opaque", "vendor_syntax" => vendor, "config_kind" => "running"}
      assert {:ok, %{"ir" => ir}} = CueEvalPool.project_ast(bundle, ast, ctx, pool: pool)

      mutated_action =
        put_in(ir, ["acls", Access.at(0), "entries", Access.at(0), "action"], "deny")

      assert {:error, _} =
               CueEvalPool.render_egress(bundle, mutated_action, ir,
                 pool: pool,
                 target_format: "cli"
               )

      mutated_seq = put_in(ir, ["acls", Access.at(0), "entries", Access.at(0), "seq"], 30)

      assert {:error, _} =
               CueEvalPool.render_egress(bundle, mutated_seq, ir,
                 pool: pool,
                 target_format: "cli"
               )

      inconsistent_struct = %{
        "schema_version" => "1",
        "metadata" => %{"vendor_syntax" => vendor, "syntax_family" => "indent"},
        "acls" => [
          %{
            "name" => "WEB_IN",
            "family" => "ipv4",
            "entries" => [
              %{
                "seq" => 10,
                "action" => "permit",
                "protocol" => "tcp",
                "src" => "192.0.2.0/24",
                "dst" => "any",
                "raw" => "10 deny ip any any"
              }
            ]
          }
        ]
      }

      assert {:error, _} =
               CueEvalPool.render_egress(bundle, inconsistent_struct, %{},
                 pool: pool,
                 target_format: "cli"
               )
    end
  end

  test "R98 & R104: Junos set evaluates ancestor deactivate/activate/delete and projects 1000-line configs under 5000ms",
       %{pool: pool, packs_by_key: packs} do
    bundle =
      packs |> Map.fetch!({"juniper_junos", "set"}) |> then(&CuePack.bundle_files(&1.cue_sources))

    ctx = %{
      "device_uid" => "sr:j-anc",
      "vendor_syntax" => "juniper_junos",
      "config_kind" => "running"
    }

    deactivated_cfg = """
    set system services ssh
    set system services telnet
    deactivate system services
    """

    {:ok, ast1} = Downparser.parse_to_ast(deactivated_cfg, :set)
    assert {:ok, %{"ir" => ir1}} = CueEvalPool.project_ast(bundle, ast1, ctx, pool: pool)
    assert ir1["services"]["telnet"]["enabled"] == false
    refute Map.has_key?(ir1["services"], "ssh")

    reactivated_cfg = deactivated_cfg <> "activate system services\n"
    {:ok, ast2} = Downparser.parse_to_ast(reactivated_cfg, :set)
    assert {:ok, %{"ir" => ir2}} = CueEvalPool.project_ast(bundle, ast2, ctx, pool: pool)
    assert ir2["services"]["telnet"]["enabled"] == true
    assert ir2["services"]["ssh"]["enabled"] == true

    # R98: deactivate parent -> deactivate telnet -> activate parent keeps telnet disabled
    selective_reactivated_cfg = """
    set system services ssh
    set system services telnet
    deactivate system services
    deactivate system services telnet
    activate system services
    """

    {:ok, ast_r98} = Downparser.parse_to_ast(selective_reactivated_cfg, :set)
    assert {:ok, %{"ir" => ir_r98}} = CueEvalPool.project_ast(bundle, ast_r98, ctx, pool: pool)
    assert ir_r98["services"]["ssh"]["enabled"] == true
    assert ir_r98["services"]["telnet"]["enabled"] == false

    deleted_then_activated_cfg = """
    set system services telnet
    delete system services
    activate system services
    """

    {:ok, ast3} = Downparser.parse_to_ast(deleted_then_activated_cfg, :set)
    assert {:ok, %{"ir" => ir3}} = CueEvalPool.project_ast(bundle, ast3, ctx, pool: pool)
    assert ir3["services"]["telnet"]["enabled"] == false

    # R104: 1,000-line Junos set config projects cleanly under 5,000ms
    lines =
      [
        "set system host-name scale01.example.net",
        "set system services ssh"
      ] ++
        for i <- 1..998 do
          unit = rem(i, 4000) + 1
          "set interfaces ge-0/0/#{rem(i, 48)} unit #{unit} description \"Port-#{i}\""
        end

    large_cfg = Enum.join(lines, "\n") <> "\n"
    started_ms = System.monotonic_time(:millisecond)
    assert {:ok, large_ast} = Downparser.parse_to_ast(large_cfg, :set)
    assert {:ok, large_proj} = CueEvalPool.project_ast(bundle, large_ast, ctx, pool: pool)
    elapsed_ms = System.monotonic_time(:millisecond) - started_ms
    assert elapsed_ms < 5_000, "1000-line Junos set projection took #{elapsed_ms}ms"
    assert large_proj["ir"]["metadata"]["hostname"] == "scale01.example.net"
    assert length(large_proj["ir"]["interfaces"]) >= 48
  end

  test "Junos set handles 1000-line pure set firewall filter terms and ~950-line mixed set/delete/deactivate under 5000ms",
       %{pool: pool, packs_by_key: packs} do
    bundle =
      packs |> Map.fetch!({"juniper_junos", "set"}) |> then(&CuePack.bundle_files(&1.cue_sources))

    ctx = %{
      "device_uid" => "sr:j-fw-scale",
      "vendor_syntax" => "juniper_junos",
      "config_kind" => "running"
    }

    actions = ["accept", "discard", "reject"]

    fw_lines =
      [
        "set system host-name fwscale01.example.net",
        "set system services ssh"
      ] ++
        for i <- 1..998 do
          act = Enum.at(actions, rem(i, 3))
          "set firewall family inet filter EDGE_IN term t#{i} then #{act}"
        end

    fw_cfg = Enum.join(fw_lines, "\n") <> "\n"
    started_fw_ms = System.monotonic_time(:millisecond)
    assert {:ok, fw_ast} = Downparser.parse_to_ast(fw_cfg, :set)
    assert {:ok, fw_proj} = CueEvalPool.project_ast(bundle, fw_ast, ctx, pool: pool)
    elapsed_fw_ms = System.monotonic_time(:millisecond) - started_fw_ms

    assert elapsed_fw_ms < 5_000,
           "1000-line Junos firewall set projection took #{elapsed_fw_ms}ms"

    assert fw_proj["ir"]["metadata"]["hostname"] == "fwscale01.example.net"
    assert fw_proj["ir"]["services"]["ssh"]["enabled"] == true
    assert [%{"name" => "EDGE_IN", "entries" => fw_entries}] = fw_proj["ir"]["acls"]
    assert length(fw_entries) == 998
    assert hd(fw_entries)["raw"] == "t1"
    assert hd(fw_entries)["action"] == "deny"
    assert List.last(fw_entries)["raw"] == "t998"
    assert List.last(fw_entries)["action"] == "deny"

    mixed_lines =
      [
        "set system host-name mixscale01.example.net",
        "set system services ssh",
        "set system services telnet",
        "deactivate system services",
        "deactivate system services telnet",
        "activate system services",
        "set snmp community \"old-comm\" authorization read-write",
        "set snmp community \"synth-comm-1\" authorization read-only",
        "delete snmp community \"old-comm\"",
        "set interfaces et-0/0/1 unit 0 description \"Deleted-Uplink\"",
        "delete interfaces et-0/0/1",
        "set interfaces et-0/0/2 unit 0 description \"Deactivated-Uplink\"",
        "deactivate interfaces et-0/0/2",
        "set interfaces et-0/0/3 unit 0 description \"Active-Uplink\""
      ] ++
        for(
          i <- 1..900,
          do: "set interfaces ge-0/0/#{rem(i, 48)} unit #{i} description \"Port-#{i}\""
        ) ++
        for(i <- 1..20, do: "delete interfaces ge-0/0/#{rem(i, 48)} unit #{i}") ++
        for(i <- 21..40, do: "deactivate interfaces ge-0/0/#{rem(i, 48)} unit #{i}")

    mixed_cfg = Enum.join(mixed_lines, "\n") <> "\n"
    started_mix_ms = System.monotonic_time(:millisecond)
    assert {:ok, mix_ast} = Downparser.parse_to_ast(mixed_cfg, :set)
    assert {:ok, mix_proj} = CueEvalPool.project_ast(bundle, mix_ast, ctx, pool: pool)
    elapsed_mix_ms = System.monotonic_time(:millisecond) - started_mix_ms

    assert elapsed_mix_ms < 5_000,
           "mixed Junos set/delete/deactivate projection took #{elapsed_mix_ms}ms"

    assert mix_proj["ir"]["metadata"]["hostname"] == "mixscale01.example.net"
    assert mix_proj["ir"]["services"]["ssh"]["enabled"] == true
    assert mix_proj["ir"]["services"]["telnet"]["enabled"] == false

    sha12 = fn val ->
      :sha256 |> :crypto.hash(val) |> Base.encode16(case: :lower) |> binary_part(0, 12)
    end

    assert [snmp_comm] = mix_proj["ir"]["services"]["snmp"]["communities"]
    assert length(mix_proj["ir"]["services"]["snmp"]["communities"]) == 1
    assert snmp_comm["access"] == "ro"
    assert snmp_comm["community_meta"]["sha256_prefix"] == sha12.("synth-comm-1")
    refute snmp_comm["community_meta"]["sha256_prefix"] == sha12.("old-comm")

    if_names = MapSet.new(mix_proj["ir"]["interfaces"], & &1["name"])
    assert MapSet.member?(if_names, "et-0/0/3.0")
    refute MapSet.member?(if_names, "et-0/0/1.0")
    refute MapSet.member?(if_names, "et-0/0/2.0")
    assert length(mix_proj["ir"]["interfaces"]) >= 48
  end

  test "IOS AAA preserves ports and unmodeled qualifiers, omits global tacacs host, and fingerprints real secret values",
       %{pool: pool, packs_by_key: packs} do
    bundle =
      packs |> Map.fetch!({"cisco_ios", "indent"}) |> then(&CuePack.bundle_files(&1.cue_sources))

    sha12 = fn val ->
      :sha256 |> :crypto.hash(val) |> Base.encode16(case: :lower) |> binary_part(0, 12)
    end

    suffix = Integer.to_string(:erlang.unique_integer([:positive]))
    auth_secret = "auth-test-#{suffix}"
    priv_secret = "priv-test-#{suffix}"
    tacacs_secret = "tacacs-test-#{suffix}"
    user_secret = "$9$scrypt-test-#{suffix}"
    view_secret = "view-test-#{suffix}"
    rad_secret = "rad-test-#{suffix}"

    cfg = """
    hostname aaa01.example.net
    snmp-server user netops netopsgrp v3 auth sha #{auth_secret} priv aes 128 #{priv_secret}
    username netops privilege 15 secret 9 #{user_secret}
    username viewops view ops secret 0 #{view_secret}
    username readonly privilege 5
    radius server AUTH
     address ipv4 192.0.2.10 auth-port 18120 acct-port 18130
     key 7 #{rad_secret}
    tacacs-server host 198.51.100.20 port 4949 single-connection key 7 #{tacacs_secret}
    """

    {:ok, ast} = Downparser.parse_to_ast(cfg, :indent)

    ctx = %{
      "device_uid" => "sr:aaa01",
      "vendor_syntax" => "cisco_ios",
      "config_kind" => "running"
    }

    assert {:ok, projected} = CueEvalPool.project_ast(bundle, ast, ctx, pool: pool)
    scrubbed_unmodeled = DeviceIrSnapshot.scrub_unmodeled_stanzas(projected["unmodeled_stanzas"])
    ir = Map.put(projected["ir"], "unmodeled_stanzas", scrubbed_unmodeled)
    assert :ok = DeviceIrSnapshot.validate_redacted_ir(ir)
    assert :ok = DeviceIrSnapshot.validate_redacted_unmodeled_stanzas(scrubbed_unmodeled)
    refute Jason.encode!(ir) =~ priv_secret
    refute Jason.encode!(ir) =~ tacacs_secret
    refute Jason.encode!(ir) =~ user_secret
    refute Jason.encode!(ir) =~ view_secret
    refute Jason.encode!(ir) =~ rad_secret

    [snmp_user] = ir["services"]["snmp"]["v3_users"]
    assert snmp_user["priv_proto"] == "aes-128"
    assert snmp_user["priv_meta"]["sha256_prefix"] == sha12.(priv_secret)
    refute snmp_user["priv_meta"]["sha256_prefix"] == sha12.("128")

    users_by_name = Map.new(ir["aaa"]["local_users"], &{&1["username"], &1})
    assert users_by_name["netops"]["privilege"] == 15
    assert users_by_name["netops"]["password_meta"]["format"] == "scrypt"
    assert users_by_name["netops"]["password_meta"]["sha256_prefix"] == sha12.(user_secret)
    assert users_by_name["readonly"]["privilege"] == 5
    refute Map.has_key?(users_by_name["readonly"], "password_meta")

    assert Enum.any?(
             scrubbed_unmodeled,
             &(&1["raw"] =~ "username viewops view ops" and &1["raw"] =~ "<redacted>")
           )

    [rad] = ir["aaa"]["radius_servers"]
    assert rad["host"] == "192.0.2.10"
    assert rad["port"] == 18_120
    assert rad["secret_meta"]["format"] == "type7"
    assert rad["secret_meta"]["sha256_prefix"] == sha12.(rad_secret)

    [tac] = ir["aaa"]["tacacs_servers"]
    assert tac["host"] == "198.51.100.20"
    assert tac["port"] == 4949
    assert tac["secret_meta"]["format"] == "type7"
    assert tac["secret_meta"]["sha256_prefix"] == sha12.(tacacs_secret)
    refute tac["secret_meta"]["sha256_prefix"] == sha12.("7")

    assert Enum.any?(
             projected["external_dependencies"],
             &(&1["kind"] == "radius_auth" and &1["target"] == "192.0.2.10" and
                 &1["port"] == 18_120)
           )

    assert Enum.any?(
             projected["external_dependencies"],
             &(&1["kind"] == "tacacs_auth" and &1["target"] == "198.51.100.20" and
                 &1["port"] == 4949)
           )

    assert Enum.any?(projected["unmodeled_stanzas"], &(&1["raw"] =~ "acct-port 18130"))
    assert Enum.any?(projected["unmodeled_stanzas"], &(&1["raw"] =~ "single-connection"))

    assert {:ok, %{"external_dependencies" => unify_deps}} =
             CueEvalPool.unify_diff(bundle, ir, ir, pool: pool)

    assert Enum.any?(
             unify_deps,
             &(&1["kind"] == "radius_auth" and &1["target"] == "192.0.2.10" and
                 &1["port"] == 18_120)
           )

    assert Enum.any?(
             unify_deps,
             &(&1["kind"] == "tacacs_auth" and &1["target"] == "198.51.100.20" and
                 &1["port"] == 4949)
           )

    # Global TACACS key without any host must not invent a fictitious "global" server/dependency.
    global_only_cfg = "hostname aaa02.example.net\ntacacs-server key 7 SynthGlobalOnly\n"
    {:ok, gast} = Downparser.parse_to_ast(global_only_cfg, :indent)
    assert {:ok, gproj} = CueEvalPool.project_ast(bundle, gast, ctx, pool: pool)
    refute Map.has_key?(gproj["ir"]["aaa"] || %{}, "tacacs_servers")
    refute Enum.any?(gproj["external_dependencies"], &(&1["target"] == "global"))
    assert Enum.any?(gproj["unmodeled_stanzas"], &(&1["raw"] =~ "tacacs-server key"))
  end

  test "FortiOS splits multi-value quoted firewall members and preserves spaces on round-trip",
       %{pool: pool, packs_by_key: packs} do
    bundle =
      packs
      |> Map.fetch!({"fortinet_fortios", "brace"})
      |> then(&CuePack.bundle_files(&1.cue_sources))

    cfg = """
    config firewall policy
        edit 1
            set srcintf "port1" "port2"
            set dstintf "wan1" "wan2"
            set srcaddr "SITE A" "SITE-B"
            set dstaddr "CORP NET" "DMZ"
            set service "HTTP" "My Custom App"
            set action accept
        next
    end
    """

    {:ok, ast} = Downparser.parse_to_ast(cfg, :brace)

    ctx = %{
      "device_uid" => "sr:fg-multi",
      "vendor_syntax" => "fortinet_fortios",
      "config_kind" => "running"
    }

    assert {:ok, %{"ir" => ir}} = CueEvalPool.project_ast(bundle, ast, ctx, pool: pool)

    [%{"rules" => [rule]}] = ir["firewall_policies"]
    assert rule["src_zones"] == ["port1", "port2"]
    assert rule["dst_zones"] == ["wan1", "wan2"]
    assert rule["src_addrs"] == ["SITE A", "SITE-B"]
    assert rule["dst_addrs"] == ["CORP NET", "DMZ"]
    assert rule["services"] == ["HTTP", "My Custom App"]

    assert {:ok, %{"commands" => cmds, "payload_text" => rendered}} =
             CueEvalPool.render_egress(bundle, ir, ir, pool: pool, target_format: "cli")

    expected_cmds = [
      "config firewall policy",
      "    edit 1",
      "        set action accept",
      ~s(        set srcintf "port1" "port2"),
      ~s(        set dstintf "wan1" "wan2"),
      ~s(        set srcaddr "SITE A" "SITE-B"),
      ~s(        set dstaddr "CORP NET" "DMZ"),
      ~s(        set service "HTTP" "My Custom App"),
      "    next",
      "end"
    ]

    assert cmds == expected_cmds
    assert rendered == Enum.join(expected_cmds, "\n")
  end

  test "Junos set resolves scalar replacements, depth-64 statements, and independent HTTP/HTTPS web-management",
       %{pool: pool, packs_by_key: packs} do
    jset_bundle =
      packs |> Map.fetch!({"juniper_junos", "set"}) |> then(&CuePack.bundle_files(&1.cue_sources))

    jxml_bundle =
      packs |> Map.fetch!({"juniper_junos", "xml"}) |> then(&CuePack.bundle_files(&1.cue_sources))

    deep64_tokens = Enum.map_join(1..64, " ", &"seg#{&1}")
    deep64_line = "set #{deep64_tokens}"

    cfg = """
    set system host-name old-host.example.net
    set system host-name new-host.example.net
    set interfaces ge-0/0/1 description "Old-IFD"
    set interfaces ge-0/0/1 description "New-IFD"
    set interfaces ge-0/0/1 unit 0 description "Old-Unit"
    set interfaces ge-0/0/1 unit 0 description "New-Unit"
    set interfaces ge-0/0/1 unit 0 family inet address 192.0.2.1/30
    set interfaces ge-0/0/1 unit 0 family inet address 198.51.100.1/30
    set snmp community SynthComm authorization read-write
    set snmp community SynthComm authorization read-only
    set system services web-management http
    #{deep64_line}
    """

    {:ok, ast} = Downparser.parse_to_ast(cfg, :set)

    ctx = %{
      "device_uid" => "sr:j-scalar",
      "vendor_syntax" => "juniper_junos",
      "config_kind" => "running"
    }

    assert {:ok, projected} = CueEvalPool.project_ast(jset_bundle, ast, ctx, pool: pool)
    ir = projected["ir"]
    assert ir["metadata"]["hostname"] == "new-host.example.net"

    ifaces = Map.new(ir["interfaces"], &{&1["name"], &1})
    assert ifaces["ge-0/0/1"]["description"] == "New-IFD"
    assert ifaces["ge-0/0/1.0"]["description"] == "New-Unit"
    assert ifaces["ge-0/0/1.0"]["ipv4_addresses"] == ["192.0.2.1/30", "198.51.100.1/30"]
    assert [%{"access" => "ro"}] = ir["services"]["snmp"]["communities"]

    assert ir["services"]["http_server"]["enabled"] == true
    assert ir["services"]["https_server"]["enabled"] == false
    assert Enum.any?(projected["unmodeled_stanzas"], &(&1["raw"] == deep64_line))

    deep65_node =
      Enum.reduce(65..1//-1, nil, fn d, child ->
        %{
          "path" => Enum.map(1..d, &"seg#{&1}"),
          "tag" => "seg#{d}",
          "attrs" => if(d == 65, do: %{"op" => "set"}, else: %{}),
          "line_span" => %{"start_line" => 1, "end_line" => 1},
          "children" => if(child == nil, do: [], else: [child]),
          "raw" => if(d == 65, do: "set " <> Enum.map_join(1..65, " ", &"seg#{&1}"), else: "")
        }
      end)

    deep65_ast = %{
      "parser_version" => "config_ast_v1",
      "syntax_family" => "set",
      "content_hash" => String.duplicate("b", 64),
      "node_count" => 66,
      "root" => %{
        "path" => [],
        "tag" => "root",
        "attrs" => %{},
        "line_span" => %{"start_line" => 1, "end_line" => 1},
        "children" => [deep65_node],
        "raw" => ""
      }
    }

    assert {:error, _} = CueEvalPool.project_ast(jset_bundle, deep65_ast, ctx, pool: pool)

    disable_https = %{
      "schema_version" => "1",
      "metadata" => %{"vendor_syntax" => "juniper_junos", "syntax_family" => "set"},
      "services" => %{"https_server" => %{"enabled" => false}}
    }

    assert {:ok, %{"commands" => cmds}} =
             CueEvalPool.render_egress(jset_bundle, disable_https, ir,
               pool: pool,
               target_format: "cli"
             )

    assert cmds == ["delete system services web-management https"]

    xml_cfg = """
    <configuration>
      <system>
        <services>
          <web-management>
            <http><port>8080</port></http>
            <https><system-generated-certificate/></https>
          </web-management>
        </services>
      </system>
    </configuration>
    """

    {:ok, xast} = Downparser.parse_to_ast(xml_cfg, :xml)
    assert {:ok, xproj} = CueEvalPool.project_ast(jxml_bundle, xast, ctx, pool: pool)
    assert xproj["ir"]["services"]["http_server"]["enabled"] == true
    assert xproj["ir"]["services"]["https_server"]["enabled"] == true
    assert Enum.any?(xproj["unmodeled_stanzas"], &(&1["tag"] == "port"))
    assert Enum.any?(xproj["unmodeled_stanzas"], &(&1["tag"] == "system-generated-certificate"))

    disable_xml_https = %{
      "schema_version" => "1",
      "metadata" => %{"vendor_syntax" => "juniper_junos", "syntax_family" => "xml"},
      "services" => %{"https_server" => %{"enabled" => false}}
    }

    assert {:ok, %{"payload_text" => xml_out}} =
             CueEvalPool.render_egress(jxml_bundle, disable_xml_https, xproj["ir"],
               pool: pool,
               target_format: "xml"
             )

    xml_doc = parse_xml!(xml_out)
    assert xml_element(xml_doc, :name) == :configuration
    assert [wm] = xml_path(xml_doc, [:system, :services, :"web-management"])
    refute xml_attr(wm, :operation) == "delete"
    assert [https_node] = xml_children(wm, :https)
    assert xml_attr(https_node, :operation) == "delete"
    assert xml_children(wm, :http) == []
  end

  test "FortiOS preserves allowaccess, rejects drop action, EOS activates http-commands, and hostname packs unify cleanly",
       %{pool: pool, packs_by_key: packs} do
    fg_bundle =
      packs
      |> Map.fetch!({"fortinet_fortios", "brace"})
      |> then(&CuePack.bundle_files(&1.cue_sources))

    fg_cfg = """
    config system global
        set hostname "fg01.example.net"
    end
    config system interface
        edit "port1"
            set allowaccess ping http https ssh
        next
    end
    config firewall policy
        edit 10
            set action drop
        next
        edit 20
            set action accept
        next
    end
    """

    {:ok, fg_ast} = Downparser.parse_to_ast(fg_cfg, :brace)

    fg_ctx = %{
      "device_uid" => "sr:fg-lossless",
      "vendor_syntax" => "fortinet_fortios",
      "config_kind" => "running"
    }

    assert {:ok, fg_proj} = CueEvalPool.project_ast(fg_bundle, fg_ast, fg_ctx, pool: pool)
    fg_ir = fg_proj["ir"]

    assert Enum.any?(
             fg_proj["unmodeled_stanzas"],
             &(&1["raw"] =~ "allowaccess ping http https ssh" and
                 Enum.any?(&1["path"], fn seg -> seg =~ "edit port1" end))
           )

    assert [%{"rules" => [%{"name" => "20", "action" => "allow"}]}] = fg_ir["firewall_policies"]
    assert Enum.any?(fg_proj["unmodeled_stanzas"], &(&1["raw"] =~ "set action drop"))

    bad_drop = %{
      "schema_version" => "1",
      "metadata" => fg_ir["metadata"],
      "firewall_policies" => [
        %{
          "name" => "fortios-firewall-policy",
          "rules" => [%{"name" => "10", "action" => "drop"}]
        }
      ]
    }

    assert {:error, _} =
             CueEvalPool.render_egress(fg_bundle, bad_drop, fg_ir,
               pool: pool,
               target_format: "cli"
             )

    for {vendor, family, old_host, new_host} <- [
          {"fortinet_fortios", "brace", "fg01.example.net", "fg02.example.net"},
          {"juniper_junos", "set", "j01.example.net", "j02.example.net"},
          {"juniper_junos", "xml", "j01.example.net", "j02.example.net"},
          {"paloalto_panos", "xml", "pa01.example.net", "pa02.example.net"},
          {"openconfig_gnmi", "json_ietf", "oc01.example.net", "oc02.example.net"}
        ] do
      bundle =
        packs |> Map.fetch!({vendor, family}) |> then(&CuePack.bundle_files(&1.cue_sources))

      obs = %{
        "schema_version" => "1",
        "metadata" => %{
          "hostname" => old_host,
          "vendor_syntax" => vendor,
          "syntax_family" => family,
          "includes_implicit_defaults" => false
        }
      }

      des = put_in(obs, ["metadata", "hostname"], new_host)

      assert {:ok, %{"conflict" => false, "changed_paths" => changed}} =
               CueEvalPool.unify_diff(bundle, obs, des, pool: pool)

      assert "metadata.hostname" in changed

      bad_vendor = put_in(obs, ["metadata", "vendor_syntax"], "other_vendor")

      assert {:ok, %{"conflict" => true}} =
               CueEvalPool.unify_diff(bundle, obs, bad_vendor, pool: pool)
    end

    eos_bundle =
      packs |> Map.fetch!({"arista_eos", "indent"}) |> then(&CuePack.bundle_files(&1.cue_sources))

    eos_enable = %{
      "schema_version" => "1",
      "metadata" => %{"vendor_syntax" => "arista_eos", "syntax_family" => "indent"},
      "services" => %{"http_server" => %{"enabled" => true}}
    }

    assert {:ok, %{"commands" => eos_cmds}} =
             CueEvalPool.render_egress(eos_bundle, eos_enable, %{},
               pool: pool,
               target_format: "cli"
             )

    assert eos_cmds == ["management api http-commands", "   protocol http", "   no shutdown"]
  end

  test "R96 & R97: CueEvalPool detects firewall rule reordering in unify_diff and rejects emptied lists and rule reorders at render",
       %{pool: pool, packs_by_key: packs} do
    ios_bundle =
      packs |> Map.fetch!({"cisco_ios", "indent"}) |> then(&CuePack.bundle_files(&1.cue_sources))

    ios_obs = %{
      "schema_version" => "1",
      "metadata" => %{"vendor_syntax" => "cisco_ios", "syntax_family" => "indent"},
      "interfaces" => [
        %{"name" => "GigabitEthernet0/1", "ipv4_addresses" => ["192.0.2.1 255.255.255.252"]}
      ],
      "acls" => [
        %{
          "name" => "EDGE_IN",
          "family" => "ipv4",
          "entries" => [
            %{
              "seq" => 10,
              "action" => "permit",
              "protocol" => "ip",
              "src" => "any",
              "dst" => "any"
            }
          ]
        }
      ],
      "services" => %{"ntp" => %{"servers" => ["198.51.100.10"]}}
    }

    for mut <- [
          put_in(ios_obs, ["services", "ntp", "servers"], []),
          put_in(ios_obs, ["interfaces", Access.at(0), "ipv4_addresses"], []),
          put_in(ios_obs, ["acls", Access.at(0), "entries"], [])
        ] do
      assert {:error, _} =
               CueEvalPool.render_egress(ios_bundle, mut, ios_obs,
                 pool: pool,
                 target_format: "cli"
               )
    end

    for {vendor, family, format, policy_name} <- [
          {"fortinet_fortios", "brace", "cli", "fortios-firewall-policy"},
          {"paloalto_panos", "xml", "xml", "panos/pa01/vsys1/security"}
        ] do
      bundle =
        packs |> Map.fetch!({vendor, family}) |> then(&CuePack.bundle_files(&1.cue_sources))

      fw_obs = %{
        "schema_version" => "1",
        "metadata" => %{"vendor_syntax" => vendor, "syntax_family" => family},
        "firewall_policies" => [
          %{
            "name" => policy_name,
            "rules" => [
              %{"name" => "r1", "action" => "allow"},
              %{"name" => "r2", "action" => "deny"}
            ]
          }
        ]
      }

      emptied_fw = put_in(fw_obs, ["firewall_policies", Access.at(0), "rules"], [])

      assert {:error, _} =
               CueEvalPool.render_egress(bundle, emptied_fw, fw_obs,
                 pool: pool,
                 target_format: format
               )

      reordered_fw =
        update_in(fw_obs, ["firewall_policies", Access.at(0), "rules"], &Enum.reverse/1)

      assert {:ok, %{"conflict" => false, "changed_paths" => changed, "semantic_diff" => sem}} =
               CueEvalPool.unify_diff(bundle, fw_obs, reordered_fw, pool: pool)

      assert Enum.any?(changed, &(&1 =~ "firewall_policies[#{policy_name}].rules"))
      assert sem != []

      assert {:error, _} =
               CueEvalPool.render_egress(bundle, reordered_fw, fw_obs,
                 pool: pool,
                 target_format: format
               )
    end
  end

  test "R100 & R101: preserves Aruba non-mgmt VRF, rejects ambiguous VRF render, and preserves NTP extra descendants",
       %{pool: pool, packs_by_key: packs} do
    # R100: Aruba AOS-CX non-mgmt VRF preservation and multi-VRF ambiguity rejection
    aruba_bundle =
      packs
      |> Map.fetch!({"aruba_aoscx", "indent"})
      |> then(&CuePack.bundle_files(&1.cue_sources))

    aruba_data_cfg = """
    hostname cx-data.example.net
    https-server vrf data
    """

    {:ok, data_ast} = Downparser.parse_to_ast(aruba_data_cfg, :indent)

    assert {:ok, data_proj} =
             CueEvalPool.project_ast(
               aruba_bundle,
               data_ast,
               %{
                 "device_uid" => "sr:cx-data",
                 "vendor_syntax" => "aruba_aoscx",
                 "config_kind" => "running"
               },
               pool: pool
             )

    assert Enum.any?(data_proj["unmodeled_stanzas"], &(&1["raw"] == "https-server vrf data"))

    assert {:ok, %{"commands" => ["no https-server vrf data"]}} =
             CueEvalPool.render_egress(
               aruba_bundle,
               %{
                 "schema_version" => "1",
                 "metadata" => %{"vendor_syntax" => "aruba_aoscx", "syntax_family" => "indent"},
                 "services" => %{"https_server" => %{"enabled" => false}}
               },
               data_proj["ir"],
               pool: pool,
               target_format: "cli"
             )

    aruba_multi_cfg = """
    hostname cx-multi.example.net
    https-server vrf mgmt
    https-server vrf data
    """

    {:ok, multi_ast} = Downparser.parse_to_ast(aruba_multi_cfg, :indent)

    assert {:ok, multi_proj} =
             CueEvalPool.project_ast(
               aruba_bundle,
               multi_ast,
               %{
                 "device_uid" => "sr:cx-multi",
                 "vendor_syntax" => "aruba_aoscx",
                 "config_kind" => "running"
               },
               pool: pool
             )

    assert {:error, _} =
             CueEvalPool.render_egress(
               aruba_bundle,
               %{
                 "schema_version" => "1",
                 "metadata" => %{"vendor_syntax" => "aruba_aoscx", "syntax_family" => "indent"},
                 "services" => %{"https_server" => %{"enabled" => false}}
               },
               multi_proj["ir"],
               pool: pool,
               target_format: "cli"
             )

    # R101: OpenConfig, Junos XML, and PAN-OS preserve extra NTP descendants in unmodeled_stanzas
    oc_bundle =
      packs
      |> Map.fetch!({"openconfig_gnmi", "json_ietf"})
      |> then(&CuePack.bundle_files(&1.cue_sources))

    oc_ntp_cfg =
      Jason.encode!(%{
        "openconfig-system:system" => %{
          "ntp" => %{
            "servers" => %{
              "server" => [
                %{
                  "address" => "198.51.100.10",
                  "config" => %{"address" => "198.51.100.10", "prefer" => true}
                }
              ]
            }
          }
        }
      })

    {:ok, oc_ast} = Downparser.parse_to_ast(oc_ntp_cfg, :json_ietf)

    assert {:ok, oc_proj} =
             CueEvalPool.project_ast(
               oc_bundle,
               oc_ast,
               %{
                 "device_uid" => "sr:oc-ntp",
                 "vendor_syntax" => "openconfig_gnmi",
                 "config_kind" => "running"
               },
               pool: pool
             )

    assert oc_proj["ir"]["services"]["ntp"]["servers"] == ["198.51.100.10"]
    assert Enum.any?(oc_proj["unmodeled_stanzas"], &(&1["tag"] == "prefer"))

    jxml_bundle =
      packs |> Map.fetch!({"juniper_junos", "xml"}) |> then(&CuePack.bundle_files(&1.cue_sources))

    jxml_ntp_cfg = """
    <configuration>
      <system>
        <ntp>
          <server>
            <name>198.51.100.11</name>
            <prefer/>
          </server>
        </ntp>
      </system>
    </configuration>
    """

    {:ok, jxml_ast} = Downparser.parse_to_ast(jxml_ntp_cfg, :xml)

    assert {:ok, jxml_proj} =
             CueEvalPool.project_ast(
               jxml_bundle,
               jxml_ast,
               %{
                 "device_uid" => "sr:jxml-ntp",
                 "vendor_syntax" => "juniper_junos",
                 "config_kind" => "running"
               },
               pool: pool
             )

    assert jxml_proj["ir"]["services"]["ntp"]["servers"] == ["198.51.100.11"]
    assert Enum.any?(jxml_proj["unmodeled_stanzas"], &(&1["tag"] == "prefer"))

    pan_bundle =
      packs
      |> Map.fetch!({"paloalto_panos", "xml"})
      |> then(&CuePack.bundle_files(&1.cue_sources))

    pan_ntp_cfg = """
    <config>
      <devices>
        <entry name="pa01">
          <deviceconfig>
            <system>
              <ntp-servers>
                <primary-ntp-server>
                  <ntp-server-address>198.51.100.12</ntp-server-address>
                  <authentication-type><none/></authentication-type>
                </primary-ntp-server>
              </ntp-servers>
            </system>
          </deviceconfig>
        </entry>
      </devices>
    </config>
    """

    {:ok, pan_ast} = Downparser.parse_to_ast(pan_ntp_cfg, :xml)

    assert {:ok, pan_proj} =
             CueEvalPool.project_ast(
               pan_bundle,
               pan_ast,
               %{
                 "device_uid" => "sr:pan-ntp",
                 "vendor_syntax" => "paloalto_panos",
                 "config_kind" => "running"
               },
               pool: pool
             )

    assert pan_proj["ir"]["services"]["ntp"]["servers"] == ["198.51.100.12"]
    assert Enum.any?(pan_proj["unmodeled_stanzas"], &(&1["tag"] == "authentication-type"))
  end

  test "Junos XML preserves ssh/telnet/inet/address unmodeled descendants and CLI packs preserve SNMP community qualifiers losslessly",
       %{pool: pool, packs_by_key: packs} do
    jxml_bundle =
      packs |> Map.fetch!({"juniper_junos", "xml"}) |> then(&CuePack.bundle_files(&1.cue_sources))

    jxml_cfg = """
    <configuration>
      <system>
        <services>
          <ssh>
            <root-login>deny</root-login>
          </ssh>
          <telnet>
            <connection-limit>5</connection-limit>
          </telnet>
        </services>
      </system>
      <interfaces>
        <interface>
          <name>ge-0/0/1</name>
          <unit>
            <name>0</name>
            <family>
              <inet>
                <filter>
                  <input>EDGE_IN</input>
                </filter>
                <address>
                  <name>192.0.2.1/30</name>
                  <primary/>
                </address>
              </inet>
            </family>
          </unit>
        </interface>
      </interfaces>
    </configuration>
    """

    {:ok, jxml_ast} = Downparser.parse_to_ast(jxml_cfg, :xml)

    assert {:ok, jxml_proj} =
             CueEvalPool.project_ast(
               jxml_bundle,
               jxml_ast,
               %{
                 "device_uid" => "sr:jxml-lossless",
                 "vendor_syntax" => "juniper_junos",
                 "config_kind" => "running"
               },
               pool: pool
             )

    assert jxml_proj["ir"]["services"]["ssh"]["enabled"] == true
    assert jxml_proj["ir"]["services"]["telnet"]["enabled"] == true

    assert [%{"name" => "ge-0/0/1.0", "ipv4_addresses" => ["192.0.2.1/30"]}] =
             jxml_proj["ir"]["interfaces"]

    unm_tags = MapSet.new(jxml_proj["unmodeled_stanzas"], & &1["tag"])
    assert MapSet.member?(unm_tags, "root-login")
    assert MapSet.member?(unm_tags, "connection-limit")
    assert MapSet.member?(unm_tags, "filter")
    assert MapSet.member?(unm_tags, "primary")

    for {vendor, line, exp_access, exp_acl} <- [
          {"cisco_ios", "snmp-server community SynthCommIos view READVIEW RW 42", "rw", "42"},
          {"arista_eos", "snmp-server community SynthCommEos view READVIEW RW 42", "rw", "42"},
          {"cisco_nxos", "snmp-server community SynthCommNxos group network-operator", "ro", nil},
          {"aruba_aoscx", "snmp-server community SynthCommCx access-level rw", "rw", nil}
        ] do
      bundle =
        packs |> Map.fetch!({vendor, "indent"}) |> then(&CuePack.bundle_files(&1.cue_sources))

      {:ok, ast} = Downparser.parse_to_ast(line <> "\n", :indent)

      assert {:ok, proj} =
               CueEvalPool.project_ast(
                 bundle,
                 ast,
                 %{
                   "device_uid" => "sr:snmp-qual",
                   "vendor_syntax" => vendor,
                   "config_kind" => "running"
                 },
                 pool: pool
               )

      assert [comm] = proj["ir"]["services"]["snmp"]["communities"]
      assert comm["access"] == exp_access
      assert Map.get(comm, "acl") == exp_acl

      scrubbed = DeviceIrSnapshot.scrub_unmodeled_stanzas(proj["unmodeled_stanzas"])
      assert :ok = DeviceIrSnapshot.validate_redacted_unmodeled_stanzas(scrubbed)
      assert Enum.any?(scrubbed, &(&1["tag"] == "snmp-server" and &1["raw"] =~ "<redacted>"))
      refute Jason.encode!(scrubbed) =~ "SynthComm"
    end
  end

  test "Junos set handles non-final terminating ACL actions, ancestor delete clearing deactivate, and deleted physical interfaces",
       %{pool: pool, packs_by_key: packs} do
    bundle =
      packs |> Map.fetch!({"juniper_junos", "set"}) |> then(&CuePack.bundle_files(&1.cue_sources))

    ctx = %{
      "device_uid" => "sr:j-regress",
      "vendor_syntax" => "juniper_junos",
      "config_kind" => "running"
    }

    acl_cfg = """
    set firewall family inet filter EDGE term allow-web then accept
    set firewall family inet filter EDGE term allow-web then count web-pkts
    """

    {:ok, acl_ast} = Downparser.parse_to_ast(acl_cfg, :set)
    assert {:ok, acl_proj} = CueEvalPool.project_ast(bundle, acl_ast, ctx, pool: pool)

    assert [
             %{
               "name" => "EDGE",
               "entries" => [%{"action" => "permit", "raw" => "allow-web"}]
             }
           ] = acl_proj["ir"]["acls"]

    assert Enum.any?(acl_proj["unmodeled_stanzas"], &(&1["raw"] =~ "then count web-pkts"))

    recreated_cfg = """
    set system services telnet
    deactivate system services telnet
    delete system services
    set system services telnet
    set interfaces ge-0/0/1 description Example
    delete interfaces ge-0/0/1
    """

    {:ok, rec_ast} = Downparser.parse_to_ast(recreated_cfg, :set)
    assert {:ok, rec_proj} = CueEvalPool.project_ast(bundle, rec_ast, ctx, pool: pool)
    assert rec_proj["ir"]["services"]["telnet"]["enabled"] == true
    refute Map.has_key?(rec_proj["ir"], "interfaces")
  end

  test "firewall prepending and non-ascending ACL or prefix-list sequence orders fail closed in CUE packs",
       %{pool: pool, packs_by_key: packs} do
    for {vendor, family, format, policy_name} <- [
          {"fortinet_fortios", "brace", "cli", "fortios-firewall-policy"},
          {"paloalto_panos", "xml", "xml", "panos/pa01/vsys1/security"}
        ] do
      bundle =
        packs |> Map.fetch!({vendor, family}) |> then(&CuePack.bundle_files(&1.cue_sources))

      obs = %{
        "schema_version" => "1",
        "metadata" => %{"vendor_syntax" => vendor, "syntax_family" => family},
        "firewall_policies" => [
          %{"name" => policy_name, "rules" => [%{"name" => "10", "action" => "deny"}]}
        ]
      }

      prepended = %{
        "schema_version" => "1",
        "metadata" => %{"vendor_syntax" => vendor, "syntax_family" => family},
        "firewall_policies" => [
          %{
            "name" => policy_name,
            "rules" => [
              %{"name" => "20", "action" => "allow"},
              %{"name" => "10", "action" => "deny"}
            ]
          }
        ]
      }

      assert {:error, _} =
               CueEvalPool.render_egress(bundle, prepended, obs,
                 pool: pool,
                 target_format: format
               )
    end

    for vendor <- ~w(cisco_ios cisco_nxos arista_eos aruba_aoscx) do
      bundle =
        packs |> Map.fetch!({vendor, "indent"}) |> then(&CuePack.bundle_files(&1.cue_sources))

      obs_acl = %{
        "schema_version" => "1",
        "metadata" => %{"vendor_syntax" => vendor, "syntax_family" => "indent"},
        "acls" => [
          %{
            "name" => "EDGE_IN",
            "family" => "ipv4",
            "entries" => [
              %{
                "seq" => 10,
                "action" => "permit",
                "protocol" => "ip",
                "src" => "any",
                "dst" => "any"
              },
              %{
                "seq" => 20,
                "action" => "deny",
                "protocol" => "ip",
                "src" => "any",
                "dst" => "any"
              }
            ]
          }
        ]
      }

      reversed_acl =
        update_in(obs_acl, ["acls", Access.at(0), "entries"], &Enum.reverse/1)

      assert {:error, _} =
               CueEvalPool.render_egress(bundle, reversed_acl, obs_acl,
                 pool: pool,
                 target_format: "cli"
               )
    end

    ios_bundle =
      packs |> Map.fetch!({"cisco_ios", "indent"}) |> then(&CuePack.bundle_files(&1.cue_sources))

    obs_pl = %{
      "schema_version" => "1",
      "metadata" => %{"vendor_syntax" => "cisco_ios", "syntax_family" => "indent"},
      "prefix_lists" => [
        %{
          "name" => "EDGE_OUT",
          "family" => "ipv4",
          "entries" => [
            %{"seq" => 10, "action" => "permit", "prefix" => "192.0.2.0/24"},
            %{"seq" => 20, "action" => "deny", "prefix" => "0.0.0.0/0"}
          ]
        }
      ]
    }

    reversed_pl = update_in(obs_pl, ["prefix_lists", Access.at(0), "entries"], &Enum.reverse/1)

    assert {:error, _} =
             CueEvalPool.render_egress(ios_bundle, reversed_pl, obs_pl,
               pool: pool,
               target_format: "cli"
             )
  end

  test "Cisco IOS preserves per-line transport input stanzas and scopes VTY hygiene strictly to VTY lines",
       %{pool: pool, packs_by_key: packs} do
    ios_bundle =
      packs |> Map.fetch!({"cisco_ios", "indent"}) |> then(&CuePack.bundle_files(&1.cue_sources))

    ctx = %{
      "device_uid" => "sr:ios-vty",
      "vendor_syntax" => "cisco_ios",
      "config_kind" => "running"
    }

    cfg_a = """
    hostname vty01.example.net
    ip ssh version 2
    line vty 0 4
     transport input ssh
    line vty 5 15
     transport input telnet
    """

    cfg_b = """
    hostname vty01.example.net
    ip ssh version 2
    line vty 0 4
     transport input telnet
    line vty 5 15
     transport input ssh
    """

    {:ok, ast_a} = Downparser.parse_to_ast(cfg_a, :indent)
    {:ok, ast_b} = Downparser.parse_to_ast(cfg_b, :indent)
    assert {:ok, proj_a} = CueEvalPool.project_ast(ios_bundle, ast_a, ctx, pool: pool)
    assert {:ok, proj_b} = CueEvalPool.project_ast(ios_bundle, ast_b, ctx, pool: pool)

    paths_a = Enum.map(proj_a["unmodeled_stanzas"], & &1["path"])
    paths_b = Enum.map(proj_b["unmodeled_stanzas"], & &1["path"])

    assert ["line vty 0 4", "transport input ssh"] in paths_a
    assert ["line vty 5 15", "transport input telnet"] in paths_a
    assert ["line vty 0 4", "transport input telnet"] in paths_b
    assert ["line vty 5 15", "transport input ssh"] in paths_b
    refute paths_a == paths_b

    cfg_non_vty = """
    hostname vty02.example.net
    ip ssh version 2
    line con 0
     transport input all
    line aux 0
     transport input telnet
    line vty 0 4
     transport input ssh
    """

    {:ok, ast_nv} = Downparser.parse_to_ast(cfg_non_vty, :indent)
    assert {:ok, proj_nv} = CueEvalPool.project_ast(ios_bundle, ast_nv, ctx, pool: pool)
    ir_nv = proj_nv["ir"]
    assert ir_nv["services"]["telnet"]["enabled"] == false
    assert ir_nv["services"]["ssh"]["enabled"] == true

    nv_paths = Enum.map(proj_nv["unmodeled_stanzas"], & &1["path"])
    assert ["line con 0", "transport input all"] in nv_paths
    assert ["line aux 0", "transport input telnet"] in nv_paths
    assert ["line vty 0 4", "transport input ssh"] in nv_paths

    assert {:ok, %{"findings" => findings}} =
             CueEvalPool.evaluate_policy(ios_bundle, ir_nv, %{}, pool: pool)

    assert Enum.any?(
             findings,
             &(&1["rule_id"] == "ncm.hygiene.telnet_disabled" and &1["status"] == "pass")
           )
  end

  test "FortiOS NTP pack renderer preserves observed edit IDs and fails closed without an edit-ID mapping",
       %{pool: pool, packs_by_key: packs} do
    fg_bundle =
      packs
      |> Map.fetch!({"fortinet_fortios", "brace"})
      |> then(&CuePack.bundle_files(&1.cue_sources))

    cfg = """
    config system ntp
        config ntpserver
            edit 5
                set server "192.0.2.10"
            next
        end
    end
    """

    {:ok, ast} = Downparser.parse_to_ast(cfg, :brace)

    assert {:ok, %{"ir" => obs_ir}} =
             CueEvalPool.project_ast(
               fg_bundle,
               ast,
               %{
                 "device_uid" => "sr:fg-ntp-cue",
                 "vendor_syntax" => "fortinet_fortios",
                 "config_kind" => "running"
               },
               pool: pool
             )

    desired = %{
      "schema_version" => "1",
      "metadata" => %{"vendor_syntax" => "fortinet_fortios", "syntax_family" => "brace"},
      "services" => %{"ntp" => %{"servers" => ["192.0.2.10", "198.51.100.20"]}}
    }

    assert {:ok, %{"commands" => cmds, "payload_text" => rendered}} =
             CueEvalPool.render_egress(fg_bundle, desired, obs_ir,
               pool: pool,
               target_format: "cli"
             )

    expected_cmds = [
      "config system ntp",
      "    config ntpserver",
      "        edit 5",
      "            set server \"192.0.2.10\"",
      "        next",
      "        edit 6",
      "            set server \"198.51.100.20\"",
      "        next",
      "    end",
      "end"
    ]

    assert cmds == expected_cmds
    assert rendered == Enum.join(expected_cmds, "\n")

    assert {:error, _} =
             CueEvalPool.render_egress(
               fg_bundle,
               desired,
               Map.delete(obs_ir, "unmodeled_stanzas"),
               pool: pool,
               target_format: "cli"
             )
  end

  test "unsequenced ACL remarks/comments with action keywords stay remarks and reject action spoofing across all 4 CLI packs",
       %{pool: pool, packs_by_key: packs} do
    cases = [
      {"cisco_ios", "ip access-list extended RMK_ACL", "remark deny ip any any", " ", [" exit"]},
      {"cisco_nxos", "ip access-list RMK_ACL", "remark deny ip any any", "  ", []},
      {"arista_eos", "ip access-list RMK_ACL", "remark deny ip any any", "   ", []},
      {"aruba_aoscx", "access-list ip RMK_ACL", "comment permit ip any any", "    ", []}
    ]

    for {vendor, header, remark_line, indent, trailer} <- cases do
      bundle =
        packs |> Map.fetch!({vendor, "indent"}) |> then(&CuePack.bundle_files(&1.cue_sources))

      cfg = """
      #{header}
       #{remark_line}
       10 permit ip any any
      """

      {:ok, ast} = Downparser.parse_to_ast(cfg, :indent)
      ctx = %{"device_uid" => "sr:rmk", "vendor_syntax" => vendor, "config_kind" => "running"}
      assert {:ok, %{"ir" => ir}} = CueEvalPool.project_ast(bundle, ast, ctx, pool: pool)

      assert [%{"name" => "RMK_ACL", "entries" => [e1, e2]}] = ir["acls"]
      assert e1["action"] == "remark"
      assert e1["raw"] == remark_line
      refute Map.has_key?(e1, "seq")
      refute Map.has_key?(e1, "protocol")
      refute Map.has_key?(e1, "src")
      refute Map.has_key?(e1, "dst")
      assert e2["seq"] == 10 and e2["action"] == "permit"

      acl_desired = Map.take(ir, ["schema_version", "metadata", "acls"])

      assert {:ok, %{"commands" => cmds}} =
               CueEvalPool.render_egress(bundle, acl_desired, ir,
                 pool: pool,
                 target_format: "cli"
               )

      assert cmds ==
               [header, "#{indent}#{remark_line}", "#{indent}10 permit ip any any"] ++ trailer

      spoofed =
        put_in(acl_desired, ["acls", Access.at(0), "entries", Access.at(0), "action"], "deny")

      assert {:error, _} =
               CueEvalPool.render_egress(bundle, spoofed, %{},
                 pool: pool,
                 target_format: "cli"
               )
    end

    ios_bundle =
      packs |> Map.fetch!({"cisco_ios", "indent"}) |> then(&CuePack.bundle_files(&1.cue_sources))

    {:ok, num_ast} =
      Downparser.parse_to_ast(
        "access-list 101 remark deny ip any any\naccess-list 101 permit ip any any\n",
        :indent
      )

    assert {:ok, %{"ir" => num_ir}} =
             CueEvalPool.project_ast(
               ios_bundle,
               num_ast,
               %{
                 "device_uid" => "sr:rmk-num",
                 "vendor_syntax" => "cisco_ios",
                 "config_kind" => "running"
               },
               pool: pool
             )

    assert [%{"name" => "101", "entries" => [ne1, ne2]}] = num_ir["acls"]
    assert ne1["action"] == "remark"
    assert ne1["raw"] == "remark deny ip any any"
    refute Map.has_key?(ne1, "protocol")
    assert ne2["action"] == "permit"
  end

  test "Cisco IOS preserves named AAA server identity, extra addresses, and scales numbered ACL and prefix-list grouping",
       %{pool: pool, packs_by_key: packs} do
    ios_bundle =
      packs |> Map.fetch!({"cisco_ios", "indent"}) |> then(&CuePack.bundle_files(&1.cue_sources))

    ctx = %{
      "device_uid" => "sr:ios-aaa-scale",
      "vendor_syntax" => "cisco_ios",
      "config_kind" => "running"
    }

    aaa_cfg = """
    radius server AUTH_PRIMARY
     address ipv4 192.0.2.10 auth-port 1812
     address ipv4 192.0.2.11 auth-port 1812
    radius server EMPTY_RAD
    tacacs server TAC_PRIMARY
     address ipv4 198.51.100.20 port 49
     address ipv4 198.51.100.21 port 49
    """

    {:ok, aaa_ast} = Downparser.parse_to_ast(aaa_cfg, :indent)
    assert {:ok, aaa_proj} = CueEvalPool.project_ast(ios_bundle, aaa_ast, ctx, pool: pool)

    assert [%{"name" => "AUTH_PRIMARY", "host" => "192.0.2.10", "port" => 1812}] =
             aaa_proj["ir"]["aaa"]["radius_servers"]

    assert [%{"name" => "TAC_PRIMARY", "host" => "198.51.100.20", "port" => 49}] =
             aaa_proj["ir"]["aaa"]["tacacs_servers"]

    assert Enum.any?(
             aaa_proj["unmodeled_stanzas"],
             &(&1["raw"] =~ "192.0.2.11" and
                 &1["path"] == [
                   "radius server AUTH_PRIMARY",
                   "address ipv4 192.0.2.11 auth-port 1812"
                 ])
           )

    assert Enum.any?(
             aaa_proj["unmodeled_stanzas"],
             &(&1["raw"] =~ "198.51.100.21" and
                 &1["path"] == [
                   "tacacs server TAC_PRIMARY",
                   "address ipv4 198.51.100.21 port 49"
                 ])
           )

    assert Enum.any?(aaa_proj["unmodeled_stanzas"], &(&1["raw"] =~ "radius server EMPTY_RAD"))

    order_cfg =
      Enum.join(
        [
          "access-list 102 permit ip 192.0.2.0 0.0.0.255 any",
          "access-list 101 permit ip 198.51.100.0 0.0.0.255 any",
          "access-list 102 deny ip any any"
        ] ++
          for(i <- 1..12, do: "ip prefix-list ORDER seq #{i * 10} permit 192.0.2.#{i}/32"),
        "\n"
      ) <> "\n"

    {:ok, order_ast} = Downparser.parse_to_ast(order_cfg, :indent)
    assert {:ok, order_proj} = CueEvalPool.project_ast(ios_bundle, order_ast, ctx, pool: pool)
    assert Enum.map(order_proj["ir"]["acls"], & &1["name"]) == ["102", "101"]
    assert [%{"name" => "102", "entries" => [a1, a2]} | _] = order_proj["ir"]["acls"]
    assert a1["action"] == "permit" and a2["action"] == "deny"

    assert [%{"name" => "ORDER", "entries" => pl_entries}] = order_proj["ir"]["prefix_lists"]
    assert Enum.map(pl_entries, & &1["seq"]) == Enum.map(1..12, &(&1 * 10))

    acl_scale_cfg =
      Enum.map_join(
        1..1000,
        "\n",
        &"access-list 101 permit ip host 192.0.#{div(&1, 256)}.#{rem(&1, 256)} any"
      ) <> "\n"

    started_acl_ms = System.monotonic_time(:millisecond)
    {:ok, acl_scale_ast} = Downparser.parse_to_ast(acl_scale_cfg, :indent)

    assert {:ok, acl_scale_proj} =
             CueEvalPool.project_ast(ios_bundle, acl_scale_ast, ctx, pool: pool)

    elapsed_acl_ms = System.monotonic_time(:millisecond) - started_acl_ms

    assert elapsed_acl_ms < 5_000,
           "1000-entry IOS numbered ACL projection took #{elapsed_acl_ms}ms"

    assert [%{"name" => "101", "entries" => big_acl}] = acl_scale_proj["ir"]["acls"]
    assert length(big_acl) == 1000

    pl_scale_cfg =
      Enum.map_join(
        1..1000,
        "\n",
        &"ip prefix-list BIG seq #{&1} permit 198.51.#{div(&1, 256)}.#{rem(&1, 256)}/32"
      ) <> "\n"

    started_pl_ms = System.monotonic_time(:millisecond)
    {:ok, pl_scale_ast} = Downparser.parse_to_ast(pl_scale_cfg, :indent)

    assert {:ok, pl_scale_proj} =
             CueEvalPool.project_ast(ios_bundle, pl_scale_ast, ctx, pool: pool)

    elapsed_pl_ms = System.monotonic_time(:millisecond) - started_pl_ms

    assert elapsed_pl_ms < 5_000,
           "1000-entry IOS prefix-list projection took #{elapsed_pl_ms}ms"

    assert [%{"name" => "BIG", "entries" => big_pl}] = pl_scale_proj["ir"]["prefix_lists"]
    assert length(big_pl) == 1000
    assert hd(big_pl)["seq"] == 1
    assert List.last(big_pl)["seq"] == 1000
  end

  test "PAN-OS NTP preserves primary-before-secondary slot order and keeps secondary-only lossless and fail-closed",
       %{pool: pool, packs_by_key: packs} do
    pan_bundle =
      packs
      |> Map.fetch!({"paloalto_panos", "xml"})
      |> then(&CuePack.bundle_files(&1.cue_sources))

    ctx = %{
      "device_uid" => "sr:pan-ntp-slot",
      "vendor_syntax" => "paloalto_panos",
      "config_kind" => "running"
    }

    reversed_xml = """
    <config>
      <devices>
        <entry name="pa01">
          <deviceconfig>
            <system>
              <ntp-servers>
                <secondary-ntp-server>
                  <ntp-server-address>198.51.100.20</ntp-server-address>
                </secondary-ntp-server>
                <primary-ntp-server>
                  <ntp-server-address>192.0.2.10</ntp-server-address>
                </primary-ntp-server>
              </ntp-servers>
            </system>
          </deviceconfig>
        </entry>
      </devices>
    </config>
    """

    {:ok, rev_ast} = Downparser.parse_to_ast(reversed_xml, :xml)
    assert {:ok, rev_proj} = CueEvalPool.project_ast(pan_bundle, rev_ast, ctx, pool: pool)
    assert rev_proj["ir"]["services"]["ntp"]["servers"] == ["192.0.2.10", "198.51.100.20"]

    desired = %{
      "schema_version" => "1",
      "metadata" => rev_proj["ir"]["metadata"],
      "services" => %{"ntp" => %{"servers" => ["192.0.2.10", "198.51.100.20"]}}
    }

    assert {:ok, %{"payload_text" => rendered_xml}} =
             CueEvalPool.render_egress(pan_bundle, desired, rev_proj["ir"],
               pool: pool,
               target_format: "xml"
             )

    doc = parse_xml!(rendered_xml)
    assert [dev_entry] = xml_path(doc, [:devices, :entry])

    assert [prim_addr] =
             xml_path(dev_entry, [
               :deviceconfig,
               :system,
               :"ntp-servers",
               :"primary-ntp-server",
               :"ntp-server-address"
             ])

    assert [sec_addr] =
             xml_path(dev_entry, [
               :deviceconfig,
               :system,
               :"ntp-servers",
               :"secondary-ntp-server",
               :"ntp-server-address"
             ])

    assert xml_text_value(prim_addr) == "192.0.2.10"
    assert xml_text_value(sec_addr) == "198.51.100.20"

    secondary_only_xml = """
    <config>
      <devices>
        <entry name="pa01">
          <deviceconfig>
            <system>
              <ntp-servers>
                <secondary-ntp-server>
                  <ntp-server-address>198.51.100.20</ntp-server-address>
                </secondary-ntp-server>
              </ntp-servers>
            </system>
          </deviceconfig>
        </entry>
      </devices>
    </config>
    """

    {:ok, sec_ast} = Downparser.parse_to_ast(secondary_only_xml, :xml)
    assert {:ok, sec_proj} = CueEvalPool.project_ast(pan_bundle, sec_ast, ctx, pool: pool)
    refute Map.has_key?(sec_proj["ir"]["services"], "ntp")

    assert Enum.any?(
             sec_proj["unmodeled_stanzas"],
             &(&1["tag"] == "ntp-server-address" and &1["raw"] =~ "198.51.100.20")
           )

    mutate_ntp = %{
      "schema_version" => "1",
      "metadata" => sec_proj["ir"]["metadata"],
      "services" => %{"ntp" => %{"servers" => ["192.0.2.10"]}}
    }

    assert {:error, _} =
             CueEvalPool.render_egress(pan_bundle, mutate_ntp, sec_proj["ir"],
               pool: pool,
               target_format: "xml"
             )

    assert {:error, {:unsupported_render_paths, ["services.ntp.servers"]}} =
             ServiceRadar.NetworkConfig.IrProjector.Support.validate_render_request(
               "paloalto_panos",
               "xml",
               mutate_ntp,
               sec_proj["ir"]
             )
  end
end
