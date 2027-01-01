defmodule ServiceRadar.NetworkConfig.ChasmCompilerTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.NetworkConfig.ChasmCompiler

  test "compiles parameterized command script to C_SEQUENCE FSM with secret split" do
    template = """
    interface $iface
     description $desc
     neighbor 192.0.2.2 password $bgp_key
    """

    vars = [
      %{"name" => "iface", "type" => "string", "required" => true},
      %{"name" => "desc", "type" => "string", "required" => true},
      %{"name" => "bgp_key", "type" => "string", "required" => true, "secret" => true}
    ]

    assert {:ok, compiled} =
             ChasmCompiler.compile_script(
               template,
               vars,
               "cisco_ios",
               %{
                 "iface" => "GigabitEthernet0/1",
                 "desc" => "Transit",
                 "bgp_key" => "synth-secret-key"
               },
               name: "set-uplink"
             )

    assert compiled.variables == %{"iface" => "GigabitEthernet0/1", "desc" => "Transit"}
    assert compiled.secret_variables == %{"bgp_key" => "synth-secret-key"}

    decoded = Jason.decode!(compiled.fsm_json)

    assert [%{"mode" => "C_SEQUENCE", "case" => cases}, %{"name" => "Verify", "mode" => "C_ANY"}] =
             decoded["state"]

    assert Enum.any?(cases, &String.contains?(&1["send"] || "", "{{{V.iface.Value}}}"))
    assert Enum.any?(cases, &String.contains?(&1["send"] || "", "{{{V.bgp_key.Value}}}"))

    refute String.contains?(compiled.fsm_json, "synth-secret-key")

    assert Enum.any?(
             decoded["parameters"]["variable"],
             &(&1["name"] == "bgp_key" and &1["secret"] == true and &1["value"] == "")
           )
  end

  test "preserves boolean false defaults and supplied false values and rejects bad defs" do
    vars = [
      %{"name" => "shut_port", "type" => "boolean", "required" => true, "default" => false},
      %{"name" => "opt_flag", "type" => "boolean", "required" => false, "default" => false}
    ]

    assert {:ok, %{variables: %{"shut_port" => "false", "opt_flag" => "false"}}} =
             ChasmCompiler.validate_and_split_variables(vars, %{})

    assert {:ok, %{variables: %{"shut_port" => "false", "opt_flag" => "true"}}} =
             ChasmCompiler.validate_and_split_variables(vars, %{
               "shut_port" => false,
               "opt_flag" => true
             })

    assert {:error, [_ | _]} =
             ChasmCompiler.validate_and_split_variables(
               [%{"name" => 123, "type" => "string"}],
               %{}
             )

    assert {:error, [_ | _]} =
             ChasmCompiler.validate_variable_definitions([
               %{
                 "name" => "api_key",
                 "type" => "string",
                 "secret" => true,
                 "default" => "plaintext-forbidden"
               }
             ])

    assert {:error, secret_type_errs} =
             ChasmCompiler.validate_variable_definitions([
               %{"name" => "api_key", "type" => "secret", "secret" => false}
             ])

    assert Enum.any?(secret_type_errs, &String.contains?(&1, "unsupported type"))

    for reserved <- ["Username", "Password", "PrivateKey", "username"] do
      assert {:error, reserved_errs} =
               ChasmCompiler.validate_variable_definitions([
                 %{"name" => reserved, "type" => "string"}
               ])

      assert Enum.any?(reserved_errs, &String.contains?(&1, "reserved"))
    end
  end

  test "rejects missing required variable and invalid CIDR/IPv4 types" do
    vars = [
      %{"name" => "peer_ip", "type" => "ipv4", "required" => true},
      %{"name" => "prefix", "type" => "cidr", "required" => true}
    ]

    assert {:error, errs} =
             ChasmCompiler.validate_and_split_variables(vars, %{
               "peer_ip" => "not-an-ip",
               "prefix" => "192.0.2.0/99"
             })

    assert length(errs) == 2
  end

  test "validates regex constraints on variable definitions, defaults, and plain or secret runtime values" do
    numeric_var = %{
      "name" => "vlan_tag",
      "type" => "string",
      "required" => true,
      "regex" => "^[0-9]+$"
    }

    assert :ok =
             ChasmCompiler.validate_variable_definitions([Map.put(numeric_var, "default", "42")])

    assert {:error, bad_default_errs} =
             ChasmCompiler.validate_variable_definitions([Map.put(numeric_var, "default", "abc")])

    assert Enum.any?(bad_default_errs, &String.contains?(&1, "default does not match regex"))

    assert {:error, invalid_re_errs} =
             ChasmCompiler.validate_variable_definitions([
               %{"name" => "vlan_tag", "type" => "string", "regex" => "[unclosed"}
             ])

    assert Enum.any?(invalid_re_errs, &String.contains?(&1, "invalid regex"))

    assert {:error, bad_type_re_errs} =
             ChasmCompiler.validate_variable_definitions([
               %{"name" => "vlan_tag", "type" => "string", "regex" => 123},
               %{"name" => "other_tag", "type" => "string", "regex" => ""}
             ])

    assert length(bad_type_re_errs) == 2

    assert {:ok, %{variables: %{"vlan_tag" => "100"}}} =
             ChasmCompiler.validate_and_split_variables([numeric_var], %{"vlan_tag" => "100"})

    assert {:error, runtime_errs} =
             ChasmCompiler.compile_script(
               "vlan $vlan_tag",
               [numeric_var],
               "cisco_ios",
               %{"vlan_tag" => "abc"}
             )

    assert Enum.any?(runtime_errs, &String.contains?(&1, "does not match regex"))

    secret_regex_var = %{
      "name" => "psk_token",
      "type" => "string",
      "required" => true,
      "secret" => true,
      "regex" => "^tok_[a-z0-9]+$"
    }

    assert {:error, secret_errs} =
             ChasmCompiler.validate_and_split_variables([secret_regex_var], %{
               "psk_token" => "bad-secret-value"
             })

    assert Enum.any?(secret_errs, &String.contains?(&1, "does not match regex"))
    refute Enum.any?(secret_errs, &String.contains?(&1, "bad-secret-value"))

    optional_regex_var = %{
      "name" => "opt_tag",
      "type" => "string",
      "required" => false,
      "regex" => "^[0-9]+$"
    }

    assert {:ok, %{variables: %{}}} =
             ChasmCompiler.validate_and_split_variables([optional_regex_var], %{})
  end

  test "enforces read-only diagnostic commands and rejects newline injection and unknown vendors" do
    assert {:ok, compiled} =
             ChasmCompiler.compile_diagnostic(
               "show bgp summary",
               [],
               "juniper_junos",
               %{},
               name: "junos-bgp-summary"
             )

    decoded = Jason.decode!(compiled.fsm_json)
    [%{"mode" => "C_SEQUENCE", "case" => cases} | _] = decoded["state"]
    assert Enum.any?(cases, &(&1["send"] == "set cli screen-length 0\n"))
    assert Enum.any?(cases, &(&1["send"] == "show bgp summary\n"))

    assert {:error, _} =
             ChasmCompiler.compile_diagnostic("configure terminal\nreload", [], "cisco_ios", %{})

    assert {:error, _} =
             ChasmCompiler.compile_diagnostic(
               "show interfaces $iface",
               [%{"name" => "iface", "type" => "string", "required" => true}],
               "cisco_ios",
               %{"iface" => "Eth1\nconfigure terminal"}
             )

    assert {:error, _} =
             ChasmCompiler.compile_diagnostic(
               "show running-config | redirect flash:x",
               [],
               "cisco_ios",
               %{}
             )

    for bad_ios <- [
          "show version | bash id",
          "show version | tee flash:out",
          "show version | format raw",
          "show version && reload",
          "show running-config | ",
          "show running-config | i hostname",
          "show running-config | e password",
          "show running-config | b interface",
          "show running-config | s router"
        ] do
      assert {:error, _} = ChasmCompiler.compile_diagnostic(bad_ios, [], "cisco_ios", %{})
    end

    assert {:ok, _} =
             ChasmCompiler.compile_diagnostic(
               "show running-config | include hostname",
               [],
               "cisco_ios",
               %{}
             )

    assert {:ok, _} =
             ChasmCompiler.compile_diagnostic(
               "show configuration | display set | no-more",
               [],
               "juniper_junos",
               %{}
             )

    assert {:error, _} =
             ChasmCompiler.compile_diagnostic(
               "show configuration | save /var/tmp/out",
               [],
               "juniper_junos",
               %{}
             )

    assert {:ok, _} =
             ChasmCompiler.compile_diagnostic(
               "/ip address print detail where disabled=no",
               [],
               "mikrotik_routeros",
               %{}
             )

    assert {:ok, _} =
             ChasmCompiler.compile_diagnostic("/export compact", [], "mikrotik_routeros", %{})

    for bad_ros <- [
          "/system script run print",
          "/interface ethernet disable ether1 print",
          "/ip address print file=dump",
          "/ip address print [ /system reboot ]",
          "/export file=backup"
        ] do
      assert {:error, _} =
               ChasmCompiler.compile_diagnostic(bad_ros, [], "mikrotik_routeros", %{})
    end

    assert {:error, _} = ChasmCompiler.compile_script("hostname r1", [], "nokia_srl", %{})
    assert {:error, _} = ChasmCompiler.compile_script("hostname r1", [], "unknown_vendor", %{})
  end

  test "rejects duplicate variable names, non-boolean flags, and undeclared template refs" do
    assert {:error, errs} =
             ChasmCompiler.validate_variable_definitions([
               %{"name" => "iface", "type" => "string"},
               %{"name" => "iface", "type" => "string"}
             ])

    assert Enum.any?(errs, &String.contains?(&1, "duplicate"))

    assert {:error, flag_errs} =
             ChasmCompiler.validate_variable_definitions([
               %{"name" => "iface_req", "type" => "string", "required" => "yes"},
               %{"name" => "iface_sec", "type" => "string", "secret" => 1}
             ])

    assert Enum.any?(flag_errs, &String.contains?(&1, "required"))
    assert Enum.any?(flag_errs, &String.contains?(&1, "secret"))

    assert {:error, ref_errs} =
             ChasmCompiler.compile_script("interface $missing_iface", [], "cisco_ios", %{})

    assert Enum.any?(ref_errs, &String.contains?(&1, "$missing_iface"))
  end

  test "restricts startup config_kind to vendors with true startup semantics" do
    for vendor <- ["cisco_ios", "cisco_nxos", "arista_eos"] do
      assert :ok = ChasmCompiler.validate_config_kind(vendor, "running")
      assert :ok = ChasmCompiler.validate_config_kind(vendor, "startup")
    end

    for vendor <- ["cisco_iosxr", "juniper_junos", "vyos", "mikrotik_routeros"] do
      assert :ok = ChasmCompiler.validate_config_kind(vendor, "running")

      assert {:error, {:unsupported_config_kind_for_vendor, ^vendor, "startup"}} =
               ChasmCompiler.validate_config_kind(vendor, "startup")
    end
  end

  test "validates inline restore semantics matching Go add-on contract" do
    assert :ok =
             ChasmCompiler.validate_restore("juniper_junos", "system {\n  host-name edge01;\n}\n")

    assert {:error, {:unsupported_restore_format, "juniper_junos", "set"}} =
             ChasmCompiler.validate_restore("juniper_junos", "set system host-name edge01\n")

    for vendor <- ["cisco_ios", "cisco_nxos", "cisco_iosxr", "arista_eos", "vyos"] do
      assert {:error, {:restore_requires_staged_replace, ^vendor}} =
               ChasmCompiler.validate_restore(vendor, "hostname edge01\nend\n")
    end

    assert {:error, {:unsupported_restore_vendor, "mikrotik_routeros"}} =
             ChasmCompiler.validate_restore(
               "mikrotik_routeros",
               "/system identity set name=edge01\n"
             )

    oversized_junos =
      "system {\n" <> Base.encode64(:crypto.strong_rand_bytes(60_000)) <> "\n}\n"

    assert {:error, {:restore_payload_too_large, _}} =
             ChasmCompiler.validate_restore("juniper_junos", oversized_junos)
  end
end
