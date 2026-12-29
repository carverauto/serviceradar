"""Fingerprint benchmark and diagnostic workloads for reproducible comparisons."""

import hashlib
import re
from pathlib import Path

from .inputs import (
    BAZELRC,
    CI_ENVIRONMENT,
    CORE_BUILD,
    CORE_TEST_CONFIG,
    CORE_TEST_ROOT,
    DATA_CASE,
    INTEGRATION_DB_ROOT,
    INTEGRATION_DISPOSITIONS,
    INTEGRATION_DISPOSITIONS_BZL,
    INTEGRATION_ENV,
    INTEGRATION_ENV_CONFIG,
    INTEGRATION_SHARDS,
    INTEGRATION_TESTS_BZL,
    OBSERVER_BINARY,
    OBSERVER_SOURCE,
    PLATFORM_BASELINE,
    ROOT,
    SELECTED_MODES,
    SRQL_INTEGRATION_ROOT,
    TEST_DATABASE_GUARD,
    TEST_HELPER,
    TEST_SUPPORT,
    integration_dispositions,
)
from .workflow import (
    integration_benchmark_action,
    named_action,
    normalized,
    observe_connections_rule,
)


def harness_hash() -> str:
    digest = hashlib.sha256()
    for value in (
        integration_benchmark_action(),
        OBSERVER_SOURCE.read_text(encoding="utf-8"),
        OBSERVER_BINARY.read_text(encoding="utf-8"),
        observe_connections_rule(),
    ):
        digest.update(normalized(value))
    return digest.hexdigest()


def cpu_diagnostic_input_paths() -> tuple[Path, ...]:
    """Return every file whose content can change the CPU diagnostic workload."""
    selected_sources = {
        CORE_TEST_ROOT.parent / row["source"]
        for row in integration_dispositions()
        if row["mode"] in SELECTED_MODES
    }
    fixed_inputs = {
        BAZELRC,
        ROOT / "build/contracts/ci_heavy_gate_contract_test.py",
        *(ROOT / "build/contracts/ci_gate").glob("*.py"),
        CORE_BUILD,
        CORE_TEST_CONFIG,
        CI_ENVIRONMENT,
        DATA_CASE,
        INTEGRATION_DISPOSITIONS,
        INTEGRATION_DISPOSITIONS_BZL,
        INTEGRATION_ENV,
        INTEGRATION_ENV_CONFIG,
        INTEGRATION_SHARDS,
        INTEGRATION_TESTS_BZL,
        PLATFORM_BASELINE,
        TEST_DATABASE_GUARD,
        TEST_HELPER,
        TEST_SUPPORT,
    }
    lifecycle_inputs = {
        path
        for root in (INTEGRATION_DB_ROOT, SRQL_INTEGRATION_ROOT)
        for path in root.rglob("*")
        if path.is_file()
    }
    return tuple(
        sorted(
            fixed_inputs | selected_sources | lifecycle_inputs,
            key=lambda path: path.relative_to(ROOT).as_posix(),
        )
    )


def normalized_cpu_diagnostic_action(action: str) -> str:
    """Exclude the one post-diagnostic production CPU choice from the base action."""
    cpu_requests = re.findall(r'^      cpu: "([^"]+)"$', action, re.MULTILINE)
    if len(cpu_requests) > 1:
        raise AssertionError("benchmark action has multiple CPU resource requests")
    if cpu_requests and cpu_requests[0] not in {"2", "12"}:
        raise AssertionError(
            f"unsupported benchmark CPU resource request: {cpu_requests[0]}"
        )
    return re.sub(r'^      cpu: "(?:2|12)"\n', "", action, count=1, flags=re.MULTILINE)


def cpu_diagnostic_input_hash() -> str:
    """Hash CPU-arm actions plus the complete checked-in measured workload."""
    digest = hashlib.sha256()
    for name in (
        "IntegrationBenchmark",
        "IntegrationBenchmarkCPU2",
        "IntegrationBenchmarkCPU12",
    ):
        digest.update(normalized(f"action:{name}"))
        action = named_action(name)
        if name == "IntegrationBenchmark":
            action = normalized_cpu_diagnostic_action(action)
        digest.update(normalized(action))

    for path in cpu_diagnostic_input_paths():
        relative_path = path.relative_to(ROOT).as_posix()
        digest.update(normalized(f"path:{relative_path}"))
        digest.update(normalized(path.read_text(encoding="utf-8")))

    return digest.hexdigest()
