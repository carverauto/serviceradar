defmodule ServiceRadar.Repo.Migrations.AddDistroSecurityPackages do
  @moduledoc """
  The security data a distribution publishes, one row per package and release.

  `entries` holds every CVE the source lists for the package: its status, fixed
  version and rating. One row per CVE would need millions of rows for a single
  distribution, and the matcher always reads a package's whole list.

  Expand-only: a new, empty table.
  """

  use Ecto.Migration

  def up do
    execute("SET LOCAL lock_timeout = '5s'")

    execute("""
    CREATE TABLE IF NOT EXISTS platform.distro_security_packages (
      feed_key text NOT NULL,
      namespace text NOT NULL,
      release text NOT NULL,
      package_name text NOT NULL,
      entries jsonb NOT NULL,
      entry_count integer NOT NULL,
      content_hash bytea NOT NULL,
      updated_at timestamp without time zone NOT NULL DEFAULT (now() AT TIME ZONE 'utc'),
      PRIMARY KEY (feed_key, namespace, release, package_name)
    )
    """)
  end

  def down do
    execute("DROP TABLE IF EXISTS platform.distro_security_packages")
  end
end
