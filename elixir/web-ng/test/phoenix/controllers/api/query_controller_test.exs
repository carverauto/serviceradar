defmodule ServiceRadarWebNGWeb.Api.QueryControllerTest do
  # Replaces the `:srql_module` setting.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Phoenix.ConnTest, only: [build_conn: 0, json_response: 2]
  import Plug.Conn, only: [assign: 3, get_resp_header: 2]

  alias ServiceRadar.Identity.User
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.Api.QueryController

  @moduletag :db_free

  defmodule FailingSRQL do
    @moduledoc false
    def query_request(_params), do: {:error, Process.get(:reason)}
  end

  setup do
    previous = Application.fetch_env(:serviceradar_web_ng, :srql_module)
    Application.put_env(:serviceradar_web_ng, :srql_module, FailingSRQL)

    on_exit(fn ->
      case previous do
        {:ok, module} -> Application.put_env(:serviceradar_web_ng, :srql_module, module)
        :error -> Application.delete_env(:serviceradar_web_ng, :srql_module)
      end
    end)
  end

  test "what is wrong with the query is said as the server put it" do
    for reason <- [
          "unsupported filter field 'colour'",
          "invalid request: failed to encode cursor",
          :starrocks_required
        ] do
      assert reason |> answer() |> json_response(400) == %{"error" => to_string(reason)}
    end
  end

  test "a query that ran out of time asks for a shorter time range" do
    for reason <- [
          :deadline,
          %Postgrex.Error{postgres: %{code: :query_canceled, message: "canceling statement"}},
          {:starrocks_mysql, "(1064) Query reached its timeout of 15 seconds"}
        ] do
      assert %{"error" => "The query took too long. Choose a shorter time range."} =
               reason |> answer() |> json_response(400)
    end
  end

  test "a failure of the database is a 503 to try again, with the cause only in the log" do
    for reason <- [
          %DBConnection.ConnectionError{message: "host01 refused the connection"},
          %Postgrex.Error{postgres: %{code: :undefined_column, message: "host01"}},
          {:starrocks_mysql, "(1064) host01 is not available"},
          # What the add-on and plugin fleets, which are not SQL, answer.
          %Ash.Error.Invalid{errors: [%{message: "host01"}]},
          {:timeout, "host01"},
          %ServiceRadar.Dgraph.TransientError{operation: :query, kind: :transient, reason: "host01 has no leader"},
          "ERROR 42P01 (undefined_table) relation \"platform.host01\" does not exist",
          "column \"host01\" does not exist",
          "syntax error at or near \"SELECT\"",
          "SELECT uid FROM platform.host01 LIMIT 1",
          "NIF panic while compiling host01",
          "internal error",
          "configuration error: host01 is not configured",
          "failed to encode SRQL translation: host01",
          "permission denied for table host01",
          "operator does not exist: host01 = integer",
          "type \"host01\" does not exist",
          "deadlock detected on host01",
          "sorry, too many clients already for host01",
          "FATAL: host01 is shutting down",
          "Unknown column 'host01' in 'field list'",
          "Table 'host01.events' doesn't exist",
          %{detail: "host01 internal map"},
          "dgraph url is not configured",
          "rpc error: dgraph://host01:9080 unavailable",
          "unknown trace layout \"host01\"",
          :connect_failed,
          :provider_unavailable,
          :invalid_srql_translation,
          :unsupported_read_model,
          :empty_sql,
          :non_read_only_sql
        ] do
      {conn, log} = with_log(fn -> answer(reason) end)

      assert %{"error" => "temporarily_unavailable"} = body = json_response(conn, 503)
      assert get_resp_header(conn, "retry-after") == ["5"]
      refute inspect(body) =~ "host01"
      assert log =~ inspect(reason)
    end
  end

  defp answer(reason) do
    Process.put(:reason, reason)
    user = %User{id: "00000000-0000-4000-8000-000000000001", role: :operator, status: :active}

    build_conn()
    |> assign(:current_scope, Scope.for_user(user, permissions: MapSet.new(["devices.view"])))
    |> QueryController.execute(%{"query" => "in:devices"})
  end
end
