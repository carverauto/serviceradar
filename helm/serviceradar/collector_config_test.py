#!/usr/bin/env python3
"""Parsed TOML/JSON contracts for chart-rendered collector configurations."""

import base64
import json
import os
import shutil
import subprocess
import sys
import tempfile
import tomllib
import unittest
from pathlib import Path

from chart_render import render_document


def fake_credentials(user, *, seed=None):
    return (
        "-----BEGIN NATS USER JWT-----\n"
        f"synthetic-{user}-jwt\n"
        "------END NATS USER JWT------\n\n"
        "Synthetic warning text\n\n"
        "-----BEGIN USER NKEY SEED-----\n"
        f"synthetic-{seed or user}-seed\n"
        "------END USER NKEY SEED------"
    )


def encoded_credentials(text):
    return base64.b64encode(text.encode()).decode()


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


class FlowCollectorConfigTest(unittest.TestCase):
    def _render_flow_collector_config(self, values=None):
        base = {
            "analytics.starrocks.enabled": True,
            "analytics.starrocks.catalog.fePasswordSecretName": "sr-fe-password",
            "flowCollector.enabled": True,
        }
        flow_doc = render_document(
            "templates/flow-collector.yaml",
            {**base, **(values or {})},
            namespace="serviceradar-test",
            kind="ConfigMap",
        )
        return json.loads(flow_doc["data"]["flow-collector.json"])

    def test_rewrites_default_ca_file_to_root_pem_when_enrolled(self):
        cfg = self._render_flow_collector_config()
        self.assertEqual(cfg["security"]["tls"]["ca_file"], "root.pem")

        abs_cfg = self._render_flow_collector_config(
            {"flowCollector.config.security.tls.ca_file": "/etc/serviceradar/certs/ca.crt"}
        )
        self.assertEqual(abs_cfg["security"]["tls"]["ca_file"], "root.pem")

    def test_preserves_custom_ca_file_when_enrolled(self):
        cfg = self._render_flow_collector_config(
            {"flowCollector.config.security.tls.ca_file": "custom-ca.pem"}
        )
        self.assertEqual(cfg["security"]["tls"]["ca_file"], "custom-ca.pem")

    def test_preserves_default_ca_file_in_legacy_static_mode(self):
        cfg = self._render_flow_collector_config(
            {"collectors.enrollment.mode": "legacy_static"}
        )
        self.assertEqual(cfg["security"]["tls"]["ca_file"], "ca.crt")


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


class NatsCredsDistributionTest(unittest.TestCase):
    def test_core_and_web_ng_receive_distinct_bootstrap_credentials(self):
        core = render_document(
            "templates/core.yaml",
            {},
            namespace="serviceradar-test",
            kind="Deployment",
            name="serviceradar-core",
        )
        core_env = {
            e["name"]: e.get("value")
            for e in core["spec"]["template"]["spec"]["containers"][0]["env"]
        }
        self.assertEqual(core_env["NATS_CREDS_FILE"], "/etc/serviceradar/creds/core.creds")
        core_vol = next(
            v
            for v in core["spec"]["template"]["spec"]["volumes"]
            if v["name"] == "nats-creds"
        )
        self.assertEqual(
            core_vol["secret"]["items"],
            [{"key": "core.creds", "path": "core.creds"}],
        )

        web = render_document(
            "templates/web.yaml",
            {},
            namespace="serviceradar-test",
            kind="Deployment",
            name="serviceradar-web-ng",
        )
        web_env = {
            e["name"]: e.get("value")
            for e in web["spec"]["template"]["spec"]["containers"][0]["env"]
        }
        self.assertEqual(web_env["NATS_CREDS_FILE"], "/etc/serviceradar/creds/platform.creds")
        web_vol = next(
            v
            for v in web["spec"]["template"]["spec"]["volumes"]
            if v["name"] == "nats-creds"
        )
        self.assertEqual(
            web_vol["secret"]["items"],
            [{"key": "platform.creds", "path": "platform.creds"}],
        )

        install_role = render_document(
            "templates/nats-creds-generator.yaml",
            {},
            namespace="serviceradar-test",
            kind="Role",
            name="serviceradar-nats-creds-generator",
            upgrade=False,
        )
        self.assertEqual(install_role["metadata"]["annotations"]["helm.sh/hook"], "pre-install")
        self.assertEqual(
            [rule["verbs"] for rule in install_role["rules"]],
            [["get"], ["create"]],
        )

        gen = render_document(
            "templates/nats-creds-generator.yaml",
            {},
            namespace="serviceradar-test",
            kind="Job",
            name="serviceradar-nats-creds-generator",
            upgrade=False,
        )
        self.assertEqual(gen["metadata"]["annotations"]["helm.sh/hook"], "pre-install")
        script = gen["spec"]["template"]["spec"]["containers"][0]["args"][0]
        posted = run_nats_creds_generator(script, existing_secret=None)
        self.assertEqual(posted["method"], "POST")
        decoded = {
            k: base64.b64decode(v).decode() for k, v in posted["body"]["data"].items()
        }
        self.assertEqual(decoded["core.creds"], fake_credentials("core"))
        self.assertEqual(decoded["platform.creds"], fake_credentials("platform"))
        self.assertEqual(decoded["system.creds"], "synthetic-system-creds")

        installed = posted["body"]["data"]
        self.assertIsNone(run_nats_creds_generator(script, existing_secret={"data": installed}))
        self.check_incomplete_secret(script, installed, "install")
        for status in (403, 503):
            with self.subTest(phase="install", status=status):
                run_nats_creds_generator(
                    script, existing_secret=None, status=status, rejection=f"HTTP {status}"
                )

        upgrade_role = render_document(
            "templates/nats-creds-generator.yaml",
            {},
            namespace="serviceradar-test",
            kind="Role",
            name="serviceradar-nats-creds-generator",
            upgrade=True,
        )
        self.assertEqual(upgrade_role["metadata"]["annotations"]["helm.sh/hook"], "pre-upgrade")
        self.assertEqual(
            [rule["verbs"] for rule in upgrade_role["rules"]],
            [["get"]],
        )

        upgrade_gen = render_document(
            "templates/nats-creds-generator.yaml",
            {},
            namespace="serviceradar-test",
            kind="Job",
            name="serviceradar-nats-creds-generator",
            upgrade=True,
        )
        self.assertEqual(upgrade_gen["metadata"]["annotations"]["helm.sh/hook"], "pre-upgrade")
        upgrade_script = upgrade_gen["spec"]["template"]["spec"]["containers"][0]["args"][0]
        run_nats_creds_generator(
            upgrade_script,
            existing_secret=None,
            rejection="Refusing to bootstrap fresh NATS identities during upgrade",
        )
        self.assertIsNone(
            run_nats_creds_generator(upgrade_script, existing_secret={"data": installed})
        )
        self.check_incomplete_secret(upgrade_script, installed, "upgrade")
        for status in (403, 503):
            with self.subTest(phase="upgrade", status=status):
                run_nats_creds_generator(
                    upgrade_script, existing_secret=None, status=status, rejection=f"HTTP {status}"
                )

    def check_incomplete_secret(self, script, installed, phase):
        blank_value = base64.b64encode(b" \n\t ").decode()
        for key in installed:
            for bad_value in (None, "", 7, blank_value):
                with self.subTest(phase=phase, key=key, value=bad_value):
                    data = installed.copy()
                    if bad_value is None:
                        del data[key]
                    else:
                        data[key] = bad_value
                    run_nats_creds_generator(
                        script, existing_secret={"data": data}, rejection=f"missing {key}"
                    )
        platform = fake_credentials("platform")
        crlf = platform.replace("Synthetic warning text", "Other banner").replace("\n", "\r\n")
        valid = {**installed, "platform.creds": encoded_credentials(crlf)}
        self.assertIsNone(run_nats_creds_generator(script, existing_secret={"data": valid}))
        for label, value in (
            ("different-format", crlf),
            ("same-seed", fake_credentials("core", seed="platform")),
            ("same-token", fake_credentials("platform", seed="core")),
            ("missing-block", fake_credentials("core").split("-----BEGIN USER")[0]),
            ("empty-seed", fake_credentials("core").replace("synthetic-core-seed", " \t")),
            ("bad-jwt", fake_credentials("core").replace("synthetic-core-jwt", "two words")),
            ("missing-end", fake_credentials("core").split("------END USER")[0]),
        ):
            with self.subTest(phase=phase, case=label):
                data = {**installed, "core.creds": encoded_credentials(value)}
                run_nats_creds_generator(
                    script,
                    existing_secret={"data": data},
                    rejection="distinct core.creds and platform.creds",
                )
        padded_platform = base64.b64encode(
            b" " + base64.b64decode(installed["platform.creds"]) + b"\n"
        ).decode()
        padded_core = base64.b64encode(
            b" " + base64.b64decode(installed["core.creds"]) + b"\n"
        ).decode()
        for label, overrides in (
            ("core-copied-from-platform", {"core.creds": installed["platform.creds"]}),
            ("platform-copied-from-core", {"platform.creds": installed["core.creds"]}),
            ("core-copied-from-platform-whitespace", {"core.creds": padded_platform}),
            ("platform-copied-from-core-whitespace", {"platform.creds": padded_core}),
        ):
            with self.subTest(phase=phase, case=label):
                data = {**installed, **overrides}
                run_nats_creds_generator(
                    script,
                    existing_secret={"data": data},
                    rejection="distinct core.creds and platform.creds",
                )

    def test_manual_credentials_are_separate_for_core_and_platform(self):
        platform = fake_credentials("platform")
        core = fake_credentials("core")
        crlf_platform = platform.replace("Synthetic warning text", "Other banner").replace("\n", "\r\n")

        for label, plat_val in (("lf", platform), ("crlf-banner", crlf_platform)):
            with self.subTest(valid=label):
                manual = render_document(
                    "templates/nats-creds.yaml",
                    {"natsCreds.platform": plat_val, "natsCreds.core": core},
                    namespace="serviceradar-test",
                    kind="Secret",
                    name="serviceradar-nats-creds",
                )
                self.assertEqual(manual["stringData"]["platform.creds"], plat_val.replace("\r\n", "\n"))
                self.assertEqual(manual["stringData"]["core.creds"], core)

        for label, values in (
            ("platform-only", {"natsCreds.platform": platform}),
            ("core-only", {"natsCreds.core": core}),
            ("identical", {"natsCreds.platform": platform, "natsCreds.core": platform}),
            ("padded", {"natsCreds.platform": platform, "natsCreds.core": f" {platform}\n"}),
            ("different-format", {"natsCreds.platform": platform, "natsCreds.core": crlf_platform}),
            ("same-seed", {"natsCreds.platform": platform, "natsCreds.core": fake_credentials("core", seed="platform")}),
            ("same-token", {"natsCreds.platform": platform, "natsCreds.core": fake_credentials("platform", seed="core")}),
            ("missing-block", {"natsCreds.platform": platform, "natsCreds.core": core.split("-----BEGIN USER")[0]}),
            ("empty-seed", {"natsCreds.platform": platform, "natsCreds.core": core.replace("synthetic-core-seed", " \t")}),
            ("bad-jwt", {"natsCreds.platform": platform, "natsCreds.core": core.replace("synthetic-core-jwt", "two words")}),
            ("missing-end", {"natsCreds.platform": platform, "natsCreds.core": core.split("------END USER")[0]}),
            ("plain-strings", {"natsCreds.platform": "plat-manual", "natsCreds.core": "core-manual"}),
        ):
            with self.subTest(case=label), self.assertRaisesRegex(AssertionError, "distinct"):
                render_document(
                    "templates/nats-creds.yaml",
                    values,
                    namespace="serviceradar-test",
                    kind="Secret",
                    name="serviceradar-nats-creds",
                )


def run_nats_creds_generator(script, *, existing_secret, status=None, rejection=None):
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        sa = root / "sa"
        sa.mkdir()
        (sa / "token").write_text("synthetic-token")
        (sa / "namespace").write_text("serviceradar-test")
        (sa / "ca.crt").write_text("synthetic-ca")

        bin_dir = root / "bin"
        bin_dir.mkdir()
        captured = root / "captured.json"
        existing_file = root / "existing.json"
        if existing_secret is not None:
            existing_file.write_text(json.dumps(existing_secret))

        issued = root / "issued"
        cli_stub = bin_dir / "serviceradar-cli"
        cli_stub.write_text(
            f"#!{sys.executable}\n"
            "import pathlib, sys\n"
            f"pathlib.Path({str(issued)!r}).touch()\n"
            "out = pathlib.Path(sys.argv[sys.argv.index('--output-dir') + 1])\n"
            "for name, val in ["
            "('operator.seed', 'synthetic-op-seed'), ('system.creds', 'synthetic-system-creds'), "
            f"('platform.creds', {fake_credentials('platform')!r}), "
            f"('core.creds', {fake_credentials('core')!r}), "
            "('system_account.pub', 'synthetic-sys-pub')]:\n"
            "    (out / name).write_text(val)\n"
        )
        cli_stub.chmod(0o755)

        curl_stub = bin_dir / "curl"
        curl_stub.write_text(
            f"#!{sys.executable}\n"
            "import json, pathlib, sys\n"
            f"existing = pathlib.Path({str(existing_file)!r})\n"
            f"captured = pathlib.Path({str(captured)!r})\n"
            "args = sys.argv[1:]\n"
            "if '-o' in args:\n"
            f"    status = {status!r} or (200 if existing.exists() else 404)\n"
            "    if status == 200:\n"
            "        pathlib.Path(args[args.index('-o') + 1]).write_text(existing.read_text())\n"
            "    if '-w' in args and args[args.index('-w') + 1] == '%{http_code}':\n"
            "        print(status)\n"
            "    sys.exit(22 if status >= 400 and '-fsS' in args else 0)\n"
            "method = args[args.index('-X') + 1]\n"
            "body = json.loads(args[args.index('-d') + 1])\n"
            "captured.write_text(json.dumps({'method': method, 'body': body}))\n"
        )
        curl_stub.chmod(0o755)

        # Run the chart's jq expressions, including the existing-Secret guard.
        jq = os.environ.get("SERVICERADAR_LINUX_JQ") if sys.platform == "linux" else None
        if not jq:
            jq = shutil.which("jq")
        if not jq or not os.access(jq, os.X_OK):
            raise FileNotFoundError("the collector hook test requires jq")
        (bin_dir / "jq").symlink_to(Path(jq).resolve())

        rewritten = script.replace(
            'SERVICEACCOUNT="/var/run/secrets/kubernetes.io/serviceaccount"',
            f'SERVICEACCOUNT="{sa}"',
        )
        env = dict(os.environ, PATH=f"{bin_dir}:{os.environ.get('PATH', '')}")
        proc = subprocess.run(
            ["bash", "-c", rewritten],
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )
        if rejection or existing_secret is not None:
            if captured.exists() or issued.exists():
                raise AssertionError("existing credentials must never be regenerated or mutated")
            if rejection:
                if proc.returncode == 0 or rejection not in proc.stderr:
                    raise AssertionError(f"expected {rejection!r} error, got {proc.stderr!r}")
                return None
            proc.check_returncode()
            return None
        if proc.returncode != 0:
            raise AssertionError(f"nats-creds-generator failed ({proc.returncode}): {proc.stdout}\n{proc.stderr}")
        return json.loads(captured.read_text())


if __name__ == "__main__":
    unittest.main()
