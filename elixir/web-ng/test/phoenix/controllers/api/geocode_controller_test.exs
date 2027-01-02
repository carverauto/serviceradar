defmodule ServiceRadarWebNGWeb.Api.GeocodeControllerTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest, only: [build_conn: 0, json_response: 2]
  import Plug.Conn, only: [assign: 3]

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.Api.GeocodeController
  alias ServiceRadarWebNGWeb.Router

  @moduletag :db_free

  defmodule FakeGeocoder do
    @moduledoc false

    def suggest("rate-limit", _opts), do: {:error, :rate_limited}
    def suggest("timeout", _opts), do: {:error, :timeout}
    def suggest("boom", _opts), do: {:error, :upstream_error}

    def suggest(query, _opts) do
      {:ok,
       [
         %{
           label: "#{query}, Example City, US",
           site_name: query,
           latitude: 37.7749,
           longitude: -122.4194,
           provider: "nominatim"
         }
       ]}
    end
  end

  setup do
    previous = Application.get_env(:serviceradar_web_ng, :geocoder_service)
    Application.put_env(:serviceradar_web_ng, :geocoder_service, FakeGeocoder)

    on_exit(fn ->
      if is_nil(previous) do
        Application.delete_env(:serviceradar_web_ng, :geocoder_service)
      else
        Application.put_env(:serviceradar_web_ng, :geocoder_service, previous)
      end
    end)

    :ok
  end

  test "router binds GET /api/v2/geocode/suggest" do
    assert %{plug: GeocodeController, plug_opts: :suggest} =
             Phoenix.Router.route_info(Router, "GET", "/api/v2/geocode/suggest", "localhost")
  end

  test "returns 401 when unauthenticated" do
    conn = GeocodeController.suggest(build_conn(), %{"q" => "Example"})

    assert %{"error" => "unauthorized"} = json_response(conn, 401)
  end

  test "returns 403 when caller lacks devices.view permission" do
    conn =
      :restricted
      |> scoped_conn()
      |> GeocodeController.suggest(%{"q" => "Example"})

    assert %{"error" => "forbidden"} = json_response(conn, 403)
  end

  test "returns 400 when q parameter is missing" do
    conn =
      :viewer
      |> scoped_conn()
      |> GeocodeController.suggest(%{})

    assert %{"error" => "invalid_query"} = json_response(conn, 400)
  end

  test "returns 200 with suggestions for authorized callers" do
    conn =
      :viewer
      |> scoped_conn()
      |> GeocodeController.suggest(%{"q" => "Example Site"})

    assert %{
             "suggestions" => [
               %{
                 "label" => "Example Site, Example City, US",
                 "site_name" => "Example Site",
                 "latitude" => 37.7749,
                 "longitude" => -122.4194,
                 "provider" => "nominatim"
               }
             ]
           } = json_response(conn, 200)
  end

  test "maps provider errors to 502 and 503" do
    assert %{"error" => "rate_limited"} =
             :viewer
             |> scoped_conn()
             |> GeocodeController.suggest(%{"q" => "rate-limit"})
             |> json_response(503)

    assert %{"error" => "timeout"} =
             :viewer
             |> scoped_conn()
             |> GeocodeController.suggest(%{"q" => "timeout"})
             |> json_response(502)

    assert %{"error" => "upstream_error"} =
             :viewer
             |> scoped_conn()
             |> GeocodeController.suggest(%{"q" => "boom"})
             |> json_response(502)
  end

  defp scoped_conn(role) do
    scope = Scope.for_user(%{id: Ecto.UUID.generate(), role: role, email: "#{role}@example.net"})
    assign(build_conn(), :current_scope, scope)
  end
end
