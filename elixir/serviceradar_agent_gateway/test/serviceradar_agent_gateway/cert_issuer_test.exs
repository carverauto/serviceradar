defmodule ServiceRadarAgentGateway.CertIssuerTest do
  use ExUnit.Case, async: false

  alias ServiceRadarAgentGateway.AgentCertificateRevocation
  alias ServiceRadarAgentGateway.CertIssuer
  alias ServiceRadarAgentGateway.ComponentIdentityResolver

  test "issues bundles using secure temp staging under the configured parent and cleans up" do
    parent_dir = unique_tmp_dir!("gateway-cert-issuer-test")

    on_exit(fn -> File.rm_rf(parent_dir) end)

    ca_cert = Path.join(parent_dir, "root.pem")
    ca_key = Path.join(parent_dir, "root-key.pem")

    assert :ok = generate_ca_bundle(ca_cert, ca_key)

    assert {:ok, bundle} =
             CertIssuer.issue_agent_bundle(
               "agent-1",
               "default",
               :agent,
               ca_cert_file: ca_cert,
               ca_key_file: ca_key,
               temp_parent_dir: parent_dir
             )

    assert bundle.cn == "agent-1.default.serviceradar"
    assert bundle.validity_days == 90
    assert bundle.validity_days == CertIssuer.default_validity_days()
    assert String.length(bundle.certificate_fingerprint) == 64
    assert bundle.private_key_pem =~ "PRIVATE KEY"
    assert bundle.certificate_pem =~ "CERTIFICATE"

    [{:Certificate, cert_der, _}] = :public_key.pem_decode(bundle.certificate_pem)
    assert {:ok, identity} = ComponentIdentityResolver.resolve_from_cert(cert_der)
    assert DateTime.diff(identity.cert_not_after, identity.cert_not_before, :second) == 90 * 86_400

    leftover_dirs =
      parent_dir
      |> File.ls!()
      |> Enum.filter(fn name -> String.starts_with?(name, "serviceradar-cert-") end)

    assert leftover_dirs == []
  end

  test "issues a distinct add-on identity without changing agent certificate defaults" do
    parent_dir = unique_tmp_dir!("gateway-addon-cert-issuer-test")

    on_exit(fn -> File.rm_rf(parent_dir) end)

    ca_cert = Path.join(parent_dir, "root.pem")
    ca_key = Path.join(parent_dir, "root-key.pem")

    assert :ok = generate_ca_bundle(ca_cert, ca_key)

    assert {:ok, bundle} =
             CertIssuer.issue_agent_bundle(
               "addon-assignment-1",
               "default",
               :addon,
               validity_days: 30,
               ca_cert_file: ca_cert,
               ca_key_file: ca_key,
               temp_parent_dir: parent_dir
             )

    assert bundle.cn == "addon-assignment-1.default.serviceradar"

    assert bundle.spiffe_id ==
             "spiffe://serviceradar.local/addon/default/addon-assignment-1"
  end

  describe "edge-site NATS leaf certificates" do
    setup do
      parent_dir = unique_tmp_dir!("gateway-nats-leaf-cert-test")
      on_exit(fn -> File.rm_rf(parent_dir) end)

      ca_cert = Path.join(parent_dir, "root.pem")
      ca_key = Path.join(parent_dir, "root-key.pem")
      assert :ok = generate_ca_bundle(ca_cert, ca_key)

      %{opts: [ca_cert_file: ca_cert, ca_key_file: ca_key, temp_parent_dir: parent_dir]}
    end

    test "leaf client certificates name the component and carry no URI SAN", %{opts: opts} do
      assert {:ok, bundle} = CertIssuer.issue_agent_bundle("leaf-nyc", "acme", :nats_leaf, opts)

      assert bundle.spiffe_id == nil
      sans = subject_alt_names(bundle.certificate_pem)
      assert sans == [{:dNSName, ~c"leaf-nyc.acme.serviceradar"}]
    end

    test "agent certificates never carry the leaf role URI", %{opts: opts} do
      assert {:ok, bundle} = CertIssuer.issue_agent_bundle("agent-1", "acme", :agent, opts)

      refute {:uniformResourceIdentifier, ~c"spiffe://serviceradar.local/nats-leaf/acme"} in subject_alt_names(
               bundle.certificate_pem
             )
    end

    test "leaf server certificates name localhost and the configured local hosts", %{opts: opts} do
      assert {:ok, bundle} =
               CertIssuer.issue_agent_bundle(
                 "leaf-nyc-server",
                 "acme",
                 :nats_leaf_server,
                 Keyword.put(opts, :server_hosts, ["10.0.1.50", "nats.nyc.example.com"])
               )

      sans = subject_alt_names(bundle.certificate_pem)
      assert {:dNSName, ~c"localhost"} in sans
      assert {:dNSName, ~c"nats.nyc.example.com"} in sans
      assert {:iPAddress, <<127, 0, 0, 1>>} in sans
      assert {:iPAddress, <<10, 0, 1, 50>>} in sans
      refute Enum.any?(sans, &match?({:uniformResourceIdentifier, _}, &1))
    end

    test "rejects a server host that is neither an IP nor a DNS name", %{opts: opts} do
      assert {:error, :invalid_server_host} =
               CertIssuer.issue_agent_bundle(
                 "leaf-nyc-server",
                 "acme",
                 :nats_leaf_server,
                 Keyword.put(opts, :server_hosts, ["bad host\nDNS.9 = evil"])
               )
    end
  end

  test "rejects invalid and over-limit validity days before loading CA files" do
    assert {:error, :invalid_validity_days} =
             CertIssuer.issue_agent_bundle("agent-1", "default", :agent, validity_days: 0)

    assert {:error, {:invalid_certificate_validity_days, 1}} =
             CertIssuer.issue_agent_bundle("agent-1", "default", :agent, validity_days: 1)

    assert {:error, {:invalid_certificate_validity_days, 6}} =
             CertIssuer.issue_agent_bundle("agent-1", "default", :agent, validity_days: 6)

    assert {:error, :invalid_validity_days} =
             CertIssuer.issue_agent_bundle("agent-1", "default", :agent, validity_days: "30")

    assert {:error, :validity_days_exceeds_limit} =
             CertIssuer.issue_agent_bundle(
               "agent-1",
               "default",
               :agent,
               validity_days: CertIssuer.max_validity_days() + 1,
               allow_long_ttl?: true,
               long_ttl_approved_by: %{role: :admin}
             )
  end

  test "allows 1-day test certificate lifetime only when allow_short_test_lifetime is set" do
    parent_dir = unique_tmp_dir!("gateway-cert-issuer-short-test")
    on_exit(fn -> File.rm_rf(parent_dir) end)

    ca_cert = Path.join(parent_dir, "root.pem")
    ca_key = Path.join(parent_dir, "root-key.pem")
    assert :ok = generate_ca_bundle(ca_cert, ca_key)

    assert {:ok, bundle} =
             CertIssuer.issue_agent_bundle(
               "agent-short-test",
               "default",
               :agent,
               validity_days: 1,
               allow_short_test_lifetime: true,
               ca_cert_file: ca_cert,
               ca_key_file: ca_key,
               temp_parent_dir: parent_dir
             )

    assert bundle.validity_days == 1
  end

  test "mints certificates with the deployment default lifetime without long-TTL approval" do
    previous = Application.fetch_env(:serviceradar_core, :agent_cert_validity_days)
    Application.put_env(:serviceradar_core, :agent_cert_validity_days, 180)

    parent_dir = unique_tmp_dir!("gateway-cert-issuer-deployment-default")

    on_exit(fn ->
      File.rm_rf(parent_dir)

      case previous do
        {:ok, days} -> Application.put_env(:serviceradar_core, :agent_cert_validity_days, days)
        :error -> Application.delete_env(:serviceradar_core, :agent_cert_validity_days)
      end
    end)

    ca_cert = Path.join(parent_dir, "root.pem")
    ca_key = Path.join(parent_dir, "root-key.pem")
    assert :ok = generate_ca_bundle(ca_cert, ca_key)

    # web-ng sends the resolved default explicitly; gateway-internal callers omit it.
    for requested <- [[validity_days: 180], []] do
      assert {:ok, bundle} =
               CertIssuer.issue_agent_bundle(
                 "agent-deployment-default",
                 "default",
                 :agent,
                 requested ++
                   [ca_cert_file: ca_cert, ca_key_file: ca_key, temp_parent_dir: parent_dir]
               )

      [{:Certificate, cert_der, _}] = :public_key.pem_decode(bundle.certificate_pem)
      assert {:ok, identity} = ComponentIdentityResolver.resolve_from_cert(cert_der)
      assert DateTime.diff(identity.cert_not_after, identity.cert_not_before, :second) == 180 * 86_400
    end
  end

  test "requires admin approval for certificate TTL above the default" do
    assert {:error, :long_ttl_approval_required} =
             CertIssuer.issue_agent_bundle(
               "agent-1",
               "default",
               :agent,
               validity_days: CertIssuer.default_validity_days() + 1
             )
  end

  test "rejects unsafe certificate identity tokens before loading CA files" do
    assert {:error, :invalid_component_id} =
             CertIssuer.issue_agent_bundle("agent.prod", "default", :agent)

    assert {:error, :invalid_component_id} =
             CertIssuer.issue_agent_bundle(" agent-1", "default", :agent)

    assert {:error, :invalid_partition_id} =
             CertIssuer.issue_agent_bundle("agent-1", "partition/prod", :agent)

    assert {:error, :invalid_partition_id} =
             CertIssuer.issue_agent_bundle("agent-1", "partition\nprod", :agent)
  end

  test "rejects component mismatch before loading CA files" do
    assert {:error, :component_not_authorized} =
             CertIssuer.issue_agent_bundle(
               "agent-b",
               "partition-a",
               :agent,
               authorized_component_id: "agent-a"
             )
  end

  test "rejects partition mismatch before loading CA files" do
    assert {:error, :partition_not_authorized} =
             CertIssuer.issue_agent_bundle(
               "agent-1",
               "partition-b",
               :agent,
               authorized_partition_id: "partition-a"
             )
  end

  test "allows explicit long TTL opt-in" do
    parent_dir = unique_tmp_dir!("gateway-cert-issuer-long-ttl-test")

    on_exit(fn -> File.rm_rf(parent_dir) end)

    ca_cert = Path.join(parent_dir, "root.pem")
    ca_key = Path.join(parent_dir, "root-key.pem")

    assert :ok = generate_ca_bundle(ca_cert, ca_key)

    assert {:ok, bundle} =
             CertIssuer.issue_agent_bundle(
               "agent-1",
               "default",
               :agent,
               ca_cert_file: ca_cert,
               ca_key_file: ca_key,
               temp_parent_dir: parent_dir,
               validity_days: 180,
               long_ttl_approved_by: %{id: "admin-1", role: :admin}
             )

    assert bundle.validity_days == 180
  end

  test "returns the issuance audit for the requesting node, without key or certificate material" do
    parent_dir = unique_tmp_dir!("gateway-cert-issuer-audit-test")

    on_exit(fn -> File.rm_rf(parent_dir) end)

    ca_cert = Path.join(parent_dir, "root.pem")
    ca_key = Path.join(parent_dir, "root-key.pem")
    actor = %{id: "operator-1", email: "operator@example.test"}

    assert :ok = generate_ca_bundle(ca_cert, ca_key)

    assert {:ok, bundle} =
             CertIssuer.issue_agent_bundle(
               "agent-audit",
               "partition-a",
               :agent,
               ca_cert_file: ca_cert,
               ca_key_file: ca_key,
               temp_parent_dir: parent_dir,
               authorized_partition_id: "partition-a",
               audit_actor: actor
             )

    event = Map.new(bundle.issuance_audit)

    assert event.action == :agent_certificate_issue
    assert event.resource_type == "agent_certificate"
    assert event.resource_id == "agent-audit"
    assert event.resource_name == "agent-audit.partition-a.serviceradar"
    assert event.actor == actor
    assert event.severity == :informational

    assert event.details == %{
             authorized_component_id: nil,
             authorized_partition_id: "partition-a",
             certificate_fingerprint: bundle.certificate_fingerprint,
             cn: "agent-audit.partition-a.serviceradar",
             component_id: "agent-audit",
             component_type: :agent,
             granted_partition_id: "partition-a",
             long_ttl_approved_by: nil,
             predecessor_certificate_fingerprint: nil,
             predecessor_certificate_revoked: false,
             predecessor_certificate_serial_number: nil,
             requested_partition_id: "partition-a",
             spiffe_id: "spiffe://serviceradar.local/agent/partition-a/agent-audit",
             validity_days: CertIssuer.default_validity_days()
           }

    refute Map.has_key?(event.details, :private_key_pem)
    refute Map.has_key?(event.details, :certificate_pem)
    refute Map.has_key?(event.details, :bundle_pem)
    refute inspect(event) =~ "PRIVATE KEY"
    refute inspect(event) =~ "CERTIFICATE-----"
  end

  test "revokes predecessor certificate fingerprint and serial after renewal succeeds" do
    ensure_revocation_store!()
    AgentCertificateRevocation.clear()

    parent_dir = unique_tmp_dir!("gateway-cert-issuer-renewal-test")

    on_exit(fn ->
      if Process.whereis(AgentCertificateRevocation), do: AgentCertificateRevocation.clear()
      File.rm_rf(parent_dir)
    end)

    ca_cert = Path.join(parent_dir, "root.pem")
    ca_key = Path.join(parent_dir, "root-key.pem")

    assert :ok = generate_ca_bundle(ca_cert, ca_key)

    predecessor_fingerprint = String.duplicate("a", 64)
    predecessor_serial_number = 12_345

    assert {:ok, _bundle} =
             CertIssuer.issue_agent_bundle(
               "agent-renewal",
               "partition-a",
               :agent,
               ca_cert_file: ca_cert,
               ca_key_file: ca_key,
               temp_parent_dir: parent_dir,
               predecessor_certificate_fingerprint: String.upcase(predecessor_fingerprint),
               predecessor_certificate_serial_number: predecessor_serial_number,
               predecessor_revocation_reason: "renewed by test"
             )

    assert AgentCertificateRevocation.revoked?(%{
             certificate_fingerprint: predecessor_fingerprint,
             serial_number: predecessor_serial_number
           })
  end

  test "issues renewed certificate from a verified ECDSA CSR and returns agent_certificate_renew audit" do
    parent_dir = unique_tmp_dir!("gateway-cert-issuer-csr-test")

    on_exit(fn -> File.rm_rf(parent_dir) end)

    ca_cert = Path.join(parent_dir, "root.pem")
    ca_key = Path.join(parent_dir, "root-key.pem")
    assert :ok = generate_ca_bundle(ca_cert, ca_key)

    csr_der =
      generate_csr_der!(
        ["req", "-new", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes", "-keyout", "/dev/null"],
        "/CN=agent-1.default.serviceradar",
        "URI:spiffe://serviceradar.local/agent/default/agent-1,DNS:agent-1.default.serviceradar"
      )

    assert {:ok, issued} =
             CertIssuer.issue_from_csr(
               csr_der,
               "agent-1",
               "default",
               :agent,
               ca_cert_file: ca_cert,
               ca_key_file: ca_key,
               temp_parent_dir: parent_dir
             )

    assert issued.cn == "agent-1.default.serviceradar"
    assert issued.spiffe_id == "spiffe://serviceradar.local/agent/default/agent-1"
    assert byte_size(issued.certificate_fingerprint) == 64
    assert byte_size(issued.serial_number) > 0
    assert is_integer(issued.serial_number_int) and issued.serial_number_int > 0
    assert issued.not_after_unix > issued.not_before_unix

    sans = subject_alt_names(issued.certificate_pem)

    assert {:uniformResourceIdentifier, ~c"spiffe://serviceradar.local/agent/default/agent-1"} in sans
    assert {:dNSName, ~c"agent-1.default.serviceradar"} in sans

    assert issued.issuance_audit[:action] == :agent_certificate_renew
    assert issued.issuance_audit[:resource_id] == "agent-1"
  end

  test "managed collector CSR signs only approved server names and reports the actual issuer fingerprint" do
    parent_dir = unique_tmp_dir!("managed-collector-csr")
    on_exit(fn -> File.rm_rf(parent_dir) end)
    ca_cert = Path.join(parent_dir, "root.pem")
    ca_key = Path.join(parent_dir, "root-key.pem")
    assert :ok = generate_ca_bundle(ca_cert, ca_key)
    [{:Certificate, issuer_der, _}] = :public_key.pem_decode(File.read!(ca_cert))

    for type <- [:log_collector, :flow_collector, :bmp_collector, :gnmi_collector, :trapd] do
      csr =
        generate_csr_der!(
          ["req", "-new", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes", "-keyout", "/dev/null"],
          "/CN=example-collector.example.serviceradar",
          "DNS:example-collector.example.serviceradar,DNS:collector.example.test"
        )

      options = [
        ca_cert_file: ca_cert,
        ca_key_file: ca_key,
        temp_parent_dir: parent_dir,
        server_hosts: ["collector.example.test"],
        authorized_component_id: "example-collector",
        authorized_partition_id: "example"
      ]

      assert {:ok, issued} = CertIssuer.issue_from_csr(csr, "example-collector", "example", type, options)
      assert issued.issuer_fingerprint == Base.encode16(:crypto.hash(:sha256, issuer_der), case: :lower)

      assert issued.spiffe_id == nil

      assert normalized_sans(issued.certificate_pem) ==
               Enum.sort([
                 {:dns, "collector.example.test"},
                 {:dns, "example-collector.example.serviceradar"}
               ])

      refute Map.has_key?(issued, :private_key_pem)

      extra_uri =
        generate_csr_der!(
          ["req", "-new", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes", "-keyout", "/dev/null"],
          "/CN=example-collector.example.serviceradar",
          "DNS:example-collector.example.serviceradar,URI:spiffe://serviceradar.local/#{type}/example/example-collector"
        )

      assert {:error, :csr_identity_mismatch} =
               CertIssuer.issue_from_csr(extra_uri, "example-collector", "example", type, options)

      assert {:error, :csr_identity_mismatch} =
               CertIssuer.issue_from_csr(
                 csr,
                 "example-collector",
                 "example",
                 type,
                 Keyword.put(options, :server_hosts, ["different.example.test"])
               )
    end
  end

  test "managed collector with a UUID identity signs a bounded CN and the full DNS identity" do
    parent_dir = unique_tmp_dir!("managed-long-collector")
    on_exit(fn -> File.rm_rf(parent_dir) end)
    ca_cert = Path.join(parent_dir, "root.pem")
    ca_key = Path.join(parent_dir, "root-key.pem")
    assert :ok = generate_ca_bundle(ca_cert, ca_key)
    component_id = "collector-11111111-2222-4333-8444-555555555555"
    cn = "972377158e25ac5f5d62010910da01e3fa7ba0a4006793d5cc501c95355b989a"

    csr =
      generate_csr_der!(
        ["req", "-new", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes", "-keyout", "/dev/null"],
        "/CN=#{cn}",
        "DNS:localhost,IP:127.0.0.1"
      )

    options = [
      ca_cert_file: ca_cert,
      ca_key_file: ca_key,
      temp_parent_dir: parent_dir,
      server_hosts: ["localhost", "127.0.0.1"],
      authorized_component_id: component_id,
      authorized_partition_id: "default"
    ]

    assert {:ok, issued} = CertIssuer.issue_from_csr(csr, component_id, "default", :log_collector, options)
    assert issued.cn == cn

    assert normalized_sans(issued.certificate_pem) ==
             Enum.sort([
               {:dns, "collector-11111111-2222-4333-8444-555555555555.default.serviceradar"},
               {:dns, "localhost"},
               {:ip, "127.0.0.1"}
             ])

    assert {:error, :csr_identity_mismatch} =
             CertIssuer.issue_from_csr(
               csr,
               component_id <> "x",
               "default",
               :log_collector,
               Keyword.put(options, :authorized_component_id, component_id <> "x")
             )
  end

  test "managed leaf certificates contain only the issuer extfile names" do
    parent_dir = unique_tmp_dir!("managed-leaf-csr")
    on_exit(fn -> File.rm_rf(parent_dir) end)
    ca_cert = Path.join(parent_dir, "root.pem")
    ca_key = Path.join(parent_dir, "root-key.pem")
    assert :ok = generate_ca_bundle(ca_cert, ca_key)

    upstream =
      generate_csr_der!(
        ["req", "-new", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes", "-keyout", "/dev/null"],
        "/CN=example-leaf.example.serviceradar",
        "DNS:example-leaf.example.serviceradar"
      )

    assert {:ok, client} =
             CertIssuer.issue_from_csr(upstream, "example-leaf", "example", :nats_leaf,
               ca_cert_file: ca_cert,
               ca_key_file: ca_key,
               temp_parent_dir: parent_dir,
               authorized_component_id: "example-leaf",
               authorized_partition_id: "example"
             )

    assert client.spiffe_id == nil

    assert normalized_sans(client.certificate_pem) == [
             {:dns, "example-leaf.example.serviceradar"}
           ]

    server =
      generate_csr_der!(
        ["req", "-new", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes", "-keyout", "/dev/null"],
        "/CN=example-leaf-server.example.serviceradar",
        "DNS:example-leaf-server.example.serviceradar,DNS:leaf.example.test,IP:192.0.2.10"
      )

    assert {:ok, listening} =
             CertIssuer.issue_from_csr(server, "example-leaf-server", "example", :nats_leaf_server,
               ca_cert_file: ca_cert,
               ca_key_file: ca_key,
               temp_parent_dir: parent_dir,
               server_hosts: ["leaf.example.test", "192.0.2.10"],
               authorized_component_id: "example-leaf-server",
               authorized_partition_id: "example"
             )

    assert normalized_sans(listening.certificate_pem) ==
             Enum.sort([
               {:dns, "example-leaf-server.example.serviceradar"},
               {:dns, "leaf.example.test"},
               {:dns, "localhost"},
               {:ip, "127.0.0.1"},
               {:ip, "192.0.2.10"}
             ])
  end

  test "rejects CSR with forged signature or weak key or mismatched CN/SAN" do
    parent_dir = unique_tmp_dir!("gateway-cert-issuer-csr-reject-test")
    on_exit(fn -> File.rm_rf(parent_dir) end)

    ca_cert = Path.join(parent_dir, "root.pem")
    ca_key = Path.join(parent_dir, "root-key.pem")
    assert :ok = generate_ca_bundle(ca_cert, ca_key)

    valid_csr_der =
      generate_csr_der!(
        ["req", "-new", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes", "-keyout", "/dev/null"],
        "/CN=agent-1.default.serviceradar",
        "URI:spiffe://serviceradar.local/agent/default/agent-1,DNS:agent-1.default.serviceradar"
      )

    {:CertificationRequest, info, sig_algo, sig} =
      :public_key.der_decode(:CertificationRequest, valid_csr_der)

    <<first, rest::binary>> = sig
    tampered_sig = <<Bitwise.bxor(first, 0xFF), rest::binary>>

    forged_csr_der =
      :public_key.der_encode(
        :CertificationRequest,
        {:CertificationRequest, info, sig_algo, tampered_sig}
      )

    assert {:error, :invalid_csr_signature} =
             CertIssuer.issue_from_csr(
               forged_csr_der,
               "agent-1",
               "default",
               :agent,
               ca_cert_file: ca_cert,
               ca_key_file: ca_key,
               temp_parent_dir: parent_dir
             )

    weak_csr_der =
      generate_csr_der!(
        ["req", "-new", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:secp256k1", "-nodes", "-keyout", "/dev/null"],
        "/CN=agent-1.default.serviceradar",
        nil
      )

    assert {:error, :weak_public_key} =
             CertIssuer.issue_from_csr(
               weak_csr_der,
               "agent-1",
               "default",
               :agent,
               ca_cert_file: ca_cert,
               ca_key_file: ca_key,
               temp_parent_dir: parent_dir
             )

    mismatched_cn_csr =
      generate_csr_der!(
        ["req", "-new", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes", "-keyout", "/dev/null"],
        "/CN=agent-2.default.serviceradar",
        nil
      )

    assert {:error, :csr_identity_mismatch} =
             CertIssuer.issue_from_csr(
               mismatched_cn_csr,
               "agent-1",
               "default",
               :agent,
               ca_cert_file: ca_cert,
               ca_key_file: ca_key,
               temp_parent_dir: parent_dir
             )

    mismatched_san_csr =
      generate_csr_der!(
        ["req", "-new", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes", "-keyout", "/dev/null"],
        "/CN=agent-1.default.serviceradar",
        "URI:spiffe://serviceradar.local/agent/default/agent-2,DNS:agent-1.default.serviceradar"
      )

    assert {:error, :csr_identity_mismatch} =
             CertIssuer.issue_from_csr(
               mismatched_san_csr,
               "agent-1",
               "default",
               :agent,
               ca_cert_file: ca_cert,
               ca_key_file: ca_key,
               temp_parent_dir: parent_dir
             )
  end

  defp generate_csr_der!(base_args, subj, san) do
    args =
      base_args ++
        ["-subj", subj] ++
        if(is_binary(san), do: ["-addext", "subjectAltName=#{san}"], else: [])

    case System.cmd("openssl", args, stderr_to_stdout: false) do
      {pem, 0} ->
        [{:CertificationRequest, der, :not_encrypted}] = :public_key.pem_decode(pem)
        der

      {output, status} ->
        flunk("openssl CSR generation failed (#{status}): #{output}")
    end
  end

  defp normalized_sans(cert_pem) do
    cert_pem
    |> subject_alt_names()
    |> Enum.map(&normalize_san/1)
    |> Enum.sort()
  end

  defp normalize_san({:dNSName, name}), do: {:dns, to_string(name)}
  defp normalize_san({:uniformResourceIdentifier, uri}), do: {:uri, to_string(uri)}

  defp normalize_san({:iPAddress, <<a, b, c, d>>}), do: {:ip, ip_string({a, b, c, d})}
  defp normalize_san({:iPAddress, {_, _, _, _} = address}), do: {:ip, ip_string(address)}
  defp normalize_san({:iPAddress, {_, _, _, _, _, _, _, _} = address}), do: {:ip, ip_string(address)}

  defp ip_string(address), do: address |> :inet.ntoa() |> to_string()

  defp subject_alt_names(cert_pem) do
    [{:Certificate, der, _}] = :public_key.pem_decode(cert_pem)
    cert = :public_key.pkix_decode_cert(der, :otp)
    {:OTPCertificate, tbs, _, _} = cert
    extensions = elem(tbs, 10)

    Enum.find_value(extensions, [], fn
      {:Extension, {2, 5, 29, 17}, _critical, sans} -> sans
      _ -> nil
    end)
  end

  defp generate_ca_bundle(ca_cert, ca_key) do
    args = [
      "req",
      "-x509",
      "-newkey",
      "rsa:2048",
      "-keyout",
      ca_key,
      "-out",
      ca_cert,
      "-sha256",
      "-days",
      "1",
      "-nodes",
      "-subj",
      "/CN=ServiceRadar Test Root"
    ]

    case System.cmd("openssl", args, stderr_to_stdout: true) do
      {_output, 0} -> :ok
      {output, status} -> flunk("openssl test CA generation failed (#{status}): #{output}")
    end
  end

  defp unique_tmp_dir!(prefix) do
    dir =
      Path.join(
        System.tmp_dir!(),
        "#{prefix}-" <> (8 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false))
      )

    File.mkdir_p!(dir)
    dir
  end

  defp ensure_revocation_store! do
    if Process.whereis(AgentCertificateRevocation) do
      :ok
    else
      start_supervised!(AgentCertificateRevocation)
    end
  end
end
