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

defmodule ServiceRadarWebNG.SRQLRedactionInterfacesTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  alias Ecto.Adapters.SQL
  alias Phoenix.LiveView.Socket
  alias ServiceRadar.Identity.OAuthClient.Credentials
  alias ServiceRadar.Identity.RBAC
  alias ServiceRadar.Repo
  alias ServiceRadar.TelemetryWriter.Settings
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.SRQL
  alias ServiceRadarWebNG.TestSupport.WebTestEnv
  alias ServiceRadarWebNGWeb.Components.PromotionRuleBuilder
  alias ServiceRadarWebNGWeb.Components.PromotionRuleBuilder.RuleForm

  @moduletag :web_ng_shared_fixture_db

  test "SNMP incident preview matches raw data but hides copies in the sample" do
    WebTestEnv.put_env!(:srql_redaction_policy, %{"enabled" => false})

    id = Ecto.UUID.generate()
    text = "SNMP trap from 192.0.2.41: preview-value"

    metadata = %{
      "incident_group_values" => %{"snmp.community" => "preview-value"},
      "bgp" => %{"community" => "preview-value"}
    }

    SQL.query!(
      Repo,
      "INSERT INTO platform.alerts (id, title, description, metadata) VALUES ($1, $2, $3, $4)",
      [Ecto.UUID.dump!(id), text, text, metadata]
    )

    scope = %{permissions: MapSet.new(["observability.alerts.view"])}

    assert {:ok, %{"results" => [sample]}} =
             SRQL.preview_match(~s(in:alerts id:"#{id}" limit:1), %{scope: scope}, fn rows ->
               {:ok, %{"results" => Enum.filter(rows, &(&1["description"] == text))}}
             end)

    assert sample["title"] == "SNMP trap from 192.0.2.41: [REDACTED]"
    assert sample["description"] == sample["title"]
    assert sample["metadata"]["bgp"]["community"] == "preview-value"
  end

  test "JSON and MCP mask the same log only at read time" do
    for key <- [:mcp_enabled, :srql_redaction_policy] do
      previous = Application.fetch_env(:serviceradar_web_ng, key)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:serviceradar_web_ng, key, value)
          :error -> Application.delete_env(:serviceradar_web_ng, key)
        end
      end)
    end

    Application.put_env(:serviceradar_web_ng, :mcp_enabled, true)
    token = mcp_token(admin_user_fixture())
    id = "019bc186-de7b-7000-8000-000000000042"
    raw = "login failed password=example-pass-01"
    binary_id = Ecto.UUID.dump!(id)

    SQL.query!(
      Repo,
      "INSERT INTO logs (timestamp, id, severity_text, body, service_name) VALUES ($1, $2, 'INFO', $3, 'example')",
      [DateTime.utc_now(), binary_id, raw]
    )

    args = %{"query" => ~s(in:logs id:"#{id}" limit:1)}

    for {enabled, expected} <- [{false, raw}, {true, "login failed password=[REDACTED]"}] do
      policy = Settings.redaction_policy(%{Settings.defaults() | read_time_redaction_enabled: enabled})
      Application.put_env(:serviceradar_web_ng, :srql_redaction_policy, policy)

      api = token |> json_conn() |> post("/api/query", args) |> json_response(200)
      assert %{"results" => [%{"id" => ^id, "body" => ^expected}]} = api

      rpc = %{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "tools/call",
        "params" => %{"name" => "execute_srql", "arguments" => %{"input" => args}}
      }

      response = token |> json_conn() |> post("/mcp", rpc) |> json_response(200)

      refute response["result"]["isError"]
      text = hd(response["result"]["content"])["text"]
      assert %{"results" => [%{"id" => ^id, "body" => ^expected}]} = Jason.decode!(text)
      assert [[^raw]] = SQL.query!(Repo, "SELECT body FROM logs WHERE id = $1", [binary_id]).rows
    end
  end

  test "rule preview matches unredacted fields while returning redacted sample rows" do
    previous = Application.fetch_env(:serviceradar_web_ng, :srql_redaction_policy)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:serviceradar_web_ng, :srql_redaction_policy, value)
        :error -> Application.delete_env(:serviceradar_web_ng, :srql_redaction_policy)
      end
    end)

    policy =
      Settings.redaction_policy(%{
        Settings.defaults()
        | read_time_redaction_enabled: true,
          read_time_redaction_extra_keys: ["account_pin"]
      })

    Application.put_env(:serviceradar_web_ng, :srql_redaction_policy, policy)

    id = "019bc186-de7b-7000-8000-000000000043"
    raw_body = "login failed password=example-pass-01"
    attrs = %{"account_pin" => "0000", "service" => "svc-a"}

    SQL.query!(
      Repo,
      "INSERT INTO logs (timestamp, id, severity_text, body, service_name, attributes) VALUES ($1, $2, 'INFO', $3, 'example', $4)",
      [DateTime.utc_now(), Ecto.UUID.dump!(id), raw_body, Jason.encode!(attrs)]
    )

    user = admin_user_fixture()
    scope = Scope.for_user(user, permissions: RBAC.permissions_for_user(user))

    # Untrusted query_request ignores any caller-supplied redaction bypass key.
    assert {:ok, %{"results" => [public_row]}} =
             SRQL.query_request(%{
               "query" => ~s(in:logs id:"#{id}" limit:1),
               "scope" => scope,
               "_redact" => false
             })

    assert public_row["body"] == "login failed password=[REDACTED]"
    assert is_binary(public_row["attributes"])
    refute String.contains?(public_row["attributes"], "0000")
    assert Jason.decode!(public_row["attributes"]) == %{"account_pin" => "[REDACTED]", "service" => "svc-a"}

    for form_params <- [
          %{"body_contains_enabled" => true, "body_contains" => "example-pass-01"},
          %{"attribute_enabled" => true, "attribute_key" => "account_pin", "attribute_value" => "0000"}
        ] do
      {:ok, socket} = PromotionRuleBuilder.mount(%Socket{})

      socket =
        socket
        |> Phoenix.Component.assign(:current_scope, scope)
        |> Phoenix.Component.assign(:form, RuleForm.build_form(form_params))

      assert {:noreply, socket} = PromotionRuleBuilder.handle_event("test_rule", %{}, socket)
      assert socket.assigns.preview_state == :done
      assert %{match_count: 1, sample_logs: [sample]} = socket.assigns.preview_result
      assert sample["body"] == "login failed password=[REDACTED]"
      assert is_binary(sample["attributes"])
      refute String.contains?(sample["attributes"], "0000")
      assert Jason.decode!(sample["attributes"]) == %{"account_pin" => "[REDACTED]", "service" => "svc-a"}
    end

    # preview_match fails closed if the redaction policy cannot be loaded.
    Application.put_env(:serviceradar_web_ng, :srql_redaction_policy, fn -> {:error, :db_timeout} end)

    assert {:error, {:redaction_policy_unavailable, :db_timeout}} =
             SRQL.preview_match(~s(in:logs id:"#{id}" limit:1), %{scope: scope}, fn rows ->
               {:ok, %{"results" => rows}}
             end)
  end

  defp json_conn(token) do
    build_conn()
    |> put_req_header("accept", "application/json")
    |> put_req_header("content-type", "application/json")
    |> put_req_header("authorization", "Bearer #{token}")
  end

  defp mcp_token(owner) do
    {:ok, client, secret} =
      Credentials.create_client(owner.id,
        name: "Redaction test #{System.unique_integer([:positive])}",
        scopes: ["read", "mcp"],
        actor: owner
      )

    conn =
      post(build_conn(), "/oauth/token", %{
        "grant_type" => "client_credentials",
        "client_id" => client.id,
        "client_secret" => secret
      })

    json_response(conn, 200)["access_token"]
  end
end
