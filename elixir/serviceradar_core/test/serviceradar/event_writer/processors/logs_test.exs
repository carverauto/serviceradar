defmodule ServiceRadar.EventWriter.Processors.LogsTest do
  use ExUnit.Case, async: true

  alias Opentelemetry.Proto.Collector.Logs.V1.ExportLogsServiceRequest
  alias Opentelemetry.Proto.Common.V1.AnyValue
  alias Opentelemetry.Proto.Common.V1.InstrumentationScope
  alias Opentelemetry.Proto.Common.V1.KeyValue
  alias Opentelemetry.Proto.Logs.V1.LogRecord
  alias Opentelemetry.Proto.Logs.V1.ResourceLogs
  alias Opentelemetry.Proto.Logs.V1.ScopeLogs
  alias Opentelemetry.Proto.Resource.V1.Resource
  alias ServiceRadar.EventWriter.Processors.Logs

  describe "table_name/0" do
    test "returns correct table name" do
      assert Logs.table_name() == "logs"
    end
  end

  describe "parse_message/1" do
    test "parses valid OTEL log message" do
      json_data =
        Jason.encode!(%{
          "timestamp" => "2024-01-15T10:30:00Z",
          "trace_id" => "0123456789abcdef0123456789abcdef",
          "span_id" => "0123456789abcdef",
          "severity_text" => "INFO",
          "severity_number" => 9,
          "body" => "Application started successfully",
          "service_name" => "my-service",
          "service_version" => "1.0.0",
          "service_instance" => "instance-1",
          "scope_name" => "my-scope",
          "attributes" => %{"key" => "value"},
          "resource_attributes" => %{"host.name" => "server1"}
        })

      message = %{data: json_data, metadata: %{subject: "logs.app"}}

      result = Logs.parse_message(message)

      assert result.timestamp == ~U[2024-01-15 10:30:00.000000Z]
      assert result.trace_id == "0123456789abcdef0123456789abcdef"
      assert result.span_id == "0123456789abcdef"
      assert result.severity_text == "INFO"
      assert result.severity_number == 9
      assert result.body == "Application started successfully"
      assert result.service_name == "my-service"
      assert result.service_version == "1.0.0"
      assert result.service_instance == "instance-1"
      assert result.scope_name == "my-scope"
      assert result.attributes["key"] == "value"
      assert result.attributes["serviceradar.ingest"]["subject"] == "logs.app"
      assert result.resource_attributes == %{"host.name" => "server1"}
      assert result.id
      assert %DateTime{} = result.created_at
    end

    test "redacts sensitive NATS credentials before storing log rows" do
      json_data =
        Jason.encode!(%{
          "timestamp" => "2024-01-15T10:30:00Z",
          "severity_text" => "ERROR",
          "body" =>
            ~S|#{label => {gen_server,terminate},state => #{nkey_seed => <<"SENSITIVE_NKEY">>,jwt => <<"SENSITIVE_JWT">>}}|,
          "attributes" => %{
            "jwt" => "SENSITIVE_ATTR_JWT",
            "nested" => %{"nkey_seed" => "SENSITIVE_NESTED_SEED"},
            "safe" => "kept"
          },
          "resource_attributes" => %{"service.name" => "web-ng"}
        })

      result = Logs.parse_message(%{data: json_data, metadata: %{subject: "logs.otel"}})

      assert result.body =~ ~s|nkey_seed => <<"[REDACTED]">>|
      assert result.body =~ ~s|jwt => <<"[REDACTED]">>|
      refute result.body =~ "SENSITIVE_NKEY"
      refute result.body =~ "SENSITIVE_JWT"
      assert result.attributes["jwt"] == "[REDACTED]"
      assert result.attributes["nested"]["nkey_seed"] == "[REDACTED]"
      assert result.attributes["safe"] == "kept"
    end

    test "redacts a raw `key` attribute that holds NUL" do
      data =
        Jason.encode!(%{
          "timestamp" => "2024-01-15T10:30:00Z",
          "body" => "synthetic record",
          "attributes" => %{"key" => "synthetic-secret\0", "note" => "a\0b"}
        })

      row = Logs.parse_message(%{data: data, metadata: %{subject: "logs.otel"}})

      assert %{"key" => "[REDACTED]", "note" => "a\uFFFDb"} = row.attributes
    end

    test "redacts a crash report's TURN and ICE credentials in every rendering" do
      # Invented values in the shape of a crashed TURN client: its password,
      # the HMAC key derived from it, and an ICE agent's passwords.
      key = :crypto.hash(:md5, "1700000000:synthetic-user:realm.example.com:synthetic-pass")
      [k1, k2, k3 | _] = :binary.bin_to_list(key)

      client = %{
        username: "1700000000:synthetic-user",
        password: "synthetic-turn-password",
        key: key,
        transactions: %{1 => %{integrity: {true, key}}},
        ice: %{local_pwd: "synthetic-local-pwd", remote_pwd: "synthetic-remote-pwd"}
      }

      erlang = IO.chardata_to_string(:io_lib.format(~c"~0tp", [{:badmatch, {:ok, client}}]))
      elixir = inspect({:ok, client}, pretty: true, limit: :infinity)

      json_data =
        Jason.encode!(%{
          "timestamp" => "2024-01-15T10:30:00Z",
          "severity_text" => "ERROR",
          "body" => "GenServer terminating\n" <> elixir,
          "attributes" => %{
            "crash_reason" => erlang,
            "reason" => erlang,
            "elixir_translation" => elixir
          }
        })

      result = Logs.parse_message(%{data: json_data, metadata: %{subject: "logs.otel"}})
      stored = Jason.encode!([result.body, result.attributes])

      for secret <- [
            "synthetic-turn-password",
            "synthetic-local-pwd",
            "synthetic-remote-pwd",
            "#{k1}, #{k2}, #{k3}",
            "#{k1},#{k2},#{k3}"
          ] do
        refute stored =~ secret
      end

      refute stored =~ "[REDACTED]]"
      assert result.attributes["crash_reason"] =~ ~s(password => <<"[REDACTED]">>)
      assert result.body =~ ~s(password: "[REDACTED]")
      assert result.attributes["crash_reason"] =~ "1700000000:synthetic-user"
    end

    test "parses camelCase fields" do
      json_data =
        Jason.encode!(%{
          "traceId" => "ABCDEF0123456789ABCDEF0123456789",
          "spanId" => "ABCDEF0123456789",
          "severityText" => "ERROR",
          "severityNumber" => 17,
          "serviceName" => "camel-service",
          "serviceVersion" => "2.0.0",
          "serviceInstance" => "camel-instance",
          "scopeName" => "camel-scope",
          "scopeVersion" => "1.0.0",
          "resourceAttributes" => %{"env" => "prod"},
          "body" => "Error occurred"
        })

      message = %{data: json_data, metadata: %{}}

      result = Logs.parse_message(message)

      # Uppercase hex ids are downcased to the canonical form
      assert result.trace_id == "abcdef0123456789abcdef0123456789"
      assert result.span_id == "abcdef0123456789"
      assert result.severity_text == "ERROR"
      assert result.severity_number == 17
      assert result.service_name == "camel-service"
      assert result.scope_name == "camel-scope"
      assert result.scope_version == "1.0.0"
      assert result.body == "Error occurred"
    end

    test "extracts body from various fields" do
      result1 =
        Logs.parse_message(%{data: Jason.encode!(%{"body" => "from body"}), metadata: %{}})

      assert result1.body == "from body"

      result2 =
        Logs.parse_message(%{
          data: Jason.encode!(%{"body" => %{"nested" => "data"}}),
          metadata: %{}
        })

      assert result2.body == ~s({"nested":"data"})

      result3 =
        Logs.parse_message(%{data: Jason.encode!(%{"message" => "from message"}), metadata: %{}})

      assert result3.body == "from message"

      result4 = Logs.parse_message(%{data: Jason.encode!(%{"msg" => "from msg"}), metadata: %{}})
      assert result4.body == "from msg"

      result5 =
        Logs.parse_message(%{
          data: Jason.encode!(%{"short_message" => "from short_message"}),
          metadata: %{}
        })

      assert result5.body == "from short_message"
    end

    test "does not reconstruct SNMP trap text outside the logs.snmp Zen path" do
      result =
        Logs.parse_message(%{
          data:
            Jason.encode!(%{
              "varbinds" => [
                %{
                  "oid" => "1.3.6.1.2.1.16.9.1.1.2.4911",
                  "value" =>
                    "OCTET STRING: I 03/08/26 20:28:41 04911 ntp: The NTP Server 162.159.200.1 is unreachable."
                }
              ]
            }),
          metadata: %{}
        })

      assert result.body == nil
    end

    test "does not use SNMPv2 sysUpTime TimeTicks as the trap message" do
      result =
        Logs.parse_message(%{
          data:
            Jason.encode!(%{
              "source" => "192.168.1.10:4161",
              "source_ip" => "192.168.1.10",
              "version" => "V2C",
              "varbinds" => [
                %{"oid" => "1.3.6.1.2.1.1.3.0", "value" => "TIMETICKS: 38611538"},
                %{
                  "oid" => "1.3.6.1.6.3.1.1.4.1.0",
                  "value" => "OBJECT IDENTIFIER: 1.3.6.1.4.1.9.9.41.2.0.1"
                },
                %{
                  "oid" => "1.3.6.1.4.1.9.9.41.1.2.3.1.5.1",
                  "value" =>
                    "OCTET STRING: I 03/08/26 20:28:41 04911 ntp: The NTP Server 162.159.200.1 is unreachable."
                }
              ]
            }),
          metadata: %{subject: "logs.snmp"}
        })

      assert result.body ==
               "SNMP trap 1.3.6.1.4.1.9.9.41.2.0.1 from 192.168.1.10: I 03/08/26 20:28:41 04911 ntp: The NTP Server 162.159.200.1 is unreachable."

      assert result.source_ip == "192.168.1.10"
      assert result.attributes["snmp"]["trap_oid"] == "1.3.6.1.4.1.9.9.41.2.0.1"
    end

    test "stores no SNMP community from a trap daemon that still sends one" do
      result =
        Logs.parse_message(%{
          data:
            Jason.encode!(%{
              "source" => "192.0.2.10:4161",
              "source_ip" => "192.0.2.10",
              "version" => "V2C",
              "community" => "example-community",
              "body" => "SNMP trap from 192.0.2.10",
              "varbinds" => [
                %{
                  "oid" => "1.3.6.1.6.3.1.1.4.1.0",
                  "value" => "OBJECT IDENTIFIER: 1.3.6.1.6.3.1.1.5.3"
                },
                # snmpTrapCommunity.0, in both spellings of a numeric OID.
                %{
                  "oid" => "1.3.6.1.6.3.18.1.4.0",
                  "value" => "OCTET STRING: example-community"
                },
                %{
                  "oid" => ".1.3.6.1.6.3.18.1.4.0",
                  "value" => "OCTET STRING: example-community"
                }
              ]
            }),
          metadata: %{subject: "logs.snmp"}
        })

      assert result.body == "SNMP trap 1.3.6.1.6.3.1.1.5.3 from 192.0.2.10"
      assert result.attributes["snmp"]["version"] == "V2C"
      refute Map.has_key?(result.attributes["snmp"], "community")
      refute inspect(result, limit: :infinity, printable_limit: :infinity) =~ "example-community"
    end

    test "stores a community that is not joined to snmp as one key unchanged" do
      for text <- [
            "community: 64500:100",
            "ip community-list standard EXAMPLE-LIST permit 64500:100",
            ~s({"source":"snmp","community":"64500:100"}),
            "snmp, community: 64500:100",
            "snmp/community=64500:100",
            "polled over snmp\ncommunity: 64500:100"
          ] do
        result =
          Logs.parse_message(%{
            data: Jason.encode!(%{"body" => text, "service_name" => "router"}),
            metadata: %{subject: "logs.app"}
          })

        assert result.body == text
      end
    end

    test "stores no forwarded SNMP community an older trap daemon put in its body" do
      result =
        Logs.parse_message(%{
          data:
            Jason.encode!(%{
              "source" => "192.0.2.10:4161",
              "source_ip" => "192.0.2.10",
              "version" => "V2C",
              "body" => "SNMP trap from 192.0.2.10: example-community",
              "varbinds" => [
                %{"oid" => "1.3.6.1.6.3.18.1.4.0", "value" => "OCTET STRING: example-community"}
              ]
            }),
          metadata: %{subject: "logs.snmp"}
        })

      assert result.body == "SNMP trap from 192.0.2.10: [REDACTED]"
      refute inspect(result, limit: :infinity, printable_limit: :infinity) =~ "example-community"
    end

    test "snmp_severity rebuilds a trap body when the producer copied TimeTicks" do
      result =
        Logs.parse_message(%{
          data:
            Jason.encode!(%{
              "source" => "10.0.0.8:162",
              "source_ip" => "10.0.0.8",
              "body" => "38611538",
              "varbinds" => [
                %{"oid" => "1.3.6.1.2.1.1.3.0", "value" => "TIMETICKS: 38611538"},
                %{
                  "oid" => "1.3.6.1.6.3.1.1.4.1.0",
                  "value" => "OBJECT IDENTIFIER: 1.3.6.1.6.3.1.1.5.3"
                }
              ]
            }),
          metadata: %{subject: "logs.snmp"}
        })

      assert result.body == "SNMP trap 1.3.6.1.6.3.1.1.5.3 from 10.0.0.8"
    end

    test "stores the trap identity and exact varbind bytes beside what the snmp rule sets" do
      varbind = %{
        "oid" => "1.3.6.1.2.1.2.2.1.6.7",
        "value" => "OCTET STRING: 0x02005e100001",
        "type" => "OCTET STRING",
        "raw" => "02005e100001"
      }

      result =
        Logs.parse_message(%{
          data:
            Jason.encode!(%{
              "source" => "192.0.2.10:50162",
              "source_ip" => "192.0.2.10",
              "version" => "V1",
              "body" => "SNMP trap 1.3.6.1.6.3.1.1.5.3 from 192.0.2.10: 0x02005e100001",
              "varbinds" => [varbind],
              "attributes" => %{
                "snmp" => %{
                  "pdu_type" => "trap-v1",
                  "trap" => %{"oid" => "1.3.6.1.6.3.1.1.5.3"},
                  "uptime" => 4242,
                  "enterprise" => "1.3.6.1.4.1.99999.7",
                  "agent_address" => "192.0.2.7",
                  "generic_trap" => 2,
                  "specific_trap" => 0,
                  "partial" => true,
                  "undecoded_varbind" => 2,
                  "undecoded_bytes" => 40
                }
              }
            }),
          metadata: %{subject: "logs.snmp"}
        })

      assert %{
               "source" => "192.0.2.10:50162",
               "version" => "V1",
               "varbinds" => [^varbind],
               "pdu_type" => "trap-v1",
               "trap" => %{"oid" => "1.3.6.1.6.3.1.1.5.3"},
               "uptime" => 4242,
               "enterprise" => "1.3.6.1.4.1.99999.7",
               "agent_address" => "192.0.2.7",
               "generic_trap" => 2,
               "specific_trap" => 0,
               "partial" => true,
               "undecoded_varbind" => 2,
               "undecoded_bytes" => 40
             } = result.attributes["snmp"]

      # An SNMPv1 trap has no snmpTrapOID.0 varbind, so the rule has only the decoded trap OID.
      assert result.body == "SNMP trap 1.3.6.1.6.3.1.1.5.3 from 192.0.2.10: 0x02005e100001"
      assert result.attributes["snmp"]["trap_oid"] == "1.3.6.1.6.3.1.1.5.3"
    end

    test "snmp_severity skips an empty varbind when choosing the detail" do
      result =
        Logs.parse_message(%{
          data:
            Jason.encode!(%{
              "source" => "192.0.2.20:162",
              "source_ip" => "192.0.2.20",
              "version" => "V1",
              "body" => "SNMP trap 1.3.6.1.6.3.1.1.5.3 from 192.0.2.20: Port 7",
              "varbinds" => [
                %{
                  "oid" => "1.3.6.1.2.1.31.1.1.1.18.7",
                  "value" => "OCTET STRING: ",
                  "type" => "OCTET STRING"
                },
                %{
                  "oid" => "1.3.6.1.2.1.2.2.1.2.7",
                  "value" => "OCTET STRING: Port 7",
                  "type" => "OCTET STRING"
                }
              ],
              "attributes" => %{"snmp" => %{"trap" => %{"oid" => "1.3.6.1.6.3.1.1.5.3"}}}
            }),
          metadata: %{subject: "logs.snmp"}
        })

      assert result.body == "SNMP trap 1.3.6.1.6.3.1.1.5.3 from 192.0.2.20: Port 7"
      assert result.attributes["snmp"]["detail"] == "Port 7"
    end

    test "keeps the trap sender IP when Zen overwrites source with snmp" do
      result =
        Logs.parse_message(%{
          data:
            Jason.encode!(%{
              "source" => "192.168.2.55:32768",
              "varbinds" => [
                %{"oid" => "1.3.6.1.2.1.1.3.0", "value" => "TIMETICKS: 12"},
                %{
                  "oid" => "1.3.6.1.6.3.1.1.4.1.0",
                  "value" => "OBJECT IDENTIFIER: 1.3.6.1.6.3.1.1.5.1"
                }
              ]
            }),
          metadata: %{subject: "logs.snmp"}
        })

      assert result.source_ip == "192.168.2.55"
      assert result.body == "SNMP trap 1.3.6.1.6.3.1.1.5.1 from 192.168.2.55"
    end

    test "uses receive time for RFC3164 clock skew and preserves the parsed time" do
      received_at = ~U[2030-10-06 03:20:29Z]

      for timestamp <- ["2030-10-05T22:20:29Z", "2030-10-06T08:20:29Z"] do
        row =
          Logs.parse_message(%{
            data:
              Jason.encode!(%{
                "timestamp" => timestamp,
                "host" => "host01.example.com",
                "short_message" => "app[100]: synthetic example",
                "_syslog_format" => "rfc3164"
              }),
            metadata: %{subject: "logs.syslog", received_at: received_at}
          })

        assert DateTime.compare(row.timestamp, received_at) == :eq
        assert DateTime.compare(row.observed_timestamp, received_at) == :eq
        assert row.attributes["_syslog_original_timestamp"] == timestamp
        assert row.attributes["_syslog_timestamp_fallback"] == true
      end
    end

    test "stores the time a syslog sender wrote, which the collector sends as seconds" do
      row =
        Logs.parse_message(%{
          data:
            Jason.encode!(%{
              "timestamp" => 1_893_553_445.25,
              "short_message" => "synthetic example",
              "_syslog_format" => "rfc5424"
            }),
          metadata: %{subject: "logs.syslog", received_at: ~U[2030-01-02 09:00:00Z]}
        })

      assert row.timestamp == ~U[2030-01-02 03:04:05.250000Z]
    end

    test "uses receive time for a zoned syslog time no working clock would write" do
      received_at = ~U[2030-10-06 03:20:29Z]

      for timestamp <- ["2030-10-07T03:20:30Z", "2030-09-06T03:20:28Z"] do
        row =
          Logs.parse_message(%{
            data: Jason.encode!(%{"timestamp" => timestamp, "_syslog_format" => "rfc5424"}),
            metadata: %{subject: "logs.syslog", received_at: received_at}
          })

        assert DateTime.compare(row.timestamp, received_at) == :eq
        assert row.attributes["_syslog_original_timestamp"] == timestamp
        assert row.attributes["_syslog_timestamp_fallback"] == true
      end
    end

    test "keeps a zoned syslog time a skewed clock or a delayed relay explains" do
      received_at = ~U[2030-10-06 03:20:29Z]

      for timestamp <- ["2030-10-07T03:20:29Z", "2030-09-06T03:20:29Z"] do
        row =
          Logs.parse_message(%{
            data: Jason.encode!(%{"timestamp" => timestamp, "_syslog_format" => "rfc5424"}),
            metadata: %{subject: "logs.syslog", received_at: received_at}
          })

        assert {:ok, written, 0} = DateTime.from_iso8601(timestamp)
        assert DateTime.compare(row.timestamp, written) == :eq
        refute Map.has_key?(row.attributes, "_syslog_original_timestamp")
      end
    end

    test "preserves recent RFC3164 time and explicitly zoned syslog time" do
      received_at = ~U[2030-10-06 03:20:29Z]

      for {format, timestamp} <- [
            {"rfc3164", "2030-10-06T02:20:29Z"},
            {"rfc3164", "2030-10-06T04:20:29Z"},
            {"rfc5424", "2030-10-05T22:20:29Z"}
          ] do
        row =
          Logs.parse_message(%{
            data: Jason.encode!(%{"timestamp" => timestamp, "_syslog_format" => format}),
            metadata: %{subject: "logs.syslog", received_at: received_at}
          })

        assert {:ok, written, 0} = DateTime.from_iso8601(timestamp)
        assert DateTime.compare(row.timestamp, written) == :eq
        refute Map.has_key?(row.attributes, "_syslog_original_timestamp")
      end
    end

    test "uses syslog host as service fallback" do
      result =
        Logs.parse_message(%{
          data:
            Jason.encode!(%{
              "host" => "docker-mailserver-6bbcfbc66c-p4xjt",
              "short_message" => "dovecot: disconnected"
            }),
          metadata: %{subject: "logs.syslog.processed"}
        })

      assert result.body == "dovecot: disconnected"
      assert result.service_name == "docker-mailserver-6bbcfbc66c-p4xjt"
    end

    test "parses severity emitted by syslog normalization" do
      result =
        Logs.parse_message(%{
          data:
            Jason.encode!(%{
              "host" => "syslog-host-1",
              "full_message" => "full CEF payload",
              "short_message" => "CEF:0|vendor|product|1|100|event|9|msg=blocked",
              "severity" => "Very High"
            }),
          metadata: %{subject: "logs.syslog"}
        })

      assert result.body == "CEF:0|vendor|product|1|100|event|9|msg=blocked"
      assert result.severity_text == "Very High"
      assert result.service_name == "syslog-host-1"
    end

    test "maps a bare numeric syslog level to OTEL severity text and number" do
      result =
        Logs.parse_message(%{
          data:
            Jason.encode!(%{
              "host" => "unifi-gw",
              "level" => 4,
              "short_message" => "[NETFILTER] iptables drop"
            }),
          metadata: %{subject: "logs.syslog.processed"}
        })

      assert result.severity_text == "WARN"
      assert result.severity_number == 15
    end

    test "does not store a bare level integer as severity_text" do
      result =
        Logs.parse_message(%{
          data: Jason.encode!(%{"level" => 6, "short_message" => "info line"}),
          metadata: %{}
        })

      assert result.severity_text == "INFO"
      assert result.severity_number == 9
    end

    test "promotes partition-qualified syslog peer metadata to source_ip" do
      result =
        Logs.parse_message(%{
          data:
            Jason.encode!(%{
              "host" => "switch-1",
              "short_message" => "interface changed",
              "_remote_addr" => "default:10.208.254.4",
              "_syslog_format" => "rfc3164",
              "attributes" => %{"device" => "switch-1"}
            }),
          metadata: %{subject: "logs.syslog"}
        })

      assert result.source_ip == "10.208.254.4"
      assert result.attributes["_remote_addr"] == "default:10.208.254.4"
      assert result.attributes["_syslog_format"] == "rfc3164"
      assert result.attributes["device"] == "switch-1"
    end

    test "preserves IPv6 peer metadata without splitting its colons" do
      result =
        Logs.parse_message(%{
          data:
            Jason.encode!(%{
              "body" => "ipv6 syslog",
              "_remote_addr" => "site-a:2001:db8::42"
            }),
          metadata: %{subject: "logs.syslog"}
        })

      assert result.source_ip == "2001:db8::42"
      assert result.attributes["_remote_addr"] == "site-a:2001:db8::42"
    end

    test "does not create source_ip from invalid peer metadata" do
      result =
        Logs.parse_message(%{
          data: Jason.encode!(%{"body" => "unknown syslog", "_remote_addr" => "not-an-ip"}),
          metadata: %{subject: "logs.syslog"}
        })

      assert result.source_ip == nil
      assert result.attributes["_remote_addr"] == "not-an-ip"
    end

    test "preserves source_ip and fallback markers for opaque syslog records" do
      result =
        Logs.parse_message(%{
          data:
            Jason.encode!(%{
              "short_message" => "<134>LEEF:2.0|Vendor|Product|1|100|An event|",
              "_remote_addr" => "default:10.208.254.4",
              "_syslog_format" => "unknown",
              "_syslog_parse_fallback" => true
            }),
          metadata: %{subject: "logs.syslog"}
        })

      assert result.source_ip == "10.208.254.4"
      assert result.attributes["_remote_addr"] == "default:10.208.254.4"
      assert result.attributes["_syslog_format"] == "unknown"
      assert result.attributes["_syslog_parse_fallback"]
    end

    test "drops empty nested metadata from unmatched Zen rules" do
      result =
        Logs.parse_message(%{
          data:
            Jason.encode!(%{
              "attributes" => %{
                "event_type" => nil,
                "security" => %{"signal" => %{"kind" => nil, "source" => nil}},
                "waf" => %{
                  "client_ip" => nil,
                  "rule_id" => nil,
                  "rule_message" => nil
                }
              },
              "short_message" => "regular syslog message"
            }),
          metadata: %{}
        })

      assert result.attributes == %{}
    end

    test "keeps the microseconds of a nanosecond timestamp" do
      timestamp_ns = 1_705_315_800_123_456_789

      json_data =
        Jason.encode!(%{
          "time_unix_nano" => timestamp_ns,
          "body" => "test"
        })

      message = %{data: json_data, metadata: %{}}

      result = Logs.parse_message(message)

      assert result.timestamp == ~U[2024-01-15 10:50:00.123456Z]
    end

    test "returns nil for invalid JSON" do
      message = %{data: "not valid json", metadata: %{}}

      result = Logs.parse_message(message)

      assert result == nil
    end

    test "normalizes non-canonical ids to nil" do
      json_data =
        Jason.encode!(%{
          "trace_id" => "trace-123",
          "span_id" => "span-4567-bad",
          "body" => "garbage ids"
        })

      result = Logs.parse_message(%{data: json_data, metadata: %{}})

      assert result.trace_id == nil
      assert result.span_id == nil
    end

    test "folds legacy double-hex ids arriving via JSON" do
      trace_hex = "0123456789abcdef0123456789abcdef"
      span_hex = "0123456789abcdef"

      json_data =
        Jason.encode!(%{
          "trace_id" => Base.encode16(trace_hex, case: :lower),
          "span_id" => Base.encode16(span_hex, case: :lower),
          "body" => "double hex"
        })

      result = Logs.parse_message(%{data: json_data, metadata: %{}})

      assert result.trace_id == trace_hex
      assert result.span_id == span_hex
    end

    test "protobuf bytes fields carrying ascii hex are not hexed again" do
      # The Erlang OTLP logs exporter copies hex Logger metadata verbatim
      # into the protobuf bytes fields.
      trace_hex = "0123456789abcdef0123456789abcdef"
      span_hex = "0123456789abcdef"

      log_record = %LogRecord{
        time_unix_nano: 1_705_315_800_000_000_000,
        body: %AnyValue{value: {:string_value, "ascii hex ids"}},
        trace_id: trace_hex,
        span_id: span_hex
      }

      request = %ExportLogsServiceRequest{
        resource_logs: [
          %ResourceLogs{scope_logs: [%ScopeLogs{log_records: [log_record]}]}
        ]
      }

      [row] = Logs.parse_message(%{data: ExportLogsServiceRequest.encode(request), metadata: %{}})

      assert row.trace_id == trace_hex
      assert row.span_id == span_hex
    end

    test "protobuf empty and zero ids are stored as nil" do
      log_record = %LogRecord{
        time_unix_nano: 1_705_315_800_000_000_000,
        body: %AnyValue{value: {:string_value, "no span context"}},
        trace_id: <<>>,
        span_id: :binary.copy(<<0>>, 8)
      }

      request = %ExportLogsServiceRequest{
        resource_logs: [
          %ResourceLogs{scope_logs: [%ScopeLogs{log_records: [log_record]}]}
        ]
      }

      [row] = Logs.parse_message(%{data: ExportLogsServiceRequest.encode(request), metadata: %{}})

      assert row.trace_id == nil
      assert row.span_id == nil
    end

    test "normalizes protobuf severity numbers and missing SDK text" do
      cases = [
        {:SEVERITY_NUMBER_WARN, "", "WARN", 13},
        {:SEVERITY_NUMBER_TRACE, "", "TRACE", 1},
        {:SEVERITY_NUMBER_DEBUG4, "", "DEBUG", 8},
        {:SEVERITY_NUMBER_INFO, "", "INFO", 9},
        {:SEVERITY_NUMBER_ERROR, "", "ERROR", 17},
        {:SEVERITY_NUMBER_FATAL4, "", "FATAL", 24},
        {:SEVERITY_NUMBER_WARN, "SEVERITY_NUMBER_WARN", "WARN", 13},
        {:SEVERITY_NUMBER_ERROR, "SEVERITY_NUMBER_ERROR", "ERROR", 17},
        {:SEVERITY_NUMBER_WARN, "warn", "warn", 13},
        {:SEVERITY_NUMBER_ERROR, "error", "error", 17},
        {:SEVERITY_NUMBER_ERROR3, "ERROR", "ERROR", 19},
        {:SEVERITY_NUMBER_UNSPECIFIED, "", "", 0},
        {25, "custom", "custom", 25}
      ]

      for {number, text, expected_text, expected_number} <- cases do
        request = %ExportLogsServiceRequest{
          resource_logs: [
            %ResourceLogs{
              scope_logs: [
                %ScopeLogs{
                  log_records: [
                    %LogRecord{
                      time_unix_nano: 1_705_315_800_000_000_000,
                      severity_number: number,
                      severity_text: text,
                      body: %AnyValue{value: {:string_value, "synthetic severity example"}}
                    }
                  ]
                }
              ]
            }
          ]
        }

        [row] =
          Logs.parse_message(%{data: ExportLogsServiceRequest.encode(request), metadata: %{}})

        assert row.severity_text == expected_text
        assert row.severity_number == expected_number
      end
    end

    test "parses protobuf ExportLogsServiceRequest" do
      trace_id = <<1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16>>
      span_id = <<1, 2, 3, 4, 5, 6, 7, 8>>

      log_record = %LogRecord{
        time_unix_nano: 1_705_315_800_000_000_000,
        observed_time_unix_nano: 1_705_315_801_000_000_000,
        severity_number: :SEVERITY_NUMBER_INFO,
        severity_text: "INFO",
        body: %AnyValue{value: {:string_value, "protobuf log"}},
        trace_id: trace_id,
        span_id: span_id,
        # Only the low byte is the W3C trace flags.
        flags: 0x101,
        event_name: "session.start",
        attributes: [
          %KeyValue{key: "custom", value: %AnyValue{value: {:string_value, "value"}}},
          %KeyValue{key: "source_ip", value: %AnyValue{value: {:string_value, "192.0.2.10"}}}
        ]
      }

      scope = %InstrumentationScope{
        name: "scope",
        version: "1.2.3",
        attributes: [
          %KeyValue{key: "scope.kind", value: %AnyValue{value: {:string_value, "library"}}}
        ]
      }

      scope_logs = %ScopeLogs{
        scope: scope,
        log_records: [log_record]
      }

      resource = %Resource{
        attributes: [
          %KeyValue{
            key: "service.name",
            value: %AnyValue{value: {:string_value, "proto-service"}}
          },
          %KeyValue{key: "service.version", value: %AnyValue{value: {:string_value, "0.1.0"}}}
        ]
      }

      resource_logs = %ResourceLogs{
        resource: resource,
        scope_logs: [scope_logs]
      }

      request = %ExportLogsServiceRequest{resource_logs: [resource_logs]}
      payload = ExportLogsServiceRequest.encode(request)

      result = Logs.parse_message(%{data: payload, metadata: %{}})

      assert is_list(result)
      assert length(result) == 1

      row = hd(result)

      assert row.body == "protobuf log"
      assert row.service_name == "proto-service"
      assert row.service_version == "0.1.0"
      assert row.scope_name == "scope"
      assert row.scope_version == "1.2.3"
      assert row.trace_id == Base.encode16(trace_id, case: :lower)
      assert row.span_id == Base.encode16(span_id, case: :lower)
      assert row.attributes["custom"] == "value"
      assert row.id

      # The columns a JSON log row carries are filled from their OTLP fields.
      assert DateTime.compare(row.observed_timestamp, ~U[2024-01-15 10:50:01Z]) == :eq
      assert row.trace_flags == 1
      assert row.event_name == "session.start"
      assert row.source_ip == "192.0.2.10"
      assert row.scope_attributes == %{"scope.kind" => "library"}
    end

    test "an OTLP record keeps the microseconds of its times" do
      request = %ExportLogsServiceRequest{
        resource_logs: [
          %ResourceLogs{
            scope_logs: [
              %ScopeLogs{
                log_records: [
                  %LogRecord{
                    time_unix_nano: 1_705_315_800_123_456_789,
                    observed_time_unix_nano: 1_705_315_801_000_250_000,
                    body: %AnyValue{value: {:string_value, "sub-second"}}
                  }
                ]
              }
            ]
          }
        ]
      }

      [row] =
        Logs.parse_message(%{data: ExportLogsServiceRequest.encode(request), metadata: %{}})

      assert row.timestamp == ~U[2024-01-15 10:50:00.123456Z]
      assert row.observed_timestamp == ~U[2024-01-15 10:50:01.000250Z]
    end

    test "protobuf record without a trace, event name or observed time" do
      request = %ExportLogsServiceRequest{
        resource_logs: [
          %ResourceLogs{
            scope_logs: [
              %ScopeLogs{
                log_records: [
                  %LogRecord{
                    time_unix_nano: 1_705_315_800_000_000_000,
                    flags: 1,
                    body: %AnyValue{value: {:string_value, "bare"}}
                  }
                ]
              }
            ]
          }
        ]
      }

      received_at = ~U[2024-01-15 10:50:05Z]

      [row] =
        Logs.parse_message(%{
          data: ExportLogsServiceRequest.encode(request),
          metadata: %{received_at: received_at}
        })

      # Like a JSON row, a record with no observed time takes the receive time.
      assert DateTime.compare(row.observed_timestamp, received_at) == :eq
      # Flags describe a trace; without one they say nothing.
      assert row.trace_flags == nil
      assert row.event_name == nil
      assert row.source_ip == nil
      assert row.scope_attributes == %{}
    end

    test "protobuf source_ip accepts only attribute values that parse as an IP" do
      row_for = fn attributes ->
        request = %ExportLogsServiceRequest{
          resource_logs: [
            %ResourceLogs{
              scope_logs: [
                %ScopeLogs{
                  log_records: [
                    %LogRecord{
                      time_unix_nano: 1_705_315_800_000_000_000,
                      body: %AnyValue{value: {:string_value, "sender"}},
                      attributes:
                        Enum.map(attributes, fn {key, value} ->
                          %KeyValue{key: key, value: %AnyValue{value: {:string_value, value}}}
                        end)
                    }
                  ]
                }
              ]
            }
          ]
        }

        [row] =
          Logs.parse_message(%{data: ExportLogsServiceRequest.encode(request), metadata: %{}})

        row
      end

      # A sender-supplied value that is not an address is not stored.
      assert row_for.([{"source_ip", "not-an-ip"}]).source_ip == nil
      # The receiver-style `_remote_addr` key carries "ip:port"; only the address is kept.
      assert row_for.([{"_remote_addr", "198.51.100.7:5140"}]).source_ip == "198.51.100.7"
      # The camelCase key the JSON path accepts is honoured here too.
      assert row_for.([{"sourceIp", "2001:db8::5"}]).source_ip == "2001:db8::5"
    end
  end

  describe "parse_message/1 normalized log subject" do
    @ruleset "sha256:578cb4621ff7758cbcec93bfcb0208ddce0a52cb01011eb5b28f15332d4d70b4"
    @normalized_headers [{"Sr-Log-Schema", "otlp-normalized-v1"}, {"Sr-Ruleset-Id", @ruleset}]

    defp normalized_batch do
      ExportLogsServiceRequest.encode(%ExportLogsServiceRequest{
        resource_logs: [
          %ResourceLogs{
            scope_logs: [
              %ScopeLogs{
                log_records: [
                  %LogRecord{
                    time_unix_nano: 1_705_315_800_000_000_000,
                    severity_text: "WARN",
                    body: %AnyValue{value: {:string_value, "link down"}}
                  }
                ]
              }
            ]
          }
        ]
      })
    end

    test "stores a collector-normalized batch as its source kind, with its ruleset" do
      [row] =
        Logs.parse_message(%{
          data: normalized_batch(),
          metadata: %{subject: "logs.normalized.syslog", headers: @normalized_headers}
        })

      assert row.body == "link down"
      assert row.source == "syslog"

      assert row.attributes["serviceradar.ingest"] == %{
               "subject" => "logs.normalized.syslog",
               "source_kind" => "syslog",
               "ruleset_id" => @ruleset
             }
    end

    # Column attributes are the log collector's word. Any OTLP sender can
    # write an attribute, so elsewhere they are only attributes.
    test "an OTLP sender cannot state a column" do
      data =
        ExportLogsServiceRequest.encode(%ExportLogsServiceRequest{
          resource_logs: [
            %ResourceLogs{
              scope_logs: [
                %ScopeLogs{
                  log_records: [
                    %LogRecord{
                      time_unix_nano: 1_705_315_800_000_000_000,
                      attributes: [
                        %KeyValue{
                          key: "serviceradar.column.service_name",
                          value: %AnyValue{value: {:string_value, "forged"}}
                        }
                      ]
                    }
                  ]
                }
              ]
            }
          ]
        })

      [row] = Logs.parse_message(%{data: data, metadata: %{subject: "logs.otel"}})

      assert row.service_name == nil
      assert row.attributes["serviceradar.column.service_name"] == "forged"
    end

    test "refuses a batch whose schema it does not know" do
      for headers <- [[], [{"Sr-Log-Schema", "otlp-normalized-v2"}]] do
        assert Logs.parse_message(%{
                 data: normalized_batch(),
                 metadata: %{subject: "logs.normalized.syslog", headers: headers}
               }) == nil
      end
    end

    test "never reads a JSON log from the normalized subject" do
      json = Jason.encode!(%{"short_message" => "claims to be normalized", "host" => "host01"})

      result =
        Logs.parse_message(%{
          data: json,
          metadata: %{subject: "logs.normalized.syslog", headers: @normalized_headers}
        })

      assert result in [nil, []]
    end

    test "a protobuf batch is read only where protobuf is the subject's format" do
      # Rules for these subjects run on JSON logs; protobuf would skip them.
      for subject <- ["logs.syslog", "logs.snmp", "logs.internal.audit", "logs.otelx"] do
        assert Logs.parse_message(%{
                 data: normalized_batch(),
                 metadata: %{subject: subject, headers: @normalized_headers}
               }) == nil,
               "stored a protobuf log from #{subject}"
      end

      for subject <- ["logs.otel", "logs.otel.gateway"] do
        assert [%{body: "link down"}] =
                 Logs.parse_message(%{data: normalized_batch(), metadata: %{subject: subject}})
      end
    end

    test "the headers mean nothing on any other subject" do
      [row] =
        Logs.parse_message(%{
          data: normalized_batch(),
          metadata: %{subject: "logs.otel", headers: @normalized_headers}
        })

      assert row.source == "otel"
      refute Map.has_key?(row.attributes["serviceradar.ingest"], "ruleset_id")
    end
  end

  describe "parse_message/1 ingest attribution" do
    @sr_headers [
      {"Sr-Ingest-Identity", "spiffe://serviceradar/gateway/gw-1"},
      {"Sr-Agent-Id", "agent-7"},
      {"Sr-Partition", "site-a"}
    ]

    test "maps Sr-* headers onto the ingest columns" do
      data =
        Jason.encode!(%{
          "timestamp" => "2024-01-15T10:30:00Z",
          "body" => "hello",
          "service_name" => "svc"
        })

      row =
        Logs.parse_message(%{
          data: data,
          metadata: %{subject: "logs.otel", headers: @sr_headers}
        })

      assert row.ingest_identity == "spiffe://serviceradar/gateway/gw-1"
      assert row.ingest_agent_id == "agent-7"
      assert row.ingest_partition == "site-a"
    end

    test "absent headers default the ingest columns to empty strings" do
      data = Jason.encode!(%{"timestamp" => "2024-01-15T10:30:00Z", "body" => "hello"})

      row = Logs.parse_message(%{data: data, metadata: %{subject: "logs.otel"}})

      assert row.ingest_identity == ""
      assert row.ingest_agent_id == ""
      assert row.ingest_partition == ""
    end
  end

  describe "prepare_rows_for_insert/1" do
    test "uses insert placeholders for repeated batch-constant text values" do
      timestamp = ~U[2024-01-15 10:30:00Z]

      rows = [
        %{
          id: Ecto.UUID.generate(),
          timestamp: timestamp,
          body: "first",
          service_name: "shared-service",
          resource_attributes: %{"host.name" => "host-a"},
          attributes: %{"serviceradar.ingest" => %{"subject" => "logs.otel"}},
          ingest_partition: "site-a"
        },
        %{
          id: Ecto.UUID.generate(),
          timestamp: timestamp,
          body: "second",
          service_name: "shared-service",
          resource_attributes: %{"host.name" => "host-a"},
          attributes: %{"serviceradar.ingest" => %{"subject" => "logs.otel"}},
          ingest_partition: "site-a"
        }
      ]

      {prepared_rows, placeholders} = Logs.prepare_rows_for_insert(rows)

      assert placeholders.logs_service_name == "shared-service"
      assert placeholders.logs_attributes == ~s({"serviceradar.ingest":{"subject":"logs.otel"}})
      assert placeholders.logs_resource_attributes == ~s({"host.name":"host-a"})
      assert placeholders.logs_ingest_partition == "site-a"

      assert Enum.all?(prepared_rows, fn row ->
               row.service_name == {:placeholder, :logs_service_name} and
                 row.attributes == {:placeholder, :logs_attributes} and
                 row.resource_attributes == {:placeholder, :logs_resource_attributes} and
                 row.ingest_partition == {:placeholder, :logs_ingest_partition}
             end)

      assert Enum.map(prepared_rows, & &1.body) == ["first", "second"]
    end

    test "leaves mixed or single-use values as ordinary binds" do
      timestamp = ~U[2024-01-15 10:30:00Z]

      rows = [
        %{id: Ecto.UUID.generate(), timestamp: timestamp, body: "one", service_name: "svc-a"},
        %{id: Ecto.UUID.generate(), timestamp: timestamp, body: "two", service_name: "svc-b"}
      ]

      {prepared_rows, placeholders} = Logs.prepare_rows_for_insert(rows)

      refute Map.has_key?(placeholders, :logs_service_name)
      refute Map.has_key?(placeholders, :logs_body)
      assert Enum.map(prepared_rows, & &1.service_name) == ["svc-a", "svc-b"]
      assert Enum.map(prepared_rows, & &1.body) == ["one", "two"]
    end
  end

  describe "row ids across redelivery" do
    @log Jason.encode!(%{
           "timestamp" => "2026-01-15T10:30:00Z",
           "severity_text" => "INFO",
           "body" => "gateway state changed",
           "service_name" => "serviceradar.core"
         })

    defp delivered(sequence, delivery_count) do
      %{
        data: @log,
        metadata: %{
          subject: "logs.internal.health",
          headers: [],
          jetstream_ack: %{
            stream: "events",
            stream_sequence: sequence,
            delivery_count: delivery_count
          }
        }
      }
    end

    # A batch that failed after inserting is redelivered; the same ids make the
    # insert conflict instead of storing and promoting the log a second time.
    test "a redelivered message parses to the ids it had on first delivery" do
      assert Logs.parse_message(delivered(42, 1)).id == Logs.parse_message(delivered(42, 2)).id
    end

    test "different messages get different ids" do
      refute Logs.parse_message(delivered(42, 1)).id == Logs.parse_message(delivered(43, 1)).id
    end

    test "a producer's Nats-Msg-Id identifies the message" do
      message = put_in(delivered(42, 1), [:metadata, :headers], [{"Nats-Msg-Id", "log-alpha"}])

      other_position =
        put_in(delivered(99, 1), [:metadata, :headers], [{"Nats-Msg-Id", "log-alpha"}])

      assert Logs.parse_message(message).id == Logs.parse_message(other_position).id
    end

    test "a message with no JetStream identity keeps generated ids" do
      message = %{data: @log, metadata: %{subject: "logs.app"}}

      refute Logs.parse_message(message).id == Logs.parse_message(message).id
    end
  end
end
