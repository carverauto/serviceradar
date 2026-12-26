defmodule ServiceRadar.EventWriter.Processors.LogsStructuredBodyTest do
  use ExUnit.Case, async: true

  alias Opentelemetry.Proto.Collector.Logs.V1.ExportLogsServiceRequest
  alias Opentelemetry.Proto.Common.V1.AnyValue
  alias Opentelemetry.Proto.Common.V1.ArrayValue
  alias Opentelemetry.Proto.Common.V1.KeyValue
  alias Opentelemetry.Proto.Common.V1.KeyValueList
  alias Opentelemetry.Proto.Logs.V1.LogRecord
  alias Opentelemetry.Proto.Logs.V1.ResourceLogs
  alias Opentelemetry.Proto.Logs.V1.ScopeLogs
  alias ServiceRadar.EventWriter.Processors.Logs

  # Every value below is invented.

  @other_varbind %{
    "oid" => "1.3.6.1.2.1.2.2.1.2.3",
    "value" => "OCTET STRING: synthetic link down"
  }

  @varbinds [
    %{"oid" => "1.3.6.1.6.3.18.1.4.0", "value" => "OCTET STRING: example-community"},
    %{"oid" => ".1.3.6.1.6.3.18.1.4.0", "value" => "OCTET STRING: example-community"},
    @other_varbind
  ]

  @masked_varbinds [
    %{"oid" => "1.3.6.1.6.3.18.1.4.0", "value" => "[REDACTED]"},
    %{"oid" => ".1.3.6.1.6.3.18.1.4.0", "value" => "[REDACTED]"},
    @other_varbind
  ]

  @snmp_body %{
    "event" => "trap",
    "snmp" => %{"community" => "example-community", "version" => "V2C"}
  }

  @masked_snmp_body %{
    "event" => "trap",
    "snmp" => %{"community" => "[REDACTED]", "version" => "V2C"}
  }

  @unchanged_bodies [
    %{"community" => "64500:100", "peer" => "192.0.2.1"},
    %{"source" => "snmp", "community" => "64500:100"}
  ]

  describe "a JSON log with a structured body" do
    test "masks the community of an snmp map and keeps the other fields" do
      assert json_body(@snmp_body) == @masked_snmp_body
    end

    test "masks a forwarded community varbind in either OID spelling" do
      assert json_body(%{"varbinds" => @varbinds}) == %{"varbinds" => @masked_varbinds}
    end

    test "keeps a community that is not an SNMP one, byte for byte" do
      for body <- @unchanged_bodies do
        assert stored_json_body(body) == Jason.encode!(body)
      end

      assert stored_json_body("community: 64500:100") == "community: 64500:100"
    end
  end

  describe "an OTLP log with a structured body" do
    test "masks the community of an snmp map body" do
      assert @snmp_body |> otlp_body() |> Jason.decode!() == @masked_snmp_body
    end

    test "masks a forwarded community varbind in a map body and in an array body" do
      assert %{"varbinds" => @varbinds} |> otlp_body() |> Jason.decode!() ==
               %{"varbinds" => @masked_varbinds}

      assert @varbinds |> otlp_body() |> Jason.decode!() == @masked_varbinds
    end

    test "keeps a community that is not an SNMP one, byte for byte" do
      for body <- @unchanged_bodies do
        assert otlp_body(body) == Jason.encode!(body)
      end

      assert otlp_body("community: 64500:100") == "community: 64500:100"
    end
  end

  describe "a log whose body is serialized JSON" do
    test "masks the community of an snmp map in a string body and a message fallback" do
      text = Jason.encode!(@snmp_body)

      assert text |> stored_json_body() |> Jason.decode!() == @masked_snmp_body
      assert text |> stored_message() |> Jason.decode!() == @masked_snmp_body
      assert text |> otlp_body() |> Jason.decode!() == @masked_snmp_body
    end

    test "masks a forwarded community varbind in a string body and a message fallback" do
      for varbind <- Enum.take(@varbinds, 2), masked <- [%{varbind | "value" => "[REDACTED]"}] do
        text = Jason.encode!(%{"varbinds" => [varbind, @other_varbind]})
        expected = %{"varbinds" => [masked, @other_varbind]}

        assert text |> stored_json_body() |> Jason.decode!() == expected
        assert text |> stored_message() |> Jason.decode!() == expected
        assert text |> otlp_body() |> Jason.decode!() == expected
      end
    end

    test "keeps any other string body byte for byte" do
      for text <- [
            ~s({"community": "64500:100"}),
            ~s({"peer": "192.0.2.1", "state": "established"}),
            ~s({"snmp": {"community": "example-community"),
            "link up on 192.0.2.1",
            String.duplicate("link up on 192.0.2.1; ", 20_000)
          ] do
        assert stored_json_body(text) == text
        assert stored_message(text) == text
        assert otlp_body(text) == text
      end
    end
  end

  defp stored_message(text) do
    result =
      Logs.parse_message(%{
        data: Jason.encode!(%{"message" => text, "service_name" => "router"}),
        metadata: %{subject: "logs.app"}
      })

    result.body
  end

  defp stored_json_body(body) do
    result =
      Logs.parse_message(%{
        data: Jason.encode!(%{"body" => body, "service_name" => "router"}),
        metadata: %{subject: "logs.app"}
      })

    result.body
  end

  defp json_body(body), do: body |> stored_json_body() |> Jason.decode!()

  defp otlp_body(body) do
    request = %ExportLogsServiceRequest{
      resource_logs: [
        %ResourceLogs{
          scope_logs: [
            %ScopeLogs{
              log_records: [
                %LogRecord{time_unix_nano: 1_705_315_800_000_000_000, body: any_value(body)}
              ]
            }
          ]
        }
      ]
    }

    [row] = Logs.parse_message(%{data: ExportLogsServiceRequest.encode(request), metadata: %{}})
    row.body
  end

  defp any_value(value) when is_binary(value), do: %AnyValue{value: {:string_value, value}}

  defp any_value(value) when is_list(value),
    do: %AnyValue{value: {:array_value, %ArrayValue{values: Enum.map(value, &any_value/1)}}}

  defp any_value(value) when is_map(value) do
    values =
      Enum.map(value, fn {key, nested} -> %KeyValue{key: key, value: any_value(nested)} end)

    %AnyValue{value: {:kvlist_value, %KeyValueList{values: values}}}
  end
end
