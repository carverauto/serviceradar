#!/usr/bin/env python3
"""The BMP collector config.json the chart renders, parsed as the collector reads it.

The collector rejects idle_timeout_secs = 0 (it is a NonZeroU64), so an unset or
zero idleTimeoutSecs must render JSON null, which the collector reads as "never
close an idle session". read_timeout_secs keeps its documented default of 30.
"""

import hashlib
import json
import unittest

from chart_render import render_document


def render(kind, values=None):
    return render_document(
        "templates/bmp-collector.yaml",
        {"bmpCollector.enabled": True, **(values or {})},
        namespace="serviceradar-test",
        kind=kind,
    )


def render_config(values=None):
    return json.loads(render("ConfigMap", values)["data"]["config.json"])


def pod_annotations(values=None):
    return render("Deployment", values)["spec"]["template"]["metadata"]["annotations"]


def merge_patch(live, patch):
    """Strategic-merge semantics for plain maps: a null deletes the key and nested
    maps merge recursively."""
    merged = dict(live)
    for key, value in patch.items():
        if value is None:
            merged.pop(key, None)
        elif isinstance(value, dict) and isinstance(merged.get(key), dict):
            merged[key] = merge_patch(merged[key], value)
        else:
            merged[key] = value
    return merged


class BmpCollectorConfigTest(unittest.TestCase):
    def test_idle_timeout_is_null_by_default(self):
        config = render_config()
        self.assertIn("idle_timeout_secs", config)
        self.assertIsNone(config["idle_timeout_secs"])
        self.assertEqual(config["read_timeout_secs"], 30)

    def test_zero_idle_timeout_renders_null(self):
        self.assertIsNone(render_config({"bmpCollector.config.idleTimeoutSecs": 0})["idle_timeout_secs"])

    def test_configured_idle_timeout_renders_a_number(self):
        value = render_config({"bmpCollector.config.idleTimeoutSecs": 3600})["idle_timeout_secs"]
        self.assertIs(type(value), int)
        self.assertEqual(value, 3600)

    def test_config_checksum_covers_the_whole_rendered_config(self):
        """The collector reads config.json only at startup, so the pod template must
        carry a hash of exactly the config it mounts; any setting change then changes
        the pod template, which makes Kubernetes replace the pod."""
        for values in ({}, {"bmpCollector.config.maxConnections": 32}):
            with self.subTest(values=values):
                config_json = render("ConfigMap", values)["data"]["config.json"]
                # The ConfigMap's YAML literal block adds one trailing newline.
                self.assertTrue(config_json.endswith("\n"))
                expected = hashlib.sha256(config_json[:-1].encode()).hexdigest()
                self.assertEqual(pod_annotations(values)["checksum/config"], expected)

    def test_pvc_backed_collector_replaces_its_pod_without_overlap(self):
        """A ReadWriteOnce claim attaches to one node, so a rolling update whose new pod
        lands elsewhere waits on the old pod forever; Recreate releases it first."""
        for values in (
            {},
            {"bmpCollector.data.enabled": False, "bmpCollector.data.existingClaim": "bmp-data"},
        ):
            with self.subTest(values=values):
                strategy = render("Deployment", values)["spec"]["strategy"]
                self.assertEqual(strategy["type"], "Recreate")
                # A Deployment first installed without a strategy was stored with the
                # API server's RollingUpdate defaults. Helm's three-way upgrade patch
                # keeps live-only fields unless the manifest deletes them with null,
                # and the API server rejects Recreate alongside rollingUpdate.
                live = {
                    "type": "RollingUpdate",
                    "rollingUpdate": {"maxSurge": "25%", "maxUnavailable": "25%"},
                }
                self.assertEqual(merge_patch(live, strategy), {"type": "Recreate"})

    def test_collector_without_a_pvc_keeps_the_default_rolling_update(self):
        spec = render("Deployment", {"bmpCollector.data.enabled": False})["spec"]
        self.assertNotIn("strategy", spec)


if __name__ == "__main__":
    unittest.main()
