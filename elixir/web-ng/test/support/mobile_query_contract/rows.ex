defmodule ServiceRadarWebNGWeb.MobileQueryContract.Rows do
  @moduledoc """
  Two invented rows for each answer of `MobileQueryContract`, with the types the database
  drivers return. Columns that are left out are null.
  """

  @device "sr:00000000-0000-4000-8000-0000000000d1"
  @trace "0123456789abcdef0123456789abcdef"
  @ingest %{"ingest_identity" => "", "ingest_agent_id" => "", "ingest_partition" => ""}

  def rows("devices") do
    [
      %{
        "uid" => @device,
        "type_id" => 12,
        "type" => "Switch",
        "name" => "Access switch 1",
        "hostname" => "host01.example.com",
        "ip" => "192.0.2.10",
        "mac" => "00:00:5E:00:53:01",
        "vendor_name" => "Example Corp",
        "model" => "EX-48",
        "first_seen_time" => ~U[2026-05-01 08:00:00.000000Z],
        "last_seen_time" => ~U[2026-06-12 11:58:30.123456Z],
        "created_time" => ~U[2026-05-01 08:00:00.000000Z],
        "modified_time" => ~U[2026-06-12 11:58:30.123456Z],
        "is_managed" => true,
        "os" => %{"name" => "Example OS", "version" => "2.1"},
        "hw_info" => %{"serial_number" => "EXAMPLE-0001"},
        "network_interfaces" => [%{"name" => "eth0", "ip" => "192.0.2.10"}],
        "agent_list" => [],
        "gateway_id" => "gateway-site01",
        "agent_id" => "agent-site01",
        "discovery_sources" => ["mapper", "sweep"],
        "is_available" => true,
        "availability_state" => "available",
        "availability_changed_at" => ~N[2026-06-10 09:15:00.000000],
        "availability_conflict" => false,
        "is_active" => true,
        "tags" => %{"site" => "SITE01"},
        "metadata" => %{"snmp_location" => "SITE01 Hall A"},
        "has_location" => false,
        "location_pinned" => false,
        "partition" => "default"
      },
      %{
        "uid" => "sr:00000000-0000-4000-8000-0000000000d2",
        "type_id" => 0,
        "ip" => "192.0.2.11",
        "created_time" => ~U[2026-06-11 10:00:00.000000Z],
        "modified_time" => ~U[2026-06-11 10:00:00.000000Z],
        "availability_state" => "unknown",
        "availability_conflict" => false,
        "has_location" => false,
        "location_pinned" => false,
        "partition" => "default"
      }
    ]
  end

  def rows("alerts") do
    [
      %{
        "id" => uuid("0000000000e1"),
        "title" => "CPU usage is high on host01.example.com",
        "description" => "CPU usage was above 90 % for 5 minutes",
        "severity" => "critical",
        "status" => "escalated",
        "source_type" => "device",
        "source_id" => @device,
        "device_uid" => @device,
        "agent_uid" => "agent-site01",
        "metric_name" => "cpu.usage_percent",
        "metric_value" => 97.5,
        "threshold_value" => 90.0,
        "comparison" => "greater_than",
        "triggered_at" => ~U[2026-06-12 11:40:00Z],
        "escalated_at" => ~U[2026-06-12 11:50:00Z],
        "escalation_level" => 1,
        "escalation_reason" => "Not acknowledged for 10 minutes",
        "notification_count" => 2,
        "last_notification_at" => ~U[2026-06-12 11:50:01Z],
        "snooze_until" => ~U[2026-06-12 13:00:00.000000Z],
        "metadata" => %{"site" => "SITE01"},
        "tags" => ["cpu"],
        "created_at" => ~U[2026-06-12 11:40:00.250000Z],
        "updated_at" => ~U[2026-06-12 11:50:01.000000Z]
      },
      %{
        "id" => uuid("0000000000e2"),
        "title" => "Service check failed",
        "severity" => "warning",
        "status" => "pending",
        "triggered_at" => ~U[2026-06-12 10:05:00Z],
        "created_at" => ~U[2026-06-12 10:05:00.000000Z],
        "updated_at" => ~U[2026-06-12 10:05:00.000000Z]
      }
    ]
  end

  def rows("logs") do
    [
      Map.merge(@ingest, %{
        "timestamp" => ~U[2026-06-12 11:59:58.123456Z],
        "observed_timestamp" => ~U[2026-06-12 11:59:58.200000Z],
        "id" => uuid("000000000101"),
        "trace_id" => @trace,
        "span_id" => "0123456789abcdef",
        "trace_flags" => 1,
        "severity_text" => "ERROR",
        "severity_number" => 17,
        "body" => "connection refused\nwhile calling 192.0.2.20:8443",
        "event_name" => "http.client.error",
        "source" => "otel",
        "service_name" => "checkout-api",
        "service_version" => "1.4.0",
        "service_instance" => "checkout-api-1",
        "scope_name" => "http.client",
        "scope_version" => "1.0.0",
        "attributes" => ~s({"http.method":"POST","retry":2}),
        "resource_attributes" => ~s({"host.name":"host01.example.com"}),
        "created_at" => ~U[2026-06-12 11:59:59.000000Z],
        "source_ip" => "192.0.2.10"
      }),
      Map.merge(@ingest, %{
        "timestamp" => ~U[2026-06-12 11:59:57.000000Z],
        "id" => uuid("000000000102"),
        "created_at" => ~U[2026-06-12 11:59:58.000000Z]
      })
    ]
  end

  def rows("events") do
    [
      %{
        "time" => ~U[2026-06-12 11:55:00.000000Z],
        "id" => uuid("000000000201"),
        "class_uid" => 3002,
        "category_uid" => 3,
        "type_uid" => 300_201,
        "activity_id" => 1,
        "activity_name" => "Logon",
        "severity_id" => 4,
        "severity" => "High",
        "message" => "Failed login for operator",
        "status_id" => 2,
        "status" => "Failure",
        "status_code" => "401",
        "status_detail" => "Wrong password",
        "metadata" => %{"product" => %{"name" => "Example product"}, "version" => "1.3.0"},
        "observables" => [%{"name" => "src_endpoint.ip", "value" => "198.51.100.7"}],
        "trace_id" => @trace,
        "span_id" => "0123456789abcdef",
        "actor" => %{"user" => %{"name" => "operator"}},
        "device" => %{"uid" => @device, "hostname" => "host01.example.com"},
        "src_endpoint" => %{"ip" => "198.51.100.7", "port" => 51_514},
        "dst_endpoint" => %{"ip" => "192.0.2.10", "port" => 22},
        "log_name" => "auth",
        "log_provider" => "sshd",
        "log_level" => "warning",
        "log_version" => "1",
        "unmapped" => %{"attempt" => 3},
        "raw_data" => ~s({"msg":"Failed login"}),
        "created_at" => ~U[2026-06-12 11:55:01.000000Z]
      },
      %{
        "time" => ~U[2026-06-12 11:50:00.000000Z],
        "id" => uuid("000000000202"),
        "class_uid" => 1008,
        "category_uid" => 1,
        "type_uid" => 100_800,
        "activity_id" => 0,
        "metadata" => %{},
        "observables" => [],
        "actor" => %{},
        "device" => %{},
        "src_endpoint" => %{},
        "dst_endpoint" => %{},
        "unmapped" => %{},
        "created_at" => ~U[2026-06-12 11:50:01.000000Z]
      }
    ]
  end

  def rows("traces") do
    [
      %{
        "timestamp" => ~U[2026-06-12 11:59:00.000000Z],
        "trace_id" => @trace,
        "root_span_id" => "0123456789abcdef",
        "root_span_name" => "POST /checkout",
        "root_service_name" => "checkout-api",
        "root_service_namespace" => "shop",
        "deployment_environment" => "test",
        "root_span_kind" => 2,
        "start_time_unix_nano" => 1_781_265_540_000_000_000,
        "end_time_unix_nano" => 1_781_265_541_250_500_000,
        "duration_ms" => 1250.5,
        "status_code" => 2,
        "status_message" => "payment failed",
        "service_set" => ["checkout-api", "payment-api"],
        "span_count" => 7,
        "error_count" => 1
      },
      %{
        "timestamp" => ~U[2026-06-12 11:58:00.000000Z],
        "trace_id" => "fedcba9876543210fedcba9876543210",
        "span_count" => 1,
        "error_count" => 0
      }
    ]
  end

  def rows("spans") do
    dropped = %{"dropped_attributes_count" => 0, "dropped_events_count" => 0, "dropped_links_count" => 0}
    always = Map.merge(@ingest, dropped)

    [
      Map.merge(always, %{
        "timestamp" => ~U[2026-06-12 11:59:00.000000Z],
        "trace_id" => @trace,
        "span_id" => "0123456789abcdef",
        "name" => "POST /checkout",
        "kind" => 2,
        "start_time_unix_nano" => 1_781_265_540_000_000_000,
        "end_time_unix_nano" => 1_781_265_541_250_500_000,
        "service_name" => "checkout-api",
        "service_version" => "1.4.0",
        "service_instance" => "checkout-api-1",
        "service_namespace" => "shop",
        "deployment_environment" => "test",
        "scope_name" => "http.server",
        "status_code" => 2,
        "status_message" => "payment failed",
        "attributes" => ~s({"http.method":"POST"}),
        "resource_attributes" => ~s({"host.name":"host01.example.com"}),
        "events" => "[]",
        "links" => "[]",
        "created_at" => ~U[2026-06-12 11:59:02.000000Z]
      }),
      Map.merge(always, %{
        "timestamp" => ~U[2026-06-12 11:59:00.200000Z],
        "trace_id" => @trace,
        "span_id" => "1123456789abcdef",
        "parent_span_id" => "0123456789abcdef",
        "service_namespace" => "",
        "deployment_environment" => "",
        "created_at" => ~U[2026-06-12 11:59:02.000000Z]
      })
    ]
  end

  def rows("metrics") do
    [
      Map.merge(@ingest, %{
        "timestamp" => ~U[2026-06-12 11:59:00.000000Z],
        "trace_id" => @trace,
        "span_id" => "0123456789abcdef",
        "service_name" => "checkout-api",
        "span_name" => "POST /checkout",
        "span_kind" => "server",
        "duration_ms" => 1250.5,
        "duration_seconds" => 1.2505,
        "metric_type" => "http",
        "http_method" => "POST",
        "http_route" => "/checkout",
        "http_status_code" => "502",
        "is_slow" => true,
        "component" => "otel-collector",
        "level" => "warn",
        "unit" => "ms",
        "created_at" => ~U[2026-06-12 11:59:02.000000Z]
      }),
      Map.merge(@ingest, %{
        "timestamp" => ~U[2026-06-12 11:58:00.000000Z],
        "metric_type" => "span",
        "created_at" => ~U[2026-06-12 11:58:02.000000Z]
      })
    ]
  end

  # From StarRocks, whose DATETIME columns have no time zone.
  def rows("flows") do
    [
      %{
        "id" => "00000000-0000-4000-8000-000000000301",
        "time" => ~N[2026-06-12 11:59:00.000000],
        "device_uid" => @device,
        "src_endpoint_ip" => "192.0.2.10",
        "dst_endpoint_ip" => "2001:db8::1",
        "src_endpoint_port" => 51_514,
        "dst_endpoint_port" => 443,
        "protocol_num" => 6,
        "protocol_name" => "TCP",
        "protocol_group" => "tcp",
        "bytes_total" => 1_250_000,
        "packets_total" => 1800,
        "bytes_in" => 250_000,
        "bytes_out" => 1_000_000,
        "packets_in" => 800,
        "packets_out" => 1000,
        "sampling_rate" => 1,
        "direction_label" => "outbound",
        "sampler_address" => "192.0.2.1",
        "flow_source" => "netflow",
        "dst_service_label" => "https",
        "app" => "https",
        "src_as_number" => 64_496,
        "dst_as_number" => 64_497,
        "tcp_flags" => 27,
        "input_snmp" => 3,
        "output_snmp" => 4,
        "start_time" => ~N[2026-06-12 11:58:30.000000],
        "end_time" => ~N[2026-06-12 11:59:00.000000],
        "partition" => "default",
        "agent_id" => "agent-site01",
        "pid" => 4242,
        "uid" => 1000,
        "comm" => "checkout-api"
      },
      %{
        "id" => "00000000-0000-4000-8000-000000000302",
        "time" => ~N[2026-06-12 11:58:00.000000],
        "protocol_group" => "other",
        "bytes_total" => 0,
        "packets_total" => 0,
        "app" => "unknown"
      }
    ]
  end

  def rows("interfaces") do
    [
      %{
        "timestamp" => ~U[2026-06-12 11:55:00Z],
        "agent_id" => "agent-site01",
        "gateway_id" => "gateway-site01",
        "device_ip" => "192.0.2.10",
        "device_id" => @device,
        "interface_uid" => "ifindex:3",
        "if_index" => 3,
        "if_name" => "eth0",
        "if_descr" => "Ethernet 0",
        "if_alias" => "Uplink to SITE01 core",
        "if_type" => 6,
        "if_type_name" => "ethernetCsmacd",
        "interface_kind" => "physical",
        "if_speed" => 1_000_000_000,
        "speed_bps" => 10_000_000_000,
        "mtu" => 1500,
        "duplex" => "full",
        "if_phys_address" => "00:00:5E:00:53:01",
        "ip_addresses" => ["192.0.2.10", "2001:db8::10"],
        "if_admin_status" => 1,
        "if_oper_status" => 1,
        "metadata" => %{},
        "available_metrics" => [%{"name" => "ifHCInOctets", "supports_64bit" => true}],
        "created_at" => ~U[2026-05-01 08:00:00Z],
        "in_errors" => 0.0,
        "out_errors" => 12.0,
        "favorited" => true,
        "metrics_enabled" => true
      },
      %{
        "timestamp" => ~U[2026-06-12 11:55:00Z],
        "device_id" => @device,
        "interface_uid" => "ifindex:4",
        "created_at" => ~U[2026-05-01 08:00:00Z],
        "favorited" => false,
        "metrics_enabled" => false
      }
    ]
  end

  # One column whose value is the camera, built by PostgreSQL, so its times are text already.
  def rows("cameras") do
    [
      %{
        "payload" => %{
          "id" => "00000000-0000-4000-8000-0000000000c1",
          "device_uid" => @device,
          "vendor" => "Example Corp",
          "vendor_camera_id" => "camera-1",
          "display_name" => "SITE01 entrance",
          "assigned_agent_id" => "agent-site01",
          "assigned_gateway_id" => "gateway-site01",
          "availability_status" => "available",
          "availability_reason" => nil,
          "last_activity_at" => "2026-06-12T11:59:00+00:00",
          "last_event_at" => "2026-06-12T11:30:00+00:00",
          "last_event_type" => "motion",
          "inserted_at" => "2026-05-01T08:00:00+00:00",
          "updated_at" => "2026-06-12T11:59:00+00:00",
          "missing_since" => nil,
          "retired_at" => nil,
          "retired_reason" => nil,
          "lifecycle_state" => "active",
          "stream_profiles" => [
            %{
              "id" => "00000000-0000-4000-8000-0000000000c9",
              "profile_name" => "main",
              "vendor_profile_id" => "profile-1",
              "codec_hint" => "h264",
              "container_hint" => nil,
              "rtsp_transport" => "tcp",
              "last_seen_at" => "2026-06-12T11:59:00+00:00"
            }
          ]
        }
      },
      %{
        "payload" => %{
          "id" => "00000000-0000-4000-8000-0000000000c2",
          "device_uid" => @device,
          "vendor" => "Example Corp",
          "vendor_camera_id" => "camera-2",
          "display_name" => nil,
          "assigned_agent_id" => nil,
          "assigned_gateway_id" => nil,
          "availability_status" => nil,
          "availability_reason" => nil,
          "last_activity_at" => nil,
          "last_event_at" => nil,
          "last_event_type" => nil,
          "inserted_at" => "2026-05-01T08:00:00+00:00",
          "updated_at" => "2026-05-01T08:00:00+00:00",
          "missing_since" => nil,
          "retired_at" => nil,
          "retired_reason" => nil,
          "lifecycle_state" => "active",
          "stream_profiles" => []
        }
      }
    ]
  end

  # `bucket:` queries truncate the time without a time zone.
  def rows("series") do
    [
      %{"timestamp" => ~N[2026-06-12 11:45:00.000000], "series" => "ifHCInOctets", "value" => 125_000.5},
      %{"timestamp" => ~N[2026-06-12 11:45:00.000000], "series" => "ifHCOutOctets"}
    ]
  end

  # PostgreSQL sends a uuid as 16 bytes.
  defp uuid(tail), do: Ecto.UUID.dump!("00000000-0000-4000-8000-" <> tail)
end
