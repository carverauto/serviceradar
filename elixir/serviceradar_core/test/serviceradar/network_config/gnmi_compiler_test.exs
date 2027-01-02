defmodule ServiceRadar.NetworkConfig.GnmiCompilerTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.NetworkConfig.GnmiCompiler
  alias ServiceRadar.NetworkConfig.GnmiPath

  @moduletag :unit

  describe "JSON-type-safe interpolation and injection prevention" do
    test "preserves native integer and boolean JSON types and safely escapes string injection" do
      var_defs = [
        %{"name" => "iface", "type" => "string", "required" => true},
        %{"name" => "mtu", "type" => "integer", "required" => true},
        %{"name" => "enabled", "type" => "boolean", "required" => true},
        %{"name" => "desc", "type" => "string", "required" => true}
      ]

      ops = [
        %{
          "op" => "update",
          "origin" => "openconfig",
          "path" => "/interfaces/interface[name=$iface]/config",
          "encoding" => "json_ietf",
          "value_template" => %{
            "mtu" => "$mtu",
            "enabled" => "$enabled",
            "description" => "$desc"
          }
        }
      ]

      malicious_desc = ~s(uplink"}, "delete": ["/"])

      assert {:ok, compiled} =
               GnmiCompiler.compile_operations(ops, var_defs, %{
                 "iface" => "Ethernet1",
                 "mtu" => "9216",
                 "enabled" => "true",
                 "desc" => malicious_desc
               })

      assert [op] = compiled.operations
      assert op["path"] == "/interfaces/interface[name=Ethernet1]/config"
      assert op["value_json"]["mtu"] === 9216
      assert op["value_json"]["enabled"] === true
      assert op["value_json"]["description"] === malicious_desc
      refute Map.has_key?(op["value_json"], "delete")

      assert compiled.rollback_paths == [
               %{
                 "origin" => "openconfig",
                 "path" => "/interfaces/interface[name=Ethernet1]/config"
               }
             ]
    end

    test "rejects dynamic origin, dynamic JSON object keys, and non-json_ietf set encodings" do
      var_defs = [
        %{"name" => "orig", "type" => "string", "required" => true},
        %{"name" => "field", "type" => "string", "required" => true}
      ]

      dyn_origin = [
        %{
          "op" => "update",
          "origin" => "$orig",
          "path" => "/system/config/hostname",
          "encoding" => "json_ietf",
          "value_template" => "edge01.example.net"
        }
      ]

      assert {:error, orig_errs} = GnmiCompiler.validate_operations(dyn_origin, var_defs)
      assert Enum.any?(orig_errs, &(&1 =~ "origin"))

      dyn_key = [
        %{
          "op" => "update",
          "origin" => "openconfig",
          "path" => "/interfaces/interface[name=Ethernet1]/config",
          "encoding" => "json_ietf",
          "value_template" => %{"$field" => 9216}
        }
      ]

      assert {:error, key_errs} = GnmiCompiler.validate_operations(dyn_key, var_defs)
      assert Enum.any?(key_errs, &(&1 =~ "static literals"))

      for enc <- ["json", "ascii"] do
        bad_enc = [
          %{
            "op" => "update",
            "origin" => "openconfig",
            "path" => "/system/config/hostname",
            "encoding" => enc,
            "value_template" => "edge01.example.net"
          }
        ]

        assert {:error, enc_errs} = GnmiCompiler.validate_operations(bad_enc, [])
        assert Enum.any?(enc_errs, &(&1 =~ "unsupported encoding"))
      end
    end

    test "derives rollback targets from non-secret vars even when required secret vars are omitted" do
      var_defs = [
        %{"name" => "peer_ip", "type" => "ipv4", "required" => true},
        %{"name" => "bgp_md5_key", "type" => "string", "required" => true, "secret" => true}
      ]

      ops = [
        %{
          "op" => "update",
          "origin" => "openconfig",
          "path" =>
            "/network-instances/network-instance[name=default]/protocols/protocol[identifier=BGP][name=BGP]/bgp/neighbors/neighbor[neighbor-address=$peer_ip]/config",
          "encoding" => "json_ietf",
          "value_template" => %{"auth-password" => "$bgp_md5_key"}
        }
      ]

      assert {:ok, [target]} =
               GnmiCompiler.derive_rollback_targets(ops, var_defs, %{"peer_ip" => "192.0.2.2"})

      assert target == %{
               "origin" => "openconfig",
               "path" =>
                 "/network-instances/network-instance[name=default]/protocols/protocol[identifier=BGP][name=BGP]/bgp/neighbors/neighbor[neighbor-address=192.0.2.2]/config"
             }

      assert {:error, _} = GnmiCompiler.derive_rollback_targets(ops, var_defs, %{})
    end

    test "compiles and redacts typed gNMI diagnostic paths with static origin" do
      var_defs = [
        %{"name" => "iface", "type" => "string", "required" => true},
        %{"name" => "tok", "type" => "string", "required" => false, "secret" => true}
      ]

      assert {:ok, compiled} =
               GnmiCompiler.compile_diagnostic_paths(
                 "openconfig",
                 ["/interfaces/interface[name=$iface]/state"],
                 var_defs,
                 %{"iface" => "Ethernet1/1", "tok" => Ash.UUIDv7.generate()},
                 redact_secrets?: true
               )

      assert compiled.origin == "openconfig"
      assert compiled.paths == ["/interfaces/interface[name=Ethernet1\\/1]/state"]
      assert compiled.secret_variables == %{}

      assert {:error, _} =
               GnmiCompiler.validate_diagnostic_paths("$iface", ["/system/state"], var_defs)
    end

    test "redacts secret variables in dry-run preview without exposing plaintext" do
      var_defs = [
        %{"name" => "peer_ip", "type" => "ipv4", "required" => true},
        %{"name" => "bgp_md5_key", "type" => "string", "required" => true, "secret" => true}
      ]

      ops = [
        %{
          "op" => "update",
          "origin" => "openconfig",
          "path" =>
            "/network-instances/network-instance[name=default]/protocols/protocol[identifier=BGP][name=bgp]/bgp/neighbors/neighbor[neighbor-address=$peer_ip]/config",
          "encoding" => "json_ietf",
          "value_template" => %{
            "auth-password" => "$bgp_md5_key",
            "description" => "peer-$peer_ip"
          }
        }
      ]

      secret_val = Ash.UUIDv7.generate()

      assert {:ok, preview} =
               GnmiCompiler.compile_operations(
                 ops,
                 var_defs,
                 %{"peer_ip" => "192.0.2.2", "bgp_md5_key" => secret_val},
                 redact_secrets?: true
               )

      assert [op] = preview.operations
      assert op["value_json"]["auth-password"] == "[REDACTED]"
      assert op["value_json"]["description"] == "peer-192.0.2.2"
      assert preview.secret_variables == %{}
      refute Jason.encode!(preview) =~ secret_val
    end

    test "forbids secret variables inside gNMI path keys" do
      var_defs = [%{"name" => "tok", "type" => "string", "required" => true, "secret" => true}]

      ops = [
        %{
          "op" => "delete",
          "origin" => "openconfig",
          "path" => "/interfaces/interface[name=$tok]/config/description",
          "encoding" => "json_ietf"
        }
      ]

      assert {:error, [msg]} =
               GnmiCompiler.compile_operations(ops, var_defs, %{"tok" => Ash.UUIDv7.generate()})

      assert msg =~ "forbidden inside gNMI path keys"
    end
  end

  describe "gNMI path parsing and escaping" do
    test "escapes bracket injection inside path keys" do
      var_defs = [%{"name" => "iface", "type" => "string", "required" => true}]

      ops = [
        %{
          "op" => "delete",
          "origin" => "openconfig",
          "path" => "/interfaces/interface[name=$iface]/config/description",
          "encoding" => "json_ietf"
        }
      ]

      assert {:ok, compiled} =
               GnmiCompiler.compile_operations(ops, var_defs, %{
                 "iface" => "Ethernet1]/../system"
               })

      assert [op] = compiled.operations

      assert op["path"] ==
               "/interfaces/interface[name=Ethernet1\\]\\/..\\/system]/config/description"

      assert {:ok, segments} = GnmiPath.parse_path_segments(op["path"])
      assert Enum.map(segments, & &1.name) == ["interfaces", "interface", "config", "description"]
      assert Enum.at(segments, 1).keys == [{"name", "Ethernet1]/../system"}]
    end

    test "rejects unclosed brackets, newlines, nil/non-string paths, duplicate keys, and undeclared variables" do
      assert {:error, _} = GnmiPath.validate_path_syntax("")
      assert {:error, _} = GnmiPath.validate_path_syntax("system/config")
      assert {:error, _} = GnmiPath.validate_path_syntax("//system/config")
      assert {:error, _} = GnmiPath.validate_path_syntax("/system/config/")
      assert {:ok, []} = GnmiPath.parse_path_segments("/")
      assert {:error, _} = GnmiPath.validate_path_syntax("/interfaces/interface[name=Eth1")
      assert {:error, _} = GnmiPath.validate_path_syntax("/system/config\n/hostname")
      assert {:error, _} = GnmiPath.parse_path_segments(nil)
      assert {:error, _} = GnmiPath.parse_path_segments(123)
      assert {:error, _} = GnmiPath.parse_path_segments("/interfaces/interface[name=a][name=b]")
      assert {:error, _} = GnmiPath.escape_path_key("bad\0key")

      assert {:error, missing_path_errs} =
               GnmiCompiler.validate_operations(
                 [
                   %{
                     "op" => "update",
                     "encoding" => "json_ietf",
                     "value_template" => %{"mtu" => 1500}
                   }
                 ],
                 []
               )

      assert Enum.any?(missing_path_errs, &(&1 =~ "path"))

      ops = [
        %{
          "op" => "update",
          "path" => "/interfaces/interface[name=$missing]/config",
          "encoding" => "json_ietf",
          "value_template" => %{"mtu" => 1500}
        }
      ]

      assert {:error, errs} = GnmiCompiler.validate_operations(ops, [])
      assert Enum.any?(errs, &(&1 =~ "undeclared variable '$missing'"))
    end
  end

  describe "rollback operation derivation" do
    test "derives origin-aware replace and delete from serviceradar.gnmi_config_snapshot.v1 scalar and subtree snapshots" do
      snapshot_body =
        Jason.encode!(%{
          "schema" => "serviceradar.gnmi_config_snapshot.v1",
          "encoding" => "JSON_IETF",
          "data_type" => "CONFIG",
          "requested_paths" => [
            %{"origin" => "openconfig", "path" => "/system/config/hostname"},
            %{"origin" => "vendor-a", "path" => "/interfaces/interface[name=Ethernet1]/config"},
            %{"origin" => "openconfig", "path" => "/interfaces/interface[name=Ethernet2]/config"}
          ],
          "updates" => [
            %{
              "origin" => "openconfig",
              "prefix" => "",
              "path" => "/system/config/hostname",
              "val_json_ietf" => Jason.encode!("edge01.example.net")
            },
            %{
              "origin" => "vendor-a",
              "prefix" => "",
              "path" => "/interfaces/interface[name=Ethernet1]/config",
              "val_json_ietf" => Jason.encode!(%{"name" => "Ethernet1", "mtu" => 1500})
            }
          ]
        })

      targets = [
        %{"origin" => "openconfig", "path" => "/system/config/hostname"},
        %{"origin" => "vendor-a", "path" => "/interfaces/interface[name=Ethernet1]/config"},
        %{"origin" => "openconfig", "path" => "/interfaces/interface[name=Ethernet2]/config"}
      ]

      assert {:ok, [host_op, eth1_op, eth2_op]} =
               GnmiCompiler.derive_rollback_operations(snapshot_body, targets, "openconfig")

      assert host_op == %{
               "op" => "replace",
               "origin" => "openconfig",
               "path" => "/system/config/hostname",
               "encoding" => "json_ietf",
               "value_json" => "edge01.example.net"
             }

      assert eth1_op["op"] == "replace"
      assert eth1_op["origin"] == "vendor-a"
      assert eth1_op["value_json"]["mtu"] == 1500

      assert eth2_op == %{
               "op" => "delete",
               "origin" => "openconfig",
               "path" => "/interfaces/interface[name=Ethernet2]/config",
               "encoding" => "json_ietf"
             }

      assert {:error, :unresolvable_pre_backup_snapshot} =
               GnmiCompiler.derive_rollback_operations(~s("bare-scalar"), targets, "openconfig")

      assert {:error, :unresolvable_pre_backup_snapshot} =
               GnmiCompiler.derive_rollback_operations(
                 ~s({"system":{"config":{"hostname":"edge01.example.net"}}}),
                 targets,
                 "openconfig"
               )
    end

    test "reconstructs parent subtrees from descendant updates and resolves omitted response origin without spurious deletes" do
      descendant_snapshot =
        Jason.encode!(%{
          "schema" => "serviceradar.gnmi_config_snapshot.v1",
          "encoding" => "JSON_IETF",
          "data_type" => "CONFIG",
          "requested_paths" => [%{"origin" => "openconfig", "path" => "/system/config"}],
          "updates" => [
            %{
              "origin" => "",
              "prefix" => "",
              "path" => "/system/config/hostname",
              "val_json_ietf" => Jason.encode!("edge01.example.net")
            },
            %{
              "origin" => "",
              "prefix" => "",
              "path" => "/system/config/domain-name",
              "val_json_ietf" => Jason.encode!("example.net")
            }
          ]
        })

      assert {:ok, [op]} =
               GnmiCompiler.derive_rollback_operations(
                 descendant_snapshot,
                 [%{"origin" => "openconfig", "path" => "/system/config"}],
                 "openconfig"
               )

      assert op["op"] == "replace"
      assert op["origin"] == "openconfig"
      assert op["path"] == "/system/config"

      assert op["value_json"] == %{
               "hostname" => "edge01.example.net",
               "domain-name" => "example.net"
             }

      ambiguous_origin_snapshot =
        Jason.encode!(%{
          "schema" => "serviceradar.gnmi_config_snapshot.v1",
          "encoding" => "JSON_IETF",
          "data_type" => "CONFIG",
          "requested_paths" => [
            %{"origin" => "openconfig", "path" => "/system/config"},
            %{"origin" => "vendor-x", "path" => "/system/config"}
          ],
          "updates" => [
            %{
              "origin" => "",
              "prefix" => "",
              "path" => "/system/config/hostname",
              "val_json_ietf" => Jason.encode!("edge01.example.net")
            }
          ]
        })

      assert {:error, :ambiguous_pre_backup_snapshot} =
               GnmiCompiler.derive_rollback_operations(
                 ambiguous_origin_snapshot,
                 [%{"origin" => "openconfig", "path" => "/system/config"}],
                 "openconfig"
               )
    end

    test "reconstructs unkeyed list rollback replace from same-depth keyed updates without spurious delete" do
      snapshot =
        Jason.encode!(%{
          "schema" => "serviceradar.gnmi_config_snapshot.v1",
          "encoding" => "JSON_IETF",
          "data_type" => "CONFIG",
          "requested_paths" => [%{"origin" => "openconfig", "path" => "/interfaces/interface"}],
          "updates" => [
            %{
              "origin" => "openconfig",
              "prefix" => "",
              "path" => "/interfaces/interface[name=Ethernet1]",
              "val_json_ietf" => Jason.encode!(%{"config" => %{"mtu" => 9216}})
            },
            %{
              "origin" => "openconfig",
              "prefix" => "",
              "path" => "/interfaces/interface[name=Ethernet2]",
              "val_json_ietf" => Jason.encode!(%{"config" => %{"mtu" => 1500}})
            }
          ]
        })

      assert {:ok, [op]} =
               GnmiCompiler.derive_rollback_operations(
                 snapshot,
                 [%{"origin" => "openconfig", "path" => "/interfaces/interface"}],
                 "openconfig"
               )

      assert op["op"] == "replace"
      assert op["origin"] == "openconfig"
      assert op["path"] == "/interfaces/interface"

      assert op["value_json"] == [
               %{"name" => "Ethernet1", "config" => %{"mtu" => 9216}},
               %{"name" => "Ethernet2", "config" => %{"mtu" => 1500}}
             ]
    end

    test "preserves keyed list item keys on nested descendant reconstruction and rejects empty snapshot deletes" do
      nested_snapshot =
        Jason.encode!(%{
          "schema" => "serviceradar.gnmi_config_snapshot.v1",
          "encoding" => "JSON_IETF",
          "data_type" => "CONFIG",
          "requested_paths" => [%{"origin" => "openconfig", "path" => "/interfaces"}],
          "updates" => [
            %{
              "origin" => "openconfig",
              "prefix" => "",
              "path" => "/interfaces/interface[name=Ethernet1]",
              "val_json_ietf" => Jason.encode!(%{"config" => %{"mtu" => 9216}})
            },
            %{
              "origin" => "openconfig",
              "prefix" => "",
              "path" => "/interfaces/interface[name=Ethernet1]",
              "val_json_ietf" => Jason.encode!(%{"config" => %{"description" => "uplink"}})
            }
          ]
        })

      assert {:ok, [op]} =
               GnmiCompiler.derive_rollback_operations(
                 nested_snapshot,
                 [%{"origin" => "openconfig", "path" => "/interfaces"}],
                 "openconfig"
               )

      assert op["op"] == "replace"

      assert op["value_json"] == %{
               "interface" => [
                 %{
                   "name" => "Ethernet1",
                   "config" => %{"mtu" => 9216, "description" => "uplink"}
                 }
               ]
             }

      empty_snapshot =
        Jason.encode!(%{
          "schema" => "serviceradar.gnmi_config_snapshot.v1",
          "encoding" => "JSON_IETF",
          "data_type" => "CONFIG",
          "requested_paths" => [
            %{"origin" => "openconfig", "path" => "/interfaces/interface[name=Ethernet1]/config"}
          ],
          "updates" => []
        })

      assert {:error,
              {:incomplete_pre_backup_snapshot, "/interfaces/interface[name=Ethernet1]/config"}} =
               GnmiCompiler.derive_rollback_operations(
                 empty_snapshot,
                 [
                   %{
                     "origin" => "openconfig",
                     "path" => "/interfaces/interface[name=Ethernet1]/config"
                   }
                 ],
                 "openconfig"
               )
    end

    test "preserves explicitly empty origin separately from omitted default origin" do
      ops = [
        %{
          "op" => "update",
          "origin" => "",
          "path" => "/system/config/hostname",
          "encoding" => "json_ietf",
          "value_template" => "edge01.example.net"
        },
        %{
          "op" => "update",
          "path" => "/system/config/domain-name",
          "encoding" => "json_ietf",
          "value_template" => "example.net"
        }
      ]

      assert {:ok, compiled} = GnmiCompiler.compile_operations(ops, [], %{})
      assert [empty_op, default_op] = compiled.operations
      assert empty_op["origin"] == ""
      assert default_op["origin"] == "openconfig"

      assert {:ok, [empty_target, default_target]} =
               GnmiCompiler.derive_rollback_targets(ops, [], %{})

      assert empty_target["origin"] == ""
      assert default_target["origin"] == "openconfig"
    end

    test "reconciles numeric YANG list keys and merges ancestor updates with complementary descendants" do
      numeric_whole_snap =
        Jason.encode!(%{
          "schema" => "serviceradar.gnmi_config_snapshot.v1",
          "encoding" => "JSON_IETF",
          "data_type" => "CONFIG",
          "requested_paths" => [
            %{
              "origin" => "openconfig",
              "path" => "/interfaces/interface[name=Ethernet1]/subinterfaces"
            }
          ],
          "updates" => [
            %{
              "origin" => "openconfig",
              "prefix" => "",
              "path" =>
                "/interfaces/interface[name=Ethernet1]/subinterfaces/subinterface[index=0]",
              "val_json_ietf" =>
                Jason.encode!(%{"index" => 0, "config" => %{"description" => "sub0"}})
            },
            %{
              "origin" => "openconfig",
              "prefix" => "",
              "path" =>
                "/interfaces/interface[name=Ethernet1]/subinterfaces/subinterface[index=0]/index",
              "val_json_ietf" => "0"
            }
          ]
        })

      assert {:ok, [sub_op]} =
               GnmiCompiler.derive_rollback_operations(
                 numeric_whole_snap,
                 [
                   %{
                     "origin" => "openconfig",
                     "path" => "/interfaces/interface[name=Ethernet1]/subinterfaces"
                   }
                 ],
                 "openconfig"
               )

      assert sub_op["value_json"] == %{
               "subinterface" => [%{"index" => 0, "config" => %{"description" => "sub0"}}]
             }

      descendant_only_snap =
        Jason.encode!(%{
          "schema" => "serviceradar.gnmi_config_snapshot.v1",
          "encoding" => "JSON_IETF",
          "data_type" => "CONFIG",
          "requested_paths" => [
            %{
              "origin" => "openconfig",
              "path" => "/interfaces/interface[name=Ethernet1]/subinterfaces"
            }
          ],
          "updates" => [
            %{
              "origin" => "openconfig",
              "prefix" => "",
              "path" =>
                "/interfaces/interface[name=Ethernet1]/subinterfaces/subinterface[index=0]/config/description",
              "val_json_ietf" => Jason.encode!("sub0")
            }
          ]
        })

      assert {:ok, [desc_sub_op]} =
               GnmiCompiler.derive_rollback_operations(
                 descendant_only_snap,
                 [
                   %{
                     "origin" => "openconfig",
                     "path" => "/interfaces/interface[name=Ethernet1]/subinterfaces"
                   }
                 ],
                 "openconfig"
               )

      assert desc_sub_op["value_json"]["subinterface"] == [
               %{"index" => 0, "config" => %{"description" => "sub0"}}
             ]

      merged_ancestor_snap =
        Jason.encode!(%{
          "schema" => "serviceradar.gnmi_config_snapshot.v1",
          "encoding" => "JSON_IETF",
          "data_type" => "CONFIG",
          "requested_paths" => [%{"origin" => "openconfig", "path" => "/system/config"}],
          "updates" => [
            %{
              "origin" => "openconfig",
              "prefix" => "",
              "path" => "/system/config",
              "val_json_ietf" => Jason.encode!(%{"hostname" => "edge01.example.net"})
            },
            %{
              "origin" => "openconfig",
              "prefix" => "",
              "path" => "/system/config/domain-name",
              "val_json_ietf" => Jason.encode!("example.net")
            }
          ]
        })

      assert {:ok, [sys_op]} =
               GnmiCompiler.derive_rollback_operations(
                 merged_ancestor_snap,
                 [%{"origin" => "openconfig", "path" => "/system/config"}],
                 "openconfig"
               )

      assert sys_op["value_json"] == %{
               "hostname" => "edge01.example.net",
               "domain-name" => "example.net"
             }

      conflicting_snap =
        Jason.encode!(%{
          "schema" => "serviceradar.gnmi_config_snapshot.v1",
          "encoding" => "JSON_IETF",
          "data_type" => "CONFIG",
          "requested_paths" => [%{"origin" => "openconfig", "path" => "/system/config"}],
          "updates" => [
            %{
              "origin" => "openconfig",
              "prefix" => "",
              "path" => "/system/config",
              "val_json_ietf" => Jason.encode!(%{"hostname" => "edge01.example.net"})
            },
            %{
              "origin" => "openconfig",
              "prefix" => "",
              "path" => "/system/config/hostname",
              "val_json_ietf" => Jason.encode!("other.example.net")
            }
          ]
        })

      assert {:error, {:ambiguous_pre_backup_snapshot, "/system/config"}} =
               GnmiCompiler.derive_rollback_operations(
                 conflicting_snap,
                 [%{"origin" => "openconfig", "path" => "/system/config"}],
                 "openconfig"
               )

      # High-precision decimal64 values survive rollback derivation and JSON serialization verbatim.
      decimal_snap =
        Jason.encode!(%{
          "schema" => "serviceradar.gnmi_config_snapshot.v1",
          "encoding" => "JSON_IETF",
          "data_type" => "CONFIG",
          "requested_paths" => [%{"origin" => "openconfig", "path" => "/system/config"}],
          "updates" => [
            %{
              "origin" => "openconfig",
              "prefix" => "",
              "path" => "/system/config/metric",
              "val_json_ietf" => "900719925474099.31"
            },
            %{
              "origin" => "openconfig",
              "prefix" => "",
              "path" => "/system/config/weights",
              "val_json_ietf" => "[-90071992547409.93, 0.005]"
            }
          ]
        })

      assert {:ok, [dec_op]} =
               GnmiCompiler.derive_rollback_operations(
                 decimal_snap,
                 [%{"origin" => "openconfig", "path" => "/system/config"}],
                 "openconfig"
               )

      encoded_op = Jason.encode!(dec_op)
      assert encoded_op =~ ~s("metric":900719925474099.31)
      assert encoded_op =~ ~s("weights":[-90071992547409.93,0.005])

      conflicting_decimal_snap =
        Jason.encode!(%{
          "schema" => "serviceradar.gnmi_config_snapshot.v1",
          "encoding" => "JSON_IETF",
          "data_type" => "CONFIG",
          "requested_paths" => [%{"origin" => "openconfig", "path" => "/system/config"}],
          "updates" => [
            %{
              "origin" => "openconfig",
              "prefix" => "",
              "path" => "/system/config",
              "val_json_ietf" => ~s({"metric":900719925474099.30})
            },
            %{
              "origin" => "openconfig",
              "prefix" => "",
              "path" => "/system/config/metric",
              "val_json_ietf" => "900719925474099.31"
            }
          ]
        })

      assert {:error, {:ambiguous_pre_backup_snapshot, "/system/config"}} =
               GnmiCompiler.derive_rollback_operations(
                 conflicting_decimal_snap,
                 [%{"origin" => "openconfig", "path" => "/system/config"}],
                 "openconfig"
               )

      equivalent_whole_snap =
        Jason.encode!(%{
          "schema" => "serviceradar.gnmi_config_snapshot.v1",
          "encoding" => "JSON_IETF",
          "data_type" => "CONFIG",
          "requested_paths" => [%{"origin" => "openconfig", "path" => "/system/config"}],
          "updates" => [
            %{
              "origin" => "openconfig",
              "prefix" => "",
              "path" => "/system/config",
              "val_json_ietf" => ~s({"metric":100.0})
            },
            %{
              "origin" => "openconfig",
              "prefix" => "",
              "path" => "/system/config/metric",
              "val_json_ietf" => "100"
            }
          ]
        })

      assert {:ok, [eq_op]} =
               GnmiCompiler.derive_rollback_operations(
                 equivalent_whole_snap,
                 [%{"origin" => "openconfig", "path" => "/system/config"}],
                 "openconfig"
               )

      assert eq_op["value_json"] == %{"metric" => 100}
    end
  end
end
