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
  alias ServiceRadar.Gnmi.Presets
  alias ServiceRadar.Inventory.Discovery.Decoders

  describe "native gnmi credential descriptor" do
    test "registers gnmi descriptor with rules, gnmi_subscribe purpose, scopes, and encodes both auth methods" do
      assert {:ok, descriptor} = NativeDescriptors.fetch("gnmi")
      assert descriptor["supports_rules"] == true
      assert descriptor["purposes"] == ["gnmi_subscribe"]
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

      payload = DpiEventBatch.encode(%DpiEventBatch{events: [event], subject_ips: ["192.0.2.10"]})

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

      assert Enum.any?(ocsf["observables"], &(&1["type_id"] == 2 and &1["name"] == "192.0.2.10"))
      assert Enum.any?(ocsf["observables"], &(&1["type_id"] == 8 and &1["name"] == "6030"))
    end
  end
end
