# Copyright 2026 Carver Automation Corporation.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

"""Generate the committed schema baseline from a migration-replayed database.

See docs/agent-runbooks.md for replay prerequisites and the regeneration command.

A database created from the baseline must end up where a full replay ends up. `pg_dump
--schema-only` captures only part of that, so the baseline is the dump plus four sections
generated from the same database's catalogs:

1. TimescaleDB hypertable registration (schema-only dumps leave plain tables).
2. Continuous aggregates and their refresh policies (likewise left as plain views).
3. Compression settings, compression policies and retention policies.
4. Seed data: every row the migrations left in an application table.

The first two sections are what the retired `scripts/db/generate-platform-baseline.sh` emitted,
byte for byte. Anything in the catalog this tool does not know how to
reproduce (a job type, a compressed continuous aggregate, a sparse compression index) stops it,
because a baseline that silently omits state is the defect it exists to prevent.

`pg_dump` and `psql` come from PATH, or from `PG_DUMP` / `PSQL`; `pg_dump` must be PostgreSQL
18, the major version the baseline metadata records.
"""

from __future__ import annotations

import hashlib
import json
import os
import pathlib
import re
import subprocess
import sys
import tempfile

import baseline_queries as queries

POSTGRES_MAJOR = 18
BASELINE_RELATIVE = pathlib.Path("elixir/serviceradar_core/priv/repo/baseline")
MIGRATIONS_RELATIVE = pathlib.Path("elixir/serviceradar_core/priv/repo/migrations")
SCHEMA_FILE = "platform_schema.sql"
METADATA_FILE = "metadata.json"

SEED_DATA_MARKER = "-- ServiceRadar: seed data left by the migrations."
POLICY_MARKER = "-- ServiceRadar: restore TimescaleDB compression and retention."


class GenerationError(RuntimeError):
    pass


# -- database access ---------------------------------------------------------------------------


def _binary(env_name: str, default: str) -> str:
    return os.environ.get(env_name) or default


def psql(url: str, sql: str) -> str:
    """Run `sql` and return psql's unaligned, tuples-only output without a trailing newline."""
    result = subprocess.run(
        [_binary("PSQL", "psql"), "-w", url, "-v", "ON_ERROR_STOP=1", "-q", "-X", "-t", "-A", "-f", "-"],
        input=sql,
        capture_output=True,
        text=True,
        check=False,
    )
    if result.returncode != 0:
        raise GenerationError(f"psql failed:\n{result.stderr}")
    return result.stdout.rstrip("\n")


def check_pg_dump_major() -> None:
    output = subprocess.run(
        [_binary("PG_DUMP", "pg_dump"), "--version"], capture_output=True, text=True, check=True
    ).stdout
    match = re.search(r"\b(\d+)(?:\.\d+)+", output)
    if not match or int(match.group(1)) != POSTGRES_MAJOR:
        raise GenerationError(
            f"pg_dump must be PostgreSQL {POSTGRES_MAJOR} (got {output.strip()!r}); "
            "set PG_DUMP to a matching binary"
        )


def pg_dump_schema(url: str) -> str:
    with tempfile.TemporaryDirectory() as tmp:
        out = pathlib.Path(tmp) / "schema.sql"
        # TimescaleDB's internal compressed-chunk tables are not schema the baseline owns:
        # TimescaleDB creates `_compressed_hypertable_<id>` itself whenever compression is
        # enabled, numbering it from its own catalog. pg_dump emits them as plain, empty tables,
        # and on a database bootstrapped from the baseline those leftovers occupy names
        # TimescaleDB later picks for real compressed tables (42P07 duplicate_table). Leave
        # them out; the compression section below recreates them through the extension.
        subprocess.run(
            [
                _binary("PG_DUMP", "pg_dump"),
                url,
                "--schema-only",
                "--no-owner",
                "--no-privileges",
                "--exclude-table=_timescaledb_internal._compressed_hypertable_*",
                f"--file={out}",
            ],
            check=True,
        )
        return out.read_text()


# -- sections ----------------------------------------------------------------------------------


def normalize_schema_dump(dump: str) -> str:
    for schema in ("platform", "ag_catalog", "platform_graph"):
        dump = dump.replace(f"CREATE SCHEMA {schema};", f"CREATE SCHEMA IF NOT EXISTS {schema};")
    return dump.rstrip("\n") + "\n"


def hypertable_section(calls: str) -> str:
    if not calls:
        return ""
    return "\n".join(
        [
            "",
            "--",
            "-- ServiceRadar: restore TimescaleDB hypertable registration.",
            "--",
            "-- pg_dump --schema-only does not capture hypertable catalog state (see",
            "-- comment above). Re-establish it here so a database bootstrapped from",
            "-- this baseline has the same hypertables, on the same time column and",
            "-- chunk interval, as the database this baseline was generated from.",
            "--",
            calls,
            "",
        ]
    )


def cagg_section(drops: str, creates: str, refresh_policies: str) -> str:
    if not creates:
        return ""
    lines = [
        "",
        "--",
        "-- ServiceRadar: restore TimescaleDB continuous aggregates.",
        "--",
        "-- Same gap as hypertables above, for continuous aggregates: schema-only",
        "-- pg_dump does not capture this catalog registration. Recreate each cagg",
        "-- from its own view_definition, then restore its refresh policy, so a",
        "-- database bootstrapped from this baseline has the same continuous",
        "-- aggregates as the database this baseline was generated from.",
        "--",
        "-- view_definition's own table references are unqualified (Postgres omits",
        "-- the schema when the object is on the rendering connection's own",
        "-- search_path), so this block needs platform on search_path -- unlike the",
        "-- rest of this file, which pg_dump already schema-qualifies throughout.",
        "SET search_path = platform, public;",
    ]
    if drops:
        lines.append(drops)
    lines.append(creates)
    if refresh_policies:
        lines += ["", refresh_policies]
    lines += ["", "RESET search_path;", ""]
    return "\n".join(lines)


def policy_section(compression_settings: str, policy_jobs: str) -> str:
    if not compression_settings and not policy_jobs:
        return ""
    lines = [
        "",
        "--",
        POLICY_MARKER,
        "--",
        "-- pg_dump --schema-only captures neither a hypertable's compression settings",
        "-- nor its compression and retention policy jobs. Without this block a",
        "-- database bootstrapped from the baseline stores those hypertables",
        "-- uncompressed and keeps their rows forever.",
        "--",
    ]
    if compression_settings:
        lines.append(compression_settings)
    if policy_jobs:
        lines.append(policy_jobs)
    lines.append("")
    return "\n".join(lines)


def seed_data_section(statements: str) -> str:
    if not statements:
        return ""
    return "\n".join(
        [
            "",
            "--",
            SEED_DATA_MARKER,
            "--",
            "-- A migration that inserts default rows (settings singletons, built-in",
            "-- catalogs, default profiles) is recorded as applied by the baseline and",
            "-- never runs, so its rows are carried here. Columns whose default is not",
            "-- immutable are omitted, so each installation generates its own ids, epochs",
            "-- and timestamps.",
            "--",
            statements,
            "",
        ]
    )


def assemble(schema_dump: str, sections: list[str]) -> str:
    return (normalize_schema_dump(schema_dump) + "".join(sections)).rstrip("\n") + "\n"


def render_metadata(included_through: int, schema_sha256: str, ledger: list[int]) -> str:
    # An older timestamp may land after the dump was generated. Record only
    # versions actually replayed in the database that produced this snapshot.
    versions = sorted(ledger)
    rows = ",\n".join(
        "    " + ", ".join(map(str, versions[i : i + 6])) for i in range(0, len(versions), 6)
    )
    return (
        "{\n"
        '  "version": 1,\n'
        f'  "included_through": {included_through},\n'
        f'  "migration_versions": [\n{rows}\n  ],\n'
        f'  "schema_file": "{SCHEMA_FILE}",\n'
        f'  "schema_sha256": "{schema_sha256}",\n'
        f'  "postgres_major": {POSTGRES_MAJOR},\n'
        '  "generated_from": "migration-replayed empty database"\n'
        "}\n"
    )


def migration_versions(migrations_dir: pathlib.Path) -> list[int]:
    return sorted(int(p.name.split("_", 1)[0]) for p in migrations_dir.glob("*.exs"))


def included_through(ledger: list[int], on_disk: list[int]) -> int:
    """The newest replayed version, after proving the database replayed exactly this tree."""
    if not ledger:
        raise GenerationError("the database records no migrations; replay them first")
    newest = max(ledger)
    expected = [v for v in on_disk if v <= newest]
    if sorted(ledger) != expected:
        missing = sorted(set(expected) - set(ledger))
        extra = sorted(set(ledger) - set(expected))
        raise GenerationError(
            f"the database's migration ledger does not match the migrations on disk through "
            f"{newest}: missing {missing[:10]}, not on disk {extra[:10]}"
        )
    return newest


def generate(url: str, workspace: pathlib.Path) -> pathlib.Path:
    check_pg_dump_major()

    unsupported = psql(url, queries.UNSUPPORTED_TIMESCALEDB_STATE_SQL)
    if unsupported:
        raise GenerationError(
            "TimescaleDB state this generator does not reproduce:\n" + unsupported
        )
    unreproduced = psql(url, queries.UNREPRODUCED_DATA_SQL)
    if unreproduced:
        raise GenerationError("rows outside the platform tables would be lost:\n" + unreproduced)

    # Both ledgers belong in the baseline schema (see SchemaBootstrap.sync_migration_ledgers!/1);
    # replaying without creating `platform` first puts the ledger in `public`, and replaying
    # under one app's config alone creates only one ledger.
    missing_ledgers = psql(
        url,
        "SELECT table_name FROM (VALUES ('platform.schema_migrations'), "
        "('platform.ash_schema_migrations')) AS t(table_name) "
        "WHERE to_regclass(table_name) IS NULL",
    ).splitlines()
    if missing_ledgers:
        raise GenerationError(
            f"{', '.join(missing_ledgers)} missing; create the `platform` schema first "
            "(`CREATE SCHEMA IF NOT EXISTS platform`) and replay with "
            "`mix serviceradar.db.migrate --no-baseline` so both platform ledgers are populated"
        )
    ledger = [int(v) for v in psql(url, "SELECT version FROM platform.schema_migrations").split()]
    ash_ledger = [
        int(v) for v in psql(url, "SELECT version FROM platform.ash_schema_migrations").split()
    ]
    if sorted(ash_ledger) != sorted(ledger):
        raise GenerationError(
            "platform.schema_migrations and platform.ash_schema_migrations disagree; "
            "create the `platform` schema first (`CREATE SCHEMA IF NOT EXISTS platform`) and "
            "replay with `mix serviceradar.db.migrate --no-baseline` so both ledgers match"
        )
    through = included_through(ledger, migration_versions(workspace / MIGRATIONS_RELATIVE))

    body = assemble(
        pg_dump_schema(url),
        [
            hypertable_section(psql(url, queries.HYPERTABLE_SQL)),
            cagg_section(
                psql(url, queries.CAGG_DROPS_SQL),
                psql(url, queries.CAGG_CREATES_SQL),
                psql(url, queries.CAGG_REFRESH_POLICIES_SQL),
            ),
            policy_section(psql(url, queries.COMPRESSION_SETTINGS_SQL), psql(url, queries.POLICY_JOBS_SQL)),
            seed_data_section(psql(url, queries.SEED_DATA_SQL)),
        ],
    )

    baseline_dir = workspace / BASELINE_RELATIVE
    schema_path = baseline_dir / SCHEMA_FILE
    schema_path.write_text(body)
    sha = hashlib.sha256(body.encode()).hexdigest()
    (baseline_dir / METADATA_FILE).write_text(render_metadata(through, sha, ledger))
    return schema_path


def main() -> int:
    url = os.environ.get("DATABASE_URL")
    if not url:
        print("DATABASE_URL must point at a migration-replayed empty database", file=sys.stderr)
        return 2
    workspace = pathlib.Path(os.environ.get("BUILD_WORKSPACE_DIRECTORY") or os.getcwd())
    try:
        schema_path = generate(url, workspace)
    except (GenerationError, subprocess.CalledProcessError) as error:
        print(error, file=sys.stderr)
        return 1
    print(f"Wrote {schema_path}")
    print(f"Wrote {schema_path.with_name(METADATA_FILE)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
