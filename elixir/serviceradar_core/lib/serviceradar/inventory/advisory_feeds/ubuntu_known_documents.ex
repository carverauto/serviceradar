defmodule ServiceRadar.Inventory.AdvisoryFeeds.UbuntuKnownDocuments do
  @moduledoc """
  Lists the source documents the stored Ubuntu advisories were projected from.

  Canonical republishes its whole archive every run, and projecting one kernel CVE
  takes hundreds of milliseconds. The feed helper compares each document with this
  list and projects only the ones that differ, so a run costs what changed. A load
  that outlasts the job timeout also continues where it stopped instead of
  projecting the stored part again.

  The same documents give the same projection as long as
  `Parsers.Ubuntu.normalization_version/0` and `projectionVersion` in
  `go/cmd/tools/ubuntu-feed-merge` stay the same. Rows from another version are left
  out, so a version bump projects everything once.
  """

  import Ecto.Query

  alias ServiceRadar.Inventory.AdvisoryFeeds.Parsers
  alias ServiceRadar.Repo

  @schema "platform"
  @timeout_ms 120_000

  @doc "Writes one `CVE<TAB>OSV digest<TAB>VEX digest` line per stored advisory."
  @spec write!(Path.t(), String.t(), String.t()) :: :ok
  def write!(path, provider, feed_key) do
    lines =
      provider
      |> stored_documents(feed_key)
      |> Enum.map(fn {cve_id, osv, vex} -> [cve_id, ?\t, osv || "", ?\t, vex || "", ?\n] end)

    File.write!(path, lines)
  end

  # A row without an ordinal has to go through the loader, which numbers it.
  defp stored_documents(provider, feed_key) do
    version = Parsers.Ubuntu.normalization_version()

    query =
      from(a in "vulnerability_advisories",
        where: a.provider == ^provider and a.feed_key == ^feed_key,
        where: not is_nil(a.ordinal),
        where: fragment("?->'normalization_version' = to_jsonb(?::int)", a.metadata, ^version),
        select: {
          a.cve_id,
          fragment("?->'projection_provenance'->>'osv_document_sha256'", a.raw),
          fragment("?->'projection_provenance'->>'vex_document_sha256'", a.raw)
        }
      )

    query
    |> Repo.all(prefix: @schema, timeout: @timeout_ms)
    |> Enum.reject(fn {_cve_id, osv, vex} -> is_nil(osv) and is_nil(vex) end)
  end
end
