defmodule ServiceRadar.Gnmi.GnmiUnitTest do
  use ExUnit.Case, async: true

  alias Serviceradar.Agent.Netprobe.V1.DpiEvent
  alias Serviceradar.Agent.Netprobe.V1.DpiEventBatch
  alias ServiceRadar.Credentials.CredentialSecretBuilder
  alias ServiceRadar.Credentials.NativeDescriptors
  alias ServiceRadar.Edge.CollectorPackage
  alias ServiceRadar.Edge.ManagedComponent
  alias ServiceRadar.Edge.ManagedComponentCertificateIssuer
  alias ServiceRadar.Edge.ManagedComponentNatsPermissions
  alias ServiceRadar.Edge.ManagedComponentRegistration
  alias ServiceRadar.Edge.NatsLeafConfigGenerator
  alias ServiceRadar.Gnmi.CollectorBundle
  alias ServiceRadar.Gnmi.CredentialRedeemer
  alias ServiceRadar.Gnmi.CredentialRedeemResponder
  alias ServiceRadar.Gnmi.DesiredStateBucket
  alias ServiceRadar.Gnmi.DesiredStateCompiler
  alias ServiceRadar.Gnmi.GnmiTargetAssignment
  alias ServiceRadar.Gnmi.Presets
  alias ServiceRadar.Gnmi.SyncStatusProjector
  alias ServiceRadar.Ingestion.TelemetryFields
  alias ServiceRadar.Inventory.Discovery.Decoders

  describe "native gnmi credential descriptor" do
    test "registers gnmi descriptor with rules, gnmi_subscribe and gnmi_config purposes, scopes, and encodes both auth methods" do
      assert {:ok, descriptor} = NativeDescriptors.fetch("gnmi")
      assert descriptor["supports_rules"] == true
      assert descriptor["purposes"] == ["gnmi_subscribe", "gnmi_config"]
      assert descriptor["scope_types"] == ["device", "partition", "pool"]

      assert {:ok, up_attrs} =
               CredentialSecretBuilder.build(
                 descriptor,
                 "username_password",
                 %{
                   "username" => "telemetry-ro",
                   "password" => "synthetic-pass-1",
                   "client_cert_ref" => "cert-ref-01",
                   "tls_server_name" => "switch-01.example.com",
                   "verify_tls" => "true"
                 },
                 %{}
               )

      assert up_attrs.provider == "gnmi"
      assert up_attrs.credential_kind == :username_password
      assert up_attrs.username == "telemetry-ro"
      assert Jason.decode!(up_attrs.secret_payload)["tls_server_name"] == "switch-01.example.com"

      assert {:ok, cert_attrs} =
               CredentialSecretBuilder.build(
                 descriptor,
                 "client_certificate",
                 %{
                   "client_cert_ref" => "cert-ref-02",
                   "tls_server_name" => "switch-02.example.com",
                   "verify_tls" => "false"
                 },
                 %{}
               )

      assert cert_attrs.provider == "gnmi"
      assert cert_attrs.credential_kind == :certificate
      assert Jason.decode!(cert_attrs.secret_payload)["verify_tls"] == "false"
    end
  end

  describe "desired-state compiler & NATS KV payload" do
    test "compiles AI Fabric presets and never emits raw passwords into KV payload" do
      profile = %{
        id: "01900000-0000-7000-8000-000000000001",
        name: "AI Fabric Spectrum-X",
        enabled: true,
        preset: :spectrum_x_roce,
        pool_id: "pool-fabric-01",
        partition_id: "default",
        port: 6030,
        connection_mode: :dial_in,
        tls_mode: :verified_tls,
        require_alpn_h2: true,
        ca_pem_ref: "platform-trust-roots",
        sample_interval_seconds: 10,
        heartbeat_interval_seconds: 60,
        max_in_flight: 4,
        revision: 7,
        subscriptions: Presets.for_preset(:spectrum_x_roce).subscriptions,
        metric_mappings: Presets.for_preset(:spectrum_x_roce).metric_mappings
      }

      ipv4_device = %{
        uid: "sr:synthetic-spine-01",
        ip: "192.0.2.10",
        hostname: "spine-01.example.com",
        partition_id: "default"
      }

      ipv6_device = %{
        uid: "sr:synthetic-leaf-02",
        ip: "2001:db8::20",
        hostname: "leaf-02.example.com",
        partition_id: "default"
      }

      raw_secret_sentinel = "super-secret-gnmi-password-never-in-kv"
      expires_at = ~U[2026-12-29 06:00:00Z]

      {:ok, %{targets: targets, failures: []}} =
        DesiredStateCompiler.compile_profiles(
          [profile],
          %{role: :system},
          ~U[2026-12-29 05:00:00Z],
          resolve_targets: fn _p, _a, _opts -> {:ok, [ipv4_device, ipv6_device]} end,
          resolve_credential: fn _p, _d, _a, _opts ->
            {:ok, %{secret_id: "01900000-0000-7000-8000-000000000099", rule_id: nil}}
          end,
          issue_grant: fn attrs, _a, _now, _opts ->
            {:ok,
             %{
               id: "01900000-0000-7000-8000-000000000123",
               secret_ref: "cred:01900000-0000-7000-8000-000000000099",
               purpose: attrs.purpose,
               expires_at: expires_at,
               secret_payload: raw_secret_sentinel
             }}
          end
        )

      assert length(targets) == 2

      v4 = Enum.find(targets, &(&1.device_uid == "sr:synthetic-spine-01"))
      v6 = Enum.find(targets, &(&1.device_uid == "sr:synthetic-leaf-02"))

      assert v4.key == DesiredStateBucket.target_key("pool-fabric-01", "sr:synthetic-spine-01")
      refute String.contains?(v4.key, ":")
      assert v4.payload["schema"] == "serviceradar.gnmi.desired_target.v1"
      assert v4.payload["endpoint"] == "192.0.2.10:6030"
      assert v4.payload["block_id"] == DesiredStateBucket.block_for_key("sr:synthetic-spine-01")
      assert v4.payload["profile"]["preset"] == "spectrum_x_roce"

      assert v4.payload["credential_grant"]["redeem_subject"] ==
               "serviceradar.control.gnmi.credentials.redeem"

      assert v6.payload["endpoint"] == "[2001:db8::20]:6030"

      encoded = Jason.encode!(v4.payload)
      refute encoded =~ raw_secret_sentinel
      refute Map.has_key?(v4.payload, "password")
      refute Map.has_key?(v4.payload["credential_grant"], "password")
    end

    test "supports dial_out_grpctunnel connection_mode" do
      profile = %{
        id: "01900000-0000-7000-8000-000000000002",
        name: "Dial-out Tunnel",
        enabled: true,
        preset: :arista_sonic_optics,
        pool_id: "pool-nat-01",
        partition_id: "default",
        port: 57_400,
        connection_mode: :dial_out_grpctunnel,
        tls_mode: :mtls,
        subscriptions: Presets.for_preset(:arista_sonic_optics).subscriptions,
        metric_mappings: Presets.for_preset(:arista_sonic_optics).metric_mappings
      }

      device = %{
        uid: "sr:synthetic-edge-sw-01",
        ip: "198.51.100.12",
        hostname: "edge-sw-01.example.com"
      }

      payload =
        DesiredStateCompiler.build_desired_payload(profile, device, %{
          id: "01900000-0000-7000-8000-000000000124",
          secret_ref: "cred:01900000-0000-7000-8000-000000000099",
          purpose: "gnmi_subscribe",
          expires_at: ~U[2026-12-29 06:00:00Z]
        })

      assert payload["connection_mode"] == "dial_out_grpctunnel"
      assert payload["tunnel_target_id"] == "sr:synthetic-edge-sw-01"
      assert payload["tls"]["mode"] == "mtls"
    end
  end

  describe "credential redemption boundary" do
    test "validates active gnmi-collector, grant scope, device_uid, endpoint, and expiry" do
      now = ~U[2026-12-29 05:00:00Z]
      expires_at = ~U[2026-12-29 06:00:00Z]

      grant = %{
        id: "01900000-0000-7000-8000-000000000201",
        secret_id: "01900000-0000-7000-8000-000000000301",
        status: :issued,
        expires_at: expires_at,
        consumer_kind: :gnmi,
        consumer_id: "pool-core-01",
        purpose: "gnmi_subscribe",
        target_kind: "device",
        target_id: "sr:synthetic-router-01",
        agent_id: "pool-core-01",
        resolution_location: :control_plane,
        allowed_hosts: ["192.0.2.10"],
        allowed_ports: [6030],
        metadata: %{"pool_id" => "pool-core-01"}
      }

      load_component = fn
        "collector-ok", _actor ->
          {:ok,
           %{
             component_id: "collector-ok",
             component_type: "gnmi-collector",
             blocked: false,
             pool_id: "pool-core-01"
           }}

        "collector-blocked", _actor ->
          {:ok,
           %{component_id: "collector-blocked", component_type: "gnmi-collector", blocked: true}}

        "collector-wrong-type", _actor ->
          {:ok,
           %{
             component_id: "collector-wrong-type",
             component_type: "flow-collector",
             blocked: false
           }}

        _, _actor ->
          {:ok, nil}
      end

      load_grant = fn
        "01900000-0000-7000-8000-000000000201", _actor -> {:ok, grant}
        "expired-grant", _actor -> {:ok, %{grant | expires_at: ~U[2026-12-29 04:59:00Z]}}
        _, _actor -> {:ok, nil}
      end

      resolve_grant = fn _grant, _opts ->
        {:ok,
         %{
           value:
             Jason.encode!(%{
               "username" => "gnmi-user",
               "password" => "synthetic-secret",
               "tls_server_name" => "router-01.example.com",
               "verify_tls" => "true"
             })
         }}
      end

      opts = [
        now: now,
        load_component: load_component,
        load_grant: load_grant,
        resolve_grant: resolve_grant,
        audit?: false
      ]

      assert {:ok, redeemed} =
               CredentialRedeemer.redeem(
                 %{
                   "component_id" => "collector-ok",
                   "grant_id" => grant.id,
                   "device_uid" => "sr:synthetic-router-01",
                   "endpoint" => "192.0.2.10:6030"
                 },
                 opts
               )

      assert redeemed["username"] == "gnmi-user"
      assert redeemed["password"] == "synthetic-secret"
      assert redeemed["verify_tls"] == true

      # Negative controls fail for the exact policy reason
      assert {:error, :component_blocked} =
               CredentialRedeemer.redeem(
                 %{
                   "component_id" => "collector-blocked",
                   "grant_id" => grant.id,
                   "device_uid" => "sr:synthetic-router-01",
                   "endpoint" => "192.0.2.10:6030"
                 },
                 opts
               )

      assert {:error, :unauthorized_component} =
               CredentialRedeemer.redeem(
                 %{
                   "component_id" => "collector-wrong-type",
                   "grant_id" => grant.id,
                   "device_uid" => "sr:synthetic-router-01",
                   "endpoint" => "192.0.2.10:6030"
                 },
                 opts
               )

      assert {:error, :grant_expired} =
               CredentialRedeemer.redeem(
                 %{
                   "component_id" => "collector-ok",
                   "grant_id" => "expired-grant",
                   "device_uid" => "sr:synthetic-router-01",
                   "endpoint" => "192.0.2.10:6030"
                 },
                 opts
               )

      assert {:error, {:grant_scope_mismatch, :target_id}} =
               CredentialRedeemer.redeem(
                 %{
                   "component_id" => "collector-ok",
                   "grant_id" => grant.id,
                   "device_uid" => "sr:synthetic-other-device",
                   "endpoint" => "192.0.2.10:6030"
                 },
                 opts
               )

      assert {:error, {:grant_scope_mismatch, :allowed_hosts}} =
               CredentialRedeemer.redeem(
                 %{
                   "component_id" => "collector-ok",
                   "grant_id" => grant.id,
                   "device_uid" => "sr:synthetic-router-01",
                   "endpoint" => "198.51.100.99:6030"
                 },
                 opts
               )

      assert {:error, {:grant_scope_mismatch, :allowed_ports}} =
               CredentialRedeemer.redeem(
                 %{
                   "component_id" => "collector-ok",
                   "grant_id" => grant.id,
                   "device_uid" => "sr:synthetic-router-01",
                   "endpoint" => "192.0.2.10:9339"
                 },
                 opts
               )

      reply =
        CredentialRedeemResponder.handle_payload(
          Jason.encode!(%{
            "component_id" => "collector-ok",
            "grant_id" => grant.id,
            "device_uid" => "sr:synthetic-router-01",
            "endpoint" => "192.0.2.10:6030"
          }),
          opts
        )

      assert reply["ok"] == true
      assert reply["password"] == "synthetic-secret"
    end

    test "handles ManagedComponent and CollectorPackage structs and forwards TLS PEM fields" do
      now = ~U[2026-12-29 05:00:00Z]
      expires_at = ~U[2026-12-29 06:00:00Z]
      ca_pem = "-----BEGIN CERTIFICATE-----\nSYNTHETICCA\n-----END CERTIFICATE-----\n"

      client_cert_pem =
        "-----BEGIN CERTIFICATE-----\nSYNTHETICCLIENT\n-----END CERTIFICATE-----\n"

      client_key_pem = "-----BEGIN PRIVATE KEY-----\nSYNTHETICKEY\n-----END PRIVATE KEY-----\n"

      component =
        Map.put(
          %ManagedComponent{
            component_id: "collector-struct-01",
            component_type: "gnmi-collector",
            blocked: false,
            nats_permissions: %{}
          },
          :collector,
          %CollectorPackage{config_overrides: %{"pool_id" => "pool-synth-01"}}
        )

      grant = %{
        id: "01900000-0000-7000-8000-000000000202",
        secret_id: "01900000-0000-7000-8000-000000000302",
        status: :issued,
        expires_at: expires_at,
        consumer_kind: :gnmi,
        consumer_id: "pool-synth-01",
        purpose: "gnmi_subscribe",
        target_kind: "device",
        target_id: "sr:synthetic-switch-01",
        agent_id: "pool-synth-01",
        resolution_location: :control_plane,
        allowed_hosts: ["192.0.2.20"],
        allowed_ports: [6030],
        metadata: %{"pool_id" => "pool-synth-01"}
      }

      opts = [
        now: now,
        load_component: fn "collector-struct-01", _actor -> {:ok, component} end,
        load_grant: fn "01900000-0000-7000-8000-000000000202", _actor -> {:ok, grant} end,
        resolve_grant: fn _grant, _opts ->
          {:ok,
           %{
             value:
               Jason.encode!(%{
                 "username" => "gnmi-user",
                 "password" => "synthetic-secret",
                 "ca_pem" => ca_pem,
                 "client_cert_pem" => client_cert_pem,
                 "client_key_pem" => client_key_pem,
                 "verify_tls" => "true"
               })
           }}
        end,
        audit?: false
      ]

      assert {:ok, redeemed} =
               CredentialRedeemer.redeem(
                 %{
                   "component_id" => "collector-struct-01",
                   "grant_id" => grant.id,
                   "device_uid" => "sr:synthetic-switch-01",
                   "endpoint" => "192.0.2.20:6030",
                   "pool_id" => "pool-synth-01"
                 },
                 opts
               )

      assert redeemed["ca_pem"] == ca_pem
      assert redeemed["client_cert_pem"] == client_cert_pem
      assert redeemed["client_key_pem"] == client_key_pem

      assert {:error, :pool_mismatch} =
               CredentialRedeemer.redeem(
                 %{
                   "component_id" => "collector-struct-01",
                   "grant_id" => grant.id,
                   "device_uid" => "sr:synthetic-switch-01",
                   "endpoint" => "192.0.2.20:6030",
                   "pool_id" => "pool-other-01"
                 },
                 opts
               )
    end
  end

  describe "NATS permissions, leaf mirror, and onboarding bundle" do
    test "grants gnmi-collector, nats-leaf mirror, and provisions edge leaf JetStream streams" do
      site_id = "00000000-0000-4000-8000-000000000444"
      domain = ManagedComponentNatsPermissions.jetstream_domain(site_id)

      edge_perms =
        ManagedComponentNatsPermissions.for_component(%ManagedComponent{
          component_type: "gnmi-collector",
          edge_site_id: site_id,
          nats_permissions: %{"pool_id" => "pool-edge-01"}
        })

      assert "metrics.v1.*.gnmi.>" in edge_perms.publish
      assert "events.ocsf.gnmi.v1" in edge_perms.publish
      assert "serviceradar.control.gnmi.credentials.redeem" in edge_perms.publish
      assert "$KV.gnmi_block_leases.>" in edge_perms.publish
      assert "$JS.#{domain}.API.DIRECT.GET.KV_serviceradar-gnmi-desired.>" in edge_perms.publish
      assert "$JS.#{domain}.API.STREAM.CREATE.KV_gnmi_block_leases" in edge_perms.publish

      for prefix <- ["$JS.API", "$JS.#{domain}.API"],
          stream <- ["metrics", "events"],
          action <- ["INFO", "CREATE", "UPDATE"] do
        assert "#{prefix}.STREAM.#{action}.#{stream}" in edge_perms.publish
      end

      assert "serviceradar.control.gnmi.probe.pool-edge-01" in edge_perms.subscribe
      assert "$KV.gnmi_block_leases.>" in edge_perms.subscribe

      hub_perms =
        ManagedComponentNatsPermissions.for_component(%ManagedComponent{
          component_type: "gnmi-collector"
        })

      for stream <- ["metrics", "events"],
          action <- ["INFO", "CREATE", "UPDATE"] do
        assert "$JS.API.STREAM.#{action}.#{stream}" in hub_perms.publish
      end

      assert "serviceradar.control.gnmi.probe.*" in hub_perms.subscribe
      assert length(hub_perms.publish) == length(Enum.uniq(hub_perms.publish))

      pkg_perms =
        ManagedComponentNatsPermissions.for_package(%CollectorPackage{
          collector_type: :gnmi,
          edge_site_id: site_id,
          config_overrides: %{"pool_id" => "pool-edge-01"}
        })

      assert "serviceradar.control.gnmi.probe.pool-edge-01" in pkg_perms.subscribe_allow
      assert "$KV.serviceradar-gnmi-desired.>" in pkg_perms.publish_deny
      assert pkg_perms.allow_responses == true
      assert pkg_perms.max_responses == 16

      for prefix <- ["$JS.API", "$JS.#{domain}.API"],
          stream <- ["metrics", "events"],
          action <- ["INFO", "CREATE", "UPDATE"] do
        assert "#{prefix}.STREAM.#{action}.#{stream}" in pkg_perms.publish_allow
      end

      leaf_perms =
        ManagedComponentNatsPermissions.for_component(%ManagedComponent{
          component_type: "nats-leaf",
          edge_site_id: site_id
        })

      assert "$JS.M.>" in leaf_perms.publish
      assert "$JS.M.>" in leaf_perms.subscribe
      assert "$JS.hub.API.DIRECT.GET.KV_serviceradar-gnmi-desired.>" in leaf_perms.publish
      assert "metrics.>" in leaf_perms.publish_deny

      assert ManagedComponentRegistration.service_for(:gnmi) == "gnmi-collector"
      assert ManagedComponentCertificateIssuer.roles("gnmi-collector") == ["client"]

      # Verify leaf stream provisioning issues STREAM.CREATE for both desired mirror & local block leases
      test_pid = self()

      request = fn subject, payload ->
        send(test_pid, {:js_req, subject, Jason.decode!((payload == "" && "{}") || payload)})

        if String.contains?(subject, ".STREAM.INFO.") do
          {:error, %{"code" => 404}}
        else
          {:ok, %{"config" => %{"name" => "ok"}}}
        end
      end

      assert :ok = NatsLeafConfigGenerator.provision_gnmi_leaf_streams(request, site_id)

      expected_info_desired = "$JS.#{domain}.API.STREAM.INFO.KV_serviceradar-gnmi-desired"
      expected_create_desired = "$JS.#{domain}.API.STREAM.CREATE.KV_serviceradar-gnmi-desired"
      expected_info_leases = "$JS.#{domain}.API.STREAM.INFO.KV_gnmi_block_leases"
      expected_create_leases = "$JS.#{domain}.API.STREAM.CREATE.KV_gnmi_block_leases"

      assert_received {:js_req, ^expected_info_desired, _}
      assert_received {:js_req, ^expected_create_desired, desired_cfg}
      assert desired_cfg["mirror"]["name"] == "KV_serviceradar-gnmi-desired"
      assert desired_cfg["mirror"]["external"]["api"] == "$JS.hub.API"

      assert_received {:js_req, ^expected_info_leases, _}
      assert_received {:js_req, ^expected_create_leases, lease_cfg}
      assert lease_cfg["subjects"] == ["$KV.gnmi_block_leases.>"]

      {:ok, leaf_bundle} =
        CollectorBundle.build_config(
          deployment_mode: "local-leaf",
          edge_site_id: site_id,
          pool_id: "pool-edge-01",
          ha_replicas: 2
        )

      assert leaf_bundle["deployment_mode"] == "local-leaf"
      assert leaf_bundle["jetstream_domain"] == domain
      assert leaf_bundle["ha_replicas"] == 2
      assert leaf_bundle["desired_bucket"] == "serviceradar-gnmi-desired"
      assert leaf_bundle["lease_bucket"] == "gnmi_block_leases"

      {:ok, hub_bundle} =
        CollectorBundle.build_config(deployment_mode: "hub", pool_id: "pool-hub-01")

      assert hub_bundle["jetstream_domain"] == "hub"
    end
  end

  describe "passive DPI gnmi.candidate OCSF projection" do
    test "Decoders.Dpi emits OCSF 400199 and gnmi_candidate metadata without altering DIRE identity" do
      test_pid = self()

      event = %DpiEvent{
        source_ip: "192.0.2.50",
        destination_ip: "192.0.2.10",
        source_port: 49_152,
        destination_port: 6030,
        transport_protocol: "tcp",
        protocol: "gnmi.candidate",
        confidence: 0.97,
        observed_at_unix_nano: 1_787_500_000_000_000_000,
        interface_name: "eth0",
        profile_id: "default",
        dissector_id: "gnmi_tls_alpn_h2"
      }

      # Even when a legacy netprobe batch puts the originating client/collector IP
      # in `subject_ips` (or omits it), Core must attribute `gnmi.candidate` to
      # the destination gNMI server IP.
      for subject_ips <- [["192.0.2.50"], [], ["192.0.2.10"]] do
        payload = DpiEventBatch.encode(%DpiEventBatch{events: [event], subject_ips: subject_ips})

        publish = fn subject, json, _opts ->
          send(test_pid, {:dpi_ocsf, subject, Jason.decode!(json)})
          :ok
        end

        assert {:ok, [obs], %{observations: 1}} =
                 Decoders.Dpi.decode(payload, publish: publish, suppress?: fn _ -> false end)

        assert obs["ip"] == "192.0.2.10"
        assert obs["metadata"]["dpi.protocol"] == "gnmi.candidate"
        assert obs["metadata"]["gnmi_candidate"]["detected"] == true
        assert obs["metadata"]["gnmi_candidate"]["port"] == 6030
        assert obs["metadata"]["gnmi_candidate"]["dissector_id"] == "gnmi_tls_alpn_h2"

        assert_received {:dpi_ocsf, "events.internal.inventory", ocsf}
        assert ocsf["category_uid"] == 4
        assert ocsf["class_uid"] == 4001
        assert ocsf["activity_id"] == 99
        assert ocsf["type_uid"] == 400_199
        assert ocsf["log_provider"] == "netprobe-dpi"
        assert ocsf["device"]["ip"] == "192.0.2.10"
        assert ocsf["message"] =~ "192.0.2.10:6030"

        assert Enum.any?(
                 ocsf["observables"],
                 &(&1["type_id"] == 2 and &1["name"] == "192.0.2.10")
               )

        refute Enum.any?(
                 ocsf["observables"],
                 &(&1["type_id"] == 2 and &1["name"] == "192.0.2.50")
               )

        assert Enum.any?(ocsf["observables"], &(&1["type_id"] == 8 and &1["name"] == "6030"))
      end

      missing_dst_event = %{event | destination_ip: "   "}

      for subject_ips <- [["192.0.2.50"], []] do
        payload =
          DpiEventBatch.encode(%DpiEventBatch{
            events: [missing_dst_event],
            subject_ips: subject_ips
          })

        publish = fn subject, json, _opts ->
          send(test_pid, {:dpi_ocsf, subject, Jason.decode!(json)})
          :ok
        end

        assert {:ok, [], %{events: 1, observations: 0, skipped_no_protocol: 0, skipped_no_ip: 1}} =
                 Decoders.Dpi.decode(payload, publish: publish, suppress?: fn _ -> false end)

        refute_received {:dpi_ocsf, _, _}
      end
    end
  end

  describe "OCSF 1008 SyncStatusProjector" do
    test "parses exact collector synchronized, failure, and gap events and rejects non-contract inputs" do
      test_pid = self()
      synced_at = ~U[2026-01-01 00:10:00.000000Z]
      gap_at = ~U[2026-01-01 00:11:00.000000Z]
      fail_at = ~U[2026-01-01 00:12:00.000000Z]

      opts = [
        apply_transition: fn parsed, _actor ->
          send(test_pid, {:transition, parsed})
          {:ok, :updated}
        end
      ]

      # 1. Binary OTLP KeyValueList 1008 synchronized event
      sync_payload =
        TelemetryFields.encode!(%{
          "class_uid" => 1008,
          "activity_id" => 1,
          "status_id" => 1,
          "status_detail" => "synchronized",
          "message" => "gNMI subscription synchronized",
          "time" => DateTime.to_unix(synced_at, :millisecond),
          "device" => %{"uid" => "sr:synth-leaf-01"},
          "unmapped" => %{
            "pool_id" => "pool-synth-01",
            "reason" => "synchronized",
            "dropped_points" => 0
          }
        })

      assert {:ok, :updated} = SyncStatusProjector.project_payload(sync_payload, opts)

      assert_received {:transition,
                       %{
                         kind: :synced,
                         pool_id: "pool-synth-01",
                         device_uid: "sr:synth-leaf-01",
                         event_time: ^synced_at,
                         redacted_error: nil
                       }}

      # 2. All collector-emitted gap reasons (including batch-limit reasons) map to :gap without copying message
      for gap_reason <- [
            "lease_expired_unconfirmed",
            "unconfirmed_batches_on_close",
            "stream_error",
            "atomic notification exceeds batch limit",
            "sample exceeds batch limit"
          ] do
        gap_payload =
          TelemetryFields.encode!(%{
            "class_uid" => 1008,
            "activity_id" => 2,
            "status_id" => 2,
            "status_detail" => gap_reason,
            "message" => "secret-sensitive detail must not be copied",
            "time" => DateTime.to_unix(gap_at, :millisecond),
            "device" => %{"uid" => "sr:synth-leaf-01"},
            "unmapped" => %{
              "pool_id" => "pool-synth-01",
              "reason" => gap_reason,
              "dropped_points" => 0
            }
          })

        assert {:ok, :updated} = SyncStatusProjector.project_payload(gap_payload, opts)

        assert_received {:transition,
                         %{
                           kind: :gap,
                           pool_id: "pool-synth-01",
                           device_uid: "sr:synth-leaf-01",
                           event_time: ^gap_at,
                           redacted_error: nil
                         }}
      end

      # 3. All collector-emitted setup/credential failure reasons across dial-in & dial-out map to :failed
      #    and derive redacted_error strictly from the known collector reason (never event["message"])
      for fail_reason <- [
            "subscribe_setup_failed",
            "dialout_subscribe_failed",
            "missing_credential_grant",
            "credential_redeem_failed",
            "credential_expired_or_revoked"
          ] do
        fail_payload =
          Jason.encode!(%{
            "class_uid" => 1008,
            "activity_id" => 2,
            "status_id" => 2,
            "status_detail" => fail_reason,
            "message" => "raw internal detail that must never leak",
            "time" => DateTime.to_unix(fail_at, :millisecond),
            "device" => %{"uid" => "sr:synth-leaf-01"},
            "unmapped" => %{
              "pool_id" => "pool-synth-01",
              "reason" => fail_reason,
              "dropped_points" => 0
            }
          })

        assert {:ok, :updated} = SyncStatusProjector.project_payload(fail_payload, opts)

        assert_received {:transition,
                         %{
                           kind: :failed,
                           pool_id: "pool-synth-01",
                           device_uid: "sr:synth-leaf-01",
                           event_time: ^fail_at,
                           redacted_error: ^fail_reason
                         }}
      end

      # 4. Non-contract aliases, missing/invalid timestamps, string ints, status_detail fallback,
      #    activity/status-only sync, WJH 1008, and 4001 events are ignored
      rejected_events = [
        # Guessed/misspelled failure alias
        %{
          "class_uid" => 1008,
          "activity_id" => 2,
          "status_id" => 2,
          "time" => DateTime.to_unix(fail_at, :millisecond),
          "device" => %{"uid" => "sr:synth-leaf-01"},
          "unmapped" => %{
            "pool_id" => "pool-synth-01",
            "reason" => "credential_revoked_or_expired"
          }
        },
        # Guessed gap alias
        %{
          "class_uid" => 1008,
          "activity_id" => 2,
          "status_id" => 2,
          "time" => DateTime.to_unix(gap_at, :millisecond),
          "device" => %{"uid" => "sr:synth-leaf-01"},
          "unmapped" => %{
            "pool_id" => "pool-synth-01",
            "reason" => "overflow",
            "dropped_points" => 5
          }
        },
        # Missing unmapped.reason (status_detail fallback removed; also covers WJH 1008)
        %{
          "class_uid" => 1008,
          "activity_id" => 2,
          "status_id" => 2,
          "status_detail" => "subscribe_setup_failed",
          "time" => DateTime.to_unix(fail_at, :millisecond),
          "device" => %{"uid" => "sr:synth-leaf-01"},
          "unmapped" => %{"pool_id" => "pool-synth-01", "state" => "wjh_drop"}
        },
        # Activity/status-only sync without reason == "synchronized"
        %{
          "class_uid" => 1008,
          "activity_id" => 1,
          "status_id" => 1,
          "time" => DateTime.to_unix(synced_at, :millisecond),
          "device" => %{"uid" => "sr:synth-leaf-01"},
          "unmapped" => %{"pool_id" => "pool-synth-01", "reason" => "other"}
        },
        # Numeric string coercion removed
        %{
          "class_uid" => "1008",
          "activity_id" => "1",
          "status_id" => "1",
          "time" => DateTime.to_unix(synced_at, :millisecond),
          "device" => %{"uid" => "sr:synth-leaf-01"},
          "unmapped" => %{"pool_id" => "pool-synth-01", "reason" => "synchronized"}
        },
        # Missing timestamp (no DateTime.utc_now fallback)
        %{
          "class_uid" => 1008,
          "activity_id" => 1,
          "status_id" => 1,
          "device" => %{"uid" => "sr:synth-leaf-01"},
          "unmapped" => %{"pool_id" => "pool-synth-01", "reason" => "synchronized"}
        },
        # ISO8601 string timestamp rejected
        %{
          "class_uid" => 1008,
          "activity_id" => 1,
          "status_id" => 1,
          "time" => "2026-01-01T00:10:00Z",
          "device" => %{"uid" => "sr:synth-leaf-01"},
          "unmapped" => %{"pool_id" => "pool-synth-01", "reason" => "synchronized"}
        },
        # Zero / negative / out-of-range timestamps rejected
        %{
          "class_uid" => 1008,
          "activity_id" => 1,
          "status_id" => 1,
          "time" => 0,
          "device" => %{"uid" => "sr:synth-leaf-01"},
          "unmapped" => %{"pool_id" => "pool-synth-01", "reason" => "synchronized"}
        },
        %{
          "class_uid" => 1008,
          "activity_id" => 1,
          "status_id" => 1,
          "time" => 999_999_999_999_999_999,
          "device" => %{"uid" => "sr:synth-leaf-01"},
          "unmapped" => %{"pool_id" => "pool-synth-01", "reason" => "synchronized"}
        },
        # Non-1008 event
        %{
          "class_uid" => 4001,
          "activity_id" => 4,
          "status_id" => 2,
          "time" => DateTime.to_unix(synced_at, :millisecond),
          "device" => %{"uid" => "sr:synth-leaf-01"},
          "unmapped" => %{"pool_id" => "pool-synth-01", "reason" => "synchronized"}
        }
      ]

      for event <- rejected_events do
        assert :ignored = SyncStatusProjector.project_payload(Jason.encode!(event), opts)
        refute_received {:transition, _}
      end
    end

    test "settles deliveries with +ACK or exact -NAK, creates durable without replay cutoff, and bounds pull timers" do
      synced_at = ~U[2026-01-01 00:10:00.000000Z]

      sync_payload =
        Jason.encode!(%{
          "class_uid" => 1008,
          "activity_id" => 1,
          "status_id" => 1,
          "time" => DateTime.to_unix(synced_at, :millisecond),
          "device" => %{"uid" => "sr:synth-leaf-01"},
          "unmapped" => %{"pool_id" => "pool-synth-01", "reason" => "synchronized"}
        })

      parent = self()
      ack_fun = fn signal -> send(parent, {:ack, signal}) end

      assert {:ok, :updated} =
               SyncStatusProjector.handle_delivery(%{body: sync_payload}, ack_fun,
                 apply_transition: fn _, _ -> {:ok, :updated} end
               )

      assert_received {:ack, "+ACK"}

      assert {:ok, :stale} =
               SyncStatusProjector.handle_delivery(%{body: sync_payload}, ack_fun,
                 apply_transition: fn _, _ -> {:ok, :stale} end
               )

      assert_received {:ack, "+ACK"}

      assert :ignored =
               SyncStatusProjector.handle_delivery(%{body: "{}"}, ack_fun,
                 apply_transition: fn _, _ -> flunk("must not apply ignored") end
               )

      assert_received {:ack, "+ACK"}

      assert {:ok, :not_found} =
               SyncStatusProjector.handle_delivery(%{body: sync_payload}, ack_fun,
                 apply_transition: fn _, _ -> {:ok, :not_found} end
               )

      assert_received {:ack, "-NAK"}

      assert {:error, :transient} =
               SyncStatusProjector.handle_delivery(%{body: sync_payload}, ack_fun,
                 apply_transition: fn _, _ -> {:error, :transient} end
               )

      assert_received {:ack, "-NAK"}

      # Consumer setup uses JetstreamConsumer.consumer_info/4 (handling top-level 404)
      # and creates durable with deliver_policy: "all" and no opt_start_time cutoff
      request = fn
        "$JS.API.CONSUMER.INFO.events.serviceradar-gnmi-sync-status", "" ->
          {:error, %{"code" => 404}}

        "$JS.API.CONSUMER.DURABLE.CREATE.events.serviceradar-gnmi-sync-status", payload ->
          send(parent, {:create_durable, Jason.decode!(payload)})
          {:ok, %{"name" => "serviceradar-gnmi-sync-status"}}
      end

      assert :ok = SyncStatusProjector.ensure_pull_consumer_with_request(request)
      assert_received {:create_durable, created}
      assert created["config"]["deliver_policy"] == "all"
      refute Map.has_key?(created["config"], "opt_start_time")

      # Pull loop: duplicate :poll while inflight does not schedule extra timers;
      # empty expiry cancels deadline timer and schedules one idle poll;
      # pull_timeout recovers expired outstanding pull
      deadline_ref = Process.send_after(self(), :stale_deadline, 60_000)
      pull_id = make_ref()

      inflight_state = %SyncStatusProjector{
        connected: true,
        pull_subject: "_INBOX.test",
        pull_inflight: 16,
        pull_id: pull_id,
        timer_ref: deadline_ref
      }

      assert {:noreply, ^inflight_state} =
               SyncStatusProjector.handle_info(:poll, inflight_state)

      assert {:noreply, idle_state} =
               SyncStatusProjector.handle_info(
                 {:msg, %{body: "", topic: "_INBOX.test"}},
                 inflight_state
               )

      assert idle_state.pull_inflight == 0
      assert is_nil(idle_state.pull_id)
      assert is_reference(idle_state.timer_ref)
      assert Process.read_timer(deadline_ref) == false
      Process.cancel_timer(idle_state.timer_ref, async: false, info: false)

      timeout_ref = Process.send_after(self(), {:pull_timeout, pull_id}, 60_000)

      stuck_state = %{
        inflight_state
        | pull_inflight: 13,
          pull_id: pull_id,
          timer_ref: timeout_ref
      }

      assert {:noreply, ^stuck_state} =
               SyncStatusProjector.handle_info({:pull_timeout, make_ref()}, stuck_state)

      assert {:noreply, recovered_state} =
               SyncStatusProjector.handle_info({:pull_timeout, pull_id}, stuck_state)

      assert recovered_state.pull_inflight == 0
      assert is_nil(recovered_state.pull_id)
      assert is_reference(recovered_state.timer_ref)
      Process.cancel_timer(recovered_state.timer_ref, async: false, info: false)
    end

    test "DesiredStateCompiler upserts before KV publish, propagates upsert errors, and resets sync on profile or partition change" do
      test_pid = self()
      now = ~U[2026-01-01 00:15:00.000000Z]
      synced_at = ~U[2026-01-01 00:10:00.000000Z]

      profile = %{
        id: "01900000-0000-7000-8000-000000000010",
        name: "Order Check",
        enabled: true,
        preset: :standard_interface,
        pool_id: "pool-order-01",
        partition_id: "default",
        port: 6030,
        connection_mode: :dial_in,
        tls_mode: :verified_tls,
        require_alpn_h2: true,
        ca_pem_ref: "platform-trust-roots",
        revision: 1,
        subscriptions: Presets.for_preset(:standard_interface).subscriptions,
        metric_mappings: Presets.for_preset(:standard_interface).metric_mappings
      }

      device = %{
        uid: "sr:synth-order-01",
        ip: "192.0.2.33",
        hostname: "order-01.example.com",
        partition_id: "default"
      }

      reconcile_opts = [
        now: now,
        profiles: [profile],
        resolve_targets: fn _, _, _ -> {:ok, [device]} end,
        resolve_credential: fn _, _, _, _ ->
          {:ok, %{secret_id: "01900000-0000-7000-8000-000000000099", rule_id: nil}}
        end,
        issue_grant: fn attrs, _, _, _ ->
          {:ok,
           %{
             id: "01900000-0000-7000-8000-000000000125",
             secret_ref: "cred:01900000-0000-7000-8000-000000000099",
             purpose: attrs.purpose,
             expires_at: ~U[2026-01-01 01:15:00Z]
           }}
        end,
        kv_ensure: fn -> :ok end,
        kv_keys: fn -> {:ok, []} end,
        kv_delete: fn _ -> :ok end,
        list_assignments: fn _ -> {:ok, []} end
      ]

      order_agent = start_supervised!({Agent, fn -> [] end}, id: :compile_order_agent)

      assert {:ok, %{published: 1, failed: 0}} =
               DesiredStateCompiler.reconcile(
                 reconcile_opts ++
                   [
                     upsert_assignment: fn _entry, _now, _actor ->
                       Agent.update(order_agent, &(&1 ++ [:upsert]))
                       {:ok, %{}}
                     end,
                     kv_put: fn _key, _json ->
                       Agent.update(order_agent, &(&1 ++ [:kv_put]))
                       :ok
                     end
                   ]
               )

      assert [:upsert, :kv_put | _] = Agent.get(order_agent, & &1)

      assert {:ok, %{published: 0, failed: 1}} =
               DesiredStateCompiler.reconcile(
                 reconcile_opts ++
                   [
                     upsert_assignment: fn _entry, _now, _actor -> {:error, :db_unavailable} end,
                     kv_put: fn key, _json ->
                       send(test_pid, {:unexpected_kv_put, key})
                       :ok
                     end
                   ]
               )

      refute_received {:unexpected_kv_put, _}

      # GnmiTargetAssignment :reconcile_compiled preserves :synced only when profile_id,
      # partition_id, revision, endpoint, server_name, tunnel_target_id, connection_mode all match
      existing = %GnmiTargetAssignment{
        id: "01900000-0000-7000-8000-000000000555",
        profile_id: "01900000-0000-7000-8000-000000000010",
        pool_id: "pool-order-01",
        device_uid: "sr:synth-order-01",
        partition_id: "default",
        endpoint: "192.0.2.33:6030",
        server_name: "order-01.example.com",
        tunnel_target_id: nil,
        connection_mode: :dial_in,
        block_id: 1,
        revision: 3,
        enabled: true,
        sync_status: :synced,
        last_update_at: synced_at
      }

      base_params = %{
        profile_id: existing.profile_id,
        partition_id: existing.partition_id,
        endpoint: existing.endpoint,
        server_name: existing.server_name,
        tunnel_target_id: existing.tunnel_target_id,
        connection_mode: existing.connection_mode,
        block_id: existing.block_id,
        revision: existing.revision,
        credential_secret_id: nil,
        credential_grant_id: nil,
        grant_expires_at: nil,
        reconciled_at: now
      }

      unchanged_cs =
        Ash.Changeset.for_update(existing, :reconcile_compiled, base_params)

      assert Ash.Changeset.get_attribute(unchanged_cs, :sync_status) == :synced
      assert Ash.Changeset.get_attribute(unchanged_cs, :last_update_at) == synced_at

      for changed_field <- [
            %{revision: 4},
            %{profile_id: "01900000-0000-7000-8000-000000000099"},
            %{partition_id: "edge-west"},
            %{endpoint: "192.0.2.34:6030"}
          ] do
        changed_cs =
          Ash.Changeset.for_update(
            existing,
            :reconcile_compiled,
            Map.merge(base_params, changed_field)
          )

        assert Ash.Changeset.get_attribute(changed_cs, :sync_status) == :pending
        assert Ash.Changeset.get_attribute(changed_cs, :last_update_at) == now
      end
    end
  end
end
