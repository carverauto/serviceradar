defmodule ServiceRadar.NetworkConfig.DownparserAstTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.NetworkConfig.Downparser
  alias ServiceRadar.NetworkConfig.Native

  if System.get_env("SERVICERADAR_SKIP_NIF_COMPILATION") == "1" do
    @tag skip: "network_config_nif compilation is disabled"
  end

  test "parse_to_ast/3 parses all five syntax families through the loaded NIF" do
    indent_cfg = """
    hostname leaf01.example.net
    interface GigabitEthernet0/1
     description Transit
     ip address 192.0.2.1 255.255.255.252
    !
    """

    assert {:ok, indent_ast} = Downparser.parse_to_ast(indent_cfg, :indent)
    assert indent_ast["parser_version"] == "config_ast_v1"
    assert indent_ast["syntax_family"] == "indent"
    assert String.length(indent_ast["content_hash"]) == 64
    assert indent_ast["node_count"] >= 5
    assert indent_ast["root"]["tag"] == "root"

    forti_cfg = """
    config system interface
        edit "port1"
            set ip 198.51.100.1 255.255.255.0
        next
    end
    """

    assert {:ok, brace_ast} = Downparser.parse_to_ast(forti_cfg, :brace)
    assert brace_ast["syntax_family"] == "brace"
    [cfg_node] = brace_ast["root"]["children"]
    assert cfg_node["tag"] == "config"
    assert cfg_node["attrs"]["section"] == "system interface"

    set_cfg = """
    set interfaces ge-0/0/1 unit 0 description "Uplink"
    set interfaces ge-0/0/1 unit 0 family inet address 203.0.113.1/30
    """

    assert {:ok, set_ast} = Downparser.parse_to_ast(set_cfg, :set)
    assert set_ast["syntax_family"] == "set"

    xml_cfg = """
    <config version="11.0.0">
      <devices>
        <entry name="fw01.example.net"/>
      </devices>
    </config>
    """

    assert {:ok, xml_ast} = Downparser.parse_to_ast(xml_cfg, :xml)
    assert xml_ast["syntax_family"] == "xml"
    [xml_root] = xml_ast["root"]["children"]
    assert xml_root["tag"] == "config"
    assert xml_root["line_span"] == %{"start_line" => 1, "end_line" => 5}

    json_cfg = """
    {
      "openconfig-system:system": { "hostname": "edge01.example.net" },
      "openconfig-interfaces:interfaces": { "interface": [] }
    }
    """

    assert {:ok, json_ast} = Native.parse_to_ast(json_cfg, :json_ietf)
    assert json_ast["syntax_family"] == "json_ietf"
    [first_child, second_child] = json_ast["root"]["children"]
    assert first_child["tag"] == "openconfig-system:system"
    assert second_child["tag"] == "openconfig-interfaces:interfaces"
  end

  if System.get_env("SERVICERADAR_SKIP_NIF_COMPILATION") == "1" do
    @tag skip: "network_config_nif compilation is disabled"
  end

  test "parse_to_ast/3 rejects unknown syntax families and XML DOCTYPE" do
    assert {:error, reason} = Downparser.parse_to_ast("hostname r1\n", :unknown_syntax)
    assert reason =~ "unsupported syntax family"

    xxe = "<!DOCTYPE config><config/>"
    assert {:error, xml_err} = Downparser.parse_to_ast(xxe, :xml)
    assert xml_err =~ "DOCTYPE"
  end
end
