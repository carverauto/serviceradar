defmodule ServiceRadarWebNG.Edge.CollectorBundleGeneratorTest do
  use ExUnit.Case, async: true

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

      {:ok, bound_tarball} =
        CollectorBundleGenerator.create_tarball(
          bound_package,
          sample_nats_creds(),
          sample_tls_key(),
          nats_url: "tls://127.0.0.1:4222"
        )

      bound_json = bound_tarball |> extract_files() |> find_file("trapd.json") |> Jason.decode!()
      assert bound_json["nats_domain"] == "edge_00000000000040008000000000000321"

      assert Map.take(bound_json, ["subject", "stream_name", "stream_replicas", "output_format"]) == %{}

      unbound_package = %{bound_package | edge_site_id: nil}

      {:ok, unbound_tarball} =
        CollectorBundleGenerator.create_tarball(
          unbound_package,
          sample_nats_creds(),
          sample_tls_key(),
          nats_url: "tls://nats.example.com:4222"
        )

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
        refute File.exists?(Path.join(installed, "creds/nats.creds"))
        refute File.exists?(Path.join(installed, config_file))
        log = File.read!(Path.join(installed, "systemctl.log"))
        refute log =~ "stop #{service}"
        refute log =~ "start #{service}"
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
      assert {:ok, installed} = install_bundle(tarball, host_certs: true)

      assert File.read!(Path.join(installed, "creds/nats.creds")) == sample_nats_creds()
      assert File.read!(Path.join(installed, "certs/collector.pem")) == "host-cert-pem\n"
      assert File.read!(Path.join(installed, "certs/collector-key.pem")) == "host-key-pem\n"
      assert File.read!(Path.join(installed, "certs/ca-chain.pem")) == "host-ca-pem\n"

      flowgger = installed |> Path.join("flowgger.toml") |> File.read!() |> parse_toml!()
      launcher = installed |> Path.join("log-collector.toml") |> File.read!() |> parse_toml!()

      assert flowgger["output"]["nats_subject"] == "logs.normalized.syslog"
      assert flowgger["output"]["nats_creds_file"] == "/etc/serviceradar/creds/nats.creds"
      assert flowgger["grpc"]["mode"] == "mtls"
      assert launcher["flowgger"]["enabled"] == true
      assert launcher["otel"]["enabled"] == false
      assert launcher["rules"]["nats"]["creds_file"] == "/etc/serviceradar/creds/nats.creds"
      refute Map.has_key?(launcher["rules"]["nats"], "domain")

      for path <- [
            flowgger["output"]["nats_tls_ca_file"],
            flowgger["output"]["nats_tls_cert"],
            flowgger["output"]["nats_tls_key"],
            flowgger["grpc"]["cert_file"],
            flowgger["grpc"]["key_file"],
            flowgger["grpc"]["ca_file"],
            launcher["rules"]["nats"]["tls"]["cert_file"],
            launcher["rules"]["nats"]["tls"]["key_file"],
            launcher["rules"]["nats"]["tls"]["ca_file"]
          ] do
        assert File.regular?(installed_path(installed, path))
      end

      log = File.read!(Path.join(installed, "systemctl.log"))
      assert log =~ "stop serviceradar-log-collector"
      assert log =~ "start serviceradar-log-collector"
    end

    test "installs certificate files when the bundle includes them" do
      package = %{
        sample_flowgger_package()
        | tls_cert_pem: "cert-pem\n",
          ca_chain_pem: "ca-pem\n"
      }

      {:ok, tarball} =
        CollectorBundleGenerator.create_tarball(
          package,
          sample_nats_creds(),
          sample_tls_key(),
          nats_url: "nats://serviceradar-nats:4222"
        )

      assert {:ok, installed} = install_bundle(tarball)

      assert File.read!(Path.join(installed, "certs/collector.pem")) == "cert-pem\n"
      assert File.read!(Path.join(installed, "certs/collector-key.pem")) == sample_tls_key()
      assert File.read!(Path.join(installed, "certs/ca-chain.pem")) == "ca-pem\n"
      assert mode(Path.join(installed, "certs/collector.pem")) == 0o644
      assert mode(Path.join(installed, "certs/ca-chain.pem")) == 0o644
      assert mode(Path.join(installed, "certs/collector-key.pem")) == 0o600
      assert mode(Path.join(installed, "creds/nats.creds")) == 0o600

      flowgger = installed |> Path.join("flowgger.toml") |> File.read!() |> parse_toml!()
      launcher = installed |> Path.join("log-collector.toml") |> File.read!() |> parse_toml!()

      for path <- [
            flowgger["output"]["nats_tls_ca_file"],
            flowgger["output"]["nats_tls_cert"],
            flowgger["output"]["nats_tls_key"],
            flowgger["grpc"]["cert_file"],
            flowgger["grpc"]["key_file"],
            flowgger["grpc"]["ca_file"],
            launcher["rules"]["nats"]["tls"]["cert_file"],
            launcher["rules"]["nats"]["tls"]["key_file"],
            launcher["rules"]["nats"]["tls"]["ca_file"]
          ] do
        assert File.regular?(installed_path(installed, path))
      end

      log = File.read!(Path.join(installed, "systemctl.log"))
      assert log =~ "stop serviceradar-log-collector"
      assert log =~ "start serviceradar-log-collector"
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

  describe "update_command/3" do
    defp run_download(package, command, files \\ []) do
      {:ok, tarball} =
        CollectorBundleGenerator.create_tarball(package, sample_nats_creds(), nil,
          nats_url: "nats://nats.example.org:4222"
        )

      assert {:ok, entries} = :erl_tar.table({:binary, tarball}, [:compressed, :verbose])

      assert Enum.any?(entries, fn {name, _, _, _, mode, _, _} ->
               String.ends_with?(to_string(name), "/creds/nats.creds") and Bitwise.band(mode, 0o777) == 0o600
             end)

      run_update_command(command, tarball, token: "runtime-signed-token", certificate_files: files)
    end

    defp assert_updater_started(status, output, exec_lines) do
      assert ["sudo sh -c " <> _, "sudo ./update.sh"] = exec_lines
      assert output =~ "ServiceRadar Collector Update"
      assert output =~ "Collector Type: log-collector"
      assert status == 1, output
      assert output =~ "must be run as root" or output =~ "Service serviceradar-log-collector not found"
    end

    test "reports host certificate state before requesting a one-use bundle" do
      package = sample_flowgger_package()
      command = CollectorBundleGenerator.update_command(package, "", base_url: "https://collector.example.org")
      certs = [{"collector.pem", "cert"}, {"ca-chain.pem", "ca"}]
      empty = [{"collector-key.pem", ""} | certs]
      complete = [{"collector-key.pem", "key"} | certs]

      for {files, state} <- [{[], "absent"}, {certs, "partial"}, {empty, "partial"}, {complete, "complete"}] do
        {_, _, args, _} = run_download(package, command, files)
        assert "x-serviceradar-host-certs: #{state}" in args
        refute Enum.any?(args, &String.starts_with?(&1, "x-serviceradar-skip-overwrite"))
      end
    end

    test "uses the public collector bundle path for standard collectors" do
      package = sample_flowgger_package()

      command =
        CollectorBundleGenerator.update_command(
          package,
          "sentinel-token-value",
          base_url: "https://demo.serviceradar.cloud"
        )

      refute command =~ "sentinel-token-value"

      {status, output, curl_args, exec_lines} =
        run_download(package, command)

      assert "POST" in curl_args
      assert "x-serviceradar-download-token: runtime-signed-token" in curl_args

      assert List.last(curl_args) ==
               "https://demo.serviceradar.cloud/api/collectors/#{package.id}/bundle"

      assert_updater_started(status, output, exec_lines)
    end

    test "uses deploy.sh for falcosidekick bundles" do
      package = sample_falcosidekick_package()

      command =
        CollectorBundleGenerator.update_command(
          package,
          "sentinel-token-value",
          base_url: "https://demo.serviceradar.cloud"
        )

      refute command =~ "sentinel-token-value"

      {status, output, curl_args, exec_lines} =
        run_download(package, command)

      assert "POST" in curl_args
      assert "x-serviceradar-download-token: runtime-signed-token" in curl_args

      assert List.last(curl_args) ==
               "https://demo.serviceradar.cloud/api/collectors/#{package.id}/bundle"

      refute Enum.any?(curl_args, &String.starts_with?(&1, "x-serviceradar-host-certs"))
      assert status == 0, output
      assert output =~ "ServiceRadar Falcosidekick Deploy"
      assert Enum.any?(exec_lines, &String.starts_with?(&1, "helm upgrade --install "))
      refute Enum.any?(exec_lines, &String.starts_with?(&1, "sudo "))
    end

    test "quotes bundle URLs as shell literals" do
      marker = Path.join(System.tmp_dir!(), "update-cmd-injection-#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf(marker) end)

      package = sample_flowgger_package()

      command =
        CollectorBundleGenerator.update_command(
          package,
          "download-token",
          base_url: "https://demo.serviceradar.cloud/$(touch #{marker})"
        )

      {status, output, curl_args, exec_lines} =
        run_download(package, command)

      refute File.exists?(marker)

      assert List.last(curl_args) ==
               "https://demo.serviceradar.cloud/$(touch #{marker})/api/collectors/#{package.id}/bundle"

      assert_updater_started(status, output, exec_lines)
    end
  end
end
