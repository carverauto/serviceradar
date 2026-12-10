"""Guards the demo Dgraph Alpha Raft snapshot thresholds and unready-Alpha alerts (#7182)."""

import re
import shlex
import unittest
from pathlib import Path

import yaml

REPO = Path(__file__).resolve().parents[3]

DURATION_UNITS = {"s": 1, "m": 60, "h": 3600}


def parse_go_duration_seconds(raw):
    match = re.fullmatch(r"(\d+)([smh])", raw)
    assert match, f"unparseable duration {raw!r}"
    return int(match.group(1)) * DURATION_UNITS[match.group(2)]


def parse_superflag(raw):
    options = {}
    for part in raw.split(";"):
        part = part.strip()
        if not part:
            continue
        key, sep, value = part.partition("=")
        assert sep, f"superflag option {part!r} has no value"
        key = key.strip().lower()
        assert key not in options, f"superflag repeats {key!r}"
        options[key] = value.strip()
    return options


def extract_flag_value(extra_flags, flag_name):
    tokens = shlex.split(extra_flags)
    for idx, token in enumerate(tokens):
        if token == flag_name:
            assert idx + 1 < len(tokens), f"{flag_name} missing value"
            return tokens[idx + 1]
        if token.startswith(flag_name + "="):
            return token.split("=", 1)[1]
    raise AssertionError(f"{flag_name} not found in extraFlags")


class DgraphRaftAndAlertContractTest(unittest.TestCase):
    def test_demo_alpha_raises_raft_snapshot_thresholds_for_follower_catchup(self):
        values = yaml.safe_load((REPO / "k8s/dgraph/demo/values.yaml").read_text())
        extra_flags = values["alpha"]["extraFlags"]
        raft = parse_superflag(extract_flag_value(extra_flags, "--raft"))

        self.assertIn("snapshot-after-entries", raft)
        entries = int(raft["snapshot-after-entries"])
        self.assertGreaterEqual(entries, 50_000)

        self.assertIn("snapshot-after-duration", raft)
        duration_secs = parse_go_duration_seconds(raft["snapshot-after-duration"])
        # Must outlive ~15-20m follower snapshot rounds with margin (> v25 default 30m).
        self.assertGreaterEqual(duration_secs, 2 * 3600)

    def test_demo_prometheus_rule_alerts_on_unready_alpha_within_30m(self):
        rule_doc = yaml.safe_load((REPO / "k8s/dgraph/demo/prometheusrule.yaml").read_text())
        self.assertEqual(rule_doc["kind"], "PrometheusRule")
        self.assertEqual(rule_doc["metadata"]["namespace"], "demo")
        self.assertEqual(rule_doc["metadata"]["labels"].get("release"), "kube-prom")

        rules = [
            rule
            for group in rule_doc["spec"]["groups"]
            for rule in group["rules"]
            if "alert" in rule
        ]
        by_name = {rule["alert"]: rule for rule in rules}

        self.assertIn("DgraphAlphaPodNotReady", by_name)
        pod_alert = by_name["DgraphAlphaPodNotReady"]
        self.assertEqual(parse_go_duration_seconds(pod_alert["for"]), 30 * 60)
        self.assertIn("kube_pod_status_ready", pod_alert["expr"])
        self.assertIn("dgraph-dgraph-alpha-", pod_alert["expr"])

        self.assertIn("DgraphAlphaReplicasDegraded", by_name)
        sts_alert = by_name["DgraphAlphaReplicasDegraded"]
        self.assertEqual(parse_go_duration_seconds(sts_alert["for"]), 30 * 60)
        self.assertIn("kube_statefulset_status_replicas_ready", sts_alert["expr"])


if __name__ == "__main__":
    unittest.main()
