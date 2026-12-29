defmodule ServiceRadar.Edge.ComponentCertificateAuthorityTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Edge.CollectorPackage
  alias ServiceRadar.Edge.ComponentCertificate
  alias ServiceRadar.Edge.ComponentCertificateAuthority, as: Authority
  alias ServiceRadar.Edge.ManagedComponent
  alias ServiceRadar.Edge.ManagedComponentNatsPermissions
  alias ServiceRadar.NATS.CertificateAuthorizationToken

  @now ~U[2026-01-01 00:00:00Z]
  @first String.duplicate("a", 64)
  @second String.duplicate("b", 64)

  setup do
    component = %{component_id: "example-core", generation: 1, blocked: false}

    certificate = %{
      fingerprint: @first,
      issuer_fingerprint: String.duplicate("c", 64),
      serial_number: "17",
      component_id: component.component_id,
      generation: 1,
      not_before: DateTime.shift(@now, minute: -1),
      not_after: DateTime.shift(@now, hour: 1)
    }

    snapshot = %{
      version: 1,
      generated_at: @now,
      valid_until: DateTime.shift(@now, second: 30),
      components: [component],
      certificates: [certificate],
      revocations: []
    }

    %{snapshot: snapshot, component: component, certificate: certificate}
  end

  test "issuance preserves trailing spaces and the empty subject", ctx do
    for subject <- ["CN=example ", ""] do
      attrs =
        ctx.certificate
        |> Map.delete(:generation)
        |> Map.merge(%{expected_generation: 1, role: "client", subject: subject})

      changeset = Ash.Changeset.for_create(ComponentCertificate, :record_issuance, attrs)
      assert changeset.valid?
      assert Ash.Changeset.get_attribute(changeset, :subject) == subject
    end
  end

  test "revocation selects full fingerprint even when issuer and serial coincide", ctx do
    second = %{ctx.certificate | fingerprint: @second}

    snapshot = %{
      ctx.snapshot
      | certificates: [ctx.certificate, second],
        revocations: [
          %{component_id: "example-core", generation: 1, fingerprint: @first}
        ]
    }

    assert {:error, :certificate_revoked} =
             Authority.authorize(snapshot, "example-core", @first, @now)

    assert :ok = Authority.authorize(snapshot, "example-core", @second, @now)

    assert {:error, :unknown_certificate} =
             Authority.authorize(snapshot, "example-core", String.duplicate("d", 64), @now)

    assert {:error, :unknown_component} =
             Authority.authorize(snapshot, "unknown-component", @second, @now)
  end

  test "re-enrollment admits only the successor generation", ctx do
    blocked = %{ctx.snapshot | components: [%{ctx.component | blocked: true}]}

    assert {:error, :component_revoked} =
             Authority.authorize(blocked, "example-core", @first, @now)

    reenrolled = %{ctx.snapshot | components: [%{ctx.component | generation: 2}]}

    assert {:error, :stale_generation} =
             Authority.authorize(reenrolled, "example-core", @first, @now)

    successor = %{ctx.certificate | generation: 2, fingerprint: @second}

    reenrolled = %{
      reenrolled
      | certificates: [ctx.certificate, successor],
        revocations: [
          %{component_id: "example-core", generation: 1, fingerprint: nil}
        ]
    }

    assert :ok = Authority.authorize(reenrolled, "example-core", @second, @now)
  end

  test "signed NATS grants exclude denied fingerprints and local server roles" do
    components = [
      %{
        component_id: "example-flow",
        component_type: "flow-collector",
        edge_site_id: "00000000-0000-4000-8000-000000000123"
      },
      %{component_id: "example-leaf", component_type: "nats-leaf"}
    ]

    certificates = [
      %{component_id: "example-flow", fingerprint: @first, role: "client"},
      %{component_id: "example-leaf", fingerprint: @second, role: "local_server"},
      %{component_id: "example-flow", fingerprint: String.duplicate("c", 64), role: "client"}
    ]

    grants =
      ManagedComponentNatsPermissions.snapshot(components, certificates, [
        @first,
        @second
      ])

    assert Map.keys(grants) == [@first]
    assert "flows.raw.netflow" in grants[@first].publish

    assert "$JS.edge_00000000000040008000000000000123.API.STREAM.UPDATE.flows" in grants[@first].publish

    refute Enum.any?(grants[@first].publish, &String.starts_with?(&1, "$JS.API."))
    refute ">" in grants[@first].publish
    refute "$JS.API.>" in grants[@first].publish
    refute "logs.syslog" in grants[@first].publish
  end

  test "nats-leaf grants scope JetStream API to its edge domain and deny raw telemetry" do
    site_id = "00000000-0000-4000-8000-000000000555"
    domain = ManagedComponentNatsPermissions.jetstream_domain(site_id)

    perms =
      ManagedComponentNatsPermissions.for_component(%{
        component_type: "nats-leaf",
        edge_site_id: site_id
      })

    assert "$JS.#{domain}.API.>" in perms.publish
    assert "$JS.hub.API.STREAM.INFO.KV_serviceradar-zen-rules" in perms.publish
    assert "$JS.hub.API.DIRECT.GET.KV_serviceradar-zen-rules.>" in perms.publish
    assert "$JS.hub.API.CONSUMER.CREATE.KV_serviceradar-zen-rules" in perms.publish
    assert "$JS.hub.API.CONSUMER.CREATE.KV_serviceradar-zen-rules.>" in perms.publish
    assert "$JS.hub.API.CONSUMER.DELETE.KV_serviceradar-zen-rules.>" in perms.publish
    assert "$JS.S.>" in perms.publish
    assert "$JS.M.>" in perms.publish
    assert "$JSC.R.>" in perms.publish
    assert "$JS.FC.>" in perms.publish
    assert "$JS.ACK.>" in perms.publish
    assert "_INBOX.>" in perms.publish
    assert "serviceradar.control.>" in perms.publish
    assert "$JS.#{domain}.API.>" in perms.subscribe
    assert "$JS.hub.API.STREAM.INFO.KV_serviceradar-zen-rules" in perms.subscribe
    assert "$JS.S.>" in perms.subscribe
    assert "$JS.M.>" in perms.subscribe
    assert "$JSC.R.>" in perms.subscribe
    assert "$JS.FC.>" in perms.subscribe
    assert "$JS.ACK.>" in perms.subscribe
    assert "_INBOX.>" in perms.subscribe
    refute ">" in perms.publish
    refute ">" in perms.subscribe
    refute "$JS.API.>" in perms.publish
    refute "$JS.hub.API.>" in perms.publish

    for subject <- ManagedComponentNatsPermissions.raw_telemetry_subjects() do
      assert subject in perms.publish_deny
      assert subject in perms.subscribe_deny
    end
  end

  test "nats-leaf without an edge site gets no grant instead of a wildcard domain" do
    for site <- [nil, "", "   "] do
      component = %{component_type: "nats-leaf", edge_site_id: site}
      assert ManagedComponentNatsPermissions.for_component(component) == nil
    end

    assert ManagedComponentNatsPermissions.for_component(%{component_type: "nats-leaf"}) == nil

    leaf = String.duplicate("f", 64)

    grants =
      ManagedComponentNatsPermissions.snapshot(
        [%{component_id: "example-leaf", component_type: "nats-leaf", edge_site_id: ""}],
        [%{component_id: "example-leaf", fingerprint: leaf, role: "client"}],
        [leaf]
      )

    assert grants == %{}
  end

  test "BMP collector can publish routing updates and session events" do
    site = "00000000-0000-4000-8000-000000000123"

    components = [
      %{
        component_id: "example-bmp",
        component_type: "bmp-collector",
        edge_site_id: site
      },
      %{
        component_id: "example-flow",
        component_type: "flow-collector",
        edge_site_id: site
      }
    ]

    bmp = String.duplicate("d", 64)
    flow = String.duplicate("e", 64)

    grants =
      ManagedComponentNatsPermissions.snapshot(
        components,
        [
          %{component_id: "example-bmp", fingerprint: bmp, role: "client"},
          %{component_id: "example-flow", fingerprint: flow, role: "client"}
        ],
        [bmp, flow]
      )

    bmp_allow = signed_publish_allow(grants[bmp])
    flow_allow = signed_publish_allow(grants[flow])
    assert "$JS.edge_00000000000040008000000000000123.API.STREAM.INFO.events" in flow_allow
    refute "$JS.edge_00000000000040008000000000000123.API.STREAM.UPDATE.events" in flow_allow

    for subject <- [
          "arancini.updates.v4_192_0_2_1.64496.1_1",
          "arancini.peers.v4_192_0_2_1.64496",
          "arancini.routers.v4_192_0_2_1"
        ] do
      assert Enum.any?(bmp_allow, &nats_subject_allows?(&1, subject))
      refute Enum.any?(flow_allow, &nats_subject_allows?(&1, subject))
    end

    refute Enum.any?(bmp_allow, &nats_subject_allows?(&1, "arancini.other.router"))
    refute Enum.any?(bmp_allow, &nats_subject_allows?(&1, "arancini.updates"))
    refute Enum.any?(bmp_allow, &nats_subject_allows?(&1, "flows.raw.netflow"))
    assert Enum.any?(flow_allow, &nats_subject_allows?(&1, "flows.raw.netflow"))
    assert Enum.any?(flow_allow, &nats_subject_allows?(&1, "flows.raw.sflow"))
    refute Enum.any?(flow_allow, &nats_subject_allows?(&1, "flows.raw.netflow.extra"))
  end

  test "log collector grant covers its normalized log subject" do
    site = "00000000-0000-4000-8000-000000000123"

    components = [
      %{component_id: "example-logs", component_type: "log-collector", edge_site_id: site},
      %{
        component_id: "example-trapd",
        component_type: "trapd",
        edge_site_id: site,
        partition_id: "site.east_*"
      }
    ]

    logs = String.duplicate("d", 64)
    trapd = String.duplicate("e", 64)

    grants =
      ManagedComponentNatsPermissions.snapshot(
        components,
        [
          %{component_id: "example-logs", fingerprint: logs, role: "client"},
          %{component_id: "example-trapd", fingerprint: trapd, role: "client"}
        ],
        [logs, trapd]
      )

    logs_allow = signed_publish_allow(grants[logs])
    trapd_allow = signed_publish_allow(grants[trapd])

    assert Enum.any?(logs_allow, &nats_subject_allows?(&1, "logs.normalized.syslog"))
    refute Enum.any?(logs_allow, &nats_subject_allows?(&1, "logs.syslog"))
    refute Enum.any?(logs_allow, &nats_subject_allows?(&1, "logs.normalized.other"))
    refute Enum.any?(logs_allow, &nats_subject_allows?(&1, "logs.snmp"))

    for subject <- [
          "$JS.hub.API.STREAM.INFO.KV_serviceradar-zen-rules",
          "$JS.hub.API.DIRECT.GET.KV_serviceradar-zen-rules.$KV.serviceradar-zen-rules.zen.rulesets",
          "$JS.hub.API.CONSUMER.CREATE.KV_serviceradar-zen-rules",
          "$JS.hub.API.CONSUMER.CREATE.KV_serviceradar-zen-rules.watcher",
          "$JS.hub.API.CONSUMER.DELETE.KV_serviceradar-zen-rules.watcher",
          "$JS.FC.KV_serviceradar-zen-rules.reply"
        ] do
      assert Enum.any?(logs_allow, &nats_subject_allows?(&1, subject)), subject
    end

    for denied <- [
          "$JS.hub.API.STREAM.INFO.events",
          "$JS.hub.API.STREAM.INFO.KV_serviceradar-datasvc",
          "$JS.hub.API.STREAM.PURGE.KV_serviceradar-zen-rules",
          "$KV.serviceradar-zen-rules.zen"
        ] do
      refute Enum.any?(logs_allow, &nats_subject_allows?(&1, denied)), denied
    end

    assert Enum.any?(
             trapd_allow,
             &nats_subject_allows?(&1, "traps.snmp.v1.site_2eeast_5f_2a.b001")
           )

    assert Enum.any?(trapd_allow, &nats_subject_allows?(&1, "metrics.trapd.receiver"))

    for subject <- [
          "traps.snmp.v1.default.b001",
          "logs.normalized.syslog",
          "logs.snmp",
          "$JS.API.STREAM.CREATE.events"
        ] do
      refute Enum.any?(trapd_allow, &nats_subject_allows?(&1, subject))
    end
  end

  test "gnmi, k8s-inventory, and trivy-sidecar grants follow least privilege" do
    site = "00000000-0000-4000-8000-000000000123"

    gnmi_hub =
      ManagedComponentNatsPermissions.for_component(%{
        component_id: "col-gnmi-hub",
        component_type: "gnmi-collector",
        metadata: %{"pool_id" => "core-a"}
      })

    gnmi_leaf_component = %ManagedComponent{
      component_id: "col-gnmi-leaf",
      component_type: "gnmi-collector",
      edge_site_id: site,
      collector: %CollectorPackage{
        collector_type: :gnmi,
        edge_site_id: site,
        config_overrides: %{"pool_id" => "edge-a"}
      }
    }

    gnmi_attested_component = %ManagedComponent{
      component_id: "col-gnmi-attested",
      component_type: "gnmi-collector",
      collector: %CollectorPackage{
        collector_type: :gnmi,
        metadata: %{"pool_id" => "k8s-a"}
      }
    }

    gnmi_unloaded =
      ManagedComponentNatsPermissions.for_component(%ManagedComponent{
        component_id: "col-gnmi-unloaded",
        component_type: "gnmi-collector"
      })

    leaf_fp = String.duplicate("1", 64)
    attested_fp = String.duplicate("2", 64)

    gnmi_snapshot =
      ManagedComponentNatsPermissions.snapshot(
        [gnmi_leaf_component, gnmi_attested_component],
        [
          %{component_id: "col-gnmi-leaf", fingerprint: leaf_fp, role: "client"},
          %{component_id: "col-gnmi-attested", fingerprint: attested_fp, role: "client"}
        ],
        [leaf_fp, attested_fp]
      )

    gnmi_leaf = gnmi_snapshot[leaf_fp]
    gnmi_attested = gnmi_snapshot[attested_fp]

    k8s =
      ManagedComponentNatsPermissions.for_component(%{
        component_id: "col-k8s",
        component_type: "k8s-inventory"
      })

    trivy =
      ManagedComponentNatsPermissions.for_component(%{
        component_id: "col-trivy",
        component_type: "trivy-sidecar"
      })

    assert Enum.any?(
             gnmi_hub.publish,
             &nats_subject_allows?(&1, "metrics.v1.b001.gnmi.default.col1.dev1")
           )

    assert Enum.any?(gnmi_hub.publish, &nats_subject_allows?(&1, "events.ocsf.gnmi.v1"))
    assert Enum.any?(gnmi_hub.publish, &nats_subject_allows?(&1, "events.v1.b001.ocsf.gnmi"))
    assert "serviceradar.control.gnmi.credentials.redeem" in gnmi_hub.publish
    assert "serviceradar.control.gnmi.probe.core-a" in gnmi_hub.subscribe
    assert "$JS.API.DIRECT.GET.KV_serviceradar-gnmi-desired.>" in gnmi_hub.publish
    assert "$KV.gnmi_block_leases.>" in gnmi_hub.publish
    assert "$KV.serviceradar-gnmi-desired.>" in gnmi_hub.publish_deny
    refute Enum.any?(gnmi_hub.publish, &nats_subject_allows?(&1, "logs.normalized.syslog"))
    refute Enum.any?(gnmi_hub.publish, &nats_subject_allows?(&1, "flows.raw.netflow"))

    assert "$JS.API.DIRECT.GET.KV_serviceradar-gnmi-desired.>" in gnmi_leaf.publish
    assert "$JS.API.STREAM.CREATE.KV_gnmi_block_leases" in gnmi_leaf.publish

    assert "$JS.edge_00000000000040008000000000000123.API.DIRECT.GET.KV_serviceradar-gnmi-desired.>" in gnmi_leaf.publish

    assert "$JS.edge_00000000000040008000000000000123.API.STREAM.CREATE.KV_gnmi_block_leases" in gnmi_leaf.publish
    assert "serviceradar.control.gnmi.probe.edge-a" in gnmi_leaf.subscribe
    refute "serviceradar.control.gnmi.probe.*" in gnmi_leaf.subscribe

    refute Enum.any?(
             gnmi_leaf.subscribe,
             &nats_subject_allows?(&1, "serviceradar.control.gnmi.probe.other-pool")
           )

    assert "serviceradar.control.gnmi.probe.k8s-a" in gnmi_attested.subscribe
    refute "serviceradar.control.gnmi.probe.*" in gnmi_attested.subscribe

    refute Enum.any?(
             gnmi_attested.subscribe,
             &nats_subject_allows?(&1, "serviceradar.control.gnmi.probe.edge-a")
           )

    assert "serviceradar.control.gnmi.probe.*" in gnmi_unloaded.subscribe

    assert Enum.any?(k8s.publish, &nats_subject_allows?(&1, "inventory.k8s.public_endpoints"))
    assert Enum.any?(k8s.publish, &nats_subject_allows?(&1, "inventory.k8s.nodes"))
    assert "$JS.API.STREAM.UPDATE.k8s_inventory" in k8s.publish
    refute Enum.any?(k8s.publish, &nats_subject_allows?(&1, "trivy.report.scan"))
    refute Enum.any?(k8s.publish, &nats_subject_allows?(&1, "logs.normalized.syslog"))

    assert Enum.any?(trivy.publish, &nats_subject_allows?(&1, "trivy.report.pod1"))
    assert "$JS.API.STREAM.UPDATE.trivy_reports" in trivy.publish
    refute Enum.any?(trivy.publish, &nats_subject_allows?(&1, "inventory.k8s.nodes"))
    refute Enum.any?(trivy.publish, &nats_subject_allows?(&1, "logs.normalized.syslog"))
  end

  test "snapshot handles gnmi-collector ManagedComponent structs without Access" do
    site = "00000000-0000-4000-8000-000000000123"
    fp_default = String.duplicate("1", 64)
    fp_string_pool = String.duplicate("2", 64)
    fp_atom_pool = String.duplicate("3", 64)

    components = [
      %ManagedComponent{
        component_id: "col-gnmi-default",
        component_type: "gnmi-collector",
        edge_site_id: site,
        nats_permissions: nil
      },
      %ManagedComponent{
        component_id: "col-gnmi-string-pool",
        component_type: "gnmi-collector",
        edge_site_id: site,
        nats_permissions: %{"pool_id" => "edge-pool-a"}
      },
      %ManagedComponent{
        component_id: "col-gnmi-atom-pool",
        component_type: "gnmi-collector",
        edge_site_id: site,
        nats_permissions: %{pool_id: "edge-pool-b"}
      }
    ]

    certificates = [
      %{component_id: "col-gnmi-default", fingerprint: fp_default, role: "client"},
      %{component_id: "col-gnmi-string-pool", fingerprint: fp_string_pool, role: "client"},
      %{component_id: "col-gnmi-atom-pool", fingerprint: fp_atom_pool, role: "client"}
    ]

    grants =
      ManagedComponentNatsPermissions.snapshot(components, certificates, [
        fp_default,
        fp_string_pool,
        fp_atom_pool
      ])

    assert "serviceradar.control.gnmi.probe.*" in grants[fp_default].subscribe
    assert "serviceradar.control.gnmi.probe.edge-pool-a" in grants[fp_string_pool].subscribe
    assert "serviceradar.control.gnmi.probe.edge-pool-b" in grants[fp_atom_pool].subscribe
    assert "$KV.serviceradar-gnmi-desired.>" in grants[fp_default].publish_deny
  end

  test "managed component enrollment requires host_agent_id only for host_agent attestation" do
    for type <- [
          "log-collector",
          "flow-collector",
          "gnmi-collector",
          "k8s-inventory",
          "trivy-sidecar"
        ] do
      default_changeset =
        Ash.Changeset.for_create(ManagedComponent, :enroll, %{
          component_id: "col-host-#{type}",
          component_type: type,
          partition_id: "default"
        })

      refute default_changeset.valid?

      for mode <- [:kubernetes_sa, :bootstrap_token] do
        attested_changeset =
          Ash.Changeset.for_create(ManagedComponent, :enroll, %{
            component_id: "col-#{mode}-#{type}",
            component_type: type,
            partition_id: "monitoring",
            attestation_mode: mode
          })

        assert attested_changeset.valid?, "expected #{type} with #{mode} to be valid"
      end
    end
  end

  test "collector package accepts expanded catalog and deployment/attestation modes" do
    for type <- [
          :log_collector,
          :flowgger,
          :otel,
          :flow_collector,
          :netflow,
          :sflow,
          :trapd,
          :bmp,
          :gnmi,
          :k8s_inventory,
          :trivy_sidecar,
          :falcosidekick
        ] do
      changeset =
        Ash.Changeset.for_create(CollectorPackage, :create_attested, %{
          collector_type: type,
          deployment_mode: :kubernetes,
          attestation_mode: :kubernetes_sa,
          workload_identity: "k8s:monitoring:serviceradar-#{type}:#{type}",
          site: "monitoring",
          metadata: %{"pool_id" => "default"}
        })

      assert changeset.valid?, "expected #{type} package to be valid"
      assert Ash.Changeset.get_attribute(changeset, :status) == :installed
    end
  end

  test "component certificate accepts optional instance_id", ctx do
    attrs =
      ctx.certificate
      |> Map.delete(:generation)
      |> Map.merge(%{expected_generation: 1, role: "client", instance_id: "pod-uid-example-1"})

    changeset = Ash.Changeset.for_create(ComponentCertificate, :record_issuance, attrs)
    assert changeset.valid?
    assert Ash.Changeset.get_attribute(changeset, :instance_id) == "pod-uid-example-1"
  end

  test "receiver lease and certificate validity have independent strict boundaries", ctx do
    assert :ok = Authority.authorize(ctx.snapshot, "example-core", @first, @now)

    for now <- [DateTime.shift(@now, second: -1), DateTime.shift(@now, second: 30)] do
      assert {:error, :stale_snapshot} =
               Authority.authorize(ctx.snapshot, "example-core", @first, now)
    end

    overlong = %{ctx.snapshot | valid_until: DateTime.shift(@now, second: 31)}
    assert {:error, :stale_snapshot} = Authority.authorize(overlong, "example-core", @first, @now)

    for cert <- [
          %{ctx.certificate | not_before: DateTime.shift(@now, second: 1)},
          %{ctx.certificate | not_after: @now}
        ] do
      assert {:error, :certificate_not_valid} =
               Authority.authorize(
                 %{ctx.snapshot | certificates: [cert]},
                 "example-core",
                 @first,
                 @now
               )
    end

    assert {:error, :invalid_snapshot} = Authority.authorize(%{}, "example-core", @first, @now)
  end

  defp signed_publish_allow(permissions) do
    account = CertificateAuthorizationToken.new_key(:account)
    user = CertificateAuthorizationToken.new_key(:user)
    {:ok, signer} = NKEYS.Keypair.from_seed(account.seed)

    token =
      CertificateAuthorizationToken.encode_response(
        %{user_nkey: user.public_key, server_id: account.public_key, fingerprint: "subject"},
        {:allow, Map.put(permissions, :expires_at, 1_800_000_000)},
        signer,
        "EDGE",
        1_700_000_000
      )

    [_, body, _] = String.split(token, ".")
    {:ok, json} = Base.url_decode64(body, padding: false)
    {:ok, claims} = Jason.decode(json)
    [_, user_body, _] = String.split(claims["nats"]["jwt"], ".")
    {:ok, user_json} = Base.url_decode64(user_body, padding: false)
    {:ok, user_claims} = Jason.decode(user_json)
    user_claims["nats"]["pub"]["allow"]
  end

  defp nats_subject_allows?(pattern, subject) do
    match_subject_tokens(String.split(pattern, "."), String.split(subject, "."))
  end

  defp match_subject_tokens([">"], [_ | _]), do: true

  defp match_subject_tokens(["*" | pattern], [_ | subject]),
    do: match_subject_tokens(pattern, subject)

  defp match_subject_tokens([token | pattern], [token | subject]),
    do: match_subject_tokens(pattern, subject)

  defp match_subject_tokens([], []), do: true
  defp match_subject_tokens(_pattern, _subject), do: false
end
