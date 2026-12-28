defmodule ServiceRadar.EventWriter.Processors.LogsTest do
  use ExUnit.Case, async: true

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

    test "stores credential-shaped NATS log content as received without write-path redaction" do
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

      result = Logs.parse_message(%{data: json_data, metadata: %{subject: "logs.app"}})

      assert result.body =~ ~s|nkey_seed => <<"SENSITIVE_NKEY">>|
      assert result.body =~ ~s|jwt => <<"SENSITIVE_JWT">>|
      assert result.attributes["jwt"] == "SENSITIVE_ATTR_JWT"
      assert result.attributes["nested"]["nkey_seed"] == "SENSITIVE_NESTED_SEED"
      assert result.attributes["safe"] == "kept"
    end

    test "replaces NUL bytes in log attributes without write-path redaction" do
      data =
        Jason.encode!(%{
          "timestamp" => "2024-01-15T10:30:00Z",
          "body" => "synthetic record",
          "attributes" => %{"key" => "synthetic-secret\0", "note" => "a\0b"}
        })

      row = Logs.parse_message(%{data: data, metadata: %{subject: "logs.app"}})

      assert %{"key" => "synthetic-secret\uFFFD", "note" => "a\uFFFDb"} = row.attributes
    end

    test "stores crash report fields as received without rewriting them" do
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

      result = Logs.parse_message(%{data: json_data, metadata: %{subject: "logs.app"}})

      assert result.body == "GenServer terminating\n" <> elixir
      assert result.attributes["crash_reason"] == erlang
      assert result.attributes["reason"] == erlang
      assert result.attributes["elixir_translation"] == elixir
      assert result.attributes["crash_reason"] =~ "#{k1},#{k2},#{k3}"
      assert result.body =~ "synthetic-turn-password"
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

    test "rejects retired collector subjects before normalization" do
      for subject <- [
            "logs.snmp",
            "logs.snmp.sample",
            "logs.syslog",
            "logs.syslog.processed",
            "logs.otel"
          ] do
        assert is_nil(
                 Logs.parse_message(%{
                   data: ~s({"body":"synthetic"}),
                   metadata: %{subject: subject}
                 })
               )
      end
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
          metadata: %{subject: "logs.app", headers: @sr_headers}
        })

      assert row.ingest_identity == "spiffe://serviceradar/gateway/gw-1"
      assert row.ingest_agent_id == "agent-7"
      assert row.ingest_partition == "site-a"
    end

    test "absent headers default the ingest columns to empty strings" do
      data = Jason.encode!(%{"timestamp" => "2024-01-15T10:30:00Z", "body" => "hello"})

      row = Logs.parse_message(%{data: data, metadata: %{subject: "logs.app"}})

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
