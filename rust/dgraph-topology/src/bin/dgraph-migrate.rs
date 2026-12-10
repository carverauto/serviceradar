/*
 * Copyright 2026 Carver Automation Corporation.
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

//! One-shot topology schema migrator. Configuration is environmental.
//!
//! | Variable | Meaning |
//! |---|---|
//! | `DGRAPH_ENV` | `LOCAL`, `CI`, or `CLUSTER`. Empty is LOCAL. |
//! | `DGRAPH_URL` | Full `dgraph://` URL. Wins over host/port. |
//! | `DGRAPH_HOST` / `DGRAPH_PORT` | Assembled URL when `DGRAPH_URL` is unset. |
//! | `DGRAPH_MIGRATION_MODE` | `MIGRATE` (default), `STATUS`, or `DEPROVISION`. |
//! | `DGRAPH_MIGRATION_CONFIRM` | Required to deprovision CLUSTER. |
//! | `DGRAPH_MIGRATE_EXIT_ZERO_ON_APPLY` | When `true`/`1`/`yes`, maps `EXIT_MIGRATED` (10) to `0`. |
//! | `DGRAPH_MIGRATE_RETRY_ATTEMPTS` | Optional retry count (1..=120, default 1) for transient failures. |
//! | `DGRAPH_MIGRATE_RETRY_DELAY_SECS` | Delay between retries in seconds (default 5). |

use dgraph_migrate::{
    EXIT_CURRENT, EXIT_FAILED, EXIT_MIGRATED, EXIT_REJECTED, MigrateErrorEnum, run_from_env,
};
use dgraph_topology::schema_spec;
use std::time::Duration;

const EXIT_ZERO_ON_APPLY_ENV: &str = "DGRAPH_MIGRATE_EXIT_ZERO_ON_APPLY";
const RETRY_ATTEMPTS_ENV: &str = "DGRAPH_MIGRATE_RETRY_ATTEMPTS";
const RETRY_DELAY_SECS_ENV: &str = "DGRAPH_MIGRATE_RETRY_DELAY_SECS";

const DEFAULT_RETRY_ATTEMPTS: u32 = 1;
const MAX_RETRY_ATTEMPTS: u32 = 120;
const DEFAULT_RETRY_DELAY_SECS: u64 = 5;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct RunnerOptions {
    exit_zero_on_apply: bool,
    retry_attempts: u32,
    retry_delay_secs: u64,
}

fn parse_bool_flag(raw: Option<&str>) -> bool {
    matches!(
        raw.map(|v| v.trim().to_ascii_lowercase()).as_deref(),
        Some("1" | "true" | "yes")
    )
}

fn parse_options(
    exit_zero: Option<&str>,
    attempts: Option<&str>,
    delay_secs: Option<&str>,
) -> RunnerOptions {
    let retry_attempts = attempts
        .and_then(|v| v.trim().parse::<u32>().ok())
        .map(|n| n.clamp(1, MAX_RETRY_ATTEMPTS))
        .unwrap_or(DEFAULT_RETRY_ATTEMPTS);
    let retry_delay_secs = delay_secs
        .and_then(|v| v.trim().parse::<u64>().ok())
        .unwrap_or(DEFAULT_RETRY_DELAY_SECS);
    RunnerOptions {
        exit_zero_on_apply: parse_bool_flag(exit_zero),
        retry_attempts,
        retry_delay_secs,
    }
}

fn map_success_exit_code(raw_code: u8, exit_zero_on_apply: bool) -> i32 {
    if exit_zero_on_apply && raw_code == EXIT_MIGRATED {
        i32::from(EXIT_CURRENT)
    } else {
        i32::from(raw_code)
    }
}

#[tokio::main]
async fn main() {
    let opts = parse_options(
        std::env::var(EXIT_ZERO_ON_APPLY_ENV).ok().as_deref(),
        std::env::var(RETRY_ATTEMPTS_ENV).ok().as_deref(),
        std::env::var(RETRY_DELAY_SECS_ENV).ok().as_deref(),
    );

    let spec = schema_spec();
    for attempt in 1..=opts.retry_attempts {
        match run_from_env(spec.clone()).await {
            Ok(outcome) => {
                eprintln!("{outcome:?}");
                std::process::exit(map_success_exit_code(
                    outcome.exit_code(),
                    opts.exit_zero_on_apply,
                ));
            }
            Err(err) => {
                let code = match err.kind() {
                    MigrateErrorEnum::Mode(_) | MigrateErrorEnum::Endpoint(_) => EXIT_REJECTED,
                    _ => EXIT_FAILED,
                };
                if code == EXIT_REJECTED || attempt >= opts.retry_attempts {
                    eprintln!("{err}");
                    if opts.retry_attempts > 1 && code != EXIT_REJECTED {
                        eprintln!("dgraph schema migrate did not succeed after {attempt} attempts");
                    }
                    std::process::exit(i32::from(code));
                }
                eprintln!(
                    "dgraph not ready, retry {attempt}/{}: {err}",
                    opts.retry_attempts
                );
                tokio::time::sleep(Duration::from_secs(opts.retry_delay_secs)).await;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn default_options_preserve_single_attempt_and_exit_10() {
        let opts = parse_options(None, None, None);
        assert_eq!(
            opts,
            RunnerOptions {
                exit_zero_on_apply: false,
                retry_attempts: 1,
                retry_delay_secs: 5,
            }
        );
        assert_eq!(
            map_success_exit_code(EXIT_MIGRATED, opts.exit_zero_on_apply),
            i32::from(EXIT_MIGRATED)
        );
    }

    #[test]
    fn opt_in_env_maps_exit_migrated_to_zero_and_clamps_retries() {
        let opts = parse_options(Some("true"), Some("30"), Some("5"));
        assert!(opts.exit_zero_on_apply);
        assert_eq!(opts.retry_attempts, 30);
        assert_eq!(opts.retry_delay_secs, 5);
        assert_eq!(
            map_success_exit_code(EXIT_MIGRATED, opts.exit_zero_on_apply),
            0
        );
        assert_eq!(
            map_success_exit_code(EXIT_CURRENT, opts.exit_zero_on_apply),
            0
        );

        let clamped_low = parse_options(None, Some("0"), None);
        assert_eq!(clamped_low.retry_attempts, 1);
        let clamped_high = parse_options(None, Some("999"), None);
        assert_eq!(clamped_high.retry_attempts, MAX_RETRY_ATTEMPTS);
    }
}
