defmodule ServiceRadarWebNG.SRQLRedactionTest do
  @moduledoc false

  use ExUnit.Case, async: false

  alias ServiceRadar.TelemetryWriter.Settings
  alias ServiceRadarSRQL.Redaction
  alias ServiceRadarWebNG.SRQL
  alias ServiceRadarWebNG.SRQL.Results

  @moduletag :db_free

  @log_query "in:logs time:last_1h"
  @rows [
    %{
      "body" => "login failed password=example-pass-01",
      "attributes" => %{"account_pin" => "0000", "service" => "svc-a"}
    }
  ]

  defp policy(attrs), do: Settings.redaction_policy(struct!(Settings.defaults(), attrs))

  test "a disabled policy returns the rows unchanged and never loads a policy for an empty page" do
    assert {:ok, @rows} = Redaction.redact_rows(@rows, @log_query, policy(%{}))
    assert {:ok, []} = Redaction.redact_rows([], @log_query, fn -> flunk("policy loaded for an empty page") end)
  end

  test "an enabled policy masks built-in patterns and operator keys in telemetry rows" do
    enabled = policy(%{read_time_redaction_enabled: true, read_time_redaction_extra_keys: ["account_pin"]})

    assert {:ok, [row]} = Redaction.redact_rows(@rows, @log_query, fn -> enabled end)
    assert row["body"] == "login failed password=[REDACTED]"
    assert row["attributes"]["account_pin"] == "[REDACTED]"
    assert row["attributes"]["service"] == "svc-a"
  end

  test "promoted alerts and original logs share the read policy" do
    raw = "password=example-pass"
    masked = "password=[REDACTED]"
    rows = [%{"description" => raw, "metadata" => %{"event_summary" => %{"body" => raw}}}]
    enabled = policy(%{read_time_redaction_enabled: true})

    assert {:ok, ^rows} = Redaction.redact_rows(rows, "in:alerts", policy(%{}))
    assert {:ok, [alert]} = Redaction.redact_rows(rows, "in:alerts", enabled)
    assert alert["description"] == masked
    assert get_in(alert, ["metadata", "event_summary", "body"]) == masked
    assert {:ok, [%{"body" => ^masked}]} = Redaction.redact_rows([%{"body" => raw}], @log_query, enabled)
  end

  test "an enabled policy leaves non-telemetry entities as they are" do
    enabled = policy(%{read_time_redaction_enabled: true})
    assert {:ok, @rows} = Redaction.redact_rows(@rows, "in:devices", enabled)
  end

  test "an enabled policy fails closed when the rows cannot be redacted" do
    enabled = policy(%{read_time_redaction_enabled: true})
    assert {:error, _reason} = Redaction.redact_rows([{:not, :json}], @log_query, enabled)
    assert {:error, :invalid_redaction_input} = Redaction.redact_rows(@rows, nil, enabled)
  end

  test "a transient policy read failure fails closed instead of returning unmasked rows" do
    assert {:error, {:redaction_policy_unavailable, :db_timeout}} =
             Redaction.redact_rows(@rows, @log_query, fn -> {:error, :db_timeout} end)

    assert {:error, {:redaction_policy_unavailable, :repo_unavailable}} =
             Redaction.redact_rows(
               @rows,
               @log_query,
               {:error, {:redaction_policy_unavailable, :repo_unavailable}}
             )

    assert {:error, :invalid_redaction_policy} =
             Redaction.redact_rows(@rows, @log_query, nil)
  end

  describe "build_response" do
    setup do
      prev = Application.get_env(:serviceradar_web_ng, :srql_redaction_policy)

      on_exit(fn ->
        if is_nil(prev) do
          Application.delete_env(:serviceradar_web_ng, :srql_redaction_policy)
        else
          Application.put_env(:serviceradar_web_ng, :srql_redaction_policy, prev)
        end
      end)

      %{
        result: %Postgrex.Result{
          columns: ["body", "uid"],
          rows: [["login failed password=example-pass-01", "row-0001"]],
          num_rows: 1
        },
        translation: %{"_query" => @log_query, "pagination" => %{"limit" => 1, "next_cursor" => "cursor-0001"}}
      }
    end

    test "masks stored trap text before optional policy filtering and preserves the backend document type", %{
      translation: translation
    } do
      Application.put_env(:serviceradar_web_ng, :srql_redaction_policy, %{"enabled" => false})

      attrs = %{"snmp" => %{"community" => "example, value", "varbinds" => []}}

      for original <- [attrs, Jason.encode!(attrs)] do
        result = %Postgrex.Result{
          columns: ["uid", "body", "attributes"],
          rows: [["row-0001", "SNMP trap from 192.0.2.30: example, value", original]],
          num_rows: 1
        }

        assert {:ok, %{"results" => [row]}} = SRQL.build_response(translation, result)
        assert row["body"] == "SNMP trap from 192.0.2.30: [REDACTED]"
        assert is_binary(row["attributes"]) == is_binary(original)
        refute inspect(row) =~ "example, value"
      end
    end

    test "masks promoted event traps, refused communities, and alert grouping fields when optional masking is disabled" do
      Application.put_env(:serviceradar_web_ng, :srql_redaction_policy, %{"enabled" => false})

      event_unmapped = %{
        "log_attributes" => %{"snmp" => %{"community" => "example, value", "varbinds" => []}},
        "kept" => "yes"
      }

      for original <- [event_unmapped, Jason.encode!(event_unmapped)] do
        result = %Postgrex.Result{
          columns: ["id", "message", "unmapped"],
          rows: [["ev-1", "SNMP trap from 192.0.2.30: example, value", original]],
          num_rows: 1
        }

        translation = %{"_query" => "in:events time:last_1h", "pagination" => %{"limit" => 1}}
        assert {:ok, %{"results" => [row]}} = SRQL.build_response(translation, result)
        assert row["message"] == "SNMP trap from 192.0.2.30: [REDACTED]"
        assert is_binary(row["unmapped"]) == is_binary(original)
        refute inspect(row) =~ "example, value"

        assert {:ok, arrow_rows} =
                 Results.redact(
                   [%{"id" => "ev-1", "message" => "SNMP trap from 192.0.2.30: example, value", "unmapped" => original}],
                   %{"_query" => "in:events time:last_1h"}
                 )

        assert [arrow_row] = arrow_rows
        assert arrow_row["message"] == "SNMP trap from 192.0.2.30: [REDACTED]"
        assert is_binary(arrow_row["unmapped"]) == is_binary(original)
        refute inspect(arrow_row) =~ "example, value"
      end

      refused_result = %Postgrex.Result{
        columns: ["id", "message", "unmapped"],
        rows: [
          [
            "ev-2",
            "Request refused, community name: example-refused password=keep-when-off",
            %{"note" => "community string: 'example refused'"}
          ]
        ],
        num_rows: 1
      }

      assert {:ok, %{"results" => [refused_row]}} =
               SRQL.build_response(
                 %{"_query" => "in:events time:last_1h", "pagination" => %{"limit" => 1}},
                 refused_result
               )

      assert refused_row["message"] ==
               "Request refused, community name: [REDACTED] password=keep-when-off"

      assert refused_row["unmapped"] == %{"note" => "community string: '[REDACTED]'"}

      alert_meta = %{
        "incident_rule_id" => "rule-1",
        "incident_group_key" => "snmp.community=example value|site=SITE01",
        "incident_group_values" => %{"snmp.community" => "example value", "site" => "SITE01"},
        "token" => "keep-when-off",
        "note" => "community report for SITE01",
        "event_summary" => %{"body" => "SNMP trap from 192.0.2.30: example value"}
      }

      for original <- [alert_meta, Jason.encode!(alert_meta)] do
        alert_result = %Postgrex.Result{
          columns: ["id", "title", "description", "metadata"],
          rows: [
            [
              "al-1",
              "Stateful rule Trap triggered for snmp.community=example value|site=SITE01 (1/3 in 300s)",
              "SNMP trap from 192.0.2.30: example value",
              original
            ]
          ],
          num_rows: 1
        }

        assert {:ok, %{"results" => [alert_row]}} =
                 SRQL.build_response(
                   %{"_query" => "in:alerts time:last_1h", "pagination" => %{"limit" => 1}},
                   alert_result
                 )

        assert alert_row["title"] ==
                 "Stateful rule Trap triggered for snmp.community=[REDACTED]|site=SITE01 (1/3 in 300s)"

        assert is_binary(alert_row["metadata"]) == is_binary(original)

        decoded_meta =
          if is_binary(alert_row["metadata"]), do: Jason.decode!(alert_row["metadata"]), else: alert_row["metadata"]

        assert decoded_meta["incident_group_key"] == "snmp.community=[REDACTED]|site=SITE01"
        assert decoded_meta["incident_group_values"] == %{"snmp.community" => "[REDACTED]", "site" => "SITE01"}
        assert decoded_meta["token"] == "keep-when-off"
        assert decoded_meta["note"] == "community report for SITE01"
        assert alert_row["description"] == "SNMP trap from 192.0.2.30: [REDACTED]"
        assert decoded_meta["event_summary"]["body"] == alert_row["description"]

        assert {:ok, arrow} =
                 Results.encode_result_arrow(alert_result, "in:alerts", & &1)

        assert arrow =~ "SNMP trap from 192.0.2.30: [REDACTED]"
        refute arrow =~ "example value"
      end

      trap_json = ~s({"event":"trap","snmp":{"community":"example-community"},"password":"keep-when-off"})
      bgp_json = ~s({"community":"64500:100","peer":"192.0.2.1"})

      for {query, columns, rows} <- [
            {"in:logs time:last_1h", ["uid", "body", "attributes"],
             [["row-json", trap_json, %{}], ["row-bgp", bgp_json, %{}]]},
            {"in:events time:last_1h", ["id", "message", "unmapped"],
             [["ev-json", trap_json, %{}], ["ev-bgp", bgp_json, %{}]]},
            {"in:alerts time:last_1h", ["id", "title", "description", "metadata"],
             [["al-json", trap_json, trap_json, %{"event_summary" => %{"body" => trap_json}}]]}
          ] do
        result = %Postgrex.Result{columns: columns, rows: rows, num_rows: length(rows)}
        translation = %{"_query" => query, "pagination" => %{"limit" => 2}}

        assert {:ok, %{"results" => [masked_row | rest]}} = SRQL.build_response(translation, result)
        refute inspect(masked_row) =~ "example-community"
        assert inspect(masked_row) =~ "keep-when-off"

        for field <- Enum.filter(columns, &(&1 in ["body", "message", "title", "description"])) do
          assert is_binary(masked_row[field])
          assert Jason.decode!(masked_row[field])["snmp"]["community"] == "[REDACTED]"
        end

        if rest != [] do
          assert hd(rest)[Enum.at(columns, 1)] == bgp_json
        end

        assert {:ok, arrow} = Results.encode_result_arrow(result, query, & &1)
        assert arrow =~ "[REDACTED]"
        refute arrow =~ "example-community"
      end

      embedded_alert = %Postgrex.Result{
        columns: ["id", "title", "description", "metadata"],
        rows: [
          [
            "al-embed",
            "#{trap_json} (+1 grouped)",
            "- [WARNING] #{trap_json} - #{trap_json}",
            %{"incident_group_key" => "body=#{trap_json}|site=SITE01"}
          ]
        ],
        num_rows: 1
      }

      assert {:ok, %{"results" => [embed_row]}} =
               SRQL.build_response(
                 %{"_query" => "in:alerts time:last_1h", "pagination" => %{"limit" => 1}},
                 embedded_alert
               )

      refute inspect(embed_row) =~ "example-community"
      assert embed_row["metadata"]["incident_group_key"] =~ "[REDACTED]"

      custom_event = %Postgrex.Result{
        columns: ["id", "message", "unmapped"],
        rows: [
          [
            "ev-custom",
            "unit 7 sent example-custom today",
            %{
              "log_attributes" => %{"snmp" => %{"community" => "example-custom", "varbinds" => []}},
              "note" => "unit 7 sent example-custom today"
            }
          ]
        ],
        num_rows: 1
      }

      assert {:ok, %{"results" => [custom_row]}} =
               SRQL.build_response(
                 %{"_query" => "in:events time:last_1h", "pagination" => %{"limit" => 1}},
                 custom_event
               )

      assert custom_row["message"] == "unit 7 sent [REDACTED] today"
      assert custom_row["unmapped"]["note"] == "unit 7 sent [REDACTED] today"
      refute inspect(custom_row) =~ "example-custom"
    end

    test "returns rows unchanged under a disabled policy", %{result: result, translation: translation} do
      Application.put_env(:serviceradar_web_ng, :srql_redaction_policy, policy(%{}))

      assert {:ok, %{"results" => [row], "pagination" => %{"next_cursor" => "cursor-0001"}}} =
               SRQL.build_response(translation, result)

      assert row["body"] == "login failed password=example-pass-01"
    end

    test "redacts rows under an enabled policy after building pagination", %{result: result, translation: translation} do
      enabled = policy(%{read_time_redaction_enabled: true, read_time_redaction_extra_keys: ["uid"]})
      Application.put_env(:serviceradar_web_ng, :srql_redaction_policy, enabled)
      keyset = %{"entity" => "agents", "column" => "uid", "direction" => "desc"}
      translation = Map.put(translation, "pagination", %{"limit" => 1, "keyset" => keyset})

      assert {:ok, %{"results" => [row], "pagination" => %{"next_cursor" => cursor}}} =
               SRQL.build_response(translation, result)

      assert %{"key" => "row-0001", "col" => "uid"} =
               cursor |> Base.url_decode64!(padding: false) |> Jason.decode!()

      assert row["body"] == "login failed password=[REDACTED]"
      assert row["uid"] == "[REDACTED]"
    end

    test "fails closed when the stored policy cannot be read", %{result: result, translation: translation} do
      Application.delete_env(:serviceradar_web_ng, :srql_redaction_policy)

      assert {:error, {:redaction_policy_unavailable, :repo_unavailable}} =
               SRQL.build_response(translation, result)
    end

    test "returns rows unchanged when the settings row is genuinely absent", %{result: result, translation: translation} do
      absent_policy = Settings.fetch_redaction_policy(fn -> {:ok, :not_found} end)
      Application.put_env(:serviceradar_web_ng, :srql_redaction_policy, absent_policy)

      assert {:ok, %{"results" => [%{"body" => "login failed password=example-pass-01"}]}} =
               SRQL.build_response(translation, result)
    end
  end
end
