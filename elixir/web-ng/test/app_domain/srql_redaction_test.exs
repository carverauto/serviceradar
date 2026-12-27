defmodule ServiceRadarWebNG.SRQLRedactionTest do
  @moduledoc false

  use ExUnit.Case, async: false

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
      translation = Map.merge(translation, %{
        "pagination" => %{"limit" => 1, "keyset" => keyset}
      })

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
