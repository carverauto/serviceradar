/*
 * Copyright (c) "2026" . Marvin Hansen All Rights Reserved.
 */

use super::*;

#[test]
fn quote_ident_doubles_embedded_quotes() {
    assert_eq!(quote_ident("plain"), "\"plain\"");
    assert_eq!(quote_ident("we\"ird"), "\"we\"\"ird\"");
}

#[test]
fn quote_literal_doubles_embedded_apostrophes() {
    assert_eq!(quote_literal("plain"), "'plain'");
    assert_eq!(quote_literal("o'clock"), "'o''clock'");
}

#[test]
fn like_prefix_escapes_the_underscore_wildcard() {
    // Without this the sweep's pattern would also match srXcoreYtestZ...
    assert_eq!(like_prefix(DISPOSABLE_PREFIX), "sr\\_core\\_test\\_%");
    assert_eq!(like_prefix("a%b"), "a\\%b%");
    assert_eq!(like_prefix("a\\b"), "a\\\\b%");
}

fn stale_candidate(
    name: &str,
    is_template: bool,
    tablespace: &str,
    age_secs: Option<f64>,
) -> StaleDatabaseCandidate {
    StaleDatabaseCandidate {
        name: name.to_string(),
        is_template,
        tablespace: tablespace.to_string(),
        age_secs,
    }
}

#[test]
fn stale_drop_statement_is_quoted_and_non_forcing() {
    assert_eq!(
        stale_drop_statement("sr_core_test_123_1"),
        "DROP DATABASE IF EXISTS \"sr_core_test_123_1\";"
    );
    assert_eq!(
        stale_drop_statement("scratch\"db"),
        "DROP DATABASE IF EXISTS \"scratch\"\"db\";"
    );
}

#[test]
fn stale_database_selection_enforces_age_tablespace_template_and_protection_rules() {
    let candidates = [
        // Protected databases must never be selected regardless of age or tablespace.
        stale_candidate("postgres", false, "pg_default", Some(90_000.0)),
        stale_candidate("template0", false, "pg_default", Some(90_000.0)),
        stale_candidate("template1", false, "pg_default", Some(90_000.0)),
        stale_candidate("srql_fixture", false, "pg_default", Some(90_000.0)),
        stale_candidate("sr_tpl_0123456789abcdef", false, "pg_default", Some(90_000.0)),
        stale_candidate("sr_tpl_build_42", false, "pg_default", Some(90_000.0)),
        // Template databases must never be selected even under an unprotected name.
        stale_candidate("sandbox_template_1", true, "pg_default", Some(90_000.0)),
        // Databases outside pg_default or without a valid directory age must be skipped.
        stale_candidate("sr_core_test_custom_ts", false, "custom_tablespace", Some(90_000.0)),
        stale_candidate("sr_core_test_missing_age", false, "pg_default", None),
        stale_candidate("sr_core_test_nan_age", false, "pg_default", Some(f64::NAN)),
        stale_candidate("sr_core_test_inf_age", false, "pg_default", Some(f64::INFINITY)),
        // Databases at or younger than the cutoff must be retained.
        stale_candidate("sr_core_test_at_cutoff", false, "pg_default", Some(86_400.0)),
        stale_candidate("sr_core_test_fresh", false, "pg_default", Some(86_399.0)),
        stale_candidate("sr_core_test_future", false, "pg_default", Some(-10.0)),
        // Stale unprotected databases in pg_default must be selected.
        stale_candidate("sandbox_scratch_1", false, "pg_default", Some(86_400.5)),
        stale_candidate("sr_core_test_a1b2c3d4", false, "pg_default", Some(90_000.0)),
        stale_candidate("sr_tpl", false, "pg_default", Some(90_000.0)),
    ];

    let selected = select_stale_databases(&candidates, 86_400).unwrap();
    assert_eq!(selected, ["sandbox_scratch_1", "sr_core_test_a1b2c3d4", "sr_tpl"]);
}

#[test]
fn stale_database_sweep_rejects_non_positive_age() {
    let stale = [stale_candidate("sr_core_test_a1b2c3d4", false, "pg_default", Some(90_000.0))];

    assert!(validate_stale_age(86_400).is_ok());
    assert!(validate_stale_age(0).is_err());
    assert!(validate_stale_age(-1).is_err());
    assert!(select_stale_databases(&stale, 0).is_err());
    assert!(select_stale_databases(&stale, -1).is_err());
}

#[test]
fn assert_disposable_rejects_the_shared_fixture() {
    assert!(assert_disposable("sr_core_test_123_1").is_ok());
    assert!(assert_disposable("serviceradar_web_ng_test").is_err());
    assert!(assert_disposable("postgres").is_err());

    // The srql harness reset `database.database` -- the fixture concurrent branches share --
    // without consulting this guard. It now calls it, so this name must stay rejected.
    assert!(assert_disposable("srql_fixture").is_err());
}

#[test]
fn verified_libpq_ssl_modes_parse_for_the_rust_lifecycle() {
    for mode in ["verify-ca", "verify-full", "VERIFY-FULL"] {
        let config = parse_pg_config(
            &format!(
                "postgres://srql_test:p%40ss@192.0.2.10:30818/srql_fixture?\
                 application_name=integration&sslmode={mode}"
            ),
            "SRQL_TEST_DATABASE_URL",
        )
        .unwrap();

        assert_eq!(config.get_user(), Some("srql_test"));
        assert_eq!(config.get_dbname(), Some("srql_fixture"));
        assert_eq!(config.get_application_name(), Some("integration"));
    }
}

/// The DSN shape ConfigManager emits has to survive tokio-postgres, which is exactly where
/// the previous one died -- before the TLS connector was ever reached.
///
/// `tls_server_name` used to be appended as libpq's `&sslsni=1&host=<name>`. tokio-postgres
/// has no `sslsni` arm, so it rejected the whole connection string; and it reads a
/// query-string `host` as an ADDITIONAL host to dial, so even without the `sslsni` half the
/// verification name would have become a silent second endpoint.
#[test]
fn the_config_manager_dsn_parses_where_the_libpq_shape_did_not() {
    const BASE: &str =
        "postgres://srql_test:p%40ss@192.0.2.10:30818/srql_fixture?sslmode=verify-full";

    let parsed = parse_pg_config(BASE, "SRQL_TEST_ADMIN_URL").expect("current shape parses");
    assert_eq!(parsed.get_dbname(), Some("srql_fixture"));

    let libpq = format!("{BASE}&sslsni=1&host=srql-fixture-local");
    let error = parse_pg_config(&libpq, "SRQL_TEST_ADMIN_URL")
        .expect_err("the libpq shape must not silently work");
    let chain = format!("{error:#}");
    assert!(
        chain.contains("sslsni"),
        "must name the rejected option: {chain}"
    );
}

/// A well-formed staged name survives unchanged.
#[test]
fn validated_run_database_name_accepts_a_well_formed_name() {
    let name = validated_run_database_name("sr_core_test_a1b2c3d4").unwrap();
    assert_eq!(name, "sr_core_test_a1b2c3d4");
}

#[test]
fn validated_run_database_name_rejects_the_bootstrap_scratch_prefix() {
    let error = validated_run_database_name("sr_core_test_bootstrap")
        .unwrap_err()
        .to_string();

    assert!(
        error.contains("bootstrap"),
        "must name the reserved id: {error}"
    );
    assert!(
        error.contains("reserved"),
        "must explain the rejection: {error}"
    );
}

/// The unset flag writes an EMPTY file rather than failing at analysis, so this is the
/// message a developer actually sees. It has to name the flag and say there is no default,
/// because the old code silently substituted one constant name for every run.
#[test]
fn validated_run_database_name_rejects_an_unset_flag_with_actionable_guidance() {
    let error = validated_run_database_name("").unwrap_err().to_string();

    assert!(
        error.contains("--//build:run_id"),
        "must name the flag: {error}"
    );
    assert!(
        error.contains("no default"),
        "must say there is no default: {error}"
    );
    assert!(
        error.contains("uuidgen"),
        "must show how to mint one: {error}"
    );
    // The failure surfaces in one invocation but the fix belongs to the whole sequence.
    for target in [
        "sweep_stale_dbs",
        "cleanup_generations",
        "prepare_generation",
        "migrate_generation",
        "provision_generation",
        "integration_tests",
        "teardown_db",
        "release_generation",
    ] {
        assert!(error.contains(target), "must list {target}: {error}");
    }
}

/// The drift guard. //build/run_id.bzl writes the prefix and this checks it independently,
/// so a mismatch must fail rather than aim teardown outside the disposable namespace.
#[test]
fn validated_run_database_name_rejects_a_name_outside_the_disposable_prefix() {
    assert!(validated_run_database_name("serviceradar").is_err());
    assert!(validated_run_database_name("sr_core_prod_a1b2c3d4").is_err());
    // The shared fixture itself is the name this must never let through.
    assert!(validated_run_database_name("postgres").is_err());
}

/// Both bounds are inclusive, checked at the boundary rather than near it.
#[test]
fn validated_run_database_name_accepts_the_exact_length_bounds() {
    let shortest = format!("{DISPOSABLE_PREFIX}{}", "a".repeat(MIN_RUN_ID_BYTES));
    let longest = format!("{DISPOSABLE_PREFIX}{}", "a".repeat(MAX_RUN_ID_BYTES));

    assert!(validated_run_database_name(&shortest).is_ok(), "{shortest}");
    assert!(validated_run_database_name(&longest).is_ok(), "{longest}");
}

#[test]
fn validated_run_database_name_rejects_lengths_just_outside_the_bounds() {
    let too_short = format!("{DISPOSABLE_PREFIX}{}", "a".repeat(MIN_RUN_ID_BYTES - 1));
    let too_long = format!("{DISPOSABLE_PREFIX}{}", "a".repeat(MAX_RUN_ID_BYTES + 1));

    assert!(
        validated_run_database_name(&too_short).is_err(),
        "{too_short}"
    );
    assert!(
        validated_run_database_name(&too_long).is_err(),
        "{too_long}"
    );
}

/// `uuidgen` output is rejected until it has been stripped and lowercased, which is why the
/// error carries the exact pipeline rather than just naming the character class. An
/// unquoted dash or uppercase letter in an identifier is a different database, or a syntax
/// error, depending on where it lands.
#[test]
fn validated_run_database_name_rejects_raw_uuidgen_output() {
    let raw = format!("{DISPOSABLE_PREFIX}A1B2C3D4-E5F6");
    let dashed = format!("{DISPOSABLE_PREFIX}a1b2-c3d4");
    let upper = format!("{DISPOSABLE_PREFIX}A1B2C3D4");

    for candidate in [&raw, &dashed, &upper] {
        assert!(
            validated_run_database_name(candidate).is_err(),
            "should reject {candidate}"
        );
    }
}

/// The whole point of the change: no name is derivable without the flag, so there is no
/// constant two concurrent runs could both land on.
#[test]
fn no_run_database_name_exists_without_an_explicit_run_id() {
    assert!(validated_run_database_name("").is_err());
    assert!(validated_run_database_name(DISPOSABLE_PREFIX).is_err());
    assert!(validated_run_database_name("sr_core_test_local").is_err());
}
