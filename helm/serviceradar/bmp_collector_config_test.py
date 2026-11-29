#!/usr/bin/env python3
"""The BMP collector config.json the chart renders, parsed as the collector reads it.

The collector rejects idle_timeout_secs = 0 (it is a NonZeroU64), so an unset or
zero idleTimeoutSecs must render JSON null, which the collector reads as "never
close an idle session". read_timeout_secs keeps its documented default of 30.
"""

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

    def test_config_change_rolls_the_collector_pod(self):
        """The collector reads config.json only at startup, so a changed config must
        change the pod template, which makes Kubernetes replace the pod."""
        default = pod_annotations()
        self.assertEqual(default, pod_annotations())
        self.assertNotEqual(
            default, pod_annotations({"bmpCollector.config.idleTimeoutSecs": 3600})
        )
        self.assertNotEqual(
            default, pod_annotations({"bmpCollector.config.readTimeoutSecs": 60})
        )

    def test_pvc_backed_collector_replaces_its_pod_without_overlap(self):
        """A ReadWriteOnce claim attaches to one node, so a rolling update whose new pod
        lands elsewhere waits on the old pod forever; Recreate releases it first."""
        for values in (
            {},
            {"bmpCollector.data.enabled": False, "bmpCollector.data.existingClaim": "bmp-data"},
        ):
            with self.subTest(values=values):
                strategy = render("Deployment", values)["spec"].get("strategy")
                self.assertEqual(strategy, {"type": "Recreate"})

    def test_collector_without_a_pvc_keeps_the_default_rolling_update(self):
        spec = render("Deployment", {"bmpCollector.data.enabled": False})["spec"]
        self.assertNotIn("strategy", spec)


if __name__ == "__main__":
    unittest.main()
