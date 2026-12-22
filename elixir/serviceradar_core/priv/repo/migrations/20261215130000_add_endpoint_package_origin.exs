defmodule ServiceRadar.Repo.Migrations.AddEndpointPackageOrigin do
  @moduledoc """
  Stores where a deb, rpm or apk package came from.

  The scanner collects, per package, the deb `Maintainer` and `Origin` fields
  and the address, `Origin` and `Label` of the apt archives that have the
  installed version, the rpm `Vendor` and `Packager` tags and the long id and
  fingerprint of its signing key, and the apk repository tag, together with an
  evidence version. A null evidence version means that the
  evidence was not collected (older scanners); a version with every field null
  is evidence that was collected and is empty.

  `endpoint_packages` holds one row per package version and origin: the
  coordinate key of a package with evidence includes a digest of it.
  `endpoint_inventory_packages` keeps the evidence of each host's packages, which
  a change-only upload is applied to.

  Adding nullable columns without a default does not rewrite either table.
  """

  use Ecto.Migration

  @tables ~w(endpoint_packages endpoint_inventory_packages)

  def up do
    execute("SET LOCAL lock_timeout = '5s'")

    for table <- @tables do
      execute("""
      ALTER TABLE platform.#{table}
        ADD COLUMN IF NOT EXISTS origin_evidence_version integer,
        ADD COLUMN IF NOT EXISTS origin_deb_maintainer text,
        ADD COLUMN IF NOT EXISTS origin_deb_origin text,
        ADD COLUMN IF NOT EXISTS origin_apt_source text,
        ADD COLUMN IF NOT EXISTS origin_apt_origin text,
        ADD COLUMN IF NOT EXISTS origin_apt_label text,
        ADD COLUMN IF NOT EXISTS origin_rpm_vendor text,
        ADD COLUMN IF NOT EXISTS origin_rpm_packager text,
        ADD COLUMN IF NOT EXISTS origin_signing_key_id text,
        ADD COLUMN IF NOT EXISTS origin_signing_key_fingerprint text,
        ADD COLUMN IF NOT EXISTS origin_apk_repository_tag text
      """)
    end
  end

  def down do
    for table <- @tables do
      execute("""
      ALTER TABLE platform.#{table}
        DROP COLUMN IF EXISTS origin_evidence_version,
        DROP COLUMN IF EXISTS origin_deb_maintainer,
        DROP COLUMN IF EXISTS origin_deb_origin,
        DROP COLUMN IF EXISTS origin_apt_source,
        DROP COLUMN IF EXISTS origin_apt_origin,
        DROP COLUMN IF EXISTS origin_apt_label,
        DROP COLUMN IF EXISTS origin_rpm_vendor,
        DROP COLUMN IF EXISTS origin_rpm_packager,
        DROP COLUMN IF EXISTS origin_signing_key_id,
        DROP COLUMN IF EXISTS origin_signing_key_fingerprint,
        DROP COLUMN IF EXISTS origin_apk_repository_tag
      """)
    end
  end
end
