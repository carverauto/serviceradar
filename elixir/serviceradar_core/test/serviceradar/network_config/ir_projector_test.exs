defmodule ServiceRadar.NetworkConfig.IrProjectorTest do
  use ExUnit.Case, async: true

  alias Ash.Filter.Runtime
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.NetworkConfig.ChasmCompiler
  alias ServiceRadar.NetworkConfig.CueEvalPool
  alias ServiceRadar.NetworkConfig.CuePack
  alias ServiceRadar.NetworkConfig.CuePackSeeder
  alias ServiceRadar.NetworkConfig.DeviceIrSnapshot
  alias ServiceRadar.NetworkConfig.Downparser
  alias ServiceRadar.NetworkConfig.Ingest
  alias ServiceRadar.NetworkConfig.Ingest.Persistence
  alias ServiceRadar.NetworkConfig.IrProjector
  alias ServiceRadar.NetworkConfig.IrProjector.Support
  alias ServiceRadar.NetworkConfig.Orchestrator.ExecutionLauncher
  alias ServiceRadar.NetworkConfig.Revision

  setup do
    pool = start_supervised!({CueEvalPool, name: nil, advertise: false, pool_size: 1})
    {:ok, defs} = CuePackSeeder.builtin_pack_definitions()
    packs_by_key = Map.new(defs, fn d -> {{d.vendor_syntax, d.syntax_family}, d} end)
    {:ok, pool: pool, packs_by_key: packs_by_key}
  end

  defp to_pack_struct(defn) do
    %CuePack{
      id: Ash.UUIDv7.generate(),
      name: defn.name,
      pack_id: defn.pack_id,
      version: defn.version,
      vendor_syntax: defn.vendor_syntax,
      syntax_family: defn.syntax_family,
      egress_format: defn.egress_format,
      cue_sources: defn.cue_sources,
      manifest: defn.manifest,
      content_hash: defn.content_hash,
      active: true,
      enabled: true
    }
  end

  test "IrProjector projects revisions, hits hash fast-path, and invalidates on implicit-default upgrade",
       %{pool: pool, packs_by_key: packs} do
    pack = packs |> Map.fetch!({"cisco_ios", "indent"}) |> to_pack_struct()
    cfg = "hostname edge01.example.net\nntp server 198.51.100.10\n"
    rev_id = Ash.UUIDv7.generate()
    hash = String.duplicate("c", 64)

    rev = %Revision{
      id: rev_id,
      device_uid: "sr:edge01",
      source: "ncm-chasm",
      config_kind: :running,
      retrieved_at: DateTime.utc_now(),
      content_hash: hash,
      body: cfg,
      vendor_syntax: "cisco_ios",
      includes_implicit_defaults: false
    }

    store = fn -> %{} end |> Agent.start_link() |> elem(1)

    lookup = fn r_id, p_id, p_ver ->
      {:ok, Agent.get(store, &Map.get(&1, {r_id, p_id, p_ver}))}
    end

    writer = fn attrs ->
      snap = struct(DeviceIrSnapshot, Map.put(attrs, :id, Ash.UUIDv7.generate()))

      Agent.update(
        store,
        &Map.put(&1, {attrs.revision_id, attrs.cue_pack_id, attrs.cue_pack_version}, snap)
      )

      {:ok, snap}
    end

    opts = [
      pool: pool,
      pack_loader: fn "cisco_ios", "indent" -> {:ok, pack} end,
      snapshot_lookup: lookup,
      snapshot_writer: writer
    ]

    assert {:ok, :projected, snap1} = IrProjector.project_revision(rev, opts)
    assert snap1.includes_implicit_defaults == false
    assert snap1.ir_json["metadata"]["hostname"] == "edge01.example.net"

    # Fast-path skips AST parse & CUE evaluation when hash + implicit_defaults match
    fast_opts =
      Keyword.put(opts, :ast_parser, fn _, _, _ ->
        flunk("AST parser should not run on cached hit")
      end)

    assert {:ok, :skipped_cached, ^snap1} = IrProjector.project_revision(rev, fast_opts)

    # Upgrading includes_implicit_defaults forces re-projection
    upgraded_rev = %{rev | includes_implicit_defaults: true}
    assert {:ok, :projected, snap2} = IrProjector.project_revision(upgraded_rev, opts)
    assert snap2.includes_implicit_defaults == true
    assert snap2.ir_json["metadata"]["includes_implicit_defaults"] == true

    # A stale false projection never downgrades an already-upgraded true snapshot
    assert {:ok, :skipped_cached, ^snap2} = IrProjector.project_revision(rev, fast_opts)
  end

  test "preserves CUE vendor identity independently of legacy v2 parser and projects Junos brace backups",
       %{pool: pool, packs_by_key: packs} do
    for vendor <- ~w(aruba_aoscx fortinet_fortios paloalto_panos openconfig_gnmi) do
      assert Persistence.resolve_vendor_syntax("unknown", vendor) == vendor
    end

    jset_pack = packs |> Map.fetch!({"juniper_junos", "set"}) |> to_pack_struct()

    junos_brace_cfg = """
    system {
        host-name jbrace01.example.net;
        services {
            ssh;
            inactive: telnet;
        }
    }
    interfaces {
        ge-0/0/1 {
            unit 100 {
                description "Core Link";
                family inet {
                    address 192.0.2.10/30;
                }
            }
        }
    }
    """

    rev = %Revision{
      id: Ash.UUIDv7.generate(),
      device_uid: "sr:jbrace01",
      source: "ncm-chasm",
      config_kind: :running,
      retrieved_at: DateTime.utc_now(),
      content_hash: String.duplicate("f", 64),
      body: junos_brace_cfg,
      vendor_syntax: "juniper_junos",
      includes_implicit_defaults: false
    }

    pack_loader = fn
      "juniper_junos", "brace" -> {:ok, :no_active_pack}
      "juniper_junos", "set" -> {:ok, jset_pack}
    end

    assert {:ok, :projected, snap} =
             IrProjector.project_revision(rev,
               pool: pool,
               pack_loader: pack_loader,
               snapshot_lookup: fn _, _, _ -> {:ok, nil} end,
               snapshot_writer: fn attrs ->
                 {:ok, struct(DeviceIrSnapshot, Map.put(attrs, :id, Ash.UUIDv7.generate()))}
               end
             )

    assert snap.ir_json["metadata"]["hostname"] == "jbrace01.example.net"
    assert snap.ir_json["services"]["telnet"]["enabled"] == false
    assert snap.ir_json["services"]["ssh"]["enabled"] == true

    assert [%{"name" => "ge-0/0/1.100", "ipv4_addresses" => ["192.0.2.10/30"]}] =
             snap.ir_json["interfaces"]
  end

  test "ExecutionLauncher uses shared vendor check and enforces mandatory approval for IR-backed scripts" do
    actor = %{id: Ash.UUIDv7.generate(), role: :admin}

    attrs = %{
      kind: :script,
      vendor_syntax: "openconfig_gnmi",
      metadata: %{
        "ir_intent" => %{
          "desired_ir" => %{
            "schema_version" => "1",
            "metadata" => %{"hostname" => "oc01.example.net"}
          }
        }
      }
    }

    devices = [%{device_uid: "sr:oc01", host: "192.0.2.50", vendor_syntax: "openconfig_gnmi"}]

    assert {:error, {:unsupported_vendor_syntax, "openconfig_gnmi"}} =
             ExecutionLauncher.launch_execution(attrs, devices, actor: actor)

    ios_attrs = %{
      kind: :script,
      vendor_syntax: "cisco_ios",
      approval_required: false,
      metadata: %{
        "ir_intent" => %{
          "desired_ir" => %{
            "schema_version" => "1",
            "metadata" => %{"vendor_syntax" => "cisco_ios", "syntax_family" => "indent"},
            "services" => %{"http_server" => %{"enabled" => false}}
          }
        }
      }
    }

    ios_devices = [%{device_uid: "sr:ios01", host: "192.0.2.10", vendor_syntax: "cisco_ios"}]

    assert {:error, :ir_intent_requires_approval} =
             ExecutionLauncher.launch_execution(ios_attrs, ios_devices, actor: actor)
  end

  test "end-to-end Rust NIF -> CueEvalPool -> IrProjector unify_diff/evaluate_policy/render_egress -> ChasmCompiler",
       %{pool: pool, packs_by_key: packs} do
    pack = packs |> Map.fetch!({"cisco_ios", "indent"}) |> to_pack_struct()

    cfg = """
    hostname edge01.example.net
    ip http server
    interface GigabitEthernet0/1
     description Transit-Old
     ip address 192.0.2.1 255.255.255.252
    !
    ntp server 198.51.100.10
    """

    rev = %Revision{
      id: Ash.UUIDv7.generate(),
      device_uid: "sr:edge01",
      source: "ncm-chasm",
      config_kind: :running,
      retrieved_at: DateTime.utc_now(),
      content_hash: String.duplicate("d", 64),
      body: cfg,
      vendor_syntax: "cisco_ios",
      includes_implicit_defaults: true
    }

    opts = [
      pool: pool,
      pack_loader: fn "cisco_ios", "indent" -> {:ok, pack} end,
      snapshot_lookup: fn _, _, _ -> {:ok, nil} end,
      snapshot_writer: fn attrs ->
        {:ok, struct(DeviceIrSnapshot, Map.put(attrs, :id, Ash.UUIDv7.generate()))}
      end
    ]

    assert {:ok, :projected, snap} = IrProjector.project_revision(rev, opts)
    observed_ir = snap.ir_json

    assert {:ok, %{"passed" => false, "findings" => findings, "cve_evaluations" => []}} =
             IrProjector.evaluate_policy(observed_ir,
               pool: pool,
               pack_loader: fn "cisco_ios", "indent" -> {:ok, pack} end,
               includes_implicit_defaults: true
             )

    assert Enum.any?(
             findings,
             &(&1["rule_id"] == "ncm.hygiene.http_server_disabled" and &1["status"] == "fail")
           )

    desired_ir = %{
      "schema_version" => "1",
      "metadata" => observed_ir["metadata"],
      "interfaces" => [
        %{
          "name" => "GigabitEthernet0/1",
          "description" => "Transit-Hardened",
          "ipv4_addresses" => ["192.0.2.1 255.255.255.252"],
          "enabled" => true
        }
      ],
      "services" => %{
        "http_server" => %{"enabled" => false},
        "ntp" => %{"servers" => ["198.51.100.10"]}
      }
    }

    assert {:ok, %{"conflict" => false, "changed_paths" => changed, "semantic_diff" => sem_diff}} =
             IrProjector.unify_diff(observed_ir, desired_ir,
               pool: pool,
               pack_loader: fn "cisco_ios", "indent" -> {:ok, pack} end
             )

    assert Enum.any?(changed, &(&1 =~ "interfaces" or &1 =~ "services"))
    refute Enum.any?(sem_diff, &(&1["op"] == "remove"))

    assert {:ok, %{target_format: "cli", commands: cmds, payload_text: text}} =
             IrProjector.render_egress(desired_ir, observed_ir,
               pool: pool,
               vendor_syntax: "cisco_ios",
               pack_loader: fn "cisco_ios", "indent" -> {:ok, pack} end
             )

    assert cmds == [
             "no ip http server",
             "ntp server 198.51.100.10",
             "interface GigabitEthernet0/1",
             " description Transit-Hardened",
             " ip address 192.0.2.1 255.255.255.252",
             " no shutdown",
             " exit"
           ]

    assert text == Enum.join(cmds, "\n")

    assert {:ok, template_snapshot} =
             IrProjector.render_script_snapshot(
               %{"desired_ir" => desired_ir, "observed_ir" => observed_ir},
               "cisco_ios",
               90,
               pool: pool,
               pack_loader: fn "cisco_ios", "indent" -> {:ok, pack} end
             )

    assert {:ok, compiled} =
             ChasmCompiler.compile_script(
               template_snapshot["cli_template"],
               template_snapshot["variables"],
               "cisco_ios",
               %{}
             )

    decoded_fsm = Jason.decode!(compiled.fsm_json)
    [%{"name" => "Start", "case" => cases} | _] = decoded_fsm["state"]
    sent_cmds = cases |> Enum.map(& &1["send"]) |> Enum.reject(&is_nil/1)
    assert "configure terminal\n" in sent_cmds
    assert "no ip http server\n" in sent_cmds
    assert "interface GigabitEthernet0/1\n" in sent_cmds
    assert " description Transit-Hardened\n" in sent_cmds
    assert "end\n" in sent_cmds

    http_idx = Enum.find_index(sent_cmds, &(&1 == "no ip http server\n"))
    iface_idx = Enum.find_index(sent_cmds, &(&1 == "interface GigabitEthernet0/1\n"))
    desc_idx = Enum.find_index(sent_cmds, &(&1 == " description Transit-Hardened\n"))
    assert http_idx < iface_idx and iface_idx < desc_idx

    # Negative controls for render_script_snapshot & partial-render / vendor-mismatch rejection
    assert {:error, :missing_desired_ir} =
             IrProjector.render_script_snapshot(%{}, "cisco_ios", 90)

    assert {:error, :invalid_observed_ir} =
             IrProjector.render_script_snapshot(
               %{"desired_ir" => desired_ir, "observed_ir" => "not-a-map"},
               "cisco_ios",
               90
             )

    assert {:error, {:vendor_syntax_mismatch, "cisco_ios", "arista_eos"}} =
             IrProjector.render_script_snapshot(
               %{
                 "desired_ir" => %{
                   "schema_version" => "1",
                   "metadata" => %{"vendor_syntax" => "arista_eos", "syntax_family" => "indent"}
                 }
               },
               "cisco_ios",
               90,
               pool: pool,
               pack_loader: fn "cisco_ios", "indent" -> {:ok, pack} end
             )

    unchanged_telnet_desired =
      put_in(desired_ir, ["services", "telnet"], %{"enabled" => false})

    assert {:ok, _snapshot} =
             IrProjector.render_script_snapshot(
               %{"desired_ir" => unchanged_telnet_desired, "observed_ir" => observed_ir},
               "cisco_ios",
               90,
               pool: pool,
               pack_loader: fn "cisco_ios", "indent" -> {:ok, pack} end
             )

    partial_desired =
      put_in(desired_ir, ["services", "telnet"], %{"enabled" => true})

    assert {:error, {:unsupported_render_paths, ["services.telnet"]}} =
             IrProjector.render_script_snapshot(
               %{"desired_ir" => partial_desired, "observed_ir" => observed_ir},
               "cisco_ios",
               90,
               pool: pool,
               pack_loader: fn "cisco_ios", "indent" -> {:ok, pack} end
             )

    oc_pack = packs |> Map.fetch!({"openconfig_gnmi", "json_ietf"}) |> to_pack_struct()

    oc_desired = %{
      "schema_version" => "1",
      "metadata" => %{
        "hostname" => "oc01.example.net",
        "vendor_syntax" => "openconfig_gnmi",
        "syntax_family" => "json_ietf"
      }
    }

    assert {:error, {:unsupported_egress_format, "json_ietf"}} =
             IrProjector.render_script_snapshot(
               %{"desired_ir" => oc_desired},
               "openconfig_gnmi",
               90,
               pool: pool,
               pack_loader: fn "openconfig_gnmi", "json_ietf" -> {:ok, oc_pack} end
             )
  end

  test "DeviceIrSnapshot preserves unmodeled_stanzas verbatim, validates structure, and gates access behind ncm.configs.view",
       %{pool: pool, packs_by_key: packs} do
    pack = packs |> Map.fetch!({"cisco_ios", "indent"}) |> to_pack_struct()
    actor = SystemActor.system(:ir_projector_test)
    suffix = Integer.to_string(:erlang.unique_integer([:positive]))
    enable_secret = "enable-test-" <> suffix
    ntp_key = "ntp-test-" <> suffix
    vty_pass = "vty-test-" <> suffix

    cfg = """
    hostname sec01.example.net
    enable secret 0 #{enable_secret}
    ntp authentication-key 1 md5 #{ntp_key}
    line vty 0 4
     password #{vty_pass}
    """

    {:ok, parsed_v3} = Downparser.parse_v3(cfg, "cli_text", "cisco_ios")
    now = DateTime.utc_now()

    rev_cs =
      Ash.Changeset.for_create(
        Revision,
        :create,
        %{
          device_uid: "sr:sec01",
          source: "ncm-chasm",
          config_kind: :running,
          config_format: "cli_text",
          retrieved_at: now,
          last_verified_at: now,
          content_hash: parsed_v3.content_hash,
          body: cfg,
          parser_version: parsed_v3.parser_version,
          vendor_syntax: parsed_v3.vendor_syntax,
          stanza_count: length(parsed_v3.stanzas),
          includes_implicit_defaults: false
        },
        actor: actor
      )

    assert rev_cs.valid?
    assert Ash.Changeset.get_attribute(rev_cs, :body) == cfg
    assert Ash.Changeset.get_attribute(rev_cs, :content_hash) != Ingest.content_hash("")

    {:ok, rev} = Ash.Changeset.apply_attributes(rev_cs)
    rev = %{rev | id: Ash.UUIDv7.generate()}
    {:ok, captured_agent} = Agent.start_link(fn -> nil end)

    opts = [
      pool: pool,
      pack_loader: fn "cisco_ios", "indent" -> {:ok, pack} end,
      snapshot_lookup: fn _, _, _ -> {:ok, nil} end,
      snapshot_writer: fn attrs ->
        Agent.update(captured_agent, fn _ -> attrs end)
        {:ok, struct(DeviceIrSnapshot, Map.put(attrs, :id, Ash.UUIDv7.generate()))}
      end
    ]

    assert {:ok, :projected, snapshot} = IrProjector.project_revision(rev, opts)
    captured_attrs = Agent.get(captured_agent, & &1)

    snap_cs =
      Ash.Changeset.for_create(DeviceIrSnapshot, :upsert_snapshot, captured_attrs, actor: actor)

    assert snap_cs.valid?,
           "expected snapshot changeset to pass: #{inspect(snap_cs.errors)}"

    encoded_unmodeled =
      snap_cs |> Ash.Changeset.get_attribute(:unmodeled_stanzas) |> Jason.encode!()

    assert encoded_unmodeled =~ enable_secret
    assert encoded_unmodeled =~ ntp_key
    assert encoded_unmodeled =~ vty_pass
    refute encoded_unmodeled =~ "<redacted>"

    non_map_ir_cs =
      Ash.Changeset.for_create(
        DeviceIrSnapshot,
        :upsert_snapshot,
        Map.put(captured_attrs, :ir_json, "not-a-map"),
        actor: actor
      )

    refute non_map_ir_cs.valid?

    non_list_stanzas_cs =
      Ash.Changeset.for_create(
        DeviceIrSnapshot,
        :upsert_snapshot,
        Map.put(captured_attrs, :unmodeled_stanzas, "not-a-list"),
        actor: actor
      )

    refute non_list_stanzas_cs.valid?

    view_actor = %{role: :operator, permissions: MapSet.new(["ncm.configs.view"])}
    diag_actor = %{role: :operator, permissions: MapSet.new(["ncm.diagnostics.run"])}
    viewer_actor = %{role: :viewer, permissions: MapSet.new()}

    reads = [
      read: %{},
      by_id: %{id: snapshot.id},
      by_revision_and_pack: Map.take(snapshot, [:revision_id, :cue_pack_id, :cue_pack_version])
    ]

    for {action, args} <- reads do
      assert visible_snapshots(snapshot, action, args, view_actor) == [snapshot]
      assert visible_snapshots(snapshot, action, args, diag_actor) == []
      assert visible_snapshots(snapshot, action, args, viewer_actor) == []
    end

    assert Ash.can?({DeviceIrSnapshot, :upsert_snapshot}, diag_actor)
    refute Ash.can?({DeviceIrSnapshot, :upsert_snapshot}, view_actor)
    refute Ash.can?({DeviceIrSnapshot, :upsert_snapshot}, viewer_actor)
  end

  # Ash can deny a read outright or restrict the rows through a policy filter.
  defp visible_snapshots(snapshot, action, args, actor) do
    query = Ash.Query.for_read(DeviceIrSnapshot, action, args, actor: actor)

    case Ash.can(query, actor, alter_source?: true, run_queries?: false) do
      {:ok, false} ->
        []

      {:ok, true, authorized} ->
        {:ok, visible} =
          Runtime.filter_matches(ServiceRadar.NetworkConfig, [snapshot], authorized.filter)

        visible
    end
  end

  test "bounds Junos brace-to-set conversion on large bracketed lists and enforces node limits" do
    members = Enum.map_join(1..120, " ", &"m#{&1}")

    brace_ast = %{
      "syntax_family" => "brace",
      "root" => %{
        "path" => [],
        "tag" => "root",
        "attrs" => %{},
        "line_span" => %{"start_line" => 1, "end_line" => 4},
        "raw" => "",
        "children" => [
          %{
            "path" => ["policy-options"],
            "tag" => "block",
            "attrs" => %{},
            "line_span" => %{"start_line" => 1, "end_line" => 4},
            "raw" => "",
            "children" => [
              %{
                "path" => ["policy-options", "members [ #{members} ]"],
                "tag" => "statement",
                "attrs" => %{},
                "line_span" => %{"start_line" => 2, "end_line" => 2},
                "raw" => "members [ #{members} ];",
                "children" => []
              }
            ]
          }
        ]
      }
    }

    assert {:ok, set_ast} = Support.junos_brace_ast_to_set_ast(brace_ast)
    assert set_ast["node_count"] <= 5

    assert {:error, {:junos_ast_limit_exceeded, :max_nodes}} =
             Support.junos_brace_ast_to_set_ast(brace_ast, max_nodes: 2)
  end

  test "render guard rejects changed unsupported nested fields while allowing unchanged ones" do
    ios_obs = %{
      "schema_version" => "1",
      "metadata" => %{"vendor_syntax" => "cisco_ios", "syntax_family" => "indent"},
      "interfaces" => [%{"name" => "GigabitEthernet0/1", "vrf" => "BLUE", "description" => "Old"}],
      "services" => %{"ssh" => %{"enabled" => true, "version" => 1}}
    }

    # Changing description while keeping vrf unchanged is allowed; changing vrf is rejected.
    ios_ok =
      ios_obs
      |> put_in(["interfaces", Access.at(0), "description"], "New")
      |> put_in(["services", "ssh", "version"], 2)

    assert :ok = Support.validate_render_request("cisco_ios", "indent", ios_ok, ios_obs)

    ios_bad_vrf = put_in(ios_ok, ["interfaces", Access.at(0), "vrf"], "RED")

    assert {:error, {:unsupported_render_paths, ["interfaces.vrf"]}} =
             Support.validate_render_request("cisco_ios", "indent", ios_bad_vrf, ios_obs)

    ios_bad_ssh_enabled = put_in(ios_obs, ["services", "ssh", "enabled"], false)

    assert {:error, {:unsupported_render_paths, ["services.ssh.enabled"]}} =
             Support.validate_render_request("cisco_ios", "indent", ios_bad_ssh_enabled, ios_obs)

    ios_bad_nested = %{
      "schema_version" => "1",
      "metadata" => %{"vendor_syntax" => "cisco_ios", "syntax_family" => "indent"},
      "interfaces" => [
        %{
          "name" => "GigabitEthernet0/1",
          "vlan" => 100,
          "mtu" => 9000,
          "ipv6_addresses" => ["2001:db8::1/64"]
        }
      ],
      "acls" => [%{"name" => "V6", "family" => "ipv6", "entries" => []}],
      "prefix_lists" => [%{"name" => "PL6", "family" => "ipv6", "entries" => []}],
      "services" => %{"ntp" => %{"servers" => ["198.51.100.10"], "auth_enabled" => true}}
    }

    assert {:error, {:unsupported_render_paths, bad_paths}} =
             Support.validate_render_request("cisco_ios", "indent", ios_bad_nested, %{})

    assert "interfaces.vlan" in bad_paths
    assert "interfaces.mtu" in bad_paths
    assert "interfaces.ipv6_addresses" in bad_paths
    assert "acls.family" in bad_paths
    assert "prefix_lists.family" in bad_paths
    assert "services.ntp.auth_enabled" in bad_paths

    oc_bad = %{
      "schema_version" => "1",
      "metadata" => %{"vendor_syntax" => "openconfig_gnmi", "syntax_family" => "json_ietf"},
      "interfaces" => [%{"name" => "Ethernet1", "ipv4_addresses" => ["192.0.2.1/24"]}],
      "services" => %{"ssh" => %{"enabled" => true, "version" => 2}}
    }

    assert {:error,
            {:unsupported_render_paths, ["interfaces.ipv4_addresses", "services.ssh.version"]}} =
             Support.validate_render_request("openconfig_gnmi", "json_ietf", oc_bad, %{})

    panos_bad = %{
      "schema_version" => "1",
      "metadata" => %{"vendor_syntax" => "paloalto_panos", "syntax_family" => "xml"},
      "firewall_policies" => [
        %{
          "name" => "panos/pa01/vsys1/security",
          "rules" => [%{"name" => "r1", "seq" => 10, "action" => "allow"}]
        }
      ]
    }

    assert {:error, {:unsupported_render_paths, ["firewall_policies.rules.seq"]}} =
             Support.validate_render_request("paloalto_panos", "xml", panos_bad, %{})
  end

  test "projects Chasm gNMI snapshot envelopes and scoped_gnmi revisions via openconfig_gnmi through Revision and DeviceIrSnapshot changesets",
       %{pool: pool, packs_by_key: packs} do
    oc_pack = packs |> Map.fetch!({"openconfig_gnmi", "json_ietf"}) |> to_pack_struct()
    actor = SystemActor.system(:ir_projector_test)

    envelope_body =
      Jason.encode!(%{
        "schema" => "serviceradar.gnmi_config_snapshot.v1",
        "encoding" => "JSON_IETF",
        "data_type" => "CONFIG",
        "requested_paths" => [
          %{"origin" => "openconfig", "path" => "/system"},
          %{"origin" => "openconfig", "path" => "/interfaces/interface[name=Ethernet1]/config"}
        ],
        "updates" => [
          %{
            "origin" => "openconfig",
            "prefix" => "",
            "path" => "/system/config",
            "val_json_ietf" => Jason.encode!(%{"hostname" => "oc-edge01.example.net"})
          },
          %{
            "origin" => "openconfig",
            "prefix" => "",
            "path" => "/system/ssh-server/config",
            "val_json_ietf" => Jason.encode!(%{"enable" => false})
          },
          %{
            "origin" => "openconfig",
            "prefix" => "",
            "path" => "/system/ntp/servers/server[address=198.51.100.10]/config",
            "val_json_ietf" => Jason.encode!(%{"address" => "198.51.100.10"})
          },
          %{
            "origin" => "openconfig",
            "prefix" => "",
            "path" => "/interfaces/interface[name=Ethernet1]/config",
            "val_json_ietf" =>
              Jason.encode!(%{
                "name" => "Ethernet1",
                "description" => "Uplink-gNMI",
                "enabled" => true
              })
          }
        ]
      })

    assert {:ok, prepared_oc} = Support.prepare_openconfig_json_body(envelope_body)
    assert is_map(Jason.decode!(prepared_oc)["openconfig-system:system"])

    {:ok, parsed_v3} = Downparser.parse_v3(envelope_body, "yang_json_ietf", "arista_eos")
    now = DateTime.utc_now()

    rev_cs =
      Ash.Changeset.for_create(
        Revision,
        :create,
        %{
          device_uid: "sr:oc-edge01",
          source: "ncm-chasm",
          config_kind: :scoped_gnmi,
          config_format: "yang_json_ietf",
          transport_used: "gnmi",
          retrieved_at: now,
          last_verified_at: now,
          content_hash: parsed_v3.content_hash,
          body: envelope_body,
          parser_version: parsed_v3.parser_version,
          vendor_syntax: "arista_eos",
          scope_paths: [%{"origin" => "openconfig", "path" => "/system"}],
          stanza_count: length(parsed_v3.stanzas),
          includes_implicit_defaults: false
        },
        actor: actor
      )

    assert rev_cs.valid?
    assert Ash.Changeset.get_attribute(rev_cs, :body) == envelope_body

    {:ok, rev} = Ash.Changeset.apply_attributes(rev_cs)
    rev = %{rev | id: Ash.UUIDv7.generate()}
    {:ok, captured_agent} = Agent.start_link(fn -> nil end)

    pack_loader = fn
      "openconfig_gnmi", "json_ietf" -> {:ok, oc_pack}
      _other_vendor, _family -> {:ok, :no_active_pack}
    end

    assert {:ok, :projected, snap} =
             IrProjector.project_revision(rev,
               pool: pool,
               pack_loader: pack_loader,
               snapshot_lookup: fn _, _, _ -> {:ok, nil} end,
               snapshot_writer: fn attrs ->
                 Agent.update(captured_agent, fn _ -> attrs end)
                 {:ok, struct(DeviceIrSnapshot, Map.put(attrs, :id, Ash.UUIDv7.generate()))}
               end
             )

    snap_cs =
      Ash.Changeset.for_create(
        DeviceIrSnapshot,
        :upsert_snapshot,
        Agent.get(captured_agent, & &1),
        actor: actor
      )

    assert snap_cs.valid?
    assert snap.config_kind == :scoped_gnmi
    assert snap.vendor_syntax == "openconfig_gnmi"
    assert snap.syntax_family == "json_ietf"
    assert snap.ir_json["metadata"]["hostname"] == "oc-edge01.example.net"
    assert snap.ir_json["services"]["ssh"]["enabled"] == false
    assert snap.ir_json["services"]["ntp"]["servers"] == ["198.51.100.10"]

    assert [
             %{
               "name" => "Ethernet1",
               "description" => "Uplink-gNMI",
               "enabled" => true
             }
           ] = snap.ir_json["interfaces"]

    assert Enum.any?(
             snap.hygiene_findings,
             &(&1["rule_id"] == "ncm.hygiene.openconfig_ssh_enabled" and &1["status"] == "fail")
           )

    native_envelope =
      Jason.encode!(%{
        "schema" => "serviceradar.gnmi_config_snapshot.v1",
        "encoding" => "JSON_IETF",
        "requested_paths" => [%{"origin" => "arista", "path" => "/eos/system"}],
        "updates" => [
          %{
            "origin" => "arista",
            "prefix" => "",
            "path" => "/eos/system",
            "val_json_ietf" => Jason.encode!(%{"hostname" => "native01.example.net"})
          }
        ]
      })

    native_rev = %{
      rev
      | body: native_envelope,
        scope_paths: [%{"origin" => "arista", "path" => "/eos/system"}]
    }

    assert {:ok, :no_active_pack} =
             IrProjector.project_revision(native_rev,
               pool: pool,
               pack_loader: pack_loader,
               snapshot_lookup: fn _, _, _ -> {:ok, nil} end
             )
  end

  test "R95-R97: IrProjector render guard fails closed on opaque ACL edits, emptied lists, and firewall rule reordering",
       %{pool: pool, packs_by_key: packs} do
    # R95: opaque ACL partial edits & raw/structured mismatch across all 4 CLI packs
    for {vendor, header} <- [
          {"cisco_ios", "ip access-list extended WEB_IN"},
          {"cisco_nxos", "ip access-list WEB_IN"},
          {"arista_eos", "ip access-list WEB_IN"},
          {"aruba_aoscx", "access-list ip WEB_IN"}
        ] do
      pack = packs |> Map.fetch!({vendor, "indent"}) |> to_pack_struct()
      cfg = "#{header}\n 20 permit tcp any eq 443 any established\n"
      {:ok, ast} = Downparser.parse_to_ast(cfg, :indent)

      {:ok, %{"ir" => obs_ir}} =
        CueEvalPool.project_ast(
          CuePack.bundle_files(pack.cue_sources),
          ast,
          %{"device_uid" => "sr:r95", "vendor_syntax" => vendor, "config_kind" => "running"},
          pool: pool
        )

      loader = fn ^vendor, "indent" -> {:ok, pack} end

      partial_edit =
        put_in(obs_ir, ["acls", Access.at(0), "entries", Access.at(0), "src"], "192.0.2.0/24")

      assert {:error, {:opaque_acl_partial_edit, "WEB_IN"}} =
               IrProjector.render_script_snapshot(
                 %{"desired_ir" => partial_edit, "observed_ir" => obs_ir},
                 vendor,
                 90,
                 pool: pool,
                 pack_loader: loader
               )

      mut_action =
        put_in(obs_ir, ["acls", Access.at(0), "entries", Access.at(0), "action"], "deny")

      assert {:error, {:opaque_acl_partial_edit, "WEB_IN"}} =
               IrProjector.render_script_snapshot(
                 %{"desired_ir" => mut_action, "observed_ir" => obs_ir},
                 vendor,
                 90,
                 pool: pool,
                 pack_loader: loader
               )

      mut_raw =
        put_in(
          obs_ir,
          ["acls", Access.at(0), "entries", Access.at(0), "raw"],
          "20 deny tcp any eq 443 any established"
        )

      assert {:error, {:opaque_acl_partial_edit, "WEB_IN"}} =
               IrProjector.render_script_snapshot(
                 %{"desired_ir" => mut_raw, "observed_ir" => obs_ir},
                 vendor,
                 90,
                 pool: pool,
                 pack_loader: loader
               )

      mismatched_raw = %{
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

      assert {:error, {:opaque_acl_partial_edit, "WEB_IN"}} =
               IrProjector.render_script_snapshot(
                 %{"desired_ir" => mismatched_raw, "observed_ir" => %{}},
                 vendor,
                 90,
                 pool: pool,
                 pack_loader: loader
               )
    end

    # R96: emptied/removed lists rejected by IrProjector
    ios_pack = packs |> Map.fetch!({"cisco_ios", "indent"}) |> to_pack_struct()
    ios_loader = fn "cisco_ios", "indent" -> {:ok, ios_pack} end

    ios_obs = %{
      "schema_version" => "1",
      "metadata" => %{"vendor_syntax" => "cisco_ios", "syntax_family" => "indent"},
      "interfaces" => [
        %{
          "name" => "GigabitEthernet0/1",
          "ipv4_addresses" => ["192.0.2.1 255.255.255.252"],
          "enabled" => true
        }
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

    assert {:error, {:unsupported_list_removal, "services.ntp.servers"}} =
             IrProjector.render_script_snapshot(
               %{
                 "desired_ir" => put_in(ios_obs, ["services", "ntp", "servers"], []),
                 "observed_ir" => ios_obs
               },
               "cisco_ios",
               90,
               pool: pool,
               pack_loader: ios_loader
             )

    assert {:error, {:unsupported_list_removal, "interfaces.GigabitEthernet0/1.ipv4_addresses"}} =
             IrProjector.render_script_snapshot(
               %{
                 "desired_ir" =>
                   put_in(ios_obs, ["interfaces", Access.at(0), "ipv4_addresses"], []),
                 "observed_ir" => ios_obs
               },
               "cisco_ios",
               90,
               pool: pool,
               pack_loader: ios_loader
             )

    assert {:error, {:unsupported_list_removal, "acls.EDGE_IN.entries"}} =
             IrProjector.render_script_snapshot(
               %{
                 "desired_ir" => put_in(ios_obs, ["acls", Access.at(0), "entries"], []),
                 "observed_ir" => ios_obs
               },
               "cisco_ios",
               90,
               pool: pool,
               pack_loader: ios_loader
             )

    # R96 + R97: firewall policy list removal and rule reordering fail closed
    for {vendor, family, policy_name} <- [
          {"fortinet_fortios", "brace", "fortios-firewall-policy"},
          {"paloalto_panos", "xml", "panos/pa01/vsys1/security"}
        ] do
      pack = packs |> Map.fetch!({vendor, family}) |> to_pack_struct()
      loader = fn ^vendor, ^family -> {:ok, pack} end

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

      emptied = put_in(fw_obs, ["firewall_policies", Access.at(0), "rules"], [])
      expected_fw_path = "firewall_policies.#{policy_name}.rules"

      assert {:error, {:unsupported_list_removal, ^expected_fw_path}} =
               IrProjector.render_egress(emptied, fw_obs,
                 pool: pool,
                 vendor_syntax: vendor,
                 syntax_family: family,
                 pack_loader: loader
               )

      reordered =
        update_in(fw_obs, ["firewall_policies", Access.at(0), "rules"], &Enum.reverse/1)

      assert {:error, {:unsupported_rule_reorder, ^policy_name}} =
               IrProjector.render_egress(reordered, fw_obs,
                 pool: pool,
                 vendor_syntax: vendor,
                 syntax_family: family,
                 pack_loader: loader
               )

      prepended = %{
        "schema_version" => "1",
        "metadata" => %{"vendor_syntax" => vendor, "syntax_family" => family},
        "firewall_policies" => [
          %{
            "name" => policy_name,
            "rules" => [
              %{"name" => "r0", "action" => "allow"},
              %{"name" => "r1", "action" => "allow"},
              %{"name" => "r2", "action" => "deny"}
            ]
          }
        ]
      }

      assert {:error, {:unsupported_rule_reorder, ^policy_name}} =
               IrProjector.render_egress(prepended, fw_obs,
                 pool: pool,
                 vendor_syntax: vendor,
                 syntax_family: family,
                 pack_loader: loader
               )
    end
  end

  test "render guard rejects malformed nested IR shapes without raising and rejects reversed ACL/prefix-list sequence orders" do
    for {bad_desired, bad_observed, expected_path} <- [
          {
            %{
              "schema_version" => "1",
              "metadata" => %{"vendor_syntax" => "cisco_ios", "syntax_family" => "indent"},
              "acls" => [%{"name" => "EDGE_IN", "family" => "ipv4", "entries" => [nil]}]
            },
            %{},
            "acls[0].entries[0]"
          },
          {
            %{
              "schema_version" => "1",
              "metadata" => %{"vendor_syntax" => "cisco_ios", "syntax_family" => "indent"},
              "services" => %{"ntp" => "not-a-map"}
            },
            %{},
            "services.ntp"
          },
          {
            %{
              "schema_version" => "1",
              "metadata" => %{"vendor_syntax" => "cisco_ios", "syntax_family" => "indent"},
              "interfaces" => [nil]
            },
            %{},
            "interfaces[0]"
          },
          {
            %{
              "schema_version" => "1",
              "metadata" => %{"vendor_syntax" => "cisco_ios", "syntax_family" => "indent"}
            },
            %{
              "schema_version" => "1",
              "metadata" => %{"vendor_syntax" => "cisco_ios", "syntax_family" => "indent"},
              "firewall_policies" => [%{"name" => "p1", "rules" => [nil]}]
            },
            "firewall_policies[0].rules[0]"
          }
        ] do
      assert {:error, {:invalid_ir_shape, ^expected_path}} =
               Support.validate_render_request("cisco_ios", "indent", bad_desired, bad_observed)
    end

    obs_acl = %{
      "schema_version" => "1",
      "metadata" => %{"vendor_syntax" => "cisco_ios", "syntax_family" => "indent"},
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
            %{"seq" => 20, "action" => "deny", "protocol" => "ip", "src" => "any", "dst" => "any"}
          ]
        }
      ]
    }

    reversed_acl = update_in(obs_acl, ["acls", Access.at(0), "entries"], &Enum.reverse/1)

    assert {:error, {:unsupported_entry_order, "acls.EDGE_IN.entries"}} =
             Support.validate_render_request("cisco_ios", "indent", reversed_acl, obs_acl)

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

    assert {:error, {:unsupported_entry_order, "prefix_lists.EDGE_OUT.entries"}} =
             Support.validate_render_request("cisco_ios", "indent", reversed_pl, obs_pl)
  end

  test "scoped_gnmi interface-only backup preserves absent enabled state and skips out-of-scope SSH hygiene",
       %{pool: pool, packs_by_key: packs} do
    oc_pack = packs |> Map.fetch!({"openconfig_gnmi", "json_ietf"}) |> to_pack_struct()

    pack_loader = fn
      "openconfig_gnmi", "json_ietf" -> {:ok, oc_pack}
      _other_vendor, _family -> {:ok, :no_active_pack}
    end

    iface_only_body =
      Jason.encode!(%{
        "schema" => "serviceradar.gnmi_config_snapshot.v1",
        "encoding" => "JSON_IETF",
        "data_type" => "CONFIG",
        "requested_paths" => [
          %{
            "origin" => "openconfig",
            "path" => "/interfaces/interface[name=Ethernet1]/config/description"
          }
        ],
        "updates" => [
          %{
            "origin" => "openconfig",
            "prefix" => "",
            "path" => "/interfaces/interface[name=Ethernet1]/config/description",
            "val_json_ietf" => Jason.encode!("Uplink-Description-Only")
          }
        ]
      })

    now = DateTime.utc_now()

    rev = %Revision{
      id: Ash.UUIDv7.generate(),
      device_uid: "sr:oc-scoped-iface",
      source: "ncm-chasm",
      config_kind: :scoped_gnmi,
      config_format: "yang_json_ietf",
      transport_used: "gnmi",
      retrieved_at: now,
      last_verified_at: now,
      content_hash: :sha256 |> :crypto.hash(iface_only_body) |> Base.encode16(case: :lower),
      body: iface_only_body,
      vendor_syntax: "openconfig_gnmi",
      scope_paths: [
        %{
          "origin" => "openconfig",
          "path" => "/interfaces/interface[name=Ethernet1]/config/description"
        }
      ],
      includes_implicit_defaults: false
    }

    assert {:ok, :projected, snap} =
             IrProjector.project_revision(rev,
               pool: pool,
               pack_loader: pack_loader,
               snapshot_lookup: fn _, _, _ -> {:ok, nil} end,
               snapshot_writer: fn attrs ->
                 {:ok, struct(DeviceIrSnapshot, Map.put(attrs, :id, Ash.UUIDv7.generate()))}
               end
             )

    assert [iface] = snap.ir_json["interfaces"]
    assert iface["name"] == "Ethernet1"
    assert iface["description"] == "Uplink-Description-Only"
    refute Map.has_key?(iface, "enabled")
    assert snap.hygiene_findings == []

    sys_scoped_body =
      Jason.encode!(%{
        "schema" => "serviceradar.gnmi_config_snapshot.v1",
        "encoding" => "JSON_IETF",
        "data_type" => "CONFIG",
        "requested_paths" => [%{"origin" => "openconfig", "path" => "/system"}],
        "updates" => [
          %{
            "origin" => "openconfig",
            "prefix" => "",
            "path" => "/system/config",
            "val_json_ietf" => Jason.encode!(%{"hostname" => "oc-sys-only.example.net"})
          }
        ]
      })

    sys_rev = %{
      rev
      | id: Ash.UUIDv7.generate(),
        body: sys_scoped_body,
        content_hash: :sha256 |> :crypto.hash(sys_scoped_body) |> Base.encode16(case: :lower),
        scope_paths: []
    }

    assert {:ok, :projected, sys_snap} =
             IrProjector.project_revision(sys_rev,
               pool: pool,
               pack_loader: pack_loader,
               snapshot_lookup: fn _, _, _ -> {:ok, nil} end,
               snapshot_writer: fn attrs ->
                 {:ok, struct(DeviceIrSnapshot, Map.put(attrs, :id, Ash.UUIDv7.generate()))}
               end
             )

    assert Enum.any?(
             sys_snap.hygiene_findings,
             &(&1["rule_id"] == "ncm.hygiene.openconfig_ssh_enabled" and &1["status"] == "fail")
           )
  end

  test "Junos brace-to-set preserves full ancestor paths for bracketed statements and enforces max_depth",
       %{pool: pool, packs_by_key: packs} do
    junos_pack = packs |> Map.fetch!({"juniper_junos", "set"}) |> to_pack_struct()

    brace_cfg = """
    policy-options {
        policy-statement EXPORT-A {
            term t1 {
                then {
                    community [ BLUE GREEN ];
                }
            }
        }
        policy-statement EXPORT-B {
            term t2 {
                then {
                    community [ BLUE GREEN ];
                }
            }
        }
    }
    """

    assert {:ok, brace_ast} = Downparser.parse_to_ast(brace_cfg, :brace)
    assert {:ok, set_ast} = Support.junos_brace_ast_to_set_ast(brace_ast)

    assert {:ok, projected} =
             CueEvalPool.project_ast(
               CuePack.bundle_files(junos_pack.cue_sources),
               set_ast,
               %{
                 "device_uid" => "sr:junos-bracket",
                 "vendor_syntax" => "juniper_junos",
                 "config_kind" => "running"
               },
               pool: pool
             )

    paths = Enum.map(projected["unmodeled_stanzas"], & &1["path"])

    assert [
             "policy-options",
             "policy-statement",
             "EXPORT-A",
             "term",
             "t1",
             "then",
             "community [ BLUE GREEN ]"
           ] in paths

    assert [
             "policy-options",
             "policy-statement",
             "EXPORT-B",
             "term",
             "t2",
             "then",
             "community [ BLUE GREEN ]"
           ] in paths

    refute Enum.any?(paths, &("__unmodeled_brace__" in &1))

    assert {:error, {:junos_ast_limit_exceeded, :max_depth}} =
             Support.junos_brace_ast_to_set_ast(brace_ast, max_depth: 3)
  end

  test "FortiOS NTP render preserves observed edit IDs and fails closed when edit IDs are missing or duplicated",
       %{pool: pool, packs_by_key: packs} do
    fg_pack = packs |> Map.fetch!({"fortinet_fortios", "brace"}) |> to_pack_struct()
    fg_loader = fn "fortinet_fortios", "brace" -> {:ok, fg_pack} end

    cfg = """
    config system ntp
        config ntpserver
            edit 5
                set server "192.0.2.10"
                set interface "port1"
            next
        end
    end
    """

    {:ok, ast} = Downparser.parse_to_ast(cfg, :brace)

    {:ok, %{"ir" => obs_ir}} =
      CueEvalPool.project_ast(
        CuePack.bundle_files(fg_pack.cue_sources),
        ast,
        %{
          "device_uid" => "sr:fg-ntp-edit",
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

    assert {:ok, %{commands: cmds, payload_text: text}} =
             IrProjector.render_egress(desired, obs_ir,
               pool: pool,
               vendor_syntax: "fortinet_fortios",
               syntax_family: "brace",
               pack_loader: fg_loader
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
    assert text == Enum.join(expected_cmds, "\n")

    obs_without_unmodeled = Map.delete(obs_ir, "unmodeled_stanzas")

    assert {:error, {:unsupported_render_paths, ["services.ntp.servers"]}} =
             IrProjector.render_egress(desired, obs_without_unmodeled,
               pool: pool,
               vendor_syntax: "fortinet_fortios",
               syntax_family: "brace",
               pack_loader: fg_loader
             )

    dup_desired = put_in(desired, ["services", "ntp", "servers"], ["192.0.2.10", "192.0.2.10"])

    assert {:error, {:unsupported_render_paths, ["services.ntp.servers"]}} =
             IrProjector.render_egress(dup_desired, obs_ir,
               pool: pool,
               vendor_syntax: "fortinet_fortios",
               syntax_family: "brace",
               pack_loader: fg_loader
             )
  end
end
