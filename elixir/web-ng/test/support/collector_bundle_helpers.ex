defmodule ServiceRadarWebNG.CollectorBundleHelpers do
  @moduledoc false
  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [on_exit: 1]

  alias ServiceRadar.Edge.CollectorPackage

  def install_bundle(tarball, opts \\ []) do
    files =
      Map.new(extract_files(tarball), fn {name, content} ->
        relative = name |> String.split("/", parts: 2) |> List.last()
        {relative, content}
      end)

    install_files(files, opts)
  end

  def install_files(files, opts \\ []) when is_map(files) do
    service = Keyword.get(opts, :service, "serviceradar-log-collector")
    host_certs? = Keyword.get(opts, :host_certs, false)
    root = Path.join(System.tmp_dir!(), "collector-update-#{System.unique_integer([:positive])}")
    bundle = Path.join(root, "bundle")
    config = Path.join(root, "etc")
    bin = Path.join(root, "bin")
    log = Path.join(config, "systemctl.log")

    on_exit(fn -> File.rm_rf!(root) end)

    File.mkdir_p!(bundle)
    File.mkdir_p!(bin)
    File.mkdir_p!(config)
    File.write!(log, "")

    if host_certs? do
      certs = Path.join(config, "certs")
      File.mkdir_p!(certs)
      File.write!(Path.join(certs, "collector.pem"), "host-cert-pem\n")
      File.write!(Path.join(certs, "collector-key.pem"), "host-key-pem\n")
      File.write!(Path.join(certs, "ca-chain.pem"), "host-ca-pem\n")
    end

    Enum.each(files, fn {relative, content} ->
      dest = Path.join(bundle, relative)
      File.mkdir_p!(Path.dirname(dest))
      File.write!(dest, content)
    end)

    script_path = Path.join(bundle, "update.sh")

    script =
      script_path
      |> File.read!()
      |> String.replace(~s([ "$EUID" -ne 0 ]), ~s([ "$SR_TEST_EUID" -ne 0 ]))
      |> String.replace("/usr/local/bin/srctl", "srctl")

    File.write!(script_path, script)
    File.write!(Path.join(bin, "systemctl"), stub_systemctl(log, service))
    File.chmod!(Path.join(bin, "systemctl"), 0o755)

    # Keep the real CLI argument parser, validation, ownership and file writes.
    # Redirect only the installation destinations into this test's host tree.
    File.write!(Path.join(bin, "srctl"), """
    #!/bin/bash
    exec "$SRCTL_BINARY" "$@" --config-dir "$SR_CONFIG" --creds-dir "$SR_CONFIG/creds" --cert-dir "$SR_CONFIG/certs"
    """)

    File.chmod!(Path.join(bin, "srctl"), 0o755)

    env = [
      {"PATH", bin <> ":" <> System.get_env("PATH", "")},
      {"SR_TEST_EUID", "0"},
      {"SR_CONFIG", config},
      {"SRCTL_BINARY", srctl_binary()}
    ]

    {output, status} = System.cmd("bash", [script_path], env: env, stderr_to_stdout: true)

    if status == 0 do
      {:ok, config}
    else
      {:error, {status, output, config}}
    end
  end

  defp srctl_binary do
    binary =
      System.get_env("SRCTL_BINARY") ||
        Path.join([
          System.get_env("TEST_SRCDIR", ""),
          System.get_env("TEST_WORKSPACE", "_main"),
          "go/cmd/cli/srctl_/srctl"
        ])

    assert File.regular?(binary), "Build //go/cmd/cli:srctl and set SRCTL_BINARY to its executable for Mix"
    Path.expand(binary)
  end

  def assert_falcosidekick_runtime_certs_values(values_yaml) do
    values = YamlElixir.read_from_string!(values_yaml)
    assert length(values["extraVolumes"]) == 1
    cert_volume = Enum.find(values["extraVolumes"], &(&1["name"] == "serviceradar-certs"))
    cert_mount = Enum.find(values["extraVolumeMounts"], &(&1["name"] == "serviceradar-certs"))

    assert cert_volume["secret"] == %{
             "secretName" => "serviceradar-runtime-certs",
             "items" => [
               %{"key" => "root.pem", "path" => "root.pem"},
               %{"key" => "falcosidekick.pem", "path" => "falcosidekick.pem"},
               %{"key" => "falcosidekick-key.pem", "path" => "falcosidekick-key.pem"}
             ]
           }

    assert cert_mount == %{
             "name" => "serviceradar-certs",
             "mountPath" => "/etc/serviceradar/certs",
             "readOnly" => true
           }

    config = values["config"]
    assert config["nats"]["mutualtls"] == true
    assert config["nats"]["checkcert"] == true
    assert config["tlsclient"] == %{"cacertfile" => "/etc/serviceradar/certs/root.pem"}

    assert config["mutualtlsclient"] == %{
             "cacertfile" => "/etc/serviceradar/certs/root.pem",
             "certfile" => "/etc/serviceradar/certs/falcosidekick.pem",
             "keyfile" => "/etc/serviceradar/certs/falcosidekick-key.pem"
           }

    assert config["templatedfields"] == %{
             "serviceradar.agent_id" => ~s({{ with index . "k8s.node.name" }}agent-{{ . }}{{ end }})
           }

    assert config["otlp"]["metrics"]["extraenvvars"] == %{
             "OTEL_EXPORTER_OTLP_METRICS_CERTIFICATE" => "/etc/serviceradar/certs/root.pem",
             "OTEL_EXPORTER_OTLP_METRICS_CLIENT_CERTIFICATE" => "/etc/serviceradar/certs/falcosidekick.pem",
             "OTEL_EXPORTER_OTLP_METRICS_CLIENT_KEY" => "/etc/serviceradar/certs/falcosidekick-key.pem"
           }

    values
  end

  def run_falcosidekick_deploy(files, opts \\ []) when is_map(files) do
    secret_present? = Keyword.get(opts, :secret_present, true)
    root = Path.join(System.tmp_dir!(), "falco-deploy-#{System.unique_integer([:positive])}")
    bundle = Path.join(root, "bundle")
    bin = Path.join(root, "bin")
    log = Path.join(root, "commands.log")

    on_exit(fn -> File.rm_rf!(root) end)

    File.mkdir_p!(bundle)
    File.mkdir_p!(bin)
    File.write!(log, "")

    Enum.each(files, fn {name, content} ->
      relative =
        case String.split(name, "/", parts: 2) do
          ["collector-package-" <> _, rest] -> rest
          _ -> name
        end

      dest = Path.join(bundle, relative)
      File.mkdir_p!(Path.dirname(dest))
      File.write!(dest, content)
    end)

    stub_deployment_tools(bin, log, secret_present?)

    env =
      System.get_env()
      |> Map.put("PATH", bin <> ":" <> System.get_env("PATH", ""))
      |> Map.to_list()

    script_path = Path.join(bundle, "deploy.sh")
    {output, status} = System.cmd("bash", [script_path], env: env, stderr_to_stdout: true)
    commands = log |> File.read!() |> String.split("\n", trim: true)
    {status, output, commands, bundle}
  end

  defp stub_deployment_tools(bin, log, secret_present?) do
    kubectl = """
    #!/bin/bash
    printf 'kubectl %s\\n' "$*" >> "#{log}"
    if [ "$1" = "get" ] && [ "$2" = "secret" ]; then
      #{if secret_present?, do: "exit 0", else: "exit 1"}
    fi
    exit 0
    """

    helm = """
    #!/bin/bash
    printf 'helm %s\\n' "$*" >> "#{log}"
    if [ "$1" = "repo" ] && [ "$2" = "list" ]; then
      echo "falcosecurity https://falcosecurity.github.io/charts"
    fi
    exit 0
    """

    File.write!(Path.join(bin, "kubectl"), kubectl)
    File.write!(Path.join(bin, "helm"), helm)
    File.chmod!(Path.join(bin, "kubectl"), 0o755)
    File.chmod!(Path.join(bin, "helm"), 0o755)
  end

  def run_update_command(command, tarball, opts \\ []) do
    token = Keyword.get(opts, :token, "runtime-download-token")
    root = Path.join(System.tmp_dir!(), "update-cmd-#{System.unique_integer([:positive])}")
    work = Path.join(root, "work")
    bin = Path.join(root, "bin")
    curl_log = Path.join(root, "curl.log")
    exec_log = Path.join(root, "exec.log")
    archive = Path.join(root, "bundle.tar.gz")

    on_exit(fn -> File.rm_rf!(root) end)

    File.mkdir_p!(work)
    File.mkdir_p!(bin)
    File.write!(curl_log, "")
    File.write!(exec_log, "")

    File.write!(archive, tarball)
    stub_deployment_tools(bin, exec_log, true)

    curl = """
    #!/bin/bash
    for arg in "$@"; do
      printf '%s\\n' "$arg" >> "#{curl_log}"
    done
    cat "#{archive}"
    """

    sudo = """
    #!/bin/bash
    printf 'sudo %s\\n' "$*" >> "#{exec_log}"
    exit 1
    """

    File.write!(Path.join(bin, "curl"), curl)
    File.write!(Path.join(bin, "sudo"), sudo)
    File.chmod!(Path.join(bin, "curl"), 0o755)
    File.chmod!(Path.join(bin, "sudo"), 0o755)

    env =
      System.get_env()
      |> Map.put("PATH", bin <> ":" <> System.get_env("PATH", ""))
      |> Map.put("SERVICERADAR_DOWNLOAD_TOKEN", token)
      |> Map.to_list()

    {output, status} = System.cmd("bash", ["-c", command], cd: work, env: env, stderr_to_stdout: true)
    curl_args = curl_log |> File.read!() |> String.split("\n", trim: true)
    exec_lines = exec_log |> File.read!() |> String.split("\n", trim: true)
    {status, output, curl_args, exec_lines}
  end

  # Capture sudo's argv with expansion and shell quoting handled by Bash.
  # No privileged commands or real network requests can run here.
  def run_enrollment_command(command, opts \\ []) do
    grep_bin = System.find_executable("grep") || raise "grep executable not found"

    units =
      Keyword.get(opts, :units, [
        "serviceradar-log-collector.service",
        "serviceradar-trapd.service",
        "serviceradar-flow-collector.service"
      ])

    unit_lines = Enum.map_join(units, "\n", &"#{&1} enabled")

    script = """
    PATH=/nonexistent
    grep() { #{inspect(grep_bin)} "$@"; }
    systemctl() {
      if [ "$1" = "list-unit-files" ]; then
        printf '%s\\n' "$SR_TEST_UNITS"
      fi
    }
    sudo() {
      printf '%s\\n' "$@"
      if [ "$1" = env ]; then return #{Keyword.get(opts, :exit_status, 0)}; fi
    }
    ( #{command}
    ) <<< "$SR_TEST_INPUT"
    """

    env = [
      {"BASH_ENV", nil},
      {"SR_TEST_INPUT", Keyword.get(opts, :input, "prompted-token")},
      {"SR_TEST_UNITS", unit_lines},
      {"SERVICERADAR_DOWNLOAD_TOKEN", opts[:token]},
      {"SERVICERADAR_ONBOARDING_TOKEN_PUBLIC_KEY", opts[:public_key]}
    ]

    {output, status} = System.cmd("bash", ["--noprofile", "--norc", "-c", script], env: env, stderr_to_stdout: true)
    {status, String.split(output, "\n", trim: true)}
  end

  defp stub_systemctl(log, service) do
    """
    #!/bin/bash
    printf '%s\\n' "$*" >> "#{log}"
    if [ "$1" = "list-unit-files" ]; then
      printf '%s\\t%s\\n' "#{service}.service" enabled
    fi
    exit 0
    """
  end

  def assert_installed_tls(tls, installed, opts \\ []) do
    if Keyword.get(opts, :cert_dir, false) do
      dir = Path.join(installed, "certs")
      assert tls["cert_dir"] == dir
      assert File.dir?(dir)
    end

    for {field, filename} <- [
          {"cert_file", "collector.pem"},
          {"key_file", "collector-key.pem"},
          {"ca_file", "ca-chain.pem"}
        ] do
      path = Path.join([installed, "certs", filename])
      assert tls[field] == path
      assert File.regular?(path)
    end
  end

  def with_tls_certs(package) do
    %{package | tls_cert_pem: "cert-pem\n", ca_chain_pem: "ca-pem\n"}
  end

  def parse_toml!(content) do
    {doc, _path} =
      content
      |> String.split("\n")
      |> Enum.reduce({%{}, []}, fn raw_line, {doc, path} ->
        line = String.trim(raw_line)

        cond do
          line == "" or String.starts_with?(line, "#") ->
            {doc, path}

          String.starts_with?(line, "[") and String.ends_with?(line, "]") ->
            table_path =
              line
              |> String.slice(1..-2//1)
              |> String.split(".")
              |> Enum.map(&String.trim/1)

            {put_table(doc, table_path), table_path}

          true ->
            [raw_key, raw_value] = String.split(line, "=", parts: 2)
            key = String.trim(raw_key)
            value = raw_value |> String.trim() |> Jason.decode!()
            {put_nested(doc, path ++ [key], value), path}
        end
      end)

    doc
  end

  defp put_table(doc, [key]), do: Map.put_new(doc, key, %{})

  defp put_table(doc, [head | tail]) do
    Map.update(doc, head, put_table(%{}, tail), &put_table(&1, tail))
  end

  defp put_nested(doc, [key], value), do: Map.put(doc, key, value)

  defp put_nested(doc, [head | tail], value) do
    Map.update(doc, head, put_nested(%{}, tail, value), &put_nested(&1, tail, value))
  end

  def mode(path), do: Bitwise.band(File.stat!(path).mode, 0o777)

  def extract_files(tarball) do
    {:ok, files} = :erl_tar.extract({:binary, tarball}, [:compressed, :memory])

    Map.new(files, fn {name, content} ->
      {to_string(name), IO.iodata_to_binary(content)}
    end)
  end

  def assert_enrollment_examples(tarball) do
    readme = tarball |> extract_files() |> find_file("/README.md")
    [_, quick_start] = String.split(readme, "## Quick Start", parts: 2)
    [section | _] = String.split(quick_start, "## ", parts: 2)
    [[update], [enroll]] = Regex.scan(~r/```bash\n(.*?)```/s, section, capture: :all_but_first)

    assert {0, ["./update.sh"]} = run_enrollment_command(update)
    input = "https://core.example.com\nsynthetic-public-key\nsynthetic-token"

    enrollment = [
      "env",
      "SERVICERADAR_ONBOARDING_TOKEN_PUBLIC_KEY=synthetic-public-key",
      "/usr/local/bin/srctl",
      "enroll",
      "--force",
      "--core-url",
      "https://core.example.com",
      "--config-file",
      "flowgger.toml",
      "--token",
      "synthetic-token"
    ]

    assert {1, ["Install the serviceradar-log-collector package first."]} =
             run_enrollment_command(enroll, input: input, units: ["serviceradar-agent.service"])

    assert {7, ^enrollment} =
             run_enrollment_command(enroll,
               input: input,
               units: ["serviceradar-log-collector.service"],
               exit_status: 7
             )

    assert {0, args} =
             run_enrollment_command(enroll, input: input, units: ["serviceradar-log-collector.service"])

    assert args == enrollment ++ ["systemctl", "restart", "serviceradar-log-collector"]
  end

  def find_file(files, suffix) do
    Enum.find_value(files, fn {name, content} ->
      if String.ends_with?(name, suffix), do: content
    end)
  end

  def sample_falcosidekick_package do
    %CollectorPackage{
      id: "12345678-abcd-efgh-ijkl-1234567890ab",
      collector_type: :falcosidekick,
      site: "demo",
      inserted_at: ~U[2026-03-08 12:00:00Z],
      config_overrides: %{
        "namespace" => "demo",
        "release_name" => "falcosidekick-nats-auth"
      }
    }
  end

  def sample_otel_package(config_overrides \\ %{}) do
    %CollectorPackage{
      id: "87654321-dcba-hgfe-lkji-0987654321ba",
      collector_type: :otel,
      site: "demo",
      inserted_at: ~U[2026-03-08 12:00:00Z],
      config_overrides: config_overrides
    }
  end

  def sample_flowgger_package(config_overrides \\ %{}) do
    %CollectorPackage{
      id: "abcdef12-3456-7890-abcd-ef1234567890",
      collector_type: :flowgger,
      site: "SITE01",
      inserted_at: ~U[2030-10-06 03:20:29Z],
      config_overrides: config_overrides
    }
  end

  def restore_nats_url(nil), do: Application.delete_env(:serviceradar_web_ng, :nats_url)
  def restore_nats_url(value), do: Application.put_env(:serviceradar_web_ng, :nats_url, value)

  def sample_nats_creds do
    """
    -----BEGIN NATS USER JWT-----
    dGVzdC11c2VyLWp3dA==
    ------END NATS USER JWT------
    """
  end

  def sample_tls_key do
    """
    -----BEGIN PRIVATE KEY-----
    dGVzdC10bHMta2V5
    -----END PRIVATE KEY-----
    """
  end
end
