#!/bin/sh
# Optional Docker Compose collector enrollment wrapper.
#
# When SERVICERADAR_COLLECTOR_ENROLL_MODE=token is set, this script exchanges a
# scoped bootstrap token for a locally generated per-instance PKIX keypair and
# certificate using serviceradar-cli before exec'ing the collector entrypoint.
# When unset (default transition mode), it execs the collector directly so
# existing static-certificate Compose deployments continue unchanged.
set -eu

ENROLL_MODE="${SERVICERADAR_COLLECTOR_ENROLL_MODE:-static}"

if [ "$ENROLL_MODE" = "token" ]; then
    CLI_BIN="${SERVICERADAR_CLI_BIN:-/usr/local/bin/serviceradar-cli}"
    CORE_URL="${SERVICERADAR_CORE_URL:-}"
    COLLECTOR_TYPE="${SERVICERADAR_COLLECTOR_TYPE:-}"
    TOKEN_FILE="${SERVICERADAR_COLLECTOR_TOKEN_FILE:-/run/secrets/collector_enrollment_token}"
    CA_FILE="${SERVICERADAR_COLLECTOR_CA_FILE:-/etc/serviceradar/certs/root.pem}"
    CERT_DIR="${SERVICERADAR_COLLECTOR_CERT_DIR:-/etc/serviceradar/certs}"
    CERT_NAME="${SERVICERADAR_COLLECTOR_CERT_NAME:-collector}"
    CERT_TTL="${SERVICERADAR_COLLECTOR_CERT_TTL:-24h}"

    if [ -z "$CORE_URL" ]; then
        echo "ERROR: SERVICERADAR_CORE_URL is required when SERVICERADAR_COLLECTOR_ENROLL_MODE=token" >&2
        exit 1
    fi
    if [ -z "$COLLECTOR_TYPE" ]; then
        echo "ERROR: SERVICERADAR_COLLECTOR_TYPE is required when SERVICERADAR_COLLECTOR_ENROLL_MODE=token" >&2
        exit 1
    fi
    if [ ! -f "$TOKEN_FILE" ]; then
        echo "ERROR: enrollment token file not found at $TOKEN_FILE" >&2
        exit 1
    fi
    if [ ! -f "$CA_FILE" ]; then
        echo "ERROR: CA file not found at $CA_FILE" >&2
        exit 1
    fi
    if [ ! -x "$CLI_BIN" ]; then
        echo "ERROR: serviceradar-cli not executable at $CLI_BIN" >&2
        exit 1
    fi

    "$CLI_BIN" collector enroll \
        --mode token \
        --skip-if-valid \
        --collector-type "$COLLECTOR_TYPE" \
        --core-url "$CORE_URL" \
        --token-file "$TOKEN_FILE" \
        --ca-file "$CA_FILE" \
        --output-dir "$CERT_DIR" \
        --cert-name "$CERT_NAME" \
        --certificate-ttl "$CERT_TTL"
elif [ "$ENROLL_MODE" != "static" ]; then
    echo "ERROR: unsupported SERVICERADAR_COLLECTOR_ENROLL_MODE=$ENROLL_MODE (expected 'static' or 'token')" >&2
    exit 1
fi

if [ "$#" -gt 0 ]; then
    exec "$@"
fi
