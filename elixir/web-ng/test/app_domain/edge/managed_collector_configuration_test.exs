defmodule ServiceRadarWebNG.Edge.ManagedCollectorConfigurationTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Edge.CollectorPackage
  alias ServiceRadarWebNG.Edge.CollectorBundleGenerator

  @moduletag :db_free

  test "managed transport uses fixed current certificate paths and signed policy, without private material" do
    component = %{component_id: "example-collector", component_type: "flow-collector", partition_id: "example-partition"}
    package = %CollectorPackage{id: "3a000000-0000-4000-8000-000000000001", collector_type: :sflow, config_overrides: %{}}

    config =
      package
      |> CollectorBundleGenerator.managed_configuration(component, %{version: 1})
      |> Map.fetch!("flow-collector.json")
      |> Jason.decode!()

    assert config["listeners"] == [
             %{"protocol" => "sflow", "listen_addr" => "0.0.0.0:6343", "subject" => "flows.raw.sflow"}
           ]

    assert config["security"]["tls"]["cert_file"] ==
             "/etc/serviceradar/managed-components/example-collector/current/client/component.pem"

    assert config["security"]["cert_policy_local_leaf_file"] ==
             "/etc/serviceradar/managed-components/example-collector/local-leaf.json"

    assert config["security"]["cert_policy_file"] == "/etc/serviceradar/managed-components/policy.json"
    refute Map.has_key?(config, "nats_creds_file")

    component = %{component | component_type: "log-collector"}
    package = %{package | collector_type: :otel}
    files = CollectorBundleGenerator.managed_configuration(package, component, nil)
    launcher = parse_toml!(files["log-collector.toml"])
    flowgger = parse_toml!(files["flowgger.toml"])
    otel = parse_toml!(files["otel.toml"])

    assert launcher["otel"]["enabled"] == true
    assert launcher["flowgger"]["enabled"] == false
    refute Map.has_key?(launcher, "rules")

    assert flowgger["output"]["nats_subject"] == "logs.normalized.syslog"

    assert flowgger["output"]["nats_tls_cert"] ==
             "/etc/serviceradar/managed-components/example-collector/current/client/component.pem"

    refute Map.has_key?(flowgger["output"], "nats_creds_file")
    refute Map.has_key?(flowgger["output"], "nats_cert_policy_local_leaf_file")

    assert otel["nats"]["tls"]["cert_file"] ==
             "/etc/serviceradar/managed-components/example-collector/current/client/component.pem"

    refute Map.has_key?(otel["nats"], "creds_file")
    refute Map.has_key?(otel["nats"]["tls"], "cert_policy_local_leaf_file")

    for file <- ["log-collector.toml", "flowgger.toml", "otel.toml"] do
      refute files[file] =~ "PRIVATE KEY"
    end
  end

  test "managed edge syslog log-collector configures hub rules bucket and TLS" do
    component = %{
      component_id: "example-collector",
      component_type: "log-collector",
      partition_id: "example-partition",
      edge_site_id: "11111111-2222-3333-4444-555555555555"
    }

    package = %CollectorPackage{
      id: "3a000000-0000-4000-8000-000000000005",
      collector_type: :flowgger,
      config_overrides: %{}
    }

    files = CollectorBundleGenerator.managed_configuration(package, component, nil)
    launcher = parse_toml!(files["log-collector.toml"])

    assert launcher["flowgger"]["enabled"] == true
    assert launcher["otel"]["enabled"] == false
    assert launcher["rules"]["stream_name"] == "events"
    assert launcher["rules"]["subject"] == "logs.syslog"
    assert launcher["rules"]["nats"]["domain"] == "hub"
    assert launcher["rules"]["nats"]["bucket"] == "serviceradar-zen-rules"

    assert launcher["rules"]["nats"]["tls"] == %{
             "cert_file" => "/etc/serviceradar/managed-components/example-collector/current/client/component.pem",
             "key_file" => "/etc/serviceradar/managed-components/example-collector/current/client/component-key.pem",
             "ca_file" => "/etc/serviceradar/managed-components/example-collector/current/client/root.pem"
           }

    unbound_launcher =
      package
      |> CollectorBundleGenerator.managed_configuration(%{component | edge_site_id: nil}, nil)
      |> Map.fetch!("log-collector.toml")
      |> parse_toml!()

    assert unbound_launcher["rules"]["subject"] == "logs.syslog"
    assert unbound_launcher["rules"]["nats"]["bucket"] == "serviceradar-zen-rules"
    refute Map.has_key?(unbound_launcher["rules"]["nats"], "domain")
  end

  test "managed otel domain is on the nats table the collector deserializes" do
    component = %{
      component_id: "example-collector",
      component_type: "log-collector",
      partition_id: "example-partition",
      edge_site_id: "11111111-2222-3333-4444-555555555555"
    }

    package = %CollectorPackage{id: "3a000000-0000-4000-8000-000000000004", collector_type: :otel, config_overrides: %{}}

    otel =
      package
      |> CollectorBundleGenerator.managed_configuration(component, %{})
      |> Map.fetch!("otel.toml")
      |> parse_toml!()

    assert otel["nats"]["domain"] == "edge_11111111222233334444555555555555"
    refute Map.has_key?(otel["nats"]["tls"], "domain")

    assert otel["nats"]["tls"]["cert_file"] ==
             "/etc/serviceradar/managed-components/example-collector/current/client/component.pem"

    assert otel["nats"]["tls"]["cert_policy_file"] == "/etc/serviceradar/managed-components/policy.json"
  end

  test "every managed collector selects its site's JetStream domain" do
    component = %{
      component_id: "example-component",
      component_type: "log-collector",
      partition_id: "example-partition",
      edge_site_id: "00000000-0000-4000-8000-000000000123"
    }

    package = %CollectorPackage{id: "3a000000-0000-4000-8000-000000000003", collector_type: :otel, config_overrides: %{}}
    files = CollectorBundleGenerator.managed_configuration(package, component, nil)
    flowgger = parse_toml!(files["flowgger.toml"])
    otel = parse_toml!(files["otel.toml"])
    assert flowgger["output"]["nats_domain"] == "edge_00000000000040008000000000000123"
    assert otel["nats"]["domain"] == "edge_00000000000040008000000000000123"

    for {service, file} <- [
          {"flow-collector", "flow-collector.json"},
          {"trapd", "trapd.json"},
          {"bmp-collector", "bmp-collector.json"}
        ] do
      config =
        package
        |> CollectorBundleGenerator.managed_configuration(%{component | component_type: service}, nil)
        |> Map.fetch!(file)
        |> Jason.decode!()

      assert config["nats_domain"] == "edge_00000000000040008000000000000123"

      if service == "trapd" do
        assert config["partition"] == component.partition_id
        assert Map.take(config, ["subject", "stream_name", "stream_replicas", "output_format"]) == %{}
      end

      unbound =
        package
        |> CollectorBundleGenerator.managed_configuration(
          %{component | component_type: service, edge_site_id: nil},
          nil
        )
        |> Map.fetch!(file)
        |> Jason.decode!()

      refute Map.has_key?(unbound, "nats_domain")
    end
  end

  defp parse_toml!(content) do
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
end
