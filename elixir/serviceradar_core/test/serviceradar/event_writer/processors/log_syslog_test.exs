defmodule ServiceRadar.EventWriter.Processors.LogSyslogTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.EventWriter.Processors.LogDecoder

  describe "row_from_fields/2" do
    test "uses receive time for RFC3164 clock skew and preserves the parsed time" do
      received_at = ~U[2030-10-06 03:20:29Z]

      for timestamp <- ["2030-10-05T22:20:29Z", "2030-10-06T08:20:29Z"] do
        row =
          LogDecoder.row_from_fields(
            %{
              "timestamp" => timestamp,
              "host" => "host01.example.com",
              "short_message" => "app[100]: synthetic example",
              "_syslog_format" => "rfc3164"
            },
            %{subject: "logs.normalized.syslog", received_at: received_at}
          )

        assert DateTime.compare(row.timestamp, received_at) == :eq
        assert DateTime.compare(row.observed_timestamp, received_at) == :eq
        assert row.attributes["_syslog_original_timestamp"] == timestamp
        assert row.attributes["_syslog_timestamp_fallback"] == true
      end
    end

    test "stores the time a syslog sender wrote, which the collector sends as seconds" do
      row =
        LogDecoder.row_from_fields(
          %{
            "timestamp" => 1_893_553_445.25,
            "short_message" => "synthetic example",
            "_syslog_format" => "rfc5424"
          },
          %{subject: "logs.normalized.syslog", received_at: ~U[2030-01-02 09:00:00Z]}
        )

      assert row.timestamp == ~U[2030-01-02 03:04:05.250000Z]
    end

    test "uses receive time for a zoned syslog time no working clock would write" do
      received_at = ~U[2030-10-06 03:20:29Z]

      for timestamp <- ["2030-10-07T03:20:30Z", "2030-09-06T03:20:28Z"] do
        row =
          LogDecoder.row_from_fields(
            %{"timestamp" => timestamp, "_syslog_format" => "rfc5424"},
            %{
              subject: "logs.normalized.syslog",
              received_at: received_at
            }
          )

        assert DateTime.compare(row.timestamp, received_at) == :eq
        assert row.attributes["_syslog_original_timestamp"] == timestamp
        assert row.attributes["_syslog_timestamp_fallback"] == true
      end
    end

    test "keeps a zoned syslog time a skewed clock or a delayed relay explains" do
      received_at = ~U[2030-10-06 03:20:29Z]

      for timestamp <- ["2030-10-07T03:20:29Z", "2030-09-06T03:20:29Z"] do
        row =
          LogDecoder.row_from_fields(
            %{"timestamp" => timestamp, "_syslog_format" => "rfc5424"},
            %{
              subject: "logs.normalized.syslog",
              received_at: received_at
            }
          )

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
          LogDecoder.row_from_fields(%{"timestamp" => timestamp, "_syslog_format" => format}, %{
            subject: "logs.normalized.syslog",
            received_at: received_at
          })

        assert {:ok, written, 0} = DateTime.from_iso8601(timestamp)
        assert DateTime.compare(row.timestamp, written) == :eq
        refute Map.has_key?(row.attributes, "_syslog_original_timestamp")
      end
    end

    test "uses syslog host as service fallback" do
      result =
        LogDecoder.row_from_fields(
          %{
            "host" => "mail01.example.com",
            "short_message" => "imapd: client disconnected"
          },
          %{subject: "logs.normalized.syslog"}
        )

      assert result.body == "imapd: client disconnected"
      assert result.service_name == "mail01.example.com"
    end

    test "parses severity emitted by syslog normalization" do
      result =
        LogDecoder.row_from_fields(
          %{
            "host" => "syslog-host-1",
            "full_message" => "full CEF payload",
            "short_message" => "CEF:0|vendor|product|1|100|event|9|msg=blocked",
            "severity" => "Very High"
          },
          %{subject: "logs.normalized.syslog"}
        )

      assert result.body == "CEF:0|vendor|product|1|100|event|9|msg=blocked"
      assert result.severity_text == "Very High"
      assert result.service_name == "syslog-host-1"
    end

    test "maps a bare numeric syslog level to OTEL severity text and number" do
      result =
        LogDecoder.row_from_fields(
          %{
            "host" => "gw01.example.com",
            "level" => 4,
            "short_message" => "packet filter drop"
          },
          %{subject: "logs.normalized.syslog"}
        )

      assert result.severity_text == "WARN"
      assert result.severity_number == 15
    end

    test "does not store a bare level integer as severity_text" do
      result =
        LogDecoder.row_from_fields(%{"level" => 6, "short_message" => "info line"}, %{})

      assert result.severity_text == "INFO"
      assert result.severity_number == 9
    end

    test "promotes partition-qualified syslog peer metadata to source_ip" do
      result =
        LogDecoder.row_from_fields(
          %{
            "host" => "sw01.example.com",
            "short_message" => "interface changed",
            "_remote_addr" => "default:192.0.2.25",
            "_syslog_format" => "rfc3164",
            "attributes" => %{"device" => "sw01.example.com"}
          },
          %{subject: "logs.normalized.syslog"}
        )

      assert result.source_ip == "192.0.2.25"
      assert result.attributes["_remote_addr"] == "default:192.0.2.25"
      assert result.attributes["_syslog_format"] == "rfc3164"
      assert result.attributes["device"] == "sw01.example.com"
    end

    test "preserves IPv6 peer metadata without splitting its colons" do
      result =
        LogDecoder.row_from_fields(
          %{
            "body" => "ipv6 syslog",
            "_remote_addr" => "site-a:2001:db8::42"
          },
          %{subject: "logs.normalized.syslog"}
        )

      assert result.source_ip == "2001:db8::42"
      assert result.attributes["_remote_addr"] == "site-a:2001:db8::42"
    end

    test "does not create source_ip from invalid peer metadata" do
      result =
        LogDecoder.row_from_fields(
          %{"body" => "unknown syslog", "_remote_addr" => "not-an-ip"},
          %{
            subject: "logs.normalized.syslog"
          }
        )

      assert result.source_ip == nil
      assert result.attributes["_remote_addr"] == "not-an-ip"
    end

    test "preserves source_ip and fallback markers for opaque syslog records" do
      result =
        LogDecoder.row_from_fields(
          %{
            "short_message" => "<134>LEEF:2.0|Vendor|Product|1|100|An event|",
            "_remote_addr" => "default:198.51.100.42",
            "_syslog_format" => "unknown",
            "_syslog_parse_fallback" => true
          },
          %{subject: "logs.normalized.syslog"}
        )

      assert result.source_ip == "198.51.100.42"
      assert result.attributes["_remote_addr"] == "default:198.51.100.42"
      assert result.attributes["_syslog_format"] == "unknown"
      assert result.attributes["_syslog_parse_fallback"]
    end
  end
end
