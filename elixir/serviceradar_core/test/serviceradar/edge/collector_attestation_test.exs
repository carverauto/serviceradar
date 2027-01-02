defmodule ServiceRadar.Edge.CollectorAttestationTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Edge.CollectorAttestation
  alias ServiceRadar.Edge.CollectorFleet
  alias ServiceRadar.Edge.KubernetesServiceEndpoints

  @now ~U[2026-12-29 06:00:00Z]

  setup do
    dir =
      Path.join(
        System.tmp_dir!(),
        "sr-collector-att-test-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    ca_key_path = Path.join(dir, "ca-key.pem")
    ca_cert_path = Path.join(dir, "ca.pem")

    {_, 0} =
      System.cmd("openssl", [
        "ecparam",
        "-name",
        "prime256v1",
        "-genkey",
        "-noout",
        "-out",
        ca_key_path
      ])

    {_, 0} =
      System.cmd("openssl", [
        "req",
        "-x509",
        "-new",
        "-key",
        ca_key_path,
        "-subj",
        "/CN=Example Test CA/O=ServiceRadar",
        "-days",
        "30",
        "-out",
        ca_cert_path
      ])

    %{dir: dir, ca_cert_pem: File.read!(ca_cert_path), ca_key_pem: File.read!(ca_key_path)}
  end

  defp generate_csr(dir, curve_or_type, name) do
    key_path = Path.join(dir, "#{name}-key.pem")
    csr_path = Path.join(dir, "#{name}.csr")

    case curve_or_type do
      :ec_p256 ->
        {_, 0} =
          System.cmd("openssl", [
            "ecparam",
            "-name",
            "prime256v1",
            "-genkey",
            "-noout",
            "-out",
            key_path
          ])

      :ed25519 ->
        {_, 0} = System.cmd("openssl", ["genpkey", "-algorithm", "ED25519", "-out", key_path])

      :rsa_1024 ->
        {_, 0} =
          System.cmd("openssl", ["genrsa", "-out", key_path, "1024"], stderr_to_stdout: true)
    end

    {_, 0} =
      System.cmd("openssl", [
        "req",
        "-new",
        "-key",
        key_path,
        "-subj",
        "/CN=example.test",
        "-out",
        csr_path
      ])

    {File.read!(csr_path), File.read!(key_path)}
  end

  test "verifies valid ECDSA P-256 and Ed25519 CSRs and rejects private keys and weak keys",
       ctx do
    {ec_csr, ec_key} = generate_csr(ctx.dir, :ec_p256, "ec")
    assert {:ok, %{key_type: :ecdsa}} = CollectorAttestation.verify_csr(ec_csr)

    {ed_csr, _ed_key} = generate_csr(ctx.dir, :ed25519, "ed")
    assert {:ok, %{key_type: :eddsa}} = CollectorAttestation.verify_csr(ed_csr)

    {weak_csr, _weak_key} = generate_csr(ctx.dir, :rsa_1024, "weak")
    assert {:error, :weak_public_key} = CollectorAttestation.verify_csr(weak_csr)

    assert {:error, :private_key} = CollectorAttestation.verify_csr(ec_key)
    assert {:error, :invalid_csr} = CollectorAttestation.verify_csr("not-a-csr")
  end

  test "signs verified CSRs into short-lived CA-chained client certificates", ctx do
    # PKIX checks both chains against the current time, as does the test CA.
    now = DateTime.utc_now()
    {ec_csr, _} = generate_csr(ctx.dir, :ec_p256, "sign-ec")
    {:ok, csr_info} = CollectorAttestation.verify_csr(ec_csr)

    assert {:ok, signed} =
             CollectorAttestation.sign_csr_with_ca(
               csr_info,
               %{
                 collector_type: :flow_collector,
                 deployment_mode: :kubernetes,
                 instance_id: "pod-uid-example-001",
                 ttl_hours: 24,
                 now: now
               },
               ctx.ca_cert_pem,
               ctx.ca_key_pem
             )

    assert signed.subject =~ "CN=collector.flow_collector."
    assert signed.subject =~ "OU=Kubernetes,O=ServiceRadar"
    assert DateTime.diff(signed.not_after, signed.not_before, :hour) == 24
    assert signed.fingerprint =~ ~r/\A[0-9a-f]{64}\z/

    [{:Certificate, leaf_der, :not_encrypted}] = :public_key.pem_decode(signed.certificate_pem)
    [{:Certificate, ca_der, :not_encrypted}] = :public_key.pem_decode(ctx.ca_cert_pem)
    assert {:ok, _} = :public_key.pkix_path_validation(ca_der, [leaf_der], [])

    # Ed25519 leaf signed by ECDSA P-256 CA works with exact docker_compose OU
    {ed_csr, _} = generate_csr(ctx.dir, :ed25519, "sign-ed")
    {:ok, ed_info} = CollectorAttestation.verify_csr(ed_csr)

    assert {:ok, ed_signed} =
             CollectorAttestation.sign_csr_with_ca(
               ed_info,
               %{
                 collector_type: :bmp,
                 deployment_mode: :docker_compose,
                 instance_id: "container-example-002",
                 ttl_hours: 12,
                 now: now
               },
               ctx.ca_cert_pem,
               ctx.ca_key_pem
             )

    assert ed_signed.subject =~ "CN=collector.bmp."
    assert ed_signed.subject =~ "OU=DockerCompose,O=ServiceRadar"
    assert DateTime.diff(ed_signed.not_after, ed_signed.not_before, :hour) == 12
    [{:Certificate, ed_der, :not_encrypted}] = :public_key.pem_decode(ed_signed.certificate_pem)
    assert {:ok, _} = :public_key.pkix_path_validation(ca_der, [ed_der], [])
  end

  test "issues serverAuth EKU and Kubernetes DNS/IP SANs only for log_collector in kubernetes mode",
       ctx do
    now = DateTime.utc_now()
    {csr, _} = generate_csr(ctx.dir, :ec_p256, "san-test")
    {:ok, csr_info} = CollectorAttestation.verify_csr(csr)

    assert {:ok, log_signed} =
             CollectorAttestation.sign_csr_with_ca(
               csr_info,
               %{
                 collector_type: :log_collector,
                 deployment_mode: :kubernetes,
                 instance_id: "pod-uid-log-001",
                 namespace: "example-ns",
                 ttl_hours: 24,
                 now: now
               },
               ctx.ca_cert_pem,
               ctx.ca_key_pem
             )

    log_exts = cert_extensions(log_signed.certificate_pem)
    assert {1, 3, 6, 1, 5, 5, 7, 3, 2} in Map.fetch!(log_exts, {2, 5, 29, 37})
    assert {1, 3, 6, 1, 5, 5, 7, 3, 1} in Map.fetch!(log_exts, {2, 5, 29, 37})

    assert Map.fetch!(log_exts, {2, 5, 29, 17}) == [
             {:dNSName, ~c"serviceradar-log-collector"},
             {:dNSName, ~c"log-collector"},
             {:dNSName, ~c"log-collector.serviceradar"},
             {:dNSName, ~c"serviceradar-log-collector.example-ns.svc.cluster.local"},
             {:dNSName, ~c"serviceradar-log-collector-tcp.example-ns.svc.cluster.local"},
             {:dNSName, ~c"serviceradar-otlp.example-ns.svc.cluster.local"},
             {:dNSName, ~c"localhost"},
             {:iPAddress, <<127, 0, 0, 1>>}
           ]

    for collector_type <- [:flow_collector, :bmp, :trapd] do
      assert {:ok, client_signed} =
               CollectorAttestation.sign_csr_with_ca(
                 csr_info,
                 %{
                   collector_type: collector_type,
                   deployment_mode: :kubernetes,
                   instance_id: "pod-uid-#{collector_type}-001",
                   namespace: "example-ns",
                   ttl_hours: 24,
                   now: now
                 },
                 ctx.ca_cert_pem,
                 ctx.ca_key_pem
               )

      exts = cert_extensions(client_signed.certificate_pem)
      assert Map.fetch!(exts, {2, 5, 29, 37}) == [{1, 3, 6, 1, 5, 5, 7, 3, 2}]
      refute Map.has_key?(exts, {2, 5, 29, 17})
    end
  end

  defp cert_extensions(pem) do
    [{:Certificate, der, :not_encrypted}] = :public_key.pem_decode(pem)
    {:OTPCertificate, tbs, _, _} = :public_key.pkix_decode_cert(der, :otp)

    tbs
    |> elem(10)
    |> Map.new(fn {:Extension, oid, _crit, value} -> {oid, value} end)
  end

  test "clamps TTL hours and derives stable PKIX-safe component IDs" do
    assert CollectorAttestation.clamp_ttl_hours(nil) == 24
    assert CollectorAttestation.clamp_ttl_hours(0) == 1
    assert CollectorAttestation.clamp_ttl_hours(500) == 168
    assert CollectorAttestation.clamp_ttl_hours("48") == 48
    assert CollectorAttestation.clamp_ttl_hours("invalid") == 24

    id1 =
      CollectorAttestation.component_id_for(
        "k8s:monitoring:serviceradar-flow-collector:flow_collector"
      )

    id2 =
      CollectorAttestation.component_id_for(
        "k8s:monitoring:serviceradar-flow-collector:flow_collector"
      )

    id3 =
      CollectorAttestation.component_id_for(
        "k8s:other:serviceradar-flow-collector:flow_collector"
      )

    assert id1 == id2
    refute id1 == id3
    assert id1 =~ ~r/\A[A-Za-z0-9_-]+\z/
    assert byte_size(id1) <= 64
  end

  test "verifies scoped bootstrap tokens in constant time with expiry and collector type checks" do
    raw_token = "synthetic-compose-bootstrap-token-01"
    hashed = :sha256 |> :crypto.hash(raw_token) |> Base.encode16(case: :lower)

    tokens = [
      %{
        "token_sha256" => hashed,
        "collector_type" => "flow_collector",
        "project" => "lab",
        "service" => "flow-collector",
        "expires_at" => DateTime.shift(@now, hour: 1)
      }
    ]

    assert {:ok, %{project: "lab", service: "flow-collector"}} =
             CollectorAttestation.verify_bootstrap_token(raw_token, :flow_collector,
               bootstrap_tokens: tokens,
               now: @now
             )

    assert {:error, :unauthorized_token} =
             CollectorAttestation.verify_bootstrap_token("wrong-token", :flow_collector,
               bootstrap_tokens: tokens,
               now: @now
             )

    assert {:error, :unauthorized_token} =
             CollectorAttestation.verify_bootstrap_token(raw_token, :bmp,
               bootstrap_tokens: tokens,
               now: @now
             )

    assert {:error, :token_expired} =
             CollectorAttestation.verify_bootstrap_token(raw_token, :flow_collector,
               bootstrap_tokens: tokens,
               now: DateTime.shift(@now, hour: 2)
             )
  end

  test "build_active_grants unifies active PKIX grants and legacy JWT credentials while excluding revoked, terminated, or stale entries" do
    active_fp = String.duplicate("a", 64)
    revoked_inst_fp = String.duplicate("b", 64)
    stale_gen_fp = String.duplicate("c", 64)
    revoked_cert_fp = String.duplicate("d", 64)
    blocked_fp = String.duplicate("e", 64)
    terminated_inst_fp = String.duplicate("f", 64)

    packages = [
      %{
        id: "pkg-1",
        collector_type: :flow_collector,
        deployment_mode: :kubernetes,
        user_name: "flow-k8s",
        managed_component: %{
          component_id: "col-flow-1",
          component_type: "flow-collector",
          generation: 2,
          blocked: false
        },
        instances: [
          %{
            instance_id: "pod-1",
            workload_name: "flow-collector-0",
            current_certificate_fingerprint: active_fp,
            status: :connected,
            last_seen_at: @now
          },
          %{
            instance_id: "pod-2",
            workload_name: "flow-collector-1",
            current_certificate_fingerprint: revoked_inst_fp,
            status: :revoked,
            last_seen_at: @now
          },
          %{
            instance_id: "pod-terminated",
            workload_name: "flow-collector-old",
            current_certificate_fingerprint: terminated_inst_fp,
            status: :terminated,
            last_seen_at: DateTime.shift(@now, minute: -15)
          }
        ]
      },
      %{
        id: "pkg-2",
        collector_type: :bmp,
        deployment_mode: :docker_compose,
        user_name: "bmp-compose",
        managed_component: %{
          component_id: "col-bmp-1",
          component_type: "bmp-collector",
          generation: 1,
          blocked: true
        },
        instances: []
      }
    ]

    certs = [
      %{
        fingerprint: active_fp,
        component_id: "col-flow-1",
        instance_id: "pod-1",
        generation: 2,
        not_before: DateTime.shift(@now, minute: -1),
        not_after: DateTime.shift(@now, hour: 1)
      },
      %{
        fingerprint: revoked_inst_fp,
        component_id: "col-flow-1",
        instance_id: "pod-2",
        generation: 2,
        not_before: DateTime.shift(@now, minute: -1),
        not_after: DateTime.shift(@now, hour: 1)
      },
      %{
        fingerprint: stale_gen_fp,
        component_id: "col-flow-1",
        instance_id: "pod-old",
        generation: 1,
        not_before: DateTime.shift(@now, minute: -1),
        not_after: DateTime.shift(@now, hour: 1)
      },
      %{
        fingerprint: revoked_cert_fp,
        component_id: "col-flow-1",
        instance_id: "pod-3",
        generation: 2,
        not_before: DateTime.shift(@now, minute: -1),
        not_after: DateTime.shift(@now, hour: 1)
      },
      %{
        fingerprint: blocked_fp,
        component_id: "col-bmp-1",
        instance_id: "bmp-1",
        generation: 1,
        not_before: DateTime.shift(@now, minute: -1),
        not_after: DateTime.shift(@now, hour: 1)
      },
      %{
        fingerprint: terminated_inst_fp,
        component_id: "col-flow-1",
        instance_id: "pod-terminated",
        generation: 2,
        not_before: DateTime.shift(@now, minute: -1),
        not_after: DateTime.shift(@now, hour: 1)
      }
    ]

    revocations = [
      %{component_id: "col-flow-1", generation: 2, fingerprint: revoked_cert_fp}
    ]

    nats_creds = [
      %{
        id: "cred-1",
        user_name: "legacy-edge-flow",
        user_public_key: "UEXAMPLEKEY1",
        collector_type: :netflow,
        status: :active,
        expires_at: nil
      },
      %{
        id: "cred-2",
        user_name: "revoked-edge-flow",
        user_public_key: "UEXAMPLEKEY2",
        collector_type: :netflow,
        status: :revoked,
        expires_at: nil
      }
    ]

    grants =
      CollectorFleet.build_active_grants(packages, certs, revocations, nats_creds, now: @now)

    assert Enum.map(grants, &{&1.grant_type, &1.id}) == [
             {:certificate, active_fp},
             {:nats_jwt, "cred-1"}
           ]

    [cert_grant, jwt_grant] = grants
    assert cert_grant.collector_id == "pkg-1"
    assert cert_grant.instance_id == "pod-1"
    assert cert_grant.deployment_mode == :kubernetes
    assert "flows.raw.netflow" in cert_grant.subjects
    assert jwt_grant.user_public_key == "UEXAMPLEKEY1"
  end

  test "extract_endpoints_by_app parses LoadBalancer and ClusterIP services and skips metrics/grpc ports" do
    service_list = %{
      "items" => [
        %{
          "metadata" => %{"name" => "serviceradar-log-collector"},
          "spec" => %{
            "type" => "ClusterIP",
            "clusterIP" => "10.96.0.20",
            "selector" => %{"app" => "serviceradar-log-collector"},
            "ports" => [
              %{"name" => "syslog", "port" => 514, "protocol" => "UDP"},
              %{"name" => "otel-grpc", "port" => 4317, "protocol" => "TCP"},
              %{"name" => "grpc", "port" => 50_044, "protocol" => "TCP"}
            ]
          }
        },
        %{
          "metadata" => %{"name" => "serviceradar-log-collector-ext"},
          "spec" => %{
            "type" => "LoadBalancer",
            "clusterIP" => "10.96.0.21",
            "selector" => %{"app" => "serviceradar-log-collector"},
            "ports" => [
              %{"name" => "syslog", "port" => 514, "protocol" => "UDP"}
            ]
          },
          "status" => %{
            "loadBalancer" => %{"ingress" => [%{"ip" => "203.0.113.10"}]}
          }
        },
        %{
          "metadata" => %{"name" => "serviceradar-flow-collector-metrics"},
          "spec" => %{
            "type" => "ClusterIP",
            "clusterIP" => "10.96.0.30",
            "selector" => %{"app" => "serviceradar-flow-collector"},
            "ports" => [
              %{"name" => "metrics", "port" => 50_046, "protocol" => "TCP"}
            ]
          }
        },
        %{
          "metadata" => %{"name" => "serviceradar-bmp-collector"},
          "spec" => %{
            "type" => "LoadBalancer",
            "clusterIP" => "10.96.0.40",
            "selector" => %{"app" => "serviceradar-bmp-collector"},
            "ports" => [
              %{"name" => "bmp", "port" => 11_019, "protocol" => "TCP"},
              %{"name" => "metrics", "port" => 9092, "protocol" => "TCP"}
            ]
          },
          "status" => %{
            "loadBalancer" => %{"ingress" => [%{"ip" => "2001:db8::40"}]}
          }
        }
      ]
    }

    by_app = KubernetesServiceEndpoints.extract_endpoints_by_app(service_list)

    assert by_app["serviceradar-log-collector"] == [
             %{
               address: "203.0.113.10:514",
               ip: "203.0.113.10",
               port: 514,
               protocol: "udp",
               scope: "external",
               service_name: "serviceradar-log-collector-ext"
             },
             %{
               address: "10.96.0.20:514",
               ip: "10.96.0.20",
               port: 514,
               protocol: "udp",
               scope: "cluster",
               service_name: "serviceradar-log-collector"
             },
             %{
               address: "10.96.0.21:514",
               ip: "10.96.0.21",
               port: 514,
               protocol: "udp",
               scope: "cluster",
               service_name: "serviceradar-log-collector-ext"
             },
             %{
               address: "10.96.0.20:4317",
               ip: "10.96.0.20",
               port: 4317,
               protocol: "tcp",
               scope: "cluster",
               service_name: "serviceradar-log-collector"
             }
           ]

    refute Map.has_key?(by_app, "serviceradar-flow-collector")

    assert [
             %{address: "[2001:db8::40]:11019", scope: "external"},
             %{address: "10.96.0.40:11019", scope: "cluster"}
           ] = by_app["serviceradar-bmp-collector"]

    assert KubernetesServiceEndpoints.list_by_app(service_fetcher: fn -> {:error, :forbidden} end) ==
             %{}
  end

  test "resolve_endpoints maps Kubernetes service endpoints and edge host default ports" do
    k8s_endpoints = %{
      "serviceradar-flow-collector" => [
        %{
          address: "203.0.113.20:2055",
          ip: "203.0.113.20",
          port: 2055,
          protocol: "udp",
          scope: "external",
          service_name: "serviceradar-flow-collector"
        }
      ]
    }

    k8s_resolved =
      CollectorFleet.resolve_endpoints(
        %{
          deployment_mode: :kubernetes,
          collector_type: :flow_collector,
          metadata: %{"service_account" => "serviceradar-flow-collector"},
          instances: [
            %{pod_ip: "10.244.0.12", status: :connected},
            %{pod_ip: "10.244.0.99", status: :terminated}
          ]
        },
        k8s_endpoints,
        []
      )

    assert k8s_resolved.ip_addresses == ["203.0.113.20", "10.244.0.12"]
    assert Enum.map(k8s_resolved.endpoints, & &1.address) == ["203.0.113.20:2055"]

    edge_resolved =
      CollectorFleet.resolve_endpoints(
        %{deployment_mode: :edge_host, collector_type: :flowgger, instances: []},
        k8s_endpoints,
        ["198.51.100.25"]
      )

    assert edge_resolved.ip_addresses == ["198.51.100.25"]

    assert edge_resolved.endpoints == [
             %{
               address: "198.51.100.25:514",
               ip: "198.51.100.25",
               port: 514,
               protocol: "udp",
               scope: "host",
               service_name: nil
             }
           ]

    gnmi_resolved =
      CollectorFleet.resolve_endpoints(
        %{deployment_mode: :edge_host, collector_type: :gnmi, instances: []},
        %{},
        ["198.51.100.26"]
      )

    assert gnmi_resolved.ip_addresses == ["198.51.100.26"]

    assert gnmi_resolved.endpoints == [
             %{
               address: "198.51.100.26",
               ip: "198.51.100.26",
               port: nil,
               protocol: nil,
               scope: "host",
               service_name: nil
             }
           ]
  end
end
