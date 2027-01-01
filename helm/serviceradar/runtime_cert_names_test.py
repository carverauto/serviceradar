"""A kept certificate that lacks a name it is now asked to carry is reissued
alone.

Turning on edge leaves adds a host name to the broker certificate. The
generator must put that name on the broker certificate without touching any
other certificate: under NATS certificate authorization every client
certificate is admitted by its recorded fingerprint, so a fleet-wide reissue
to change one server certificate is a needless risk.

Render the generator ConfigMap with the chart's own helpers so changes to
collector enrollment and other feature gates reach the script under test.
"""
from functools import cache
import hashlib
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

from chart_render import render_document

LEAF_HOST = "leaf.example.com"


@cache
def render(leaf_host="", media_worker=False, enrolled=False, gnmi_collector=False, anomaly_scorer=False, namespace="example"):
    overrides = {
        "collectors.enrollment.mode": "enrolled" if enrolled else "legacy_static",
        "vantage.enabled": media_worker,
        "gnmiCollector.enabled": gnmi_collector,
        "anomalyScorer.enabled": anomaly_scorer,
    }
    if leaf_host:
        overrides["nats.leafnodes.tls.extraDnsNames"] = [leaf_host]
    scripts = render_document(
        "templates/cert-scripts-configmap.yaml",
        overrides,
        namespace=namespace,
        kind="ConfigMap",
        name="serviceradar-cert-scripts",
    )
    script = scripts["data"]["generate-certs.sh"]
    if "{{" in script:
        raise AssertionError("unrendered template expression in generate-certs.sh")
    return script


def run(cert_dir, script, **env):
    path = cert_dir.parent / "generate-certs.sh"
    path.write_text(script, encoding="utf-8")
    reissued = cert_dir.parent / "reissued"
    reissued.write_text("")
    subprocess.run(
        ["bash", str(path)],
        check=True,
        capture_output=True,
        env={**os.environ, "CERT_DIR": str(cert_dir), "REISSUED_LIST": str(reissued), **env},
    )
    return reissued.read_text().split()


def digests(cert_dir):
    return {
        str(path.relative_to(cert_dir)): hashlib.sha256(path.read_bytes()).hexdigest()
        for path in sorted(cert_dir.rglob("*"))
        if path.is_file() and path.suffix != ".srl"
    }


def names(cert):
    out = subprocess.run(
        ["openssl", "x509", "-in", str(cert), "-noout", "-ext", "subjectAltName"],
        check=True, capture_output=True, text=True,
    ).stdout
    return {entry.strip() for entry in out.splitlines()[1].split(",")}


def changed(before, after):
    return sorted(name for name in after if before.get(name) != after[name])


class RuntimeCertNamesTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(dir=os.environ.get("TEST_TMPDIR"))
        self.addCleanup(self.tmp.cleanup)
        self.certs = Path(self.tmp.name) / "certs"
        run(self.certs, render())
        self.issued = digests(self.certs)

    def test_enrolled_collectors_do_not_receive_static_keypairs(self):
        enrolled = self.certs.parent / "enrolled"
        run(enrolled, render(enrolled=True))
        issued = digests(enrolled)
        for name in ("core", "nats", "telemetry-writer"):
            self.assertIn(f"{name}.pem", issued)
            self.assertIn(f"{name}-key.pem", issued)
        for name in ("log-collector", "flow-collector", "bmp-collector", "trivy-sidecar", "k8s-inventory", "trapd"):
            for filename in (f"{name}.pem", f"{name}-key.pem"):
                self.assertIn(filename, self.issued)
                self.assertNotIn(filename, issued)

    def test_unchanged_names_reissue_nothing(self):
        self.assertEqual(run(self.certs, render(), NAMES_ONLY="true"), [])
        self.assertEqual(digests(self.certs), self.issued)

    def test_a_new_broker_name_reissues_only_the_broker_certificate(self):
        reissued = run(self.certs, render(leaf_host=LEAF_HOST), NAMES_ONLY="true")

        self.assertEqual(reissued, ["nats.pem"])
        self.assertEqual(changed(self.issued, digests(self.certs)), ["nats-key.pem", "nats.pem"])
        self.assertIn(f"DNS:{LEAF_HOST}", names(self.certs / "nats.pem"))
        subprocess.run(
            ["openssl", "verify", "-CAfile", str(self.certs / "root.pem"), str(self.certs / "nats.pem")],
            check=True, capture_output=True,
        )

        # The name is now present, so the next upgrade keeps the certificate.
        settled = digests(self.certs)
        self.assertEqual(run(self.certs, render(leaf_host=LEAF_HOST), NAMES_ONLY="true"), [])
        self.assertEqual(digests(self.certs), settled)

    def test_a_removed_name_is_not_a_reason_to_reissue(self):
        run(self.certs, render(leaf_host=LEAF_HOST), NAMES_ONLY="true")
        settled = digests(self.certs)

        self.assertEqual(run(self.certs, render(), NAMES_ONLY="true"), [])
        self.assertEqual(digests(self.certs), settled)

    def test_the_pass_creates_nothing_that_is_missing(self):
        for name in (
            "bmp-collector.pem",
            "bmp-collector-key.pem",
            "cnpg-client.pem",
            "api-key",
            "ca.crt",
            "client.pem",
            "client-key.pem",
            "flow-client.crt",
            "flow-client.key",
            "netflow-collector.pem",
            "netflow-collector-key.pem",
            "flowgger.pem",
            "flowgger-key.pem",
            "otel.pem",
            "otel-key.pem",
        ):
            (self.certs / name).unlink()
        remaining = digests(self.certs)

        self.assertEqual(run(self.certs, render(), NAMES_ONLY="true"), [])
        self.assertEqual(digests(self.certs), remaining)

    def test_copies_follow_a_reissued_certificate(self):
        # log-collector.pem is also served as flowgger.pem and otel.pem. Shorten
        # its names by issuing it afresh with one fewer, then ask for the full set.
        short = render().replace(",DNS:serviceradar-otlp.example.svc.cluster.local", "")
        self.assertNotEqual(short, render())
        for name in ("log-collector.pem", "flowgger.pem", "otel.pem"):
            (self.certs / name).unlink()
        run(self.certs, short)
        self.assertEqual((self.certs / "otel.pem").read_bytes(), (self.certs / "log-collector.pem").read_bytes())
        before = digests(self.certs)

        self.assertEqual(run(self.certs, render(), NAMES_ONLY="true"), ["log-collector.pem"])

        self.assertEqual(
            changed(before, digests(self.certs)),
            ["flowgger-key.pem", "flowgger.pem", "log-collector-key.pem", "log-collector.pem", "otel-key.pem", "otel.pem"],
        )
        for copy in ("flowgger", "otel"):
            self.assertEqual((self.certs / f"{copy}.pem").read_bytes(), (self.certs / "log-collector.pem").read_bytes())
            self.assertEqual((self.certs / f"{copy}-key.pem").read_bytes(), (self.certs / "log-collector-key.pem").read_bytes())

    def test_media_worker_cert_follows_names_only_rules(self):
        # Missing Vantage certs are not created by the NAMES_ONLY pass.
        self.assertFalse((self.certs / "media-worker.pem").exists())
        self.assertFalse((self.certs / "vantage.pem").exists())
        self.assertEqual(run(self.certs, render(media_worker=True), NAMES_ONLY="true"), [])
        self.assertEqual(digests(self.certs), self.issued)

        # Issuing with media_worker=True adds only the Vantage keypairs, and a
        # subsequent broker SAN addition leaves the Vantage certs untouched.
        run(self.certs, render(media_worker=True))
        with_worker = digests(self.certs)
        self.assertEqual(
            changed(self.issued, with_worker),
            ["media-worker-key.pem", "media-worker.pem", "vantage-key.pem", "vantage.pem"],
        )
        reissued = run(self.certs, render(leaf_host=LEAF_HOST, media_worker=True), NAMES_ONLY="true")
        self.assertEqual(reissued, ["nats.pem"])
        self.assertEqual(changed(with_worker, digests(self.certs)), ["nats-key.pem", "nats.pem"])

    def test_gnmi_collector_cert_follows_names_only_rules(self):
        self.assertFalse((self.certs / "gnmi-collector.pem").exists())
        self.assertEqual(run(self.certs, render(gnmi_collector=True), NAMES_ONLY="true"), [])
        self.assertEqual(digests(self.certs), self.issued)

        run(self.certs, render(gnmi_collector=True))
        with_gnmi = digests(self.certs)
        self.assertEqual(
            changed(self.issued, with_gnmi),
            ["gnmi-collector-key.pem", "gnmi-collector.pem"],
        )
        gnmi_cert = self.certs / "gnmi-collector.pem"
        subprocess.run(
            ["openssl", "verify", "-CAfile", str(self.certs / "root.pem"), str(gnmi_cert)],
            check=True,
            capture_output=True,
        )
        self.assertEqual(
            names(gnmi_cert),
            {
                "DNS:serviceradar-gnmi-collector",
                "DNS:gnmi-collector",
                "DNS:gnmi-collector.serviceradar",
                "DNS:serviceradar-gnmi-collector.example.svc.cluster.local",
                "DNS:localhost",
                "IP Address:127.0.0.1",
            },
        )

        # A certificate rendered for another namespace carries that namespace's FQDN
        # and rejects the default namespace.
        ns_certs = Path(self.tmp.name) / "ns-certs"
        namespace = "sr-gnmi-test"
        run(ns_certs, render(gnmi_collector=True, namespace=namespace))
        ns_gnmi_cert = ns_certs / "gnmi-collector.pem"
        subprocess.run(
            ["openssl", "verify", "-CAfile", str(ns_certs / "root.pem"), str(ns_gnmi_cert)],
            check=True,
            capture_output=True,
        )
        ns_san_names = names(ns_gnmi_cert)
        self.assertEqual(
            ns_san_names,
            {
                "DNS:serviceradar-gnmi-collector",
                "DNS:gnmi-collector",
                "DNS:gnmi-collector.serviceradar",
                f"DNS:serviceradar-gnmi-collector.{namespace}.svc.cluster.local",
                "DNS:localhost",
                "IP Address:127.0.0.1",
            },
        )
        self.assertNotIn("DNS:serviceradar-gnmi-collector.example.svc.cluster.local", ns_san_names)

        # A certificate lacking a requested short name is reissued alone during NAMES_ONLY.
        short_script = render(gnmi_collector=True).replace(",DNS:gnmi-collector,", ",")
        self.assertNotEqual(short_script, render(gnmi_collector=True))
        (self.certs / "gnmi-collector.pem").unlink()
        (self.certs / "gnmi-collector-key.pem").unlink()
        run(self.certs, short_script)
        self.assertNotIn("DNS:gnmi-collector", names(gnmi_cert))
        before_fix = digests(self.certs)
        self.assertEqual(
            run(self.certs, render(gnmi_collector=True), NAMES_ONLY="true"),
            ["gnmi-collector.pem"],
        )
        self.assertEqual(
            changed(before_fix, digests(self.certs)),
            ["gnmi-collector-key.pem", "gnmi-collector.pem"],
        )
        self.assertIn("DNS:gnmi-collector", names(gnmi_cert))

        settled = digests(self.certs)
        reissued = run(self.certs, render(leaf_host=LEAF_HOST, gnmi_collector=True), NAMES_ONLY="true")
        self.assertEqual(reissued, ["nats.pem"])
        self.assertEqual(changed(settled, digests(self.certs)), ["nats-key.pem", "nats.pem"])

    def test_anomaly_scorer_cert_follows_names_only_rules(self):
        self.assertFalse((self.certs / "anomaly-scorer.pem").exists())
        self.assertEqual(run(self.certs, render(anomaly_scorer=True), NAMES_ONLY="true"), [])
        self.assertEqual(digests(self.certs), self.issued)

        run(self.certs, render(anomaly_scorer=True))
        with_scorer = digests(self.certs)
        self.assertEqual(
            changed(self.issued, with_scorer),
            ["anomaly-scorer-key.pem", "anomaly-scorer.pem"],
        )
        cert = self.certs / "anomaly-scorer.pem"
        subprocess.run(
            ["openssl", "verify", "-CAfile", str(self.certs / "root.pem"), str(cert)],
            check=True,
            capture_output=True,
        )
        self.assertEqual(
            names(cert),
            {
                "DNS:serviceradar-anomaly-scorer",
                "DNS:anomaly-scorer",
                "DNS:anomaly-scorer.serviceradar",
                "DNS:serviceradar-anomaly-scorer.example.svc.cluster.local",
                "DNS:localhost",
                "IP Address:127.0.0.1",
            },
        )

        reissued = run(self.certs, render(leaf_host=LEAF_HOST, anomaly_scorer=True), NAMES_ONLY="true")
        self.assertEqual(reissued, ["nats.pem"])
        self.assertEqual(changed(with_scorer, digests(self.certs)), ["nats-key.pem", "nats.pem"])


if __name__ == "__main__":
    unittest.main()
