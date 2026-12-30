#!/usr/bin/env python3
"""Demo overlay, effective NetworkPolicy isolation, and non-forced cert upgrade for gNMI collector."""

import base64
import hashlib
import json
import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

from chart_render import CHART_DIR, render_document, render_release

OWN_LABEL = "serviceradar.io/dedicated-network-policy"
DEMO_VALUES = [CHART_DIR / "values-demo.yaml"]
NAMESPACE = "demo"

FAKE_K8S_API = """
import io, json, os, ssl, urllib.request

if os.environ.get("FAKE_SECRET_JSON"):
    ssl.create_default_context = lambda *args, **kwargs: None
    _secret_path = os.environ["FAKE_SECRET_JSON"]
    _upload_path = os.environ["FAKE_UPLOAD_JSON"]

    def _fake_urlopen(request, context=None):
        method = request.get_method()
        if method == "GET":
            return io.BytesIO(open(_secret_path, "rb").read())
        if method in ("PATCH", "POST"):
            with open(_upload_path, "wb") as fh:
                fh.write(request.data)
            return io.BytesIO(request.data)
        raise AssertionError(f"unexpected HTTP method {method}")

    urllib.request.urlopen = _fake_urlopen
"""


def selects(selector: dict, labels: dict) -> bool:
    for key, value in (selector.get("matchLabels") or {}).items():
        if labels.get(key) != value:
            return False
    for expression in selector.get("matchExpressions") or []:
        value = labels.get(expression["key"])
        matched = {
            "In": lambda: value in expression["values"],
            "NotIn": lambda: value not in expression["values"],
            "Exists": lambda: value is not None,
            "DoesNotExist": lambda: value is None,
        }[expression["operator"]]()
        if not matched:
            return False
    return True


def calico_selects(selector: str, labels: dict) -> bool:
    for term in selector.split("&&"):
        clause = term.strip()
        while clause.startswith("(") and clause.endswith(")"):
            clause = clause[1:-1].strip()
        if " == " in clause:
            key, _, value = clause.partition(" == ")
            if " " not in key + value and labels.get(key) != value.strip("'"):
                return False
        elif " != " in clause:
            key, _, value = clause.partition(" != ")
            if " " not in key + value and labels.get(key) == value.strip("'"):
                return False
    return True


def generator_job(values):
    job = render_document(
        "templates/cert-generator-job.yaml", values, namespace=NAMESPACE, kind="Job",
    )
    container = job["spec"]["template"]["spec"]["containers"][0]
    embedded = re.search(r"<<'EOF_SCRIPT_B64'\n(.*?)\nEOF_SCRIPT_B64", container["command"][2], re.S)
    if embedded is None:
        raise AssertionError("embedded generator not found in Job script")
    generator = base64.b64decode("".join(embedded.group(1).split())).decode("utf-8")
    env = {item["name"]: item["value"] for item in container["env"] if "value" in item}
    required = [
        re.sub(r"\$\((\w+)\)", lambda m: env[m.group(1)], arg)
        for arg in container.get("args") or []
    ]
    return generator, required, env, container["command"][2]


def openssl(*args):
    return subprocess.run(
        ["openssl", *args], check=True, capture_output=True, text=True,
    ).stdout.strip()


class GnmiCollectorDemoContractTest(unittest.TestCase):
    def test_demo_overlay_keeps_in_cluster_gnmi_collector_disabled(self):
        release = render_release({}, namespace=NAMESPACE, values_files=DEMO_VALUES)
        deployments = [
            doc
            for doc in release
            if doc["kind"] == "Deployment" and doc["metadata"]["name"] == "serviceradar-gnmi-collector"
        ]
        self.assertEqual(deployments, [])

    def test_enabling_gnmi_collector_on_demo_overlay_isolates_network_policy(self):
        release = render_release(
            {"gnmiCollector.enabled": True, "gnmiCollector.replicaCount": 2},
            namespace=NAMESPACE,
            values_files=DEMO_VALUES,
        )
        deployments = [
            doc
            for doc in release
            if doc["kind"] == "Deployment" and doc["metadata"]["name"] == "serviceradar-gnmi-collector"
        ]
        self.assertEqual(len(deployments), 1)
        deployment = deployments[0]
        self.assertEqual(deployment["spec"]["replicas"], 2)

        pod_labels = deployment["spec"]["template"]["metadata"]["labels"]
        self.assertEqual(pod_labels.get(OWN_LABEL), "true")

        container = deployment["spec"]["template"]["spec"]["containers"][0]
        self.assertTrue(
            container["image"].startswith(
                "registry.carverauto.dev/serviceradar/serviceradar-gnmi-collector:"
            ),
            container["image"],
        )
        env = {item["name"]: item.get("value") for item in container["env"]}
        self.assertEqual(env["GNMI_POOL_ID"], "pool-core-01")
        self.assertEqual(env["NATS_INBOX_PREFIX"], "_INBOX.gnmi-collector.pool-core-01")

        # Demo enables networkPolicy.podSelectorMatchAll=true; only the dedicated
        # gnmi-collector NetworkPolicy may select the collector pods.
        selecting = {"Ingress": [], "Egress": []}
        for doc in release:
            if doc["kind"] != "NetworkPolicy":
                continue
            spec = doc["spec"]
            if doc["apiVersion"].startswith("projectcalico.org/"):
                types, selected = spec["types"], calico_selects(spec["selector"], pod_labels)
            else:
                types, selected = spec["policyTypes"], selects(spec["podSelector"], pod_labels)
            for direction in types if selected else []:
                selecting[direction].append(doc["metadata"]["name"])

        self.assertEqual(selecting["Ingress"], ["serviceradar-gnmi-collector"])
        self.assertEqual(selecting["Egress"], ["serviceradar-gnmi-collector"])

    def test_enabling_gnmi_on_existing_secret_adds_only_gnmi_pair_without_rotating_existing_certs(self):
        with tempfile.TemporaryDirectory(dir=os.environ.get("TEST_TMPDIR")) as tmp:
            root = Path(tmp)
            disabled_script, _, disabled_env, _ = generator_job({"gnmiCollector.enabled": False})
            _, enabled_required, enabled_env, enabled_job = generator_job({"gnmiCollector.enabled": True})

            baseline_dir = root / "baseline"
            gen_env = dict(
                os.environ,
                CERT_DIR=str(baseline_dir),
                FORCE_REGENERATE="false",
                DEFAULT_PARTITION_ID=disabled_env["DEFAULT_PARTITION_ID"],
                DEFAULT_AGENT_COMPONENT_ID=disabled_env["DEFAULT_AGENT_COMPONENT_ID"],
            )
            subprocess.run(["bash", "-c", disabled_script], env=gen_env, check=True, capture_output=True)
            (baseline_dir / "runtime-cert-layout-version").write_text(
                disabled_env["RUNTIME_CERT_LAYOUT_VERSION"]
            )

            secret_data = {}
            for path in sorted(baseline_dir.rglob("*")):
                if path.is_file() and path.suffix != ".srl":
                    secret_data[path.name] = base64.b64encode(path.read_bytes()).decode("ascii")
            self.assertNotIn("gnmi-collector.pem", secret_data)
            self.assertNotIn("gnmi-collector-key.pem", secret_data)

            before_hashes = {
                name: hashlib.sha256(base64.b64decode(encoded)).hexdigest()
                for name, encoded in secret_data.items()
            }

            secret_json = root / "secret.json"
            upload_json = root / "upload.json"
            secret_json.write_text(json.dumps({
                "apiVersion": "v1",
                "kind": "Secret",
                "metadata": {"name": enabled_env["SECRET_NAME"]},
                "data": secret_data,
            }))
            sa = root / "sa"
            sa.mkdir()
            (sa / "token").write_text("synthetic-token")
            (sa / "namespace").write_text(NAMESPACE)
            (sa / "ca.crt").write_text("")
            site = root / "site"
            site.mkdir()
            (site / "sitecustomize.py").write_text(FAKE_K8S_API)
            job_tmp = root / "tmp"
            job_tmp.mkdir()

            script = (
                enabled_job
                .replace("/var/run/secrets/kubernetes.io/serviceaccount", str(sa))
                .replace("/tmp/", f"{job_tmp}/")
            )
            run_env = dict(
                os.environ,
                PYTHONPATH=str(site),
                FAKE_SECRET_JSON=str(secret_json),
                FAKE_UPLOAD_JSON=str(upload_json),
                CERT_DIR=str(root / "job-certs"),
                **{
                    k: enabled_env[k]
                    for k in (
                        "SECRET_NAME",
                        "DEFAULT_PARTITION_ID",
                        "DEFAULT_AGENT_COMPONENT_ID",
                        "RUNTIME_CERT_LAYOUT_VERSION",
                    )
                },
            )
            proc = subprocess.run(
                ["bash", "-c", script, "runtime-cert-generator", *enabled_required],
                env=run_env,
                capture_output=True,
                text=True,
            )
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
            self.assertTrue(upload_json.is_file(), "expected Secret PATCH upload")

            uploaded = json.loads(upload_json.read_text())["data"]
            after_hashes = {
                name: hashlib.sha256(base64.b64decode(encoded)).hexdigest()
                for name, encoded in uploaded.items()
            }

            # Every pre-existing certificate, key, and secret file keeps its exact digest.
            for name, digest in before_hashes.items():
                self.assertEqual(after_hashes.get(name), digest, f"unexpected mutation of {name}")

            # Only the newly enabled gNMI pair (plus callout signing/rotation metadata) was added.
            self.assertIn("gnmi-collector.pem", uploaded)
            self.assertIn("gnmi-collector-key.pem", uploaded)

            out_dir = root / "verify"
            out_dir.mkdir()
            for name in ("root.pem", "gnmi-collector.pem", "gnmi-collector-key.pem"):
                (out_dir / name).write_bytes(base64.b64decode(uploaded[name]))

            openssl("verify", "-CAfile", str(out_dir / "root.pem"), str(out_dir / "gnmi-collector.pem"))
            self.assertEqual(
                openssl("x509", "-in", str(out_dir / "gnmi-collector.pem"), "-noout", "-pubkey"),
                openssl("pkey", "-in", str(out_dir / "gnmi-collector-key.pem"), "-pubout"),
            )
            san = openssl("x509", "-in", str(out_dir / "gnmi-collector.pem"), "-noout", "-ext", "subjectAltName")
            self.assertIn("DNS:serviceradar-gnmi-collector", san)
            self.assertIn("DNS:gnmi-collector", san)
            self.assertIn(f"DNS:serviceradar-gnmi-collector.{NAMESPACE}.svc.cluster.local", san)


if __name__ == "__main__":
    unittest.main()
