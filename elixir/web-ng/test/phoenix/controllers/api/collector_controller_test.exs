defmodule ServiceRadarWebNGWeb.Api.CollectorControllerTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false

  import ServiceRadarWebNG.AshTestHelpers, only: [system_actor: 0]

  alias ServiceRadar.Edge.CollectorInstance
  alias ServiceRadar.Edge.CollectorPackage
  alias ServiceRadar.Edge.ComponentCertificate
  alias ServiceRadar.Edge.ManagedComponent
  alias ServiceRadar.Edge.NatsCredential
  alias ServiceRadarWebNG.Auth.Guardian
  alias ServiceRadarWebNG.CollectorBundleHelpers
  alias ServiceRadarWebNG.Edge.EnrollmentToken

  @moduletag :web_ng_shared_fixture_db

  setup do
    seed = :crypto.strong_rand_bytes(32)
    {public_key, _} = :crypto.generate_key(:eddsa, :ed25519, seed)
    prior_private = Application.get_env(:serviceradar_web_ng, :onboarding_token_private_key)
    prior_public = Application.get_env(:serviceradar_web_ng, :onboarding_token_public_key)

    Application.put_env(:serviceradar_web_ng, :onboarding_token_private_key, Base.encode64(seed))
    Application.put_env(:serviceradar_web_ng, :onboarding_token_public_key, Base.encode64(public_key))

    on_exit(fn ->
      Application.put_env(:serviceradar_web_ng, :onboarding_token_private_key, prior_private)
      Application.put_env(:serviceradar_web_ng, :onboarding_token_public_key, prior_public)
    end)

    :ok
  end

  defmodule BrokenCollectorBundleGenerator do
    @moduledoc false
    def bundle_files(_, _, _, _), do: {:error, %{secret: "collector-bundle-secret"}}

    def create_tarball(_package, _creds, _tls_key, _opts \\ []), do: {:error, %{secret: "collector-bundle-secret"}}
  end

  test "GET /api/admin/collectors lists the caller's matching collector", %{conn: conn} do
    {package, _token} = create_ready_collector_package(:trapd)

    {:ok, token, _claims} =
      Guardian.create_access_token(ServiceRadarWebNG.AshTestHelpers.admin_user_fixture())

    rows =
      conn
      |> put_req_header("authorization", "Bearer #{token}")
      |> get(~p"/api/admin/collectors", %{"collector_type" => "trapd", "status" => "ready", "limit" => "10000"})
      |> json_response(200)

    assert Enum.any?(rows, &(&1["id"] == package.id))
    assert Enum.all?(rows, &(&1["collector_type"] == "trapd" && &1["status"] == "ready"))
  end

  describe "unified collector fleet endpoints" do
    test "lists by deployment_mode, inspects instances and grants, revokes one instance, revokes and reenrolls collector",
         %{conn: conn} do
      {k8s_pkg, component, inst_a, inst_b, fp_a} = create_attested_k8s_collector(:bmp)
      {edge_pkg, _token} = create_ready_collector_package(:trapd)

      {:ok, admin_token, _claims} =
        Guardian.create_access_token(ServiceRadarWebNG.AshTestHelpers.admin_user_fixture())

      auth_conn = put_req_header(conn, "authorization", "Bearer #{admin_token}")

      k8s_rows =
        auth_conn
        |> get(~p"/api/admin/collectors", %{"deployment_mode" => "kubernetes"})
        |> json_response(200)

      assert Enum.any?(k8s_rows, fn row ->
               row["id"] == k8s_pkg.id &&
                 row["deployment_mode"] == "kubernetes" &&
                 row["attestation_mode"] == "kubernetes_sa" &&
                 row["component_id"] == component.component_id &&
                 row["instance_count"] == 2 &&
                 row["connected_instance_count"] == 2 &&
                 row["certificate_status"] == "active" &&
                 is_list(row["ip_addresses"]) &&
                 is_list(row["endpoints"]) &&
                 "10.244.1.10" in row["ip_addresses"]
             end)

      refute Enum.any?(k8s_rows, &(&1["id"] == edge_pkg.id))

      detail =
        auth_conn
        |> get(~p"/api/admin/collectors/#{k8s_pkg.id}")
        |> json_response(200)

      assert detail["id"] == k8s_pkg.id
      assert length(detail["instances"]) == 2
      assert "10.244.1.10" in detail["ip_addresses"]
      assert is_list(detail["endpoints"])

      instances =
        auth_conn
        |> get(~p"/api/admin/collectors/#{k8s_pkg.id}/instances")
        |> json_response(200)

      assert instances |> Enum.map(& &1["instance_id"]) |> Enum.sort() ==
               Enum.sort([inst_a.instance_id, inst_b.instance_id])

      assert Enum.all?(instances, &(&1["pod_ip"] == "10.244.1.10" && &1["host_ip"] == "198.51.100.10"))

      grants =
        auth_conn
        |> get(~p"/api/admin/collectors/grants")
        |> json_response(200)

      assert Enum.any?(grants, &(&1["grant_type"] == "certificate" && &1["fingerprint"] == fp_a))
      assert Enum.any?(grants, &(&1["grant_type"] == "nats_jwt"))

      revoked_inst =
        auth_conn
        |> post(~p"/api/admin/collectors/#{k8s_pkg.id}/instances/#{inst_a.instance_id}/revoke", %{
          "reason" => "synthetic-compromise"
        })
        |> json_response(200)

      assert revoked_inst["instance_id"] == inst_a.instance_id
      assert revoked_inst["revoked_fingerprint"] == fp_a
      assert revoked_inst["status"] == "revoked"

      missing = post(auth_conn, ~p"/api/admin/collectors/#{k8s_pkg.id}/instances/does-not-exist/revoke", %{})

      assert missing.status == 404

      revoked_col =
        auth_conn
        |> post(~p"/api/admin/collectors/#{k8s_pkg.id}/revoke", %{"reason" => "synthetic-maintenance"})
        |> json_response(200)

      assert revoked_col["status"] == "revoked"
      assert revoked_col["blocked"] == true

      reenrolled =
        auth_conn
        |> post(~p"/api/admin/collectors/#{k8s_pkg.id}/reenroll", %{})
        |> json_response(200)

      assert reenrolled["collector_id"] == k8s_pkg.id
      assert reenrolled["generation"] == component.generation + 1
      assert reenrolled["status"] == "installed"
    end

    test "returns 403 for callers lacking settings.edge.manage", %{conn: conn} do
      {k8s_pkg, _component, inst_a, _inst_b, _fp_a} = create_attested_k8s_collector(:gnmi)
      viewer = ServiceRadarWebNG.AshTestHelpers.viewer_user_fixture()
      {:ok, viewer_token, _claims} = Guardian.create_access_token(viewer)
      auth_conn = put_req_header(conn, "authorization", "Bearer #{viewer_token}")

      assert auth_conn |> get(~p"/api/admin/collectors/grants") |> Map.fetch!(:status) == 403
      assert auth_conn |> get(~p"/api/admin/collectors/#{k8s_pkg.id}/instances") |> Map.fetch!(:status) == 403
      assert auth_conn |> post(~p"/api/admin/collectors/#{k8s_pkg.id}/reenroll", %{}) |> Map.fetch!(:status) == 403

      assert auth_conn
             |> post(~p"/api/admin/collectors/#{k8s_pkg.id}/instances/#{inst_a.instance_id}/revoke", %{})
             |> Map.fetch!(:status) == 403
    end
  end

  describe "POST /api/admin/collectors" do
    setup %{conn: conn} do
      prior_caps = Application.get_env(:serviceradar_web_ng, :runtime_capabilities)

      on_exit(fn ->
        if prior_caps,
          do: Application.put_env(:serviceradar_web_ng, :runtime_capabilities, prior_caps),
          else: Application.delete_env(:serviceradar_web_ng, :runtime_capabilities)
      end)

      {:ok, token, _claims} =
        Guardian.create_access_token(ServiceRadarWebNG.AshTestHelpers.admin_user_fixture())

      %{conn: Plug.Conn.put_req_header(conn, "authorization", "Bearer #{token}")}
    end

    test "returns a collectorpkg enrollment token that verifies against the stored hash", %{conn: conn} do
      if not ServiceRadarWebNG.Capabilities.collectors_enabled?() do
        Application.put_env(:serviceradar_web_ng, :runtime_capabilities, %{
          enabled: [:collectors_enabled],
          configured?: true
        })
      end

      body = conn |> post(~p"/api/admin/collectors", %{"collector_type" => "flowgger"}) |> json_response(201)

      assert "collectorpkg-v2:" <> _ = body["enrollment_token"]
      assert {:ok, decoded} = EnrollmentToken.decode(body["enrollment_token"])
      assert decoded.package_id == body["id"]

      package = Ash.get!(CollectorPackage, body["id"], actor: system_actor())
      assert EnrollmentToken.verify_secret(decoded.secret, package.download_token_hash)
    end
  end

  describe "POST /api/admin/collectors/:id/download" do
    test "accepts a download token from the POST body", %{conn: _conn} do
      {package, token} = create_ready_collector_package(:flowgger)

      conn = post(build_conn(), ~p"/api/admin/collectors/#{package.id}/download", %{"download_token" => token})

      assert %{"package" => %{"status" => "downloaded"}} = json_response(conn, 200)
    end

    test "rejects query-string token fallback", %{conn: _conn} do
      {package, token} = create_ready_collector_package(:flowgger)

      conn = post(build_conn(), ~p"/api/admin/collectors/#{package.id}/download?download_token=#{token}", %{})

      assert json_response(conn, 400)["error"] == "download_token is required"
    end
  end

  describe "POST /api/collectors/:id/bundle" do
    test "downloads a standard collector bundle from the public route", %{conn: _conn} do
      {package, token} = create_ready_collector_package(:flowgger)

      conn =
        build_conn()
        |> put_req_header("x-serviceradar-download-token", token)
        |> post(~p"/api/collectors/#{package.id}/bundle", %{})

      assert response_content_type(conn, :gzip) =~ "application/gzip"

      body = response(conn, 200)
      {:ok, files} = :erl_tar.extract({:binary, body}, [:compressed, :memory])
      file_names = Enum.map(files, fn {name, _content} -> to_string(name) end)

      assert Enum.any?(file_names, &String.ends_with?(&1, "/config/flowgger.toml"))
      assert Enum.any?(file_names, &String.ends_with?(&1, "/update.sh"))
      assert Enum.any?(file_names, &String.ends_with?(&1, "/certs/collector.pem"))
    end

    test "preserves single-use token across certificate preflight failures on bundle and download", %{conn: _conn} do
      {cert_free, free_token} = create_ready_collector_package(:flowgger, %{tls: false})

      for host_certs <- ["absent", "partial"] do
        resp =
          build_conn()
          |> put_req_header("x-serviceradar-download-token", free_token)
          |> put_req_header("x-serviceradar-host-certs", host_certs)
          |> put_req_header("x-serviceradar-skip-overwrite", "false")
          |> post(~p"/api/collectors/#{cert_free.id}/bundle", %{})

        assert json_response(resp, 412)["error"] =~ "host TLS certificates"
        assert get_resp_header(resp, "x-serviceradar-preflight-error") == ["host_certs_required"]
        assert Ash.get!(CollectorPackage, cert_free.id, actor: system_actor()).status == :ready
      end

      dl_resp =
        build_conn()
        |> put_req_header("x-serviceradar-host-certs", "absent")
        |> post(~p"/api/admin/collectors/#{cert_free.id}/download", %{"download_token" => free_token})

      assert json_response(dl_resp, 412)["error"] =~ "host TLS certificates"
      assert get_resp_header(dl_resp, "x-serviceradar-preflight-error") == ["host_certs_required"]
      assert Ash.get!(CollectorPackage, cert_free.id, actor: system_actor()).status == :ready

      ok_free =
        build_conn()
        |> put_req_header("x-serviceradar-download-token", free_token)
        |> put_req_header("x-serviceradar-host-certs", "complete")
        |> put_req_header("x-serviceradar-skip-overwrite", "false")
        |> post(~p"/api/collectors/#{cert_free.id}/bundle", %{})

      assert response(ok_free, 200)
      assert Ash.get!(CollectorPackage, cert_free.id, actor: system_actor()).status == :downloaded

      {bundled, bundled_token} = create_ready_collector_package(:flowgger, %{tls: true})

      for host_certs <- ["complete", "partial"] do
        resp =
          build_conn()
          |> put_req_header("x-serviceradar-download-token", bundled_token)
          |> put_req_header("x-serviceradar-host-certs", host_certs)
          |> put_req_header("x-serviceradar-skip-overwrite", "true")
          |> post(~p"/api/collectors/#{bundled.id}/bundle", %{})

        assert json_response(resp, 412)["error"] =~ "certificates already exist"
        assert get_resp_header(resp, "x-serviceradar-preflight-error") == ["certs_exist"]
        assert Ash.get!(CollectorPackage, bundled.id, actor: system_actor()).status == :ready
      end

      ok_bundled =
        build_conn()
        |> put_req_header("x-serviceradar-download-token", bundled_token)
        |> put_req_header("x-serviceradar-host-certs", "complete")
        |> put_req_header("x-serviceradar-skip-overwrite", "false")
        |> post(~p"/api/collectors/#{bundled.id}/bundle", %{})

      assert response(ok_bundled, 200)
      assert Ash.get!(CollectorPackage, bundled.id, actor: system_actor()).status == :downloaded
    end

    test "downloads a bundle when TLS certificates were not provisioned", %{conn: _conn} do
      {package, token} = create_ready_collector_package(:flowgger, %{tls: false})

      conn =
        build_conn()
        |> put_req_header("x-serviceradar-download-token", token)
        |> post(~p"/api/collectors/#{package.id}/bundle", %{})

      body = response(conn, 200)
      {:ok, files} = :erl_tar.extract({:binary, body}, [:compressed, :memory])
      file_names = Enum.map(files, fn {name, _content} -> to_string(name) end)

      assert Enum.any?(file_names, &String.ends_with?(&1, "/creds/nats.creds"))
      assert Enum.any?(file_names, &String.ends_with?(&1, "/config/flowgger.toml"))
      refute Enum.any?(file_names, &String.contains?(&1, "/certs/"))
    end

    test "downloads a falcosidekick bundle that reuses runtime certs", %{conn: _conn} do
      {package, token} =
        create_ready_collector_package(:falcosidekick, %{
          config_overrides: %{
            "namespace" => "demo",
            "release_name" => "falcosidekick-nats-auth"
          }
        })

      conn =
        build_conn()
        |> put_req_header("x-serviceradar-download-token", token)
        |> post(~p"/api/collectors/#{package.id}/bundle", %{})

      assert response_content_type(conn, :gzip) =~ "application/gzip"

      body = response(conn, 200)
      file_map = CollectorBundleHelpers.extract_files(body)
      file_names = Map.keys(file_map)

      assert Enum.any?(file_names, &String.ends_with?(&1, "/falcosidekick.yaml"))
      assert Enum.any?(file_names, &String.ends_with?(&1, "/deploy.sh"))
      assert Enum.any?(file_names, &String.ends_with?(&1, "/README.md"))
      refute Enum.any?(file_names, &String.contains?(&1, "/certs/"))

      CollectorBundleHelpers.assert_falcosidekick_runtime_certs_values(
        CollectorBundleHelpers.find_file(file_map, "falcosidekick.yaml")
      )

      {missing_status, _out, missing_cmds, _bundle} =
        CollectorBundleHelpers.run_falcosidekick_deploy(file_map, secret_present: false)

      assert missing_status != 0
      assert "kubectl get secret serviceradar-runtime-certs --namespace demo" in missing_cmds
      refute Enum.any?(missing_cmds, &String.starts_with?(&1, "helm upgrade"))

      {ok_status, _out, ok_cmds, bundle} =
        CollectorBundleHelpers.run_falcosidekick_deploy(file_map, secret_present: true)

      assert ok_status == 0
      assert "kubectl get secret serviceradar-runtime-certs --namespace demo" in ok_cmds

      assert "helm upgrade --install falcosidekick-nats-auth falcosecurity/falcosidekick --namespace demo -f #{Path.join(bundle, "falcosidekick.yaml")}" in ok_cmds

      refute Enum.any?(ok_cmds, &String.starts_with?(&1, "kubectl create secret"))
    end

    test "returns 410 and keeps package ready when signed token expiry has passed", %{conn: _conn} do
      {package, token} = create_ready_collector_package(:flowgger, %{token_expiry_hours: -1})

      json_conn =
        post(build_conn(), ~p"/api/admin/collectors/#{package.id}/download", %{"download_token" => token})

      assert json_response(json_conn, 410) == %{"error" => "download token expired"}

      bundle_conn =
        build_conn()
        |> put_req_header("x-serviceradar-download-token", token)
        |> post(~p"/api/collectors/#{package.id}/bundle", %{})

      assert json_response(bundle_conn, 410) == %{"error" => "download token expired"}

      retained = Ash.get!(CollectorPackage, package.id, actor: system_actor())
      assert retained.status == :ready
      assert retained.download_token_hash == package.download_token_hash
    end

    test "rejects bundle download when collector capability is disabled", %{conn: _conn} do
      previous_capabilities = Application.get_env(:serviceradar_web_ng, :runtime_capabilities)

      Application.put_env(:serviceradar_web_ng, :runtime_capabilities,
        configured?: true,
        enabled: []
      )

      on_exit(fn ->
        Application.put_env(:serviceradar_web_ng, :runtime_capabilities, previous_capabilities)
      end)

      {package, token} = create_ready_collector_package(:flowgger)

      conn =
        build_conn()
        |> put_req_header("x-serviceradar-download-token", token)
        |> post(~p"/api/collectors/#{package.id}/bundle", %{})

      assert json_response(conn, 403) == %{
               "error" => "collector onboarding is disabled for this deployment"
             }
    end

    test "rejects query-string token fallback on the public bundle route", %{conn: _conn} do
      {package, token} = create_ready_collector_package(:flowgger)

      conn = post(build_conn(), ~p"/api/collectors/#{package.id}/bundle?download_token=#{token}", %{})

      assert json_response(conn, 400)["error"] == "download token is required"
    end

    test "redacts internal bundle generation errors from the client", %{conn: _conn} do
      previous = Application.get_env(:serviceradar_web_ng, :collector_bundle_generator)
      Application.put_env(:serviceradar_web_ng, :collector_bundle_generator, BrokenCollectorBundleGenerator)

      on_exit(fn ->
        if is_nil(previous) do
          Application.delete_env(:serviceradar_web_ng, :collector_bundle_generator)
        else
          Application.put_env(:serviceradar_web_ng, :collector_bundle_generator, previous)
        end
      end)

      {package, token} = create_ready_collector_package(:flowgger)

      conn =
        build_conn()
        |> put_req_header("x-serviceradar-download-token", token)
        |> post(~p"/api/collectors/#{package.id}/bundle", %{})

      assert json_response(conn, 500)["error"] == "bundle creation failed"
      refute conn.resp_body =~ "collector-bundle-secret"

      failed = post(build_conn(), ~p"/api/admin/collectors/#{package.id}/download", %{"download_token" => token})
      assert json_response(failed, 500)["error"] == "bundle creation failed"
      refute failed.resp_body =~ "collector-bundle-secret"
      retained = Ash.get!(CollectorPackage, package.id, actor: system_actor())
      assert retained.status == :ready
      assert retained.download_token_hash == package.download_token_hash
    end
  end

  describe "POST /api/admin/collectors/:id/download install script" do
    test "installs both log-collector configs without executing site or hostname metadata", %{conn: _conn} do
      unique = System.unique_integer([:positive])
      site_marker = Path.join(System.tmp_dir!(), "site-pwned-#{unique}")
      host_marker = Path.join(System.tmp_dir!(), "host-pwned-#{unique}")

      on_exit(fn ->
        File.rm_rf!(site_marker)
        File.rm_rf!(host_marker)
      end)

      {package, token} =
        create_ready_collector_package(:flowgger, %{
          site: "$(touch #{site_marker})",
          hostname: "$(touch #{host_marker})"
        })

      conn =
        post(build_conn(), ~p"/api/admin/collectors/#{package.id}/download", %{"download_token" => token})

      body = json_response(conn, 200)

      assert {:ok, installed} =
               CollectorBundleHelpers.install_files(body["files"], service: "serviceradar-log-collector")

      refute File.exists?(site_marker)
      refute File.exists?(host_marker)

      flowgger = installed |> Path.join("flowgger.toml") |> File.read!() |> CollectorBundleHelpers.parse_toml!()
      launcher = installed |> Path.join("log-collector.toml") |> File.read!() |> CollectorBundleHelpers.parse_toml!()

      assert flowgger["output"]["nats_subject"] == "logs.normalized.syslog"
      assert launcher["flowgger"]["enabled"] == true
      assert launcher["otel"]["enabled"] == false

      log = File.read!(Path.join(installed, "systemctl.log"))
      assert log == "list-unit-files\nrestart serviceradar-log-collector\n"
    end

    for {type, filename} <- [
          flowgger: "flowgger.toml",
          otel: "otel.toml",
          netflow: "flow-collector.json",
          sflow: "flow-collector.json",
          trapd: "trapd.json",
          falcosidekick: "falcosidekick.yaml"
        ] do
      @tag collector: {type, filename}
      test "delivers the complete #{type} bundle once", %{conn: conn, collector: {type, name}} do
        falco? = type == :falcosidekick
        {package, token} = create_ready_collector_package(type, %{tls: not falco?})
        route = ~p"/api/admin/collectors/#{package.id}/download"
        response = post(conn, route, %{"download_token" => token})
        assert get_resp_header(response, "cache-control") == ["private, no-store"]
        body = json_response(response, 200)
        files = body["files"]
        config = if falco?, do: name, else: "config/#{name}"
        installer = if falco?, do: "deploy.sh", else: "update.sh"

        assert body["package"]["id"] == package.id
        assert body["collector_config_filename"] == name
        assert body["collector_config"] == Map.fetch!(files, config)
        assert body["install_script"] == Map.fetch!(files, installer)
        assert body["nats_creds_file"] == sample_nats_creds()
        assert files["creds/nats.creds"] == sample_nats_creds()

        if type in [:flowgger, :otel] do
          launcher = CollectorBundleHelpers.parse_toml!(files["config/log-collector.toml"])
          assert launcher[to_string(type)]["enabled"]
        end

        if falco? do
          refute Map.has_key?(files, "certs/collector-key.pem")
        else
          assert files["certs/collector-key.pem"] == sample_tls_key()
          assert files["certs/collector.pem"] == sample_tls_cert()
          assert files["certs/ca-chain.pem"] == sample_ca_chain()
        end

        replay = post(build_conn(), route, %{"download_token" => token})
        assert json_response(replay, 409) == %{"error" => "package is not ready for download"}
      end
    end
  end

  defp create_ready_collector_package(collector_type, overrides \\ %{}) do
    unique = System.unique_integer([:positive])

    attrs =
      %{
        collector_type: collector_type,
        site: Map.get(overrides, :site, "demo"),
        hostname: Map.get(overrides, :hostname, "collector-#{unique}.example.com"),
        config_overrides: Map.get(overrides, :config_overrides, %{})
      }

    package =
      CollectorPackage
      |> Ash.Changeset.for_create(:create, attrs, actor: system_actor())
      |> Ash.create!(actor: system_actor())

    token_opts =
      case Map.fetch(overrides, :token_expiry_hours) do
        {:ok, hours} -> [expiry_hours: hours]
        :error -> []
      end

    {:ok, {token, token_hash, _secret}} = EnrollmentToken.generate(to_string(package.id), token_opts)

    provisioning_package =
      package
      |> Ash.Changeset.for_update(:provision, %{}, actor: system_actor())
      |> Ash.Changeset.force_change_attribute(:download_token_hash, token_hash)
      |> Ash.Changeset.force_change_attribute(:download_token_expires_at, DateTime.shift(DateTime.utc_now(), day: 1))
      |> Ash.update!(actor: system_actor())

    credential =
      NatsCredential
      |> Ash.Changeset.new()
      |> Ash.Changeset.set_argument(:user_public_key, sample_user_public_key(unique))
      |> Ash.Changeset.set_argument(:onboarding_package_id, nil)
      |> Ash.Changeset.for_create(
        :create,
        %{
          user_name: "collector-cred-#{unique}",
          credential_type: :collector,
          expires_at: DateTime.shift(DateTime.utc_now(), day: 30),
          metadata: %{site: "demo"}
        },
        actor: system_actor()
      )
      |> Ash.create!(actor: system_actor())

    tls_args =
      if Map.get(overrides, :tls, true),
        do: %{tls_cert_pem: sample_tls_cert(), tls_key_pem: sample_tls_key(), ca_chain_pem: sample_ca_chain()},
        else: %{}

    ready_package =
      tls_args
      |> Enum.reduce(
        provisioning_package
        |> Ash.Changeset.new()
        |> Ash.Changeset.set_argument(:nats_credential_id, credential.id)
        |> Ash.Changeset.set_argument(:nats_creds_content, sample_nats_creds()),
        fn {key, value}, acc -> Ash.Changeset.set_argument(acc, key, value) end
      )
      |> Ash.Changeset.for_update(:ready, %{}, actor: system_actor())
      |> Ash.update!(actor: system_actor())

    {ready_package, token}
  end

  defp sample_nats_creds, do: String.trim_trailing(CollectorBundleHelpers.sample_nats_creds())
  defp sample_tls_key, do: String.trim_trailing(CollectorBundleHelpers.sample_tls_key())
  defp sample_tls_cert, do: "-----BEGIN CERTIFICATE-----\ndGVzdC10bHMtY2VydA==\n-----END CERTIFICATE-----"
  defp sample_ca_chain, do: "-----BEGIN CERTIFICATE-----\ndGVzdC1jYS1jaGFpbg==\n-----END CERTIFICATE-----"

  defp sample_user_public_key(unique) do
    "U" <> (unique |> Integer.to_string() |> String.pad_trailing(55, "A") |> String.slice(0, 55))
  end

  defp create_attested_k8s_collector(collector_type) do
    unique = System.unique_integer([:positive])
    opts = [actor: system_actor()]
    now = DateTime.utc_now()
    expires = DateTime.shift(now, day: 1)
    identity = "k8s:example-ns:serviceradar-#{collector_type}:#{collector_type}-#{unique}"
    component_id = "col-example-#{collector_type}-#{unique}"

    package =
      CollectorPackage
      |> Ash.Changeset.for_create(
        :create_attested,
        %{
          collector_type: collector_type,
          site: "example-ns",
          hostname: "#{collector_type}-0",
          deployment_mode: :kubernetes,
          attestation_mode: :kubernetes_sa,
          workload_identity: identity,
          metadata: %{"namespace" => "example-ns", "service_account" => "serviceradar-#{collector_type}"}
        },
        opts
      )
      |> Ash.create!(opts)

    component =
      ManagedComponent
      |> Ash.Changeset.for_create(
        :enroll,
        %{
          component_id: component_id,
          component_type: "bmp-collector",
          partition_id: "example-ns",
          collector_id: package.id,
          attestation_mode: :kubernetes_sa
        },
        opts
      )
      |> Ash.create!(opts)

    fp_a = :sha256 |> :crypto.hash("synthetic-cert-a-#{unique}") |> Base.encode16(case: :lower)
    fp_b = :sha256 |> :crypto.hash("synthetic-cert-b-#{unique}") |> Base.encode16(case: :lower)
    issuer_fp = :sha256 |> :crypto.hash("synthetic-ca-#{unique}") |> Base.encode16(case: :lower)

    for {fp, serial, suffix} <- [{fp_a, "1001", "a"}, {fp_b, "1002", "b"}] do
      ComponentCertificate
      |> Ash.Changeset.for_create(
        :record_issuance,
        %{
          fingerprint: fp,
          issuer_fingerprint: issuer_fp,
          serial_number: "#{serial}#{unique}",
          component_id: component.component_id,
          instance_id: "pod-uid-#{unique}-#{suffix}",
          role: "client",
          not_before: DateTime.shift(now, minute: -5),
          not_after: expires,
          subject: "CN=collector.#{collector_type}.#{suffix}",
          expected_generation: component.generation
        },
        opts
      )
      |> Ash.create!(opts)
    end

    inst_a =
      create_connected_instance(
        package,
        component,
        "pod-uid-#{unique}-a",
        "#{collector_type}-0",
        fp_a,
        now,
        expires,
        opts
      )

    inst_b =
      create_connected_instance(
        package,
        component,
        "pod-uid-#{unique}-b",
        "#{collector_type}-1",
        fp_b,
        now,
        expires,
        opts
      )

    {package, component, inst_a, inst_b, fp_a}
  end

  defp create_connected_instance(package, component, instance_id, workload_name, fp, now, expires, opts) do
    CollectorInstance
    |> Ash.Changeset.for_create(
      :enroll,
      %{
        collector_package_id: package.id,
        component_id: component.component_id,
        instance_id: instance_id,
        workload_name: workload_name,
        namespace: "example-ns",
        node_name: "node-01",
        pod_ip: "10.244.1.10",
        host_ip: "198.51.100.10",
        generation: component.generation,
        current_certificate_fingerprint: fp,
        certificate_expires_at: expires,
        last_enrolled_at: now
      },
      opts
    )
    |> Ash.create!(opts)
    |> Ash.Changeset.for_update(:mark_connected, %{last_seen_at: now}, opts)
    |> Ash.update!(opts)
  end
end
