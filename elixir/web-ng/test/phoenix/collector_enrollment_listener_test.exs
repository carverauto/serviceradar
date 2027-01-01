defmodule ServiceRadarWebNGWeb.CollectorEnrollmentListenerTest do
  use ExUnit.Case, async: false

  alias ServiceRadarWebNG.CollectorEnrollmentListener

  @moduletag :db_free
  @moduletag :tmp_dir

  defmodule FakeAttestation do
    @moduledoc false

    def enroll_attested(params, _opts) do
      {:ok,
       %{
         collector_id: "00000000-0000-0000-0000-000000000201",
         component_id: "col-k8s-demo-log-collector-12345678",
         instance_id: params["instance_id"] || "pod-uid-example-01",
         generation: 1,
         certificate_pem: "-----BEGIN CERTIFICATE-----\nEXAMPLE\n-----END CERTIFICATE-----\n",
         ca_chain_pem: "-----BEGIN CERTIFICATE-----\nEXAMPLECA\n-----END CERTIFICATE-----\n",
         expires_at: ~U[2027-01-02 12:00:00Z]
       }}
    end

    def renew_instance(params, fingerprint, _opts) do
      {:ok,
       %{
         certificate_pem: "-----BEGIN CERTIFICATE-----\nRENEWED\n-----END CERTIFICATE-----\n",
         ca_chain_pem: "-----BEGIN CERTIFICATE-----\nEXAMPLECA\n-----END CERTIFICATE-----\n",
         expires_at: ~U[2027-01-03 12:00:00Z],
         generation: 2,
         echoed_fingerprint: fingerprint,
         echoed_instance_id: params["instance_id"]
       }}
    end
  end

  defmodule RecordingAttestation do
    @moduledoc false

    def enroll_attested(params, opts), do: FakeAttestation.enroll_attested(params, opts)

    def renew_instance(params, fingerprint, opts) do
      if pid = Application.get_env(:serviceradar_web_ng, :collector_enrollment_test_pid) do
        send(pid, {:renew_called, params, fingerprint})
      end

      FakeAttestation.renew_instance(params, fingerprint, opts)
    end
  end

  setup %{tmp_dir: dir} do
    {:ok, _} = Application.ensure_all_started(:ssl)
    {:ok, _} = Application.ensure_all_started(:req)

    san = {:Extension, {2, 5, 29, 17}, false, [dNSName: ~c"localhost"]}
    algorithm = [digest: :sha256, key: {:namedCurve, :secp256r1}]

    %{server_config: server, client_config: client} =
      :public_key.pkix_test_data(%{
        server_chain: %{
          root: algorithm,
          intermediates: [],
          peer: algorithm ++ [extensions: [san]]
        },
        client_chain: %{root: algorithm, intermediates: [], peer: algorithm}
      })

    cert_file = Path.join(dir, "server.pem")
    key_file = Path.join(dir, "server-key.pem")
    ca_file = Path.join(dir, "ca.pem")
    {key_type, key_der} = server[:key]

    File.write!(cert_file, :public_key.pem_encode([{:Certificate, server[:cert], :not_encrypted}]))
    File.write!(key_file, :public_key.pem_encode([{key_type, key_der, :not_encrypted}]))
    File.write!(ca_file, :public_key.pem_encode(Enum.map(server[:cacerts], &{:Certificate, &1, :not_encrypted})))

    spec =
      Supervisor.child_spec(
        CollectorEnrollmentListener.child_spec(
          port: 0,
          cert_file: cert_file,
          key_file: key_file,
          ca_file: ca_file
        ),
        id: make_ref()
      )

    pid = start_supervised!(spec)
    {:ok, {_address, port}} = ThousandIsland.listener_info(pid)

    previous_mod = Application.get_env(:serviceradar_web_ng, :collector_attestation_module)
    previous_pid = Application.get_env(:serviceradar_web_ng, :collector_enrollment_test_pid)
    Application.put_env(:serviceradar_web_ng, :collector_attestation_module, RecordingAttestation)
    Application.put_env(:serviceradar_web_ng, :collector_enrollment_test_pid, self())

    on_exit(fn ->
      restore_env(:collector_attestation_module, previous_mod)
      restore_env(:collector_enrollment_test_pid, previous_pid)
    end)

    client_without_cert = [
      cacerts: client[:cacerts],
      verify: :verify_peer,
      server_name_indication: ~c"localhost"
    ]

    client_with_cert = client ++ [verify: :verify_peer, server_name_indication: ~c"localhost"]
    client_cert_fp = :sha256 |> :crypto.hash(client[:cert]) |> Base.encode16(case: :lower)

    %{
      port: port,
      client_without_cert: client_without_cert,
      client_with_cert: client_with_cert,
      client_cert_fp: client_cert_fp
    }
  end

  test "accepts HTTPS enrollment without a client certificate", ctx do
    assert {:ok, %Req.Response{status: 201, body: body}} =
             Req.post("https://localhost:#{ctx.port}/api/collectors/enroll/attested",
               json: %{
                 "mode" => "kubernetes",
                 "collector_type" => "log_collector",
                 "instance_id" => "pod-uid-https-01",
                 "workload_name" => "log-collector-0",
                 "token" => "synthetic-sa-jwt",
                 "csr_pem" => "synthetic-csr"
               },
               retry: false,
               connect_options: [transport_opts: ctx.client_without_cert]
             )

    assert body["collector_id"] == "00000000-0000-0000-0000-000000000201"
    assert body["instance_id"] == "pod-uid-https-01"
  end

  test "rejects renewal without a client certificate with 401 client_certificate_required", ctx do
    assert {:ok, %Req.Response{status: 401, body: %{"error" => "client_certificate_required"}}} =
             Req.post("https://localhost:#{ctx.port}/api/collectors/renew",
               json: %{"csr_pem" => "synthetic-csr"},
               retry: false,
               connect_options: [transport_opts: ctx.client_without_cert]
             )

    refute_received {:renew_called, _, _}
  end

  test "delivers verified mTLS peer certificate SHA-256 fingerprint on renewal", ctx do
    assert {:ok, %Req.Response{status: 200, body: %{"generation" => 2}}} =
             Req.post("https://localhost:#{ctx.port}/api/collectors/renew",
               json: %{"csr_pem" => "synthetic-csr", "instance_id" => "pod-uid-mtls-01"},
               retry: false,
               connect_options: [transport_opts: ctx.client_with_cert]
             )

    expected_fp = ctx.client_cert_fp
    assert_received {:renew_called, %{"instance_id" => "pod-uid-mtls-01"}, ^expected_fp}
  end

  test "serves health check and returns 404 JSON for unrelated paths", ctx do
    assert {:ok, %Req.Response{status: 200, body: "ok"}} =
             Req.get("https://localhost:#{ctx.port}/health",
               retry: false,
               connect_options: [transport_opts: ctx.client_without_cert]
             )

    assert {:ok, %Req.Response{status: 404, body: %{"error" => "not_found"}}} =
             Req.get("https://localhost:#{ctx.port}/api/admin/collectors",
               retry: false,
               connect_options: [transport_opts: ctx.client_without_cert]
             )
  end

  defp restore_env(key, nil), do: Application.delete_env(:serviceradar_web_ng, key)
  defp restore_env(key, val), do: Application.put_env(:serviceradar_web_ng, key, val)
end
