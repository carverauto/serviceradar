ExUnit.start()

fixture_config_path = Path.expand("fixture_config.exs", __DIR__)
integration_config_path = Path.expand("integration_env_config.exs", __DIR__)
database_guard_path = Path.expand("../../config/test_database_guard.exs", __DIR__)

if File.exists?(fixture_config_path), do: Code.require_file(fixture_config_path)
if File.exists?(integration_config_path), do: Code.require_file(integration_config_path)
if File.exists?(database_guard_path), do: Code.require_file(database_guard_path)

defmodule ServiceRadar.DB.IntegrationEnvConfigTest do
  use ExUnit.Case, async: false

  alias ServiceRadar.DB.FixtureConfig
  alias ServiceRadar.DB.IntegrationEnvConfig
  alias ServiceRadar.DB.TestDatabaseGuard

  @environment_variables [
    "SERVICERADAR_ENV",
    "SERVICERADAR_SECRET_DATABASE_ADMIN_PASSWORD",
    "SERVICERADAR_SECRET_DATABASE_PASSWORD",
    "SRQL_TEST_DATABASE_URL",
    "SERVICERADAR_TEST_DATABASE_URL",
    "SERVICERADAR_TEST_DATABASE_CA_CERT",
    "SERVICERADAR_TEST_DATABASE_SERVER_NAME"
  ]

  setup do
    previous = Map.new(@environment_variables, &{&1, System.get_env(&1)})

    if Code.ensure_loaded?(TestDatabaseGuard) do
      TestDatabaseGuard.clear_template_lifecycle_authorization!()
    end

    on_exit(fn ->
      Enum.each(previous, fn {name, value} -> restore_env(name, value) end)

      if Code.ensure_loaded?(TestDatabaseGuard) do
        TestDatabaseGuard.clear_template_lifecycle_authorization!()
      end
    end)

    :ok
  end

  test "the ci fixture resolves only to the checked-in srql-fixtures endpoint" do
    System.put_env("SERVICERADAR_ENV", "ci")
    System.put_env("SERVICERADAR_SECRET_DATABASE_PASSWORD", "fixture-password")

    fixture =
      FixtureConfig.resolve!("sr_core_test_deadbeef_async",
        ca_fetcher: fn _url -> "-----BEGIN CERTIFICATE-----\ntest\n-----END CERTIFICATE-----" end
      )

    uri = URI.parse(fixture.url)

    assert uri.host == "srql-fixture-rw.srql-fixtures.svc.cluster.local"
    assert uri.path == "/sr_core_test_deadbeef_async"
    assert fixture.tls_server_name == "srql-fixture-rw.srql-fixtures.svc.cluster.local"
  end

  test "the ci admin connection is assembled from the same typed srql-fixtures endpoint" do
    System.put_env("SERVICERADAR_ENV", "ci")
    System.put_env("SERVICERADAR_SECRET_DATABASE_ADMIN_PASSWORD", "fixture-admin-password")

    uri =
      "postgres"
      |> FixtureConfig.admin_url!()
      |> URI.parse()

    assert uri.host == "srql-fixture-rw.srql-fixtures.svc.cluster.local"
    assert uri.path == "/postgres"
    assert uri.userinfo == "srql_hydra:fixture-admin-password"
    assert URI.decode_query(uri.query) == %{"sslmode" => "verify-full"}
  end

  test "guarded integration configuration ignores ambient legacy and direct endpoints" do
    System.put_env(
      "SRQL_TEST_DATABASE_URL",
      "postgres://wrong:wrong@production.invalid/production"
    )

    System.put_env(
      "SERVICERADAR_TEST_DATABASE_URL",
      "postgres://wrong:wrong@demo.invalid/demo"
    )

    resolver = fn database ->
      %{
        url:
          "postgres://fixture:secret@srql-fixture-rw.srql-fixtures.svc.cluster.local/#{database}?sslmode=verify-full",
        ca_pem: "fixture-ca",
        tls_server_name: "srql-fixture-rw.srql-fixtures.svc.cluster.local"
      }
    end

    assert %{database: "sr_core_test_deadbeef_async"} =
             IntegrationEnvConfig.configure!("sr_core_test_deadbeef", "async", resolver)

    configured = URI.parse(System.fetch_env!("SERVICERADAR_TEST_DATABASE_URL"))

    assert configured.host == "srql-fixture-rw.srql-fixtures.svc.cluster.local"
    assert configured.path == "/sr_core_test_deadbeef_async"
    assert System.fetch_env!("SERVICERADAR_TEST_DATABASE_CA_CERT") == "fixture-ca"

    assert System.fetch_env!("SERVICERADAR_TEST_DATABASE_SERVER_NAME") ==
             "srql-fixture-rw.srql-fixtures.svc.cluster.local"
  end

  test "an invalid run id fails before fixture resolution" do
    resolver = fn _database -> flunk("fixture resolution must not run") end

    assert_raise RuntimeError, ~r/does not start with "sr_core_test_"/, fn ->
      IntegrationEnvConfig.configure!("serviceradar", "async", resolver)
    end
  end

  test "the database guard accepts the in-cluster disposable fixture destination" do
    assert :ok =
             TestDatabaseGuard.validate!(
               "postgres://fixture:secret@srql-fixture-rw.srql-fixtures.svc.cluster.local/sr_core_test_deadbeef_async?sslmode=verify-full",
               tls_server_name: "srql-fixture-rw.srql-fixtures.svc.cluster.local",
               ssl_mode: "verify-full",
               ca_configured?: true
             )
  end

  test "the database guard accepts a workstation NodePort only with fixture TLS identity" do
    assert :ok =
             TestDatabaseGuard.validate!(
               "postgres://fixture:secret@192.168.10.31:30818/codex_guard_123?sslmode=verify-full",
               tls_server_name: "srql-fixture-rw.srql-fixtures.svc.cluster.local",
               ssl_mode: "verify-full",
               ca_configured?: true
             )
  end

  test "the database guard rejects demo and production endpoints" do
    for host <- ["demo-db.example.internal", "production-db.example.internal"] do
      assert_raise ArgumentError, ~r/srql-fixtures TLS identity/, fn ->
        TestDatabaseGuard.validate!(
          "postgres://fixture:secret@#{host}/codex_guard_123?sslmode=verify-full",
          ssl_mode: "verify-full",
          ca_configured?: true
        )
      end
    end

    assert_raise ArgumentError, ~r/srql-fixtures TLS identity/, fn ->
      TestDatabaseGuard.validate!(
        "postgres://fixture:secret@production.internal/codex_guard_123?sslmode=verify-full",
        tls_server_name: "srql-fixture-rw.srql-fixtures.svc.cluster.local",
        ssl_mode: "verify-full",
        ca_configured?: true
      )
    end
  end

  test "the database guard rejects the shared fixture database" do
    assert_raise ArgumentError, ~r/disposable test database/, fn ->
      TestDatabaseGuard.validate!(
        "postgres://fixture:secret@srql-fixture-rw.srql-fixtures.svc.cluster.local/srql_fixture?sslmode=verify-full",
        ssl_mode: "verify-full",
        ca_configured?: true
      )
    end
  end

  test "the database guard rejects the retired shared clone template in every mode" do
    url =
      "postgres://fixture:secret@srql-fixture-rw.srql-fixtures.svc.cluster.local/sr_core_template?sslmode=verify-full"

    # Without the template lifecycle option the name fails the ordinary disposable check.
    assert_raise ArgumentError, ~r/disposable test database/, fn ->
      TestDatabaseGuard.validate!(url,
        ssl_mode: "verify-full",
        ca_configured?: true
      )
    end

    # With it, the name still fails: only a manifest-selected sr_tpl_<48 hex> generation may
    # hold template lifecycle authorization, so the singleton cannot be revived through the
    # guard even by a caller that asks for the lifecycle mode.
    assert_raise ArgumentError, ~r/disposable test database/, fn ->
      TestDatabaseGuard.validate!(url,
        ssl_mode: "verify-full",
        ca_configured?: true,
        template_lifecycle?: true
      )
    end

    # And the authorization entrypoint refuses the name outright rather than recording it.
    assert_raise ArgumentError, ~r/sr_tpl_<48 hex>/, fn ->
      TestDatabaseGuard.authorize_template_lifecycle!("sr_core_template")
    end

    refute TestDatabaseGuard.template_lifecycle_authorized?()
  end

  test "template authorization permits only the manifest-selected generation" do
    selected = "sr_tpl_" <> String.duplicate("a", 48)
    other = "sr_tpl_" <> String.duplicate("b", 48)

    System.put_env("SERVICERADAR_ENV", "ci")
    System.put_env("SERVICERADAR_SECRET_DATABASE_PASSWORD", "synthetic-password")

    url = fn name ->
      FixtureConfig.resolve!(name, ca_fetcher: fn _ -> "synthetic-ca" end).url
    end

    opts = [ssl_mode: "verify-full", ca_configured?: true, template_lifecycle?: true]

    assert_raise ArgumentError, fn -> TestDatabaseGuard.validate!(url.(selected), opts) end
    TestDatabaseGuard.authorize_template_lifecycle!(selected)
    assert :ok = TestDatabaseGuard.validate!(url.(selected), opts)
    assert_raise ArgumentError, fn -> TestDatabaseGuard.validate!(url.(other), opts) end

    assert_raise ArgumentError, fn ->
      TestDatabaseGuard.validate!(url.("sr_core_template"), opts)
    end

    TestDatabaseGuard.clear_template_lifecycle_authorization!()
    assert_raise ArgumentError, fn -> TestDatabaseGuard.validate!(url.(selected), opts) end

    assert_raise ArgumentError, fn ->
      TestDatabaseGuard.authorize_template_lifecycle!("sr_tpl_invalid")
    end
  end

  test "the database guard rejects unverified fixture connections" do
    url =
      "postgres://fixture:secret@srql-fixture-rw.srql-fixtures.svc.cluster.local/codex_guard_123"

    assert_raise ArgumentError, ~r/sslmode=verify-full/, fn ->
      TestDatabaseGuard.validate!(url,
        ssl_mode: "require",
        ca_configured?: true
      )
    end

    assert_raise ArgumentError, ~r/fixture CA/, fn ->
      TestDatabaseGuard.validate!(url,
        ssl_mode: "verify-full",
        ca_configured?: false
      )
    end
  end

  test "the database guard rejects URL options that can override the verified destination" do
    base =
      "postgres://fixture:secret@srql-fixture-rw.srql-fixtures.svc.cluster.local/codex_guard_123"

    for query <- [
          "sslmode=verify-full&ssl=false",
          "sslmode=verify-full&hostname=production.invalid",
          "sslmode=verify-full&database=srql_fixture",
          "sslmode=verify-full&sslmode=disable"
        ] do
      assert_raise ArgumentError, ~r/database URL query/, fn ->
        TestDatabaseGuard.validate!("#{base}?#{query}",
          ssl_mode: "verify-full",
          ca_configured?: true
        )
      end
    end
  end

  describe "fixture CA download" do
    @url "https://ca.example.test/fixture.crt"
    @dns {:error,
          {:failed_connect,
           [{:to_address, {~c"ca.example.test", 443}}, {:inet, [:inet], :nxdomain}]}}

    test "recovers from a failed lookup with the same URL and peer verification" do
      pem = "-----BEGIN CERTIFICATE-----\nsynthetic\n-----END CERTIFICATE-----"
      {request, attempts} = responses([@dns, {:ok, {{~c"HTTP/1.1", 200, ~c"OK"}, [], pem}}])
      assert FixtureConfig.fetch_ca!(@url, request) == pem
      assert attempts.() == 2
    end

    test "a persistent name resolution failure stops after three attempts" do
      {request, attempts} = responses([@dns, @dns, @dns])
      assert_raise RuntimeError, ~r/nxdomain/, fn -> FixtureConfig.fetch_ca!(@url, request) end
      assert attempts.() == 3
    end

    test "connection, TLS, HTTP and certificate errors stop immediately" do
      for {response, message} <- [
            {{:error,
              {:failed_connect,
               [{:to_address, {~c"ca.example.test", 443}}, {:inet, [], :econnrefused}]}},
             ~r/econnrefused/},
            {{:error, {:tls_alert, :unknown_ca}}, ~r/unknown_ca/},
            {{:ok, {{~c"HTTP/1.1", 503, ~c"Unavailable"}, [], ""}}, ~r/HTTP 503/},
            {{:ok, {{~c"HTTP/1.1", 200, ~c"OK"}, [], "invalid"}}, ~r/not PEM/}
          ] do
        {request, attempts} = responses([response])
        assert_raise RuntimeError, message, fn -> FixtureConfig.fetch_ca!(@url, request) end
        assert attempts.() == 1
      end
    end
  end

  defp responses(replies) do
    counter = :counters.new(1, [])

    request = fn :get, {url, []}, options, [body_format: :binary] ->
      assert url == ~c"https://ca.example.test/fixture.crt"
      assert options[:ssl][:verify] == :verify_peer
      :counters.add(counter, 1, 1)
      Enum.fetch!(replies, :counters.get(counter, 1) - 1)
    end

    {request, fn -> :counters.get(counter, 1) end}
  end

  defp restore_env(name, nil), do: System.delete_env(name)
  defp restore_env(name, value), do: System.put_env(name, value)
end
