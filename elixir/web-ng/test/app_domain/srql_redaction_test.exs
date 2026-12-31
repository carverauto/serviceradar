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
