defmodule ServiceRadarWebNG.SRQLRedactionTest do
  @moduledoc false

  use ExUnit.Case, async: true

  alias ServiceRadar.TelemetryWriter.Settings
  alias ServiceRadarSRQL.Redaction
  alias ServiceRadarWebNG.SRQL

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

  test "an enabled policy leaves non-telemetry entities as they are" do
    enabled = policy(%{read_time_redaction_enabled: true})
    assert {:ok, @rows} = Redaction.redact_rows(@rows, "in:devices", enabled)
  end

  test "an enabled policy fails closed when the rows cannot be redacted" do
    enabled = policy(%{read_time_redaction_enabled: true})
    assert {:error, _reason} = Redaction.redact_rows([{:not, :json}], @log_query, enabled)
    assert {:error, :invalid_redaction_input} = Redaction.redact_rows(@rows, nil, enabled)
  end

  describe "build_response" do
    setup do
      %{
        result: %Postgrex.Result{
          columns: ["body", "uid"],
          rows: [["login failed password=example-pass-01", "row-0001"]],
          num_rows: 1
        },
        translation: %{"_query" => @log_query, "pagination" => %{"limit" => 1, "next_cursor" => "cursor-0001"}}
      }
    end

    test "returns rows unchanged under a disabled policy", %{result: result, translation: translation} do
      translation = Map.put(translation, "_redaction_policy", policy(%{}))

      assert {:ok, %{"results" => [row], "pagination" => %{"next_cursor" => "cursor-0001"}}} =
               SRQL.build_response(translation, result)

      assert row["body"] == "login failed password=example-pass-01"
    end

    test "redacts rows under an enabled policy after building pagination", %{result: result, translation: translation} do
      enabled = policy(%{read_time_redaction_enabled: true, read_time_redaction_extra_keys: ["uid"]})
      translation = Map.put(translation, "_redaction_policy", enabled)

      assert {:ok, %{"results" => [row], "pagination" => %{"next_cursor" => "cursor-0001"}}} =
               SRQL.build_response(translation, result)

      assert row["body"] == "login failed password=[REDACTED]"
      assert row["uid"] == "[REDACTED]"
    end

    test "defaults to the stored policy, which is disabled out of the box", %{result: result, translation: translation} do
      assert {:ok, %{"results" => [%{"body" => "login failed password=example-pass-01"}]}} =
               SRQL.build_response(translation, result)
    end
  end
end
