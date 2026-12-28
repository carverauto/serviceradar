defmodule ServiceRadar.Cluster.DatabaseBootstrapIntegrationTest.Connection do
  @moduledoc false

  import ExUnit.Assertions

  # A missing admin password is a partially configured guarded fixture and fails while the typed
  # URL above is resolved rather than silently skipping the release qualification.
  #
  # StartupMigrations reaches PostgreSQL as an administrator through
  # `admin_connection_attempts/0`, which drops every candidate whose password is empty. Hand
  # it CNPG_ADMIN_PASSWORD="" and the superuser entry it just built is discarded, leaving only
  # the application role -- the subprocess then runs the whole bootstrap unprivileged and dies
  # deep inside ownership repair with
  #
  #   ** (Postgrex.Error) ERROR 42501 (insufficient_privilege) must be owner of schema platform
  #
  # which names neither the credentials nor this test. A trust-authenticated developer
  # fixture is the usual way to end up here; CI is unaffected because its admin DSN carries a
  # password. Any password satisfies the check -- under `trust` PostgreSQL ignores the value,
  # and it exists only to keep the credential from being discarded.
  def assert_usable_admin_password!(url) do
    if password(URI.parse(url)) in [nil, ""] do
      flunk("""
      The admin DSN has no password, so this test cannot run the bootstrap with administrator
      privileges: StartupMigrations discards passwordless admin credentials and would fall
      back to the unprivileged application role.

      Configure database.admin_password for the selected SERVICERADAR_ENV identity. The guarded
      CI lifecycle selects the srql-fixtures `ci` instance and resolves that secret before this
      module can issue any DDL.
      """)
    end
  end

  # The database this lane's tests run against: a clone of the schema generation the fixture
  # lifecycle built by replaying every migration in this tree.
  def lane_database! do
    repo = Application.get_env(:serviceradar_core, ServiceRadar.Repo, [])

    case repo[:url] do
      url when is_binary(url) and url != "" -> database_name(URI.parse(url))
      _ -> Keyword.fetch!(repo, :database)
    end
  end

  def subprocess_env(admin_url, database, subprocess_ca_file, extra_env \\ []) do
    uri = URI.parse(admin_url)
    # Same resolution as the parent's connection, and as ServiceRadar.Repo's. The subprocess
    # boots the real Repo, so handing it a mode the parent did not use would have it fail the
    # handshake against a fixture the parent just connected to.
    sslmode = sslmode(uri)
    tls_server_name = tls_server_name(uri)
    app_user = "serviceradar_bootstrap_test"
    app_password = "serviceradar_bootstrap_test"

    Enum.reject(
      [
        {"MIX_ENV", "test"},
        {"SERVICERADAR_TEST_DATABASE_URL", database_url(admin_url, database)},
        {"SERVICERADAR_TEST_DATABASE_POOL_SIZE", "2"},
        {"CNPG_HOST", uri.host || "localhost"},
        {"CNPG_PORT", Integer.to_string(uri.port || 5432)},
        {"CNPG_DATABASE", database},
        {"CNPG_USERNAME", username(uri)},
        {"CNPG_PASSWORD", password(uri)},
        {"CNPG_ADMIN_USERNAME", username(uri)},
        {"CNPG_ADMIN_PASSWORD", password(uri)},
        {"CNPG_APP_USER", app_user},
        {"CNPG_APP_PASSWORD", app_password},
        {"CNPG_SSL_MODE", sslmode},
        {"SERVICERADAR_TEST_DATABASE_SERVER_NAME", tls_server_name},
        {"SRQL_TEST_DATABASE_SERVER_NAME", tls_server_name},
        {"CNPG_TLS_SERVER_NAME", tls_server_name},
        # The CONTENT form, alongside the paths below. System.cmd merges `env:` with the
        # parent environment so this would be inherited anyway, but every other credential
        # here is passed explicitly and the child must not depend on implicit inheritance or
        # on a caller-owned path. Leaving the child's only CA implicit is how it can end up
        # with CNPG_SSL_MODE=verify-full and nothing to verify against.
        {"SERVICERADAR_TEST_DATABASE_CA_CERT", ca_pem()},
        {"SERVICERADAR_TEST_DATABASE_CA_CERT_FILE", subprocess_ca_file},
        {"SERVICERADAR_TEST_DATABASE_CERT", cert_file()},
        {"SERVICERADAR_TEST_DATABASE_KEY", key_file()},
        {"SRQL_TEST_DATABASE_CA_CERT", ca_pem()},
        {"SRQL_TEST_DATABASE_CA_CERT_FILE", subprocess_ca_file},
        {"SRQL_TEST_DATABASE_CERT", cert_file()},
        {"SRQL_TEST_DATABASE_KEY", key_file()},
        {"CNPG_CERT_FILE", cert_file()},
        {"CNPG_KEY_FILE", key_file()},
        {"CNPG_CA_FILE", subprocess_ca_file},
        {"PGSSLROOTCERT", subprocess_ca_file}
      ] ++ extra_env,
      fn {_key, value} -> value in [nil, ""] end
    )
  end

  # The guarded Bazel lifecycle transports the fixture CA as PEM content because paths on the
  # workflow runner are not portable action inputs. The bootstrap child is intentionally a
  # plain `elixir` process, however, and production StartupMigrations accepts its admin CA via
  # CNPG_CA_FILE. Materialize the public CA once inside this test's private process sandbox so
  # both contracts remain honest; setup_all removes the file even when the assertion fails.
  def subprocess_ca_file do
    case ca_file() do
      path when is_binary(path) and path != "" ->
        {path, false}

      _ ->
        case ca_pem() do
          pem when is_binary(pem) and pem != "" ->
            path =
              Path.join(
                System.tmp_dir!(),
                "serviceradar-bootstrap-ca-#{System.pid()}-#{System.unique_integer([:positive, :monotonic])}.pem"
              )

            try do
              File.open!(path, [:write, :exclusive, :binary], fn file ->
                # Create an empty file first and restrict it before any certificate bytes are
                # written. If chmod or writing fails, the rescue below removes any residue.
                File.chmod!(path, 0o600)
                :ok = IO.binwrite(file, pem)
              end)
            rescue
              error ->
                _ = File.rm(path)
                reraise error, __STACKTRACE__
            end

            {path, true}

          _ ->
            {nil, false}
        end
    end
  end

  defp ca_file do
    System.get_env("SERVICERADAR_TEST_DATABASE_CA_CERT_FILE") ||
      System.get_env("SRQL_TEST_DATABASE_CA_CERT_FILE") ||
      System.get_env("CNPG_CA_FILE") ||
      System.get_env("PGSSLROOTCERT")
  end

  defp cert_file do
    System.get_env("SERVICERADAR_TEST_DATABASE_CERT") ||
      System.get_env("SRQL_TEST_DATABASE_CERT") ||
      System.get_env("CNPG_CERT_FILE") ||
      cert_dir_file("workstation.pem")
  end

  defp key_file do
    System.get_env("SERVICERADAR_TEST_DATABASE_KEY") ||
      System.get_env("SRQL_TEST_DATABASE_KEY") ||
      System.get_env("CNPG_KEY_FILE") ||
      cert_dir_file("workstation-key.pem")
  end

  defp cert_dir_file(file) do
    case System.get_env("CNPG_CERT_DIR") do
      value when value in [nil, ""] -> nil
      dir -> Path.join(dir, file)
    end
  end

  defp database_url(url, database) do
    url
    |> URI.parse()
    |> Map.put(:path, "/" <> database)
    |> URI.to_string()
  end

  def postgres_opts(url) do
    uri = URI.parse(url)

    [
      hostname: uri.host || "localhost",
      port: uri.port || 5432,
      username: username(uri),
      password: password(uri),
      database: database_name(uri),
      ssl: ssl_opts(sslmode(uri), tls_server_name(uri))
    ]
  end

  defp tls_server_name(uri) do
    System.get_env("SERVICERADAR_TEST_DATABASE_SERVER_NAME") ||
      System.get_env("SRQL_TEST_DATABASE_SERVER_NAME") ||
      System.get_env("CNPG_TLS_SERVER_NAME") ||
      uri.host ||
      "localhost"
  end

  # Resolved exactly the way config/test.exs resolves it for ServiceRadar.Repo, which is what
  # every other database-backed test in this suite connects through.
  #
  # This used to read `query["sslmode"] || CNPG_SSL_MODE || "require"`, which differed from the
  # Repo in two ways: it ignored SERVICERADAR_TEST_DATABASE_SSLMODE and
  # SRQL_TEST_DATABASE_SSLMODE, and it defaulted to "require" where the Repo defaults to no
  # TLS at all. Against a plaintext fixture that made this one test demand TLS while every
  # other test connected happily, and the failure surfaced as
  #
  #   ** (DBConnection.ConnectionError) connection not available and request was dropped from
  #      queue after 4000ms
  #
  # which reads like pool exhaustion rather than a handshake that never completes.
  #
  # Checked-in Forgejo and BuildBuddy setup is unaffected: it normalizes both fixture DSNs and
  # CNPG_SSL_MODE to "verify-full" and supplies the certificate server name. This compatibility
  # fallback is only reached by an unnormalized local caller that sets no explicit mode.
  defp sslmode(%URI{} = uri) do
    from_url =
      uri.query
      |> Kernel.||("")
      |> URI.decode_query()
      |> Map.get("sslmode")

    mode =
      from_url ||
        System.get_env("SERVICERADAR_TEST_DATABASE_SSLMODE") ||
        System.get_env("SRQL_TEST_DATABASE_SSLMODE") ||
        System.get_env("CNPG_SSL_MODE")

    case mode do
      nil -> default_sslmode()
      value -> String.downcase(value)
    end
  end

  # Nothing named a mode. If a CA was supplied then TLS was intended, and defaulting to
  # "disable" here connects in plaintext to a fixture that refuses it:
  #
  #   FATAL 28000 no pg_hba.conf entry for host "...", user "srql_hydra", ..., no encryption
  #
  # which surfaces as `connection not available ... dropped from queue after 4000ms`, because
  # Postgrex retries the failed connect behind the scenes and the first query dies on the pool
  # queue rather than on the connect. Reproduced against a TLS-only local fixture.
  #
  # This mirrors config/test.exs, where the presence of a CA enables `:ssl` on its own. An
  # explicit sslmode still wins: the case above only reaches here when nothing set one.
  #
  # "require" rather than an inferred verifying mode also matches the Repo: with no mode named,
  # it turns TLS on without inventing a hostname contract. Canonical fixture callers explicitly
  # use verify-full and pass the service DNS name separately, including for NodePort addresses.
  defp default_sslmode do
    if present?(ca_pem()) or present?(ca_file()), do: "require", else: "disable"
  end

  defp present?(value), do: is_binary(value) and String.trim(value) != ""

  defp username(%URI{userinfo: nil}), do: System.get_env("CNPG_USERNAME") || "postgres"

  defp username(%URI{userinfo: userinfo}) do
    userinfo
    |> String.split(":", parts: 2)
    |> hd()
    |> URI.decode_www_form()
  end

  defp password(%URI{userinfo: nil}), do: System.get_env("CNPG_PASSWORD") || ""

  defp password(%URI{userinfo: userinfo}) do
    case String.split(userinfo, ":", parts: 2) do
      [_user, password] -> URI.decode_www_form(password)
      [_user] -> ""
    end
  end

  defp database_name(%URI{path: nil}), do: "postgres"
  defp database_name(%URI{path: ""}), do: "postgres"
  defp database_name(%URI{path: "/" <> database}), do: database

  defp ssl_opts("disable", _host), do: false
  defp ssl_opts("allow", _host), do: false
  defp ssl_opts("prefer", _host), do: false

  defp ssl_opts(mode, host) do
    verify = if mode in ["verify-ca", "verify-full"], do: :verify_peer, else: :verify_none

    []
    |> Keyword.put(:verify, verify)
    |> put_ca()
    |> maybe_put(:certfile, cert_file())
    |> maybe_put(:keyfile, key_file())
    |> maybe_put(:server_name_indication, host && to_charlist(host))
  end

  # `:cacerts` (the decoded certificate) wins over `:cacertfile` (a path), mirroring
  # config/test.exs. Never both -- :ssl rejects the combination.
  #
  # The content form survives process and Bazel sandbox boundaries without depending on a
  # caller-owned path. //:buildbuddy_setup_fixture_env exports the fixture CA as PEM CONTENT
  # in SRQL_TEST_DATABASE_CA_CERT; the child also receives a private materialized file for
  # consumers that require a path.
  #
  # Without this, a DSN carrying sslmode=verify-full produced `verify: :verify_peer` with NO
  # certificate to verify against. The handshake then never completes, Postgrex keeps retrying
  # behind the scenes, and the first query dies on the pool queue instead:
  #
  #   ** (DBConnection.ConnectionError) connection not available and request was dropped
  #      from queue after 4000ms
  #
  # which is exactly the misleading shape the sslmode/0 comment above warns about. The note
  # there that "CI is unaffected either way" was true only of the Forgejo tier, which runs
  # scripts/ci/configure-srql-fixture.sh and does export the file paths.
  defp put_ca(opts) do
    case ca_certs() do
      [_ | _] = certs -> Keyword.put(opts, :cacerts, certs)
      _ -> maybe_put(opts, :cacertfile, ca_file())
    end
  end

  defp ca_pem do
    System.get_env("SERVICERADAR_TEST_DATABASE_CA_CERT") ||
      System.get_env("SRQL_TEST_DATABASE_CA_CERT")
  end

  defp ca_certs do
    pem = ca_pem()

    if is_binary(pem) and String.trim(pem) != "" do
      pem
      |> :public_key.pem_decode()
      |> Enum.filter(&match?({:Certificate, _der, _cipher}, &1))
      |> Enum.map(fn {:Certificate, der, _cipher} -> der end)
    end
  end

  defp maybe_put(opts, _key, nil), do: opts
  defp maybe_put(opts, _key, ""), do: opts
  defp maybe_put(opts, key, value), do: Keyword.put(opts, key, value)
end
