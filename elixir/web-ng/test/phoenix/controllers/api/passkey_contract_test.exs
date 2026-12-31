defmodule ServiceRadarWebNGWeb.Api.PasskeyContractTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNGWeb.Auth.NarrowScopes
  alias ServiceRadarWebNGWeb.OpenAPI.AdminSpec
  alias ServiceRadarWebNGWeb.PasskeyController
  alias ServiceRadarWebNGWeb.Router

  @moduletag :db_free
  @operations [
    {"get", "/api/v1/user/passkeys", :index, "200"},
    {"patch", "/api/v1/user/passkeys/{id}", :rename, "200"},
    {"delete", "/api/v1/user/passkeys/{id}", :delete, "204"},
    {"post", "/api/v1/user/passkeys/registration/options", :registration_options, "200"},
    {"post", "/api/v1/user/passkeys/registration/finish", :registration_finish, "201"},
    {"get", "/api/v1/auth/passkey-policy", :policy, "200"},
    {"put", "/api/v1/auth/passkey-policy", :update_policy, "200"},
    {"delete", "/api/v1/users/{id}/passkeys", :clear, "204"},
    {"post", "/auth/passkeys/options", :options, "200"},
    {"post", "/auth/passkeys/finish", :finish, "200"}
  ]

  test "browser sign-in and management have separate pipelines and cannot be granted to narrow clients" do
    for {verb, template, action, _status} <- @operations do
      method = String.upcase(verb)
      path = String.replace(template, "{id}", Ecto.UUID.generate())

      assert %{plug: PasskeyController, plug_opts: ^action, pipe_through: pipelines} =
               Phoenix.Router.route_info(Router, method, path, "monitor.example.org")

      if String.starts_with?(path, "/auth/") do
        assert :browser in pipelines
      else
        assert [:api_auth, :rate_limit_api_user, :interactive_user_only] -- pipelines == []
      end

      refute NarrowScopes.allowed?(NarrowScopes.known(), method, path)
    end
  end

  test "published operations include successful responses, CSRF and write-only ceremony inputs" do
    %{"paths" => paths, "components" => %{"schemas" => schemas}} = AdminSpec.document()

    for {verb, path, _action, status} <- @operations do
      operation = get_in(paths, [path, verb])
      assert get_in(operation, ["responses", status]), "#{verb} #{path} missing #{status}"

      if verb == "get" do
        assert operation["security"] == [%{"sessionAuth" => []}]
      else
        assert operation["security"] == [%{"sessionAuth" => [], "csrfToken" => []}]
      end

      if status == "204" do
        refute get_in(operation, ["responses", status, "content"])
      else
        assert "#/components/schemas/" <> schema =
                 get_in(operation, ["responses", status, "content", "application/json", "schema", "$ref"])

        assert schemas[schema]
      end
    end

    assert get_in(schemas, ["PasskeyEnrollment", "properties", "password", "writeOnly"])
    assert get_in(schemas, ["PasskeyResponse", "properties", "credential", "writeOnly"])
    assert Enum.sort(Map.keys(schemas["Passkey"]["properties"])) == ~w(id inserted_at label last_used_at)
  end
end
