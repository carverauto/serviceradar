defmodule ServiceRadarWebNGWeb.Api.CollectorEnrollmentControllerTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Plug.Conn

  @endpoint ServiceRadarWebNGWeb.Endpoint

  @moduletag :db_free

  defmodule FakeAttestation do
    @moduledoc false

    def enroll_attested(params, _opts) do
      if handler = Process.get(:collector_enroll_handler) do
        handler.(params)
      else
        {:ok,
         %{
           collector_id: "00000000-0000-0000-0000-000000000101",
           component_id: "col-k8s-demo-log-collector-abcd1234",
           instance_id: params["instance_id"] || "pod-uid-example-01",
           generation: 1,
           certificate_pem: "-----BEGIN CERTIFICATE-----\nEXAMPLE\n-----END CERTIFICATE-----\n",
           ca_chain_pem: "-----BEGIN CERTIFICATE-----\nEXAMPLECA\n-----END CERTIFICATE-----\n",
           expires_at: ~U[2026-12-30 12:00:00Z]
         }}
      end
    end

    def renew_instance(params, fingerprint, _opts) do
      if handler = Process.get(:collector_renew_handler) do
        handler.(params, fingerprint)
      else
        {:ok,
         %{
           certificate_pem: "-----BEGIN CERTIFICATE-----\nRENEWED\n-----END CERTIFICATE-----\n",
           ca_chain_pem: "-----BEGIN CERTIFICATE-----\nEXAMPLECA\n-----END CERTIFICATE-----\n",
           expires_at: ~U[2026-12-31 12:00:00Z],
           generation: 2
         }}
      end
    end
  end

  setup do
    previous_mod = Application.get_env(:serviceradar_web_ng, :collector_attestation_module)
    Application.put_env(:serviceradar_web_ng, :collector_attestation_module, FakeAttestation)

    on_exit(fn ->
      Process.delete(:collector_enroll_handler)
      Process.delete(:collector_renew_handler)

      if previous_mod do
        Application.put_env(:serviceradar_web_ng, :collector_attestation_module, previous_mod)
      else
        Application.delete_env(:serviceradar_web_ng, :collector_attestation_module)
      end
    end)

    :ok
  end

  describe "POST /api/collectors/enroll/attested" do
    test "returns 201 with enrollment contract payload and no-store header" do
      conn =
        build_conn()
        |> put_req_header("content-type", "application/json")
        |> post("/api/collectors/enroll/attested", %{
          "mode" => "kubernetes",
          "collector_type" => "log_collector",
          "instance_id" => "pod-uid-synthetic-01",
          "workload_name" => "log-collector-0",
          "token" => "synthetic-sa-jwt",
          "csr_pem" => "-----BEGIN CERTIFICATE REQUEST-----\nSYNTH\n-----END CERTIFICATE REQUEST-----\n"
        })

      assert get_resp_header(conn, "cache-control") == ["private, no-store"]

      assert %{
               "collector_id" => "00000000-0000-0000-0000-000000000101",
               "component_id" => "col-k8s-demo-log-collector-abcd1234",
               "instance_id" => "pod-uid-synthetic-01",
               "generation" => 1,
               "certificate_pem" => cert_pem,
               "ca_chain_pem" => ca_pem,
               "expires_at" => "2026-12-30T12:00:00Z"
             } = json_response(conn, 201)

      assert cert_pem =~ "BEGIN CERTIFICATE"
      assert ca_pem =~ "BEGIN CERTIFICATE"
    end

    test "maps attestation errors to the contracted HTTP statuses" do
      cases = [
        {:collector_revoked, 403},
        {:instance_revoked, 403},
        {:unauthorized_service_account, 403},
        {:unauthorized_token, 403},
        {:unauthenticated, 401},
        {:invalid_token, 401},
        {:token_expired, 401},
        {:policy_unavailable, 503},
        {:token_review_unavailable, 503},
        {:ca_not_available, 503},
        {:invalid_csr, 400},
        {:invalid_csr_signature, 400},
        {:private_key, 400},
        {:weak_public_key, 400},
        {:unsupported_collector_type, 400},
        {:missing_required_fields, 400},
        {:stale_generation, 409}
      ]

      for {reason, expected_status} <- cases do
        Process.put(:collector_enroll_handler, fn _params -> {:error, reason} end)

        conn =
          build_conn()
          |> put_req_header("content-type", "application/json")
          |> post("/api/collectors/enroll/attested", %{"mode" => "kubernetes"})

        assert json_response(conn, expected_status) == %{"error" => Atom.to_string(reason)}
      end
    end
  end

  describe "POST /api/collectors/renew" do
    test "returns 401 when no TLS peer client certificate is presented, ignoring headers" do
      conn =
        build_conn()
        |> put_req_header("content-type", "application/json")
        |> put_req_header("x-client-cert-fingerprint", String.duplicate("a", 64))
        |> put_req_header("x-ssl-client-cert", "synthetic-der")
        |> post("/api/collectors/renew", %{"csr_pem" => "csr"})

      assert json_response(conn, 401) == %{"error" => "client_certificate_required"}
    end

    test "hashes the presented peer certificate DER and returns 200 on success" do
      fake_der = "synthetic-client-cert-der-bytes"
      expected_fp = :sha256 |> :crypto.hash(fake_der) |> Base.encode16(case: :lower)

      Process.put(:collector_renew_handler, fn _params, fp ->
        assert fp == expected_fp

        {:ok,
         %{
           certificate_pem: "-----BEGIN CERTIFICATE-----\nRENEWED\n-----END CERTIFICATE-----\n",
           ca_chain_pem: "-----BEGIN CERTIFICATE-----\nEXAMPLECA\n-----END CERTIFICATE-----\n",
           expires_at: ~U[2026-12-31 12:00:00Z],
           generation: 2
         }}
      end)

      conn =
        build_conn()
        |> put_private(:peer_ssl_cert, fake_der)
        |> put_req_header("content-type", "application/json")
        |> post("/api/collectors/renew", %{"csr_pem" => "csr"})

      assert get_resp_header(conn, "cache-control") == ["private, no-store"]

      assert %{
               "certificate_pem" => _,
               "ca_chain_pem" => _,
               "expires_at" => "2026-12-31T12:00:00Z",
               "generation" => 2
             } = json_response(conn, 200)
    end

    test "returns 403 for revoked or stale-generation certificates" do
      for reason <- [:collector_revoked, :instance_revoked, :certificate_revoked, :stale_generation] do
        Process.put(:collector_renew_handler, fn _params, _fp -> {:error, reason} end)

        conn =
          build_conn()
          |> put_private(:peer_ssl_cert, "synthetic-der")
          |> put_req_header("content-type", "application/json")
          |> post("/api/collectors/renew", %{"csr_pem" => "csr"})

        assert json_response(conn, 403) == %{"error" => Atom.to_string(reason)}
      end
    end
  end
end
