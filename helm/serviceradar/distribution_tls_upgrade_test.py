#!/usr/bin/env python3
"""Rendered contract tests for the Erlang distribution TLS pre-upgrade hook."""

import unittest

from chart_render import render_document, render_release

RELEASE = "serviceradar"
NAMESPACE = "sr-dist-tls-test"
CORE_DEPENDENT_PRE_UPGRADE_JOBS = ("serviceradar-flow-collector-bootstrap",)


def _env_int(job: dict, name: str) -> int:
    env = job["spec"]["template"]["spec"]["containers"][0]["env"]
    for item in env:
        if item["name"] == name:
            return int(item["value"])
    raise AssertionError(f"missing env var {name} in cutover Job")


class DistributionTlsUpgradeTest(unittest.TestCase):
    def test_cutover_job_orders_after_core_dependent_pre_upgrade_jobs(self):
        docs = render_release(
            {
                "collectors.enrollment.mode": "legacy_static",
                "flowCollector.enabled": True,
                "analytics.starrocks.enabled": True,
                "analytics.starrocks.catalog.fePasswordSecretName": "synthetic-sr-fe-password",
            },
            release=RELEASE,
            namespace=NAMESPACE,
            upgrade=True,
        )

        pre_upgrade_jobs = {}
        for doc in docs:
            if doc.get("kind") != "Job":
                continue
            annotations = (doc.get("metadata") or {}).get("annotations") or {}
            phases = {part.strip() for part in annotations.get("helm.sh/hook", "").split(",") if part.strip()}
            if "pre-upgrade" in phases:
                pre_upgrade_jobs[doc["metadata"]["name"]] = int(annotations.get("helm.sh/hook-weight", "0"))

        self.assertIn("serviceradar-distribution-tls-upgrade", pre_upgrade_jobs)
        cutover_weight = pre_upgrade_jobs["serviceradar-distribution-tls-upgrade"]
        for name in CORE_DEPENDENT_PRE_UPGRADE_JOBS:
            self.assertIn(name, pre_upgrade_jobs, f"expected Core-dependent pre-upgrade Job {name} to render")
            self.assertGreater(
                cutover_weight,
                pre_upgrade_jobs[name],
                f"cutover Job weight ({cutover_weight}) must exceed {name} weight ({pre_upgrade_jobs[name]})",
            )

    def test_cutover_job_deadline_scales_with_core_termination_grace(self):
        default_job = render_document(
            "templates/distribution-tls-upgrade.yaml",
            {},
            namespace=NAMESPACE,
            kind="Job",
            name="serviceradar-distribution-tls-upgrade",
            upgrade=True,
        )
        long_grace = 200
        long_job = render_document(
            "templates/distribution-tls-upgrade.yaml",
            {
                "core.obanShutdownGracePeriodSeconds": 180,
                "core.terminationGracePeriodSeconds": long_grace,
            },
            namespace=NAMESPACE,
            kind="Job",
            name="serviceradar-distribution-tls-upgrade",
            upgrade=True,
        )

        default_deadline = int(default_job["spec"]["activeDeadlineSeconds"])
        long_deadline = int(long_job["spec"]["activeDeadlineSeconds"])
        long_max_wait = _env_int(long_job, "MAX_WAIT_SECONDS")

        self.assertGreater(long_deadline, default_deadline)
        self.assertGreaterEqual(long_max_wait, long_grace + 30)
        self.assertGreater(long_deadline, long_max_wait)


if __name__ == "__main__":
    unittest.main()
