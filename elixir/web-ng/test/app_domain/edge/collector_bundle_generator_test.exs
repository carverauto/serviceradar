defmodule ServiceRadarWebNG.Edge.CollectorBundleGeneratorTest do
  use ExUnit.Case, async: false

  import ServiceRadarWebNG.CollectorBundleHelpers

  alias ServiceRadar.Edge.CollectorPackage
  alias ServiceRadar.Edge.EdgeSite
  alias ServiceRadarWebNG.Edge.CollectorBundleGenerator

  @moduletag :db_free

  describe "create_tarball/4 for trapd" do
    test "uses the edge site JetStream domain instead of hardcoded edge and omits it when unbound" do
      site_id = "00000000-0000-4000-8000-000000000321"

      bound_package =
        with_tls_certs(%CollectorPackage{
          id: "3a000000-0000-4000-8000-000000000010",
          collector_type: :trapd,
          site: "SITE01",
          edge_site_id: site_id,
          config_overrides: %{}
        })

      {:ok, bound_tarball} = create_bundle(bound_package, "tls://127.0.0.1:4222")

      bound_json = bound_tarball |> extract_files() |> find_file("trapd.json") |> Jason.decode!()
      assert bound_json["nats_domain"] == "edge_00000000000040008000000000000321"
      assert bound_json["nats_creds_file"] == "/etc/serviceradar/creds/nats-collector.creds"

      assert Map.take(bound_json, ["subject", "stream_name", "stream_replicas", "output_format"]) == %{}

      unbound_package = %{bound_package | edge_site_id: nil}

      {:ok, unbound_tarball} = create_bundle(unbound_package, "tls://nats.example.com:4222")

      unbound_json = unbound_tarball |> extract_files() |> find_file("trapd.json") |> Jason.decode!()
      refute Map.has_key?(unbound_json, "nats_domain")
    end

    test "an override cannot assign a domain to an unbound collector" do
      package =
        with_tls_certs(%CollectorPackage{
          id: "3a000000-0000-4000-8000-000000000011",
          collector_type: :trapd,
          site: "SITE01",
          config_overrides: %{}
        })

      {:ok, tarball} =
        CollectorBundleGenerator.create_tarball(
          package,
          sample_nats_creds(),
          sample_tls_key(),
          nats_url: "tls://127.0.0.1:4222",
          jetstream_domain: "edge_custom_site"
        )

      trapd_json = tarball |> extract_files() |> find_file("trapd.json") |> Jason.decode!()
      refute Map.has_key?(trapd_json, "nats_domain")
    end
  end

  describe "create_tarball/4 for falcosidekick" do
    test "does not bundle a second certificate set" do
      {:ok, tarball} =
        CollectorBundleGenerator.create_tarball(
          sample_falcosidekick_package(),
          sample_nats_creds(),
          sample_tls_key(),
          nats_url: "nats://serviceradar-nats:4222"
        )

      files = extract_files(tarball)
      file_names = Map.keys(files)

      assert Enum.any?(file_names, &String.ends_with?(&1, "/creds/nats.creds"))
      assert Enum.any?(file_names, &String.ends_with?(&1, "/falcosidekick.yaml"))
      assert Enum.any?(file_names, &String.ends_with?(&1, "/deploy.sh"))
      assert Enum.any?(file_names, &String.ends_with?(&1, "/README.md"))

      refute Enum.any?(file_names, &String.contains?(&1, "/certs/"))
    end

    test "projects only the required files from the shared runtime cert secret" do
      {:ok, tarball} =
        CollectorBundleGenerator.create_tarball(
          sample_falcosidekick_package(),
          sample_nats_creds(),
          sample_tls_key(),
          nats_url: "nats://serviceradar-nats:4222"
        )

      files = extract_files(tarball)
      assert_falcosidekick_runtime_certs_values(find_file(files, "falcosidekick.yaml"))

      {missing_status, _output, missing_cmds, _bundle} =
        run_falcosidekick_deploy(files, secret_present: false)

      assert missing_status != 0
      assert "kubectl get secret serviceradar-runtime-certs --namespace demo" in missing_cmds
      refute Enum.any?(missing_cmds, &String.starts_with?(&1, "helm upgrade"))
      refute Enum.any?(missing_cmds, &String.starts_with?(&1, "kubectl create secret"))

      {ok_status, _output, ok_cmds, bundle} = run_falcosidekick_deploy(files, secret_present: true)
      assert ok_status == 0
      assert "kubectl get secret serviceradar-runtime-certs --namespace demo" in ok_cmds

      assert "helm upgrade --install falcosidekick-nats-auth falcosecurity/falcosidekick --namespace demo -f #{Path.join(bundle, "falcosidekick.yaml")}" in ok_cmds

      refute Enum.any?(ok_cmds, &String.starts_with?(&1, "kubectl create secret"))
    end
  end

  describe "create_tarball/4 for otel" do
    test "normalizes newline-bearing grpc port overrides before writing TOML" do
      {:ok, tarball} =
        CollectorBundleGenerator.create_tarball(
          with_tls_certs(
            sample_otel_package(%{
              "server" => %{"port" => "4317\nmalicious = true"}
            })
          ),
          sample_nats_creds(),
          sample_tls_key(),
          nats_url: "nats://serviceradar-nats:4222"
        )

      files = extract_files(tarball)
      otel = files |> find_file("otel.toml") |> parse_toml!()

      assert otel["nats"]["creds_file"] == "/etc/serviceradar/creds/nats-collector.creds"
      assert otel["server"]["port"] == 4317
      refute Map.has_key?(otel["server"], "malicious")
    end
  end

  describe "create_tarball/4 for flowgger" do
    test "omits certificate files when TLS material was not provisioned" do
      {:ok, tarball} =
        CollectorBundleGenerator.create_tarball(
          sample_flowgger_package(),
          sample_nats_creds(),
          nil,
          nats_url: "nats://serviceradar-nats:4222"
        )

      file_names = tarball |> extract_files() |> Map.keys()

      assert Enum.any?(file_names, &String.ends_with?(&1, "/creds/nats.creds"))
      assert Enum.any?(file_names, &String.ends_with?(&1, "/config/flowgger.toml"))
      refute Enum.any?(file_names, &String.contains?(&1, "/certs/"))
    end

    test "rejects incomplete TLS certificate sets for host collector bundles" do
      for type <- [:flowgger, :otel, :trapd, :netflow, :sflow] do
        base = %{sample_flowgger_package() | collector_type: type}

        for {package, key} <- [
              {base, sample_tls_key()},
              {%{base | tls_cert_pem: "cert-pem\n"}, nil},
              {%{base | tls_cert_pem: "cert-pem\n", ca_chain_pem: "ca-pem\n"}, nil},
              {%{base | tls_cert_pem: "cert-pem\n", ca_chain_pem: "   "}, sample_tls_key()}
            ] do
          assert {:error, :incomplete_tls_certificates} =
                   CollectorBundleGenerator.create_tarball(
                     package,
                     sample_nats_creds(),
                     key,
                     nats_url: "tls://nats.example.com:4222"
                   )
        end
      end
    end

    test "refuses to install a certificate-free bundle when host certificates are missing" do
      for {type, service, config_file} <- [
            {:flowgger, "serviceradar-log-collector", "flowgger.toml"},
            {:otel, "serviceradar-log-collector", "otel.toml"},
            {:trapd, "serviceradar-trapd", "trapd.json"},
            {:netflow, "serviceradar-flow-collector", "flow-collector.json"},
            {:sflow, "serviceradar-flow-collector", "flow-collector.json"}
          ] do
        package = %{sample_flowgger_package() | collector_type: type}

        {:ok, tarball} =
          CollectorBundleGenerator.create_tarball(
            package,
            sample_nats_creds(),
            nil,
            nats_url: "tls://nats.example.com:4222"
          )

        assert {:error, {status, output, installed}} = install_bundle(tarball, service: service)
        assert status != 0
        assert output =~ "missing or empty"
        refute File.exists?(Path.join(installed, "creds/nats-collector.creds"))
        refute File.exists?(Path.join(installed, config_file))
        log = File.read!(Path.join(installed, "systemctl.log"))
        assert log == "list-unit-files\n"
      end
    end

    test "installs a certificate-free bundle when host certificates are provisioned" do
      {:ok, tarball} =
        CollectorBundleGenerator.create_tarball(
          sample_flowgger_package(),
          sample_nats_creds(),
          nil,
          nats_url: "tls://serviceradar-nats:4222"
        )

      assert_enrollment_examples(tarball)

      assert {:error, {1, output, untouched}} =
               install_bundle(tarball, service: "serviceradar-log-collector.service.backup", host_certs: true)

      assert output =~ "Install the serviceradar-log-collector package first."
      assert File.read!(Path.join(untouched, "systemctl.log")) == "list-unit-files\n"
      refute File.exists?(Path.join(untouched, "creds/nats-collector.creds"))
      refute File.exists?(Path.join(untouched, "flowgger.toml"))

      assert {:ok, installed} = install_bundle(tarball, host_certs: true)

      assert File.read!(Path.join(installed, "creds/nats-collector.creds")) == sample_nats_creds()
      refute File.exists?(Path.join(installed, "creds/nats.creds"))
      assert File.read!(Path.join(installed, "certs/collector.pem")) == "host-cert-pem\n"
      assert File.read!(Path.join(installed, "certs/collector-key.pem")) == "host-key-pem\n"
      assert File.read!(Path.join(installed, "certs/ca-chain.pem")) == "host-ca-pem\n"

      flowgger = installed |> Path.join("flowgger.toml") |> File.read!() |> parse_toml!()
      launcher = installed |> Path.join("log-collector.toml") |> File.read!() |> parse_toml!()

      assert flowgger["output"]["nats_subject"] == "logs.normalized.syslog"
      assert flowgger["output"]["nats_creds_file"] == Path.join(installed, "creds/nats-collector.creds")
      assert flowgger["grpc"]["mode"] == "mtls"
      assert launcher["flowgger"]["enabled"] == true
      assert launcher["otel"]["enabled"] == false
      assert launcher["rules"]["nats"]["creds_file"] == Path.join(installed, "creds/nats-collector.creds")
      refute Map.has_key?(launcher["rules"]["nats"], "domain")

      assert_log_collector_tls(flowgger, launcher, installed)

      log = File.read!(Path.join(installed, "systemctl.log"))
      assert log == "list-unit-files\nrestart serviceradar-log-collector\n"
    end

    test "installs certificate files when the bundle includes them" do
      package = with_tls_certs(sample_flowgger_package())
      {:ok, tarball} = create_bundle(package, "nats://serviceradar-nats:4222")
      assert {:ok, installed} = install_bundle(tarball)

      assert File.read!(Path.join(installed, "certs/collector.pem")) == "cert-pem\n"
      assert File.read!(Path.join(installed, "certs/collector-key.pem")) == sample_tls_key()
      assert File.read!(Path.join(installed, "certs/ca-chain.pem")) == "ca-pem\n"
      assert mode(Path.join(installed, "certs/collector.pem")) == 0o644
      assert mode(Path.join(installed, "certs/ca-chain.pem")) == 0o644
      assert mode(Path.join(installed, "certs/collector-key.pem")) == 0o600
      assert mode(Path.join(installed, "creds/nats-collector.creds")) == 0o600

      flowgger = installed |> Path.join("flowgger.toml") |> File.read!() |> parse_toml!()
      launcher = installed |> Path.join("log-collector.toml") |> File.read!() |> parse_toml!()
      assert_log_collector_tls(flowgger, launcher, installed)
      assert File.read!(Path.join(installed, "systemctl.log")) == "list-unit-files\nrestart serviceradar-log-collector\n"
    end

    test "installs generated native collector bundles with active paths matching installed files" do
      for {type, service} <- [
            {:otel, "serviceradar-log-collector"},
            {:trapd, "serviceradar-trapd"},
            {:netflow, "serviceradar-flow-collector"},
            {:sflow, "serviceradar-flow-collector"}
          ] do
        package = with_tls_certs(%{sample_flowgger_package() | collector_type: type})
        {:ok, tarball} = create_bundle(package, "tls://nats.example.com:4222")
        assert {:ok, installed} = install_bundle(tarball, service: service)
        creds = Path.join(installed, "creds/nats-collector.creds")
        assert File.regular?(creds)

        case type do
          :otel ->
            otel = installed |> Path.join("otel.toml") |> File.read!() |> parse_toml!()
            launcher = installed |> Path.join("log-collector.toml") |> File.read!() |> parse_toml!()
            assert otel["nats"]["creds_file"] == creds
            assert_installed_tls(otel["nats"]["tls"], installed)
            assert_installed_tls(otel["grpc_tls"], installed)
            assert launcher["otel"]["config_file"] == Path.join(installed, "otel.toml")
            assert File.regular?(launcher["otel"]["config_file"])
            assert launcher["flowgger"]["config_file"] == Path.join(installed, "flowgger.toml")

          :trapd ->
            trapd = installed |> Path.join("trapd.json") |> File.read!() |> Jason.decode!()
            assert trapd["nats_creds_file"] == creds
            assert_installed_tls(trapd["nats_security"], installed)
            assert_installed_tls(trapd["grpc_security"], installed, cert_dir: true)

          _ ->
            flow = installed |> Path.join("flow-collector.json") |> File.read!() |> Jason.decode!()
            assert flow["nats_creds_file"] == creds
            assert_installed_tls(flow["security"]["tls"], installed)
        end
      end
    end

    test "defaults syslog input to auto detection and UTC" do
      {:ok, tarball} =
        CollectorBundleGenerator.create_tarball(
          with_tls_certs(sample_flowgger_package()),
          sample_nats_creds(),
          sample_tls_key(),
          nats_url: "nats://host01.example.com:4222"
        )

      flowgger = tarball |> extract_files() |> find_file("flowgger.toml") |> parse_toml!()

      assert flowgger["input"]["format"] == "auto"
      assert flowgger["input"]["rfc3164_timezone"] == "UTC"
    end

    test "preserves explicit RFC3164 and legacy timezone overrides" do
      for {input, timezone} <- [
            {%{"rfc3164_timezone" => "local"}, "local"},
            {%{"timezone" => "America/New_York"}, "America/New_York"},
            {%{"rfc3164_timezone" => "UTC", "timezone" => "America/New_York"}, "UTC"}
          ] do
        {:ok, tarball} =
          CollectorBundleGenerator.create_tarball(
            with_tls_certs(sample_flowgger_package(%{"input" => input})),
            sample_nats_creds(),
            sample_tls_key(),
            nats_url: "nats://host01.example.com:4222"
          )

        flowgger = tarball |> extract_files() |> find_file("flowgger.toml") |> parse_toml!()

        assert flowgger["input"]["rfc3164_timezone"] == timezone
      end
    end
  end

  describe "get_nats_url/2" do
    @tag :db_free
    test "an edge site with no leaf URL writes to the local leaf" do
      package = %CollectorPackage{
        collector_type: :flowgger,
        edge_site: %EdgeSite{nats_leaf_url: nil, nats_leaf_server: %{local_listen: "0.0.0.0:4222"}}
      }

      assert CollectorBundleGenerator.get_nats_url(package) == "tls://127.0.0.1:4222"
    end

    @tag :db_free
    test "an explicit edge site leaf URL overrides the local listen address" do
      package = %CollectorPackage{
        collector_type: :netflow,
        edge_site: %EdgeSite{
          nats_leaf_url: "tls://192.0.2.10:4222",
          nats_leaf_server: %{local_listen: "0.0.0.0:4222"}
        }
      }

      assert CollectorBundleGenerator.get_nats_url(package) == "tls://192.0.2.10:4222"
    end

    @tag :db_free
    test "a collector with no edge site keeps the platform NATS URL" do
      previous = Application.get_env(:serviceradar_web_ng, :nats_url)
      Application.put_env(:serviceradar_web_ng, :nats_url, "tls://nats.example.com:4222")
      on_exit(fn -> restore_nats_url(previous) end)

      assert CollectorBundleGenerator.get_nats_url(%CollectorPackage{collector_type: :sflow}) ==
               "tls://nats.example.com:4222"
    end
  end

  describe "update_command/2" do
    setup do
      previous_key = Application.get_env(:serviceradar_web_ng, :onboarding_token_public_key)
      Application.delete_env(:serviceradar_web_ng, :onboarding_token_public_key)

      on_exit(fn ->
        if previous_key do
          Application.put_env(:serviceradar_web_ng, :onboarding_token_public_key, previous_key)
        else
          Application.delete_env(:serviceradar_web_ng, :onboarding_token_public_key)
        end
      end)
    end

    test "reports missing deployment public key instead of accepting an environment key" do
      assert {:error, :missing_signing_key} =
               CollectorBundleGenerator.update_command(sample_flowgger_package(),
                 base_url: "https://core.example.org"
               )
    end

    test "uses the deployment key, binds config-file, checks unit readiness, and restarts only on success" do
      Application.put_env(:serviceradar_web_ng, :onboarding_token_public_key, "deployment-key")
      url = "https://example.org/core' literal $(echo expanded)"
      token = "runtime-token"

      for {type, service, config_file} <- [
            {:flowgger, "serviceradar-log-collector", "flowgger.toml"},
            {:otel, "serviceradar-log-collector", "otel.toml"},
            {:trapd, "serviceradar-trapd", "trapd.json"},
            {:netflow, "serviceradar-flow-collector", "flow-collector.json"},
            {:sflow, "serviceradar-flow-collector", "flow-collector.json"}
          ] do
        package = %{sample_flowgger_package() | collector_type: type}
        assert {:ok, command} = CollectorBundleGenerator.update_command(package, base_url: url)

        assert {1, ["Install the " <> _ = message]} =
                 run_enrollment_command(command,
                   token: token,
                   public_key: "other-key",
                   units: ["serviceradar-agent.service", "#{service}.service.backup"]
                 )

        assert message == "Install the #{service} package first."

        assert {7, args} =
                 run_enrollment_command(command,
                   token: token,
                   public_key: "other-key",
                   units: ["#{service}.service"],
                   exit_status: 7
                 )

        assert "SERVICERADAR_ONBOARDING_TOKEN_PUBLIC_KEY=deployment-key" in args
        assert Enum.take(args, -6) == ["--core-url", url, "--config-file", config_file, "--token", token]

        assert {0, success} = run_enrollment_command(command, token: token, units: ["#{service}.service"])
        assert success == args ++ ["systemctl", "restart", service]
      end
    end

    test "uses deploy.sh for falcosidekick bundles" do
      package = sample_falcosidekick_package()
      assert {:ok, command} = CollectorBundleGenerator.update_command(package, base_url: "https://core.example.org")

      {:ok, tarball} =
        CollectorBundleGenerator.create_tarball(package, sample_nats_creds(), nil,
          nats_url: "nats://nats.example.org:4222"
        )

      assert {:ok, entries} = :erl_tar.table({:binary, tarball}, [:compressed, :verbose])

      assert Enum.any?(entries, fn {name, _, _, _, mode, _, _} ->
               String.ends_with?(to_string(name), "/creds/nats.creds") and Bitwise.band(mode, 0o777) == 0o600
             end)

      {status, output, curl_args, exec_lines} = run_update_command(command, tarball, token: "runtime-signed-token")

      assert "POST" in curl_args
      assert "x-serviceradar-download-token: runtime-signed-token" in curl_args

      assert List.last(curl_args) ==
               "https://core.example.org/api/collectors/#{package.id}/bundle"

      refute Enum.any?(curl_args, &String.starts_with?(&1, "x-serviceradar-host-certs"))
      assert status == 0, output
      assert output =~ "ServiceRadar Falcosidekick Deploy"
      assert Enum.any?(exec_lines, &String.starts_with?(&1, "helm upgrade --install "))
      refute Enum.any?(exec_lines, &String.starts_with?(&1, "sudo "))
    end
  end

  defp create_bundle(package, nats_url) do
    CollectorBundleGenerator.create_tarball(package, sample_nats_creds(), sample_tls_key(), nats_url: nats_url)
  end

  defp assert_log_collector_tls(flowgger, launcher, installed) do
    output = flowgger["output"]

    nats_tls = %{
      "cert_file" => output["nats_tls_cert"],
      "key_file" => output["nats_tls_key"],
      "ca_file" => output["nats_tls_ca_file"]
    }

    assert_installed_tls(nats_tls, installed)
    assert_installed_tls(flowgger["grpc"], installed, cert_dir: true)
    assert_installed_tls(launcher["rules"]["nats"]["tls"], installed)
    assert launcher["flowgger"]["config_file"] == Path.join(installed, "flowgger.toml")
    assert File.regular?(launcher["flowgger"]["config_file"])
    assert launcher["otel"]["config_file"] == Path.join(installed, "otel.toml")
  end
end
