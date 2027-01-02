defmodule ServiceRadar.NetworkConfig.OrchestratorGnmiDbTest do
  use ServiceRadar.DataCase, async: true

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Credentials.NetworkCredentialRule
  alias ServiceRadar.Credentials.NetworkCredentialSecret
  alias ServiceRadar.NetworkConfig.CapabilitiesProbe.Store, as: CapabilityStore
  alias ServiceRadar.NetworkConfig.DeviceGnmiCapability
  alias ServiceRadar.NetworkConfig.NcmExecution
  alias ServiceRadar.NetworkConfig.NcmExecutionTarget
  alias ServiceRadar.NetworkConfig.Orchestrator
  alias ServiceRadar.NetworkConfig.Orchestrator.ResultReconciler
  alias ServiceRadar.NetworkConfig.Orchestrator.TargetDispatcher
  alias ServiceRadar.NetworkConfig.Revision
  alias ServiceRadar.NetworkConfig.Script

  @moduletag :integration

  defp synthetic_setup do
    actor = SystemActor.system(:ncm_orchestrator_gnmi_db_test)
    uid = "sr:leaf-#{System.unique_integer([:positive])}.example.net"
    inst_id = Ecto.UUID.generate()
    key_b64 = Base.encode64(:binary.copy(<<0x42>>, 32))
    {:ok, recorder} = Agent.start_link(fn -> [] end)

    device = %{
      device_uid: uid,
      host: "192.0.2.10",
      vendor_syntax: "arista_eos",
      agent_id: "agent-01",
      gateway_id: "gw-01",
      partition: "default",
      pool_id: nil,
      device_metadata: %{}
    }

    caps = %{
      "probe_status" => "succeeded",
      "supported" => true,
      "gnmi_version" => "0.10.0",
      "supported_encodings" => ["JSON_IETF", "JSON"],
      "supported_models" => [
        %{"name" => "openconfig-interfaces", "organization" => "OpenConfig", "version" => "3.0.0"}
      ],
      "config_eligibility" => "write_enabled",
      "read_verified" => true,
      "write_enabled" => true,
      "verified_origin" => "openconfig",
      "verified_paths" => ["/interfaces/interface[name=Ethernet1]/config"],
      "endpoint" => "192.0.2.10:6030",
      "port" => 6030
    }

    rule = %NetworkCredentialRule{
      id: Ecto.UUID.generate(),
      name: "gnmi-config-leaf",
      provider: "gnmi",
      auth_method: "username_password",
      purpose: "gnmi_config",
      scope_type: :device,
      scope_value: uid,
      priority: 1,
      enabled: true,
      allowed_ports: [6030],
      secret_id: Ecto.UUID.generate()
    }

    opts = [
      actor: actor,
      capabilities_lookup: fn ^uid -> caps end,
      gnmi_credential_check: fn _ -> true end,
      assignment_resolver: fn _ctx ->
        {:ok, %{agent_id: "agent-01", addon_instance: inst_id, envelope_key_b64: key_b64}}
      end,
      rules_loader: fn _ -> {:ok, [rule]} end,
      target_matcher: fn _r, _c -> true end,
      secret_resolver: fn _id, _opts ->
        {:ok,
         %{
           secret: %NetworkCredentialSecret{username: "netops"},
           value: Jason.encode!(%{"password" => Ash.UUIDv7.generate(), "verify_tls" => "true"})
         }}
      end,
      dispatcher: fn _agent, _inst, cmd, _dopts ->
        Agent.update(recorder, &(&1 ++ [cmd]))
        :ok
      end,
      parser: fn _body -> {:ok, []} end,
      projector: fn _uid, _rev, _facts -> :ok end,
      evaluate_compliance?: false
    ]

    {:ok, script} =
      Script.create(
        %{
          name: "gnmi-mtu-#{System.unique_integer([:positive])}",
          execution_kind: "gnmi_set",
          cli_template: "",
          gnmi_operations: [
            %{
              "op" => "replace",
              "origin" => "openconfig",
              "path" => "/interfaces/interface[name=$iface]/config",
              "value_template" => %{"mtu" => 9216}
            }
          ],
          variables: [%{"name" => "iface", "type" => "string", "required" => true}],
          vendor_syntaxes: ["arista_eos"],
          pre_backup: true,
          post_backup: true,
          approval_required: false,
          rollback_on_failure: true
        },
        actor: actor
      )

    %{
      actor: actor,
      uid: uid,
      inst_id: inst_id,
      device: device,
      script: script,
      recorder: recorder,
      opts: opts
    }
  end

  defp snapshot_json(val_map) do
    Jason.encode!(%{
      "schema" => "serviceradar.gnmi_config_snapshot.v1",
      "encoding" => "JSON_IETF",
      "data_type" => "CONFIG",
      "requested_paths" => [
        %{"origin" => "openconfig", "path" => "/interfaces/interface[name=Ethernet1]/config"}
      ],
      "updates" => [
        %{
          "origin" => "openconfig",
          "prefix" => "",
          "path" => "/interfaces/interface[name=Ethernet1]/config",
          "val_json_ietf" => Jason.encode!(val_map)
        }
      ]
    })
  end

  defp relay_result(target, op, body, inst_id, extra \\ %{}) do
    Map.merge(
      %{
        "return_id" => target.return_id,
        "device_uid" => target.device_uid,
        "operation" => op,
        "vendor_syntax" => target.vendor_syntax,
        "config_kind" => "scoped_gnmi",
        "transport_used" => "gnmi",
        "config_format" => "yang_json_ietf",
        "status" => "succeeded",
        "body" => body,
        "trace_redacted" => "",
        "attested_agent_id" => "agent-01",
        "attested_addon_instance" => inst_id
      },
      extra
    )
  end

  test "rejects oversized pre-backup rollback payload before dispatching any forward gnmi_set" do
    ctx = synthetic_setup()

    assert {:ok, exec, [target]} =
             Orchestrator.launch_execution(
               %{
                 kind: :script,
                 script_id: ctx.script.id,
                 target_query: "in:devices uid:#{ctx.uid}",
                 variables: %{"iface" => "Ethernet1"}
               },
               [ctx.device],
               ctx.opts
             )

    assert target.transport_used == "gnmi"
    assert {:ok, pre_target} = TargetDispatcher.start_initial_phase(exec, target, ctx.opts)
    assert pre_target.state == :pre_backup

    oversized_body =
      snapshot_json(%{"description" => String.duplicate("x", 70_000), "mtu" => 1500})

    assert :ok =
             ResultReconciler.handle_relay_result(
               relay_result(pre_target, "gnmi_get", oversized_body, ctx.inst_id),
               ctx.opts
             )

    {:ok, failed_target} = NcmExecutionTarget.get_by_id(pre_target.id, actor: ctx.actor)
    assert failed_target.state == :failed
    assert failed_target.last_error == "rollback_payload_too_large"

    dispatched_ops = Enum.map(Agent.get(ctx.recorder, & &1), & &1.operation)
    assert dispatched_ops == ["gnmi_get"]
    refute "gnmi_set" in dispatched_ops
  end

  test "ambiguous-dispatch crash reconciliation never re-sends gnmi_set and settles indeterminate via gnmi_get" do
    ctx = synthetic_setup()

    assert {:ok, exec, [target]} =
             Orchestrator.launch_execution(
               %{
                 kind: :script,
                 script_id: ctx.script.id,
                 target_query: "in:devices uid:#{ctx.uid}",
                 variables: %{"iface" => "Ethernet1"}
               },
               [ctx.device],
               ctx.opts
             )

    assert {:ok, pre_target} = TargetDispatcher.start_initial_phase(exec, target, ctx.opts)
    pre_body = snapshot_json(%{"mtu" => 1500})

    assert :ok =
             ResultReconciler.handle_relay_result(
               relay_result(pre_target, "gnmi_get", pre_body, ctx.inst_id),
               ctx.opts
             )

    {:ok, exec_target} = NcmExecutionTarget.get_by_id(pre_target.id, actor: ctx.actor)
    assert exec_target.state == :executing
    assert exec_target.dispatched_phase == "executing"
    assert exec_target.dispatched_return_id == exec_target.return_id

    # Simulate controller crash/restart after attempt deadline expires; Core must NOT re-send gnmi_set.
    expired_meta =
      Map.put(exec_target.metadata || %{}, "attempt_deadline_at", "2020-01-01T00:00:00Z")

    {:ok, expired_target} =
      NcmExecutionTarget.record_dispatch(
        exec_target,
        %{metadata: expired_meta, next_run_at: DateTime.utc_now()},
        actor: ctx.actor
      )

    assert {:ok, reconciling_target} =
             TargetDispatcher.maybe_dispatch_current_phase(exec, expired_target, ctx.opts)

    dispatched_ops = Enum.map(Agent.get(ctx.recorder, & &1), & &1.operation)
    assert Enum.count(dispatched_ops, &(&1 == "gnmi_set")) == 1
    assert dispatched_ops == ["gnmi_get", "gnmi_set", "gnmi_get"]
    assert get_in(reconciling_target.metadata || %{}, ["reconciling_dispatch"]) == true

    assert :ok =
             ResultReconciler.handle_relay_result(
               relay_result(
                 reconciling_target,
                 "gnmi_get",
                 snapshot_json(%{"mtu" => 9216}),
                 ctx.inst_id
               ),
               ctx.opts
             )

    {:ok, settled} = NcmExecutionTarget.get_by_id(pre_target.id, actor: ctx.actor)
    assert settled.state == :indeterminate
    assert is_binary(settled.reconciliation_snapshot_revision_id)
  end

  test "executes atomic gNMI rollback and verifies restored state after post-change compliance failure" do
    ctx = synthetic_setup()

    failing_opts =
      Keyword.put(ctx.opts, :compliance_checker, fn _rev_id ->
        {:ok, [%{status: :non_compliant}]}
      end)

    assert {:ok, exec, [target]} =
             Orchestrator.launch_execution(
               %{
                 kind: :script,
                 script_id: ctx.script.id,
                 target_query: "in:devices uid:#{ctx.uid}",
                 variables: %{"iface" => "Ethernet1"}
               },
               [ctx.device],
               failing_opts
             )

    assert {:ok, pre_target} = TargetDispatcher.start_initial_phase(exec, target, failing_opts)
    pre_body = snapshot_json(%{"mtu" => 1500})

    # 1. Pre-backup succeeds -> dispatches forward gnmi_set.
    assert :ok =
             ResultReconciler.handle_relay_result(
               relay_result(pre_target, "gnmi_get", pre_body, ctx.inst_id),
               failing_opts
             )

    {:ok, mut_target} = NcmExecutionTarget.get_by_id(pre_target.id, actor: ctx.actor)
    assert mut_target.state == :executing

    # 2. Forward gnmi_set succeeds -> dispatches post_backup gnmi_get.
    assert :ok =
             ResultReconciler.handle_relay_result(
               relay_result(mut_target, "gnmi_set", ~s({"responses":[]}), ctx.inst_id),
               failing_opts
             )

    {:ok, post_target} = NcmExecutionTarget.get_by_id(pre_target.id, actor: ctx.actor)
    assert post_target.state == :post_backup

    # 3. Post-backup triggers compliance failure -> checkpoints rolling_back and dispatches inverse gnmi_set.
    assert :ok =
             ResultReconciler.handle_relay_result(
               relay_result(
                 post_target,
                 "gnmi_get",
                 snapshot_json(%{"mtu" => 9216}),
                 ctx.inst_id
               ),
               failing_opts
             )

    {:ok, rb_target} = NcmExecutionTarget.get_by_id(pre_target.id, actor: ctx.actor)
    assert rb_target.state == :rolling_back

    # 4. Inverse rollback gnmi_set succeeds -> dispatches verify_rollback gnmi_get.
    assert :ok =
             ResultReconciler.handle_relay_result(
               relay_result(rb_target, "gnmi_set", ~s({"responses":[]}), ctx.inst_id),
               failing_opts
             )

    {:ok, verify_target} = NcmExecutionTarget.get_by_id(pre_target.id, actor: ctx.actor)
    assert verify_target.state == :rolling_back
    assert get_in(verify_target.metadata || %{}, ["verify_rollback"]) == true

    # 5. Rollback verification snapshot matches pre-backup -> settles :rolled_back.
    assert :ok =
             ResultReconciler.handle_relay_result(
               relay_result(verify_target, "gnmi_get", pre_body, ctx.inst_id),
               failing_opts
             )

    {:ok, rolled_back} = NcmExecutionTarget.get_by_id(pre_target.id, actor: ctx.actor)
    assert rolled_back.state == :rolled_back

    {:ok, final_exec} = NcmExecution.get_by_id(exec.id, actor: ctx.actor)
    assert final_exec.state == :failed

    dispatched_ops = Enum.map(Agent.get(ctx.recorder, & &1), & &1.operation)
    assert dispatched_ops == ["gnmi_get", "gnmi_set", "gnmi_get", "gnmi_set", "gnmi_get"]
  end

  test "rechecks write eligibility before forward gnmi_set dispatch after approval" do
    ctx = synthetic_setup()
    {:ok, write_flag} = Agent.start_link(fn -> true end)

    dynamic_caps_opts =
      Keyword.put(ctx.opts, :capabilities_lookup, fn uid ->
        base = Keyword.fetch!(ctx.opts, :capabilities_lookup).(uid)
        enabled? = Agent.get(write_flag, & &1)

        Map.merge(base, %{
          "write_enabled" => enabled?,
          "config_eligibility" => if(enabled?, do: "write_enabled", else: "read_verified")
        })
      end)

    assert {:ok, exec, [target]} =
             Orchestrator.launch_execution(
               %{
                 kind: :script,
                 script_id: ctx.script.id,
                 target_query: "in:devices uid:#{ctx.uid}",
                 variables: %{"iface" => "Ethernet1"},
                 approval_required: true
               },
               [ctx.device],
               dynamic_caps_opts
             )

    assert exec.state == :awaiting_approval
    Agent.update(write_flag, fn _ -> false end)

    {:ok, approved} =
      NcmExecution.approve(exec, %{approved_by_actor_id: "01900000-0000-7000-8000-000000000001"},
        actor: ctx.actor
      )

    assert {:ok, pre_target} =
             TargetDispatcher.start_initial_phase(approved, target, dynamic_caps_opts)

    assert :ok =
             ResultReconciler.handle_relay_result(
               relay_result(pre_target, "gnmi_get", snapshot_json(%{"mtu" => 1500}), ctx.inst_id),
               dynamic_caps_opts
             )

    {:ok, failed_target} = NcmExecutionTarget.get_by_id(pre_target.id, actor: ctx.actor)
    assert failed_target.state == :failed
    assert failed_target.last_error == ":gnmi_write_not_eligible"

    dispatched_ops = Enum.map(Agent.get(ctx.recorder, & &1), & &1.operation)
    assert dispatched_ops == ["gnmi_get"]
    refute "gnmi_set" in dispatched_ops
  end

  test "scoping compliance failure gate to gNMI leaves legacy CLI scripts unaffected" do
    ctx = synthetic_setup()

    failing_opts =
      Keyword.put(ctx.opts, :compliance_checker, fn _rev_id ->
        {:ok, [%{status: :non_compliant}]}
      end)

    {:ok, cli_script} =
      Script.create(
        %{
          name: "cli-desc-#{System.unique_integer([:positive])}",
          execution_kind: "cli_chasm",
          cli_template: "interface Ethernet1\n description test",
          variables: [],
          vendor_syntaxes: ["arista_eos"],
          pre_backup: false,
          post_backup: true,
          approval_required: false,
          rollback_on_failure: false
        },
        actor: ctx.actor
      )

    cli_opts =
      Keyword.put(failing_opts, :rules_loader, fn _ ->
        {:ok,
         [
           %NetworkCredentialRule{
             id: Ecto.UUID.generate(),
             name: "ssh-config",
             provider: "ncm",
             auth_method: "username_password",
             purpose: "ncm_config",
             scope_type: :device,
             scope_value: ctx.uid,
             priority: 1,
             enabled: true,
             allowed_ports: [22],
             secret_id: Ecto.UUID.generate()
           }
         ]}
      end)

    assert {:ok, exec, [target]} =
             Orchestrator.launch_execution(
               %{
                 kind: :script,
                 script_id: cli_script.id,
                 target_query: "in:devices uid:#{ctx.uid}",
                 variables: %{}
               },
               [ctx.device],
               cli_opts
             )

    assert target.transport_used == "ssh"

    {:ok, post_target} =
      NcmExecutionTarget.begin_executing(
        target,
        %{
          return_id: "ret-cli-1",
          attempt_count: 1,
          next_run_at: DateTime.utc_now(),
          metadata: %{"expected_operation" => "script"}
        },
        actor: ctx.actor
      )

    {:ok, verifying} =
      NcmExecutionTarget.begin_post_backup(
        post_target,
        %{
          return_id: "ret-cli-2",
          attempt_count: 2,
          next_run_at: DateTime.utc_now(),
          metadata: %{"expected_operation" => "backup"}
        },
        actor: ctx.actor
      )

    now = DateTime.utc_now()

    {:ok, post_rev} =
      Revision.create(
        %{
          device_uid: ctx.uid,
          source: "ncm-chasm",
          vendor_syntax: "arista_eos",
          config_kind: :running,
          config_format: "cli_text",
          transport_used: "ssh",
          parser_version: "network_config_v2",
          retrieved_at: now,
          last_verified_at: now,
          body: "interface Ethernet1\n description test\n",
          content_hash:
            :sha256
            |> :crypto.hash("interface Ethernet1\n description test\n")
            |> Base.encode16(case: :lower),
          stanza_count: 1
        },
        actor: ctx.actor
      )

    {:ok, verifying} =
      NcmExecutionTarget.begin_verifying(
        verifying,
        %{
          post_revision_id: post_rev.id,
          next_run_at: DateTime.utc_now(),
          metadata: verifying.metadata
        },
        actor: ctx.actor
      )

    assert {:ok, completed} = ResultReconciler.verify_target(exec, verifying, cli_opts)
    assert completed.state == :completed
  end

  test "restoring a legacy telnet CLI revision defaults to ssh instead of implicit telnet" do
    ctx = synthetic_setup()
    now = DateTime.utc_now()
    junos_body = "system {\n    host-name leaf-01;\n}\n"
    junos_device = Map.put(ctx.device, :vendor_syntax, "juniper_junos")

    {:ok, rev} =
      Revision.create(
        %{
          device_uid: ctx.uid,
          source: "ncm-chasm",
          vendor_syntax: "juniper_junos",
          config_kind: :running,
          config_format: "cli_text",
          transport_used: "telnet",
          parser_version: "network_config_v2",
          retrieved_at: now,
          last_verified_at: now,
          body: junos_body,
          content_hash: :sha256 |> :crypto.hash(junos_body) |> Base.encode16(case: :lower),
          stanza_count: 1
        },
        actor: ctx.actor
      )

    ssh_opts =
      Keyword.merge(ctx.opts,
        ssh_credential_check: fn _ -> true end,
        rules_loader: fn _ ->
          {:ok,
           [
             %NetworkCredentialRule{
               id: Ecto.UUID.generate(),
               name: "ssh-restore",
               provider: "ncm",
               auth_method: "username_password",
               purpose: "ncm_config",
               scope_type: :device,
               scope_value: ctx.uid,
               priority: 1,
               enabled: true,
               allowed_ports: [22],
               secret_id: Ecto.UUID.generate()
             }
           ]}
        end
      )

    assert {:ok, _exec, [target]} =
             Orchestrator.launch_execution(
               %{
                 kind: :restore,
                 restore_revision_id: rev.id,
                 target_query: "in:devices uid:#{ctx.uid}"
               },
               [junos_device],
               ssh_opts
             )

    assert target.transport_used == "ssh"
  end

  test "persists explicit empty verified_origin across capability upsert and cached lookup" do
    actor = SystemActor.system(:ncm_capabilities_probe)
    uid = "sr:leaf-#{Ash.UUIDv7.generate()}.example.net"

    assert {:ok, cap} =
             DeviceGnmiCapability.upsert_probe(
               %{
                 device_uid: uid,
                 endpoint: "192.0.2.10:6030",
                 port: 6030,
                 probe_status: "succeeded",
                 supported_encodings: ["JSON_IETF"],
                 read_verified: true,
                 write_enabled: false,
                 config_eligibility: "read_verified",
                 verified_origin: "",
                 verified_paths: ["/system/config"]
               },
               actor: actor
             )

    assert cap.verified_origin == ""
    assert {:ok, cached} = CapabilityStore.get_cached(uid, actor: actor, device_metadata: %{})
    assert cached["verified_origin"] == ""
  end
end
