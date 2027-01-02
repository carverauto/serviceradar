defmodule ServiceRadar.Edge.CollectorEnrollmentDbTest do
  @moduledoc """
  Database integration coverage for unified collector enrollment, per-instance
  revocation, collector-wide revocation with generation fencing, renewal, and
  broker-observed connectivity reconciliation.
  """

  use ServiceRadar.DataCase, async: true

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Edge.CollectorAttestation
  alias ServiceRadar.Edge.CollectorFleet
  alias ServiceRadar.Edge.CollectorInstance
  alias ServiceRadar.Edge.CollectorPackage
  alias ServiceRadar.Edge.ManagedComponent

  @moduletag :integration

  setup do
    dir =
      Path.join(
        System.tmp_dir!(),
        "sr-collector-db-test-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)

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
        "/CN=Example Test DB CA/O=ServiceRadar",
        "-days",
        "30",
        "-out",
        ca_cert_path
      ])

    ns = "test-#{System.unique_integer([:positive])}"
    sa = "serviceradar-bmp-collector"

    policy = %{
      "audience" => "serviceradar-collector-enrollment",
      "bindings" => [
        %{
          "namespace" => ns,
          "service_account" => sa,
          "collector_type" => "bmp"
        }
      ]
    }

    review_client = fn _token, _aud, _opts ->
      {:ok,
       %{
         "status" => %{
           "authenticated" => true,
           "audiences" => ["serviceradar-collector-enrollment"],
           "user" => %{"username" => "system:serviceaccount:#{ns}:#{sa}"}
         }
       }}
    end

    %{
      dir: dir,
      ns: ns,
      sa: sa,
      actor: SystemActor.system(:collector_enrollment_db_test),
      enroll_opts: [
        policy: policy,
        token_review_client: review_client,
        ca_cert_file: ca_cert_path,
        ca_key_file: ca_key_path
      ]
    }
  end

  defp make_csr(dir, label) do
    key_path = Path.join(dir, "#{label}.key")
    csr_path = Path.join(dir, "#{label}.csr")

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

    File.read!(csr_path)
  end

  defp cert_fingerprint(cert_pem) do
    [{:Certificate, der, :not_encrypted}] = :public_key.pem_decode(cert_pem)
    :sha256 |> :crypto.hash(der) |> Base.encode16(case: :lower)
  end

  test "full attested lifecycle: multi-replica enroll, renewal, single-instance revoke, collector revoke, re-enroll",
       ctx do
    try do
      run_lifecycle_assertions(ctx)
    after
      File.rm_rf!(ctx.dir)
    end
  end

  defp run_lifecycle_assertions(ctx) do
    # Unmapped collector type rejected without creating rows
    assert {:error, :unauthorized_service_account} =
             CollectorAttestation.enroll_attested(
               %{
                 "mode" => "kubernetes",
                 "collector_type" => "flow_collector",
                 "token" => "test-jwt",
                 "csr_pem" => make_csr(ctx.dir, "bad"),
                 "instance_id" => "pod-bad",
                 "workload_name" => "bad-0"
               },
               ctx.enroll_opts
             )

    # Enroll two replicas under one logical collector
    {:ok, r1} =
      CollectorAttestation.enroll_attested(
        %{
          "mode" => "kubernetes",
          "collector_type" => "bmp",
          "token" => "test-jwt-1",
          "csr_pem" => make_csr(ctx.dir, "pod1"),
          "instance_id" => "pod-uid-1",
          "workload_name" => "bmp-collector-0",
          "namespace" => ctx.ns,
          "node_name" => "node-a",
          "pod_ip" => "10.244.0.10",
          "host_ip" => "198.51.100.10"
        },
        ctx.enroll_opts
      )

    {:ok, r2} =
      CollectorAttestation.enroll_attested(
        %{
          "mode" => "kubernetes",
          "collector_type" => "bmp",
          "token" => "test-jwt-2",
          "csr_pem" => make_csr(ctx.dir, "pod2"),
          "instance_id" => "pod-uid-2",
          "workload_name" => "bmp-collector-1",
          "namespace" => ctx.ns,
          "node_name" => "node-b",
          "pod_ip" => "not-an-ip",
          "host_ip" => "198.51.100.11"
        },
        ctx.enroll_opts
      )

    assert r1.collector_id == r2.collector_id
    assert r1.component_id == r2.component_id
    assert r1.generation == 1

    fp1 = cert_fingerprint(r1.certificate_pem)
    fp2 = cert_fingerprint(r2.certificate_pem)
    refute fp1 == fp2

    # Broker observation marks both connected
    now = DateTime.utc_now()

    assert {:ok, %{connected: 2, stale: 0}} =
             CollectorFleet.reconcile_observed_fingerprints([fp1, fp2],
               complete_scan?: true,
               now: now
             )

    assert {:ok, [summary]} =
             CollectorFleet.list_collectors(
               %{deployment_mode: :kubernetes, collector_type: :bmp},
               actor: ctx.actor
             )

    assert summary.id == r1.collector_id
    assert summary.deployment_status == "installed"
    assert summary.instance_count == 2
    assert summary.connected_instance_count == 2
    assert "10.244.0.10" in summary.ip_addresses

    # Verify CollectorDeploymentStatus for docker_compose with a managed component and no operation
    compose_pkg =
      CollectorPackage
      |> Ash.Changeset.for_create(
        :create_attested,
        %{
          collector_type: :bmp,
          site: ctx.ns,
          hostname: "bmp-compose",
          deployment_mode: :docker_compose,
          attestation_mode: :bootstrap_token,
          workload_identity: "compose:#{ctx.ns}:bmp-compose"
        },
        actor: ctx.actor
      )
      |> Ash.create!(actor: ctx.actor)

    compose_comp =
      ManagedComponent
      |> Ash.Changeset.for_create(
        :enroll,
        %{
          component_id: "col-compose-#{ctx.ns}",
          component_type: "bmp-collector",
          partition_id: ctx.ns,
          collector_id: compose_pkg.id,
          attestation_mode: :bootstrap_token
        },
        actor: ctx.actor
      )
      |> Ash.create!(actor: ctx.actor)

    assert Ash.get!(CollectorPackage, compose_pkg.id,
             actor: ctx.actor,
             load: :deployment_status
           ).deployment_status == "installed"

    compose_comp
    |> Ash.Changeset.for_update(:block, %{}, actor: ctx.actor)
    |> Ash.update!(actor: ctx.actor)

    assert Ash.get!(CollectorPackage, compose_pkg.id,
             actor: ctx.actor,
             load: :deployment_status
           ).deployment_status == "revoked"

    # Verify stale and expired rolled-out instances are reaped to :terminated
    # while a freshly enrolled instance remains :enrolling
    old_seen = DateTime.shift(now, second: -700)
    stale_fp = :sha256 |> :crypto.hash("synthetic-stale-#{ctx.ns}") |> Base.encode16(case: :lower)

    expired_fp =
      :sha256 |> :crypto.hash("synthetic-expired-#{ctx.ns}") |> Base.encode16(case: :lower)

    fresh_fp = :sha256 |> :crypto.hash("synthetic-fresh-#{ctx.ns}") |> Base.encode16(case: :lower)

    stale_inst =
      CollectorInstance
      |> Ash.Changeset.for_create(
        :enroll,
        %{
          collector_package_id: r1.collector_id,
          component_id: r1.component_id,
          instance_id: "pod-uid-stale",
          workload_name: "bmp-collector-stale",
          namespace: ctx.ns,
          pod_ip: "10.244.0.98",
          generation: 1,
          current_certificate_fingerprint: stale_fp,
          certificate_expires_at: DateTime.shift(now, hour: 1),
          last_enrolled_at: old_seen
        },
        actor: ctx.actor
      )
      |> Ash.create!(actor: ctx.actor)
      |> Ash.Changeset.for_update(:mark_connected, %{last_seen_at: old_seen}, actor: ctx.actor)
      |> Ash.update!(actor: ctx.actor)

    expired_inst =
      CollectorInstance
      |> Ash.Changeset.for_create(
        :enroll,
        %{
          collector_package_id: r1.collector_id,
          component_id: r1.component_id,
          instance_id: "pod-uid-expired",
          workload_name: "bmp-collector-expired",
          namespace: ctx.ns,
          pod_ip: "10.244.0.97",
          generation: 1,
          current_certificate_fingerprint: expired_fp,
          certificate_expires_at: DateTime.shift(now, second: -10),
          last_enrolled_at: now
        },
        actor: ctx.actor
      )
      |> Ash.create!(actor: ctx.actor)

    fresh_inst =
      CollectorInstance
      |> Ash.Changeset.for_create(
        :enroll,
        %{
          collector_package_id: r1.collector_id,
          component_id: r1.component_id,
          instance_id: "pod-uid-fresh",
          workload_name: "bmp-collector-fresh",
          namespace: ctx.ns,
          generation: 1,
          current_certificate_fingerprint: fresh_fp,
          certificate_expires_at: DateTime.shift(now, hour: 1),
          last_enrolled_at: now
        },
        actor: ctx.actor
      )
      |> Ash.create!(actor: ctx.actor)

    assert {:ok, %{connected: 2, stale: 1, terminated: 2}} =
             CollectorFleet.reconcile_observed_fingerprints([fp1, fp2],
               complete_scan?: true,
               now: now
             )

    assert Ash.get!(CollectorInstance, stale_inst.id, actor: ctx.actor).status == :terminated
    assert Ash.get!(CollectorInstance, expired_inst.id, actor: ctx.actor).status == :terminated
    assert Ash.get!(CollectorInstance, fresh_inst.id, actor: ctx.actor).status == :enrolling

    assert {:ok, [after_reap]} =
             CollectorFleet.list_collectors(
               %{deployment_mode: :kubernetes, collector_type: :bmp},
               actor: ctx.actor
             )

    assert after_reap.instance_count == 3
    assert after_reap.connected_instance_count == 2
    refute "10.244.0.98" in after_reap.ip_addresses
    refute "10.244.0.97" in after_reap.ip_addresses

    # Clean up temporary fresh instance so subsequent assertions keep their counts intact
    fresh_inst
    |> Ash.Changeset.for_update(:terminate, %{}, actor: ctx.actor)
    |> Ash.update!(actor: ctx.actor)

    assert {:ok, instances} = CollectorFleet.list_instances(r1.collector_id, actor: ctx.actor)
    inst_by_id = Map.new(instances, &{&1.instance_id, &1})
    assert inst_by_id["pod-uid-1"].pod_ip == "10.244.0.10"
    assert inst_by_id["pod-uid-1"].host_ip == "198.51.100.10"
    assert inst_by_id["pod-uid-2"].pod_ip == nil
    assert inst_by_id["pod-uid-2"].host_ip == "198.51.100.11"

    # Renewal succeeds for active instance in the same generation
    {:ok, renewed} =
      CollectorAttestation.renew_instance(
        %{"csr_pem" => make_csr(ctx.dir, "pod1-renew")},
        fp1,
        ctx.enroll_opts
      )

    assert renewed.generation == 1
    fp1_next = cert_fingerprint(renewed.certificate_pem)
    refute fp1_next == fp1

    # Single-instance revoke leaves parent and sibling intact
    assert {:ok, %{status: :revoked, revoked_fingerprint: ^fp1_next}} =
             CollectorFleet.revoke_instance(r1.collector_id, "pod-uid-1", "compromised",
               actor: ctx.actor
             )

    assert {:error, :certificate_revoked} =
             CollectorAttestation.renew_instance(
               %{"csr_pem" => make_csr(ctx.dir, "pod1-blocked")},
               fp1_next,
               ctx.enroll_opts
             )

    assert {:error, :instance_revoked} =
             CollectorAttestation.enroll_attested(
               %{
                 "mode" => "kubernetes",
                 "collector_type" => "bmp",
                 "token" => "test-jwt-1",
                 "csr_pem" => make_csr(ctx.dir, "pod1-re"),
                 "instance_id" => "pod-uid-1",
                 "workload_name" => "bmp-collector-0"
               },
               ctx.enroll_opts
             )

    # Sibling still renews
    assert {:ok, %{generation: 1}} =
             CollectorAttestation.renew_instance(
               %{"csr_pem" => make_csr(ctx.dir, "pod2-renew")},
               fp2,
               ctx.enroll_opts
             )

    # Collector-wide revoke blocks new pods even with valid TokenReview
    assert {:ok, %{status: :revoked}} =
             CollectorFleet.revoke_collector(r1.collector_id, "kill switch", actor: ctx.actor)

    assert Ash.get!(CollectorPackage, r1.collector_id,
             actor: ctx.actor,
             load: :deployment_status
           ).deployment_status == "revoked"

    assert {:error, :collector_revoked} =
             CollectorAttestation.enroll_attested(
               %{
                 "mode" => "kubernetes",
                 "collector_type" => "bmp",
                 "token" => "test-jwt-3",
                 "csr_pem" => make_csr(ctx.dir, "pod3-blocked"),
                 "instance_id" => "pod-uid-3",
                 "workload_name" => "bmp-collector-2"
               },
               ctx.enroll_opts
             )

    # Re-enroll advances generation; old gen-1 cert stays rejected while new pod enrolls in gen-2
    assert {:ok, %{generation: 2, status: :installed}} =
             CollectorFleet.reenroll_collector(r1.collector_id, actor: ctx.actor)

    assert {:error, :stale_generation} =
             CollectorAttestation.renew_instance(
               %{"csr_pem" => make_csr(ctx.dir, "pod2-stale")},
               fp2,
               ctx.enroll_opts
             )

    assert {:ok, r3} =
             CollectorAttestation.enroll_attested(
               %{
                 "mode" => "kubernetes",
                 "collector_type" => "bmp",
                 "token" => "test-jwt-3",
                 "csr_pem" => make_csr(ctx.dir, "pod3-gen2"),
                 "instance_id" => "pod-uid-3",
                 "workload_name" => "bmp-collector-2"
               },
               ctx.enroll_opts
             )

    assert r3.generation == 2

    assert {:ok, grants} = CollectorFleet.list_active_grants(actor: ctx.actor)
    fp3 = cert_fingerprint(r3.certificate_pem)
    assert Enum.any?(grants, &(&1.grant_type == :certificate and &1.fingerprint == fp3))
  end
end
