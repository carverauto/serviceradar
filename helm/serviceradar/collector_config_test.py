#!/usr/bin/env python3
"""Parsed TOML/JSON contracts for chart-rendered collector configurations."""

import json
import tomllib
import unittest

from chart_render import render_document


def render_log_collector_config(values=None, *, namespace="serviceradar-test"):
    doc = render_document(
        "templates/log-collector.yaml",
        values or {},
        namespace=namespace,
        kind="ConfigMap",
        name="serviceradar-log-collector-config",
    )
    data = doc["data"]
    return (
        tomllib.loads(data["log-collector.toml"]),
        tomllib.loads(data["flowgger.toml"]),
        tomllib.loads(data["otel.toml"]),
    )


def render_serviceradar_config(values=None, *, namespace="serviceradar-test"):
    doc = render_document(
        "templates/serviceradar-config.yaml",
        values or {},
        namespace=namespace,
        kind="ConfigMap",
    )
    return doc["data"]


class LogCollectorConfigTest(unittest.TestCase):
    def test_default_syslog_listeners_output_and_rule_bucket_auth(self):
        launcher, flowgger, _otel = render_log_collector_config(namespace="sr-logs")

        self.assertTrue(launcher["flowgger"]["enabled"])
        self.assertTrue(launcher["otel"]["enabled"])
        self.assertEqual(
            launcher["rules"]["nats"]["url"],
            "tls://serviceradar-nats.sr-logs.svc.cluster.local:4222",
        )
        self.assertEqual(
            launcher["rules"]["nats"]["tls"],
            {
                "cert_file": "/etc/serviceradar/certs/log-collector.pem",
                "key_file": "/etc/serviceradar/certs/log-collector-key.pem",
                "ca_file": "/etc/serviceradar/certs/root.pem",
            },
        )

        self.assertEqual(flowgger["input"]["type"], "udp")
        self.assertEqual(flowgger["input"]["rfc3164_timezone"], "UTC")
        self.assertEqual(
            flowgger["inputs"],
            [
                {
                    "type": "tcp",
                    "listen": "0.0.0.0:514",
                    "format": "auto",
                    "framing": "line",
                }
            ],
        )

        output = flowgger["output"]
        self.assertEqual(output["nats_subject"], "logs.normalized.syslog")
        self.assertEqual(output["nats_stream"], "events")
        self.assertEqual(output["nats_connect_attempts"], 10)
        self.assertEqual(output["nats_connect_initial_backoff_ms"], 500)
        self.assertEqual(output["nats_connect_max_backoff_ms"], 30000)
        self.assertNotIn("format", output)
        self.assertNotIn("nats_creds_file", output)

    def test_follows_no_ruleset_when_kv_is_disabled(self):
        launcher, _flowgger, _otel = render_log_collector_config({"kv.enabled": False})
        self.assertNotIn("rules", launcher)

    def test_applies_timezone_tcp_codec_and_listen_overrides(self):
        _launcher, flowgger, _otel = render_log_collector_config(
            {
                "logCollector.rfc3164Timezone": "America/New_York",
                "logCollector.tcpCollector.format": "rfc5424",
                "logCollector.tcpCollector.framing": "syslen",
                "logCollector.tcpCollector.listen": "0.0.0.0:1514",
            }
        )
        self.assertEqual(flowgger["input"]["rfc3164_timezone"], "America/New_York")
        self.assertEqual(
            flowgger["inputs"],
            [
                {
                    "type": "tcp",
                    "listen": "0.0.0.0:1514",
                    "format": "rfc5424",
                    "framing": "syslen",
                }
            ],
        )

    def test_disabling_tcp_removes_tcp_inputs_without_removing_udp(self):
        _launcher, flowgger, _otel = render_log_collector_config(
            {"logCollector.tcpCollector.enabled": False}
        )
        self.assertEqual(flowgger["input"]["type"], "udp")
        self.assertNotIn("inputs", flowgger)


class TrapdAndReplicaCapConfigTest(unittest.TestCase):
    def test_trapd_config_omits_retired_stream_and_format_selectors(self):
        trapd = json.loads(render_serviceradar_config()["trapd.json"])
        for retired in ("stream_replicas", "stream_name", "subject", "output_format"):
            self.assertNotIn(retired, trapd)

    def test_replica_counts_in_rendered_configs_follow_nats_server_count(self):
        starrocks = {
            "analytics.starrocks.enabled": True,
            "analytics.starrocks.catalog.fePasswordSecretName": "sr-fe-password",
        }
        for nats_replicas, expected in ((1, 1), (3, 3)):
            with self.subTest(nats_replicas=nats_replicas):
                base = {**starrocks, "nats.replicas": nats_replicas}

                datasvc = json.loads(render_serviceradar_config(base)["datasvc.json"])
                self.assertEqual(datasvc["jetstream_replicas"], expected)

                _launcher, flowgger, otel = render_log_collector_config(base)
                self.assertEqual(otel["nats"]["stream_replicas"], expected)
                self.assertEqual(flowgger["output"]["nats_stream_replicas"], expected)

                flow_doc = render_document(
                    "templates/flow-collector.yaml",
                    {**base, "flowCollector.enabled": True},
                    namespace="serviceradar-test",
                    kind="ConfigMap",
                )
                flow_cfg = json.loads(flow_doc["data"]["flow-collector.json"])
                self.assertEqual(flow_cfg["stream_replicas"], expected)

                bmp_doc = render_document(
                    "templates/bmp-collector.yaml",
                    {
                        **base,
                        "bmpCollector.enabled": True,
                        "bmpCollector.config.streamReplicas": 3,
                    },
                    namespace="serviceradar-test",
                    kind="ConfigMap",
                )
                bmp_cfg = json.loads(bmp_doc["data"]["config.json"])
                self.assertEqual(bmp_cfg["stream_replicas"], expected)


if __name__ == "__main__":
    unittest.main()
