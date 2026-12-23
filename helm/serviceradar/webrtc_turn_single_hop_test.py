"""The single-hop TURN server's network isolation.

Kubernetes policies add up, so one chart-wide allow that also selects the TURN
pods undoes their own egress policy. The first test therefore looks at every
policy of the release, under the widest chart-wide settings. The second runs the
rendered start-up check that holds the pod back on a cluster whose network
plugin does not enforce policies.
"""

import os
from pathlib import Path
import subprocess
import tempfile
import unittest

from chart_render import render_document, render_release

TURN = "serviceradar-turn"
VALUES = {
    "webrtc.iceCredentials.backend": "static_secret",
    "webrtc.iceCredentials.staticSecret.existingSecretName": "turn-shared-secret",
    "webrtc.turnServer.enabled": True,
    "webrtc.turnServer.externalHostname": "turn.example.com",
    "webrtc.turnServer.exposure": "service",
    "webrtc.turnServer.singleHop": True,
    "webrtc.turnServer.mediaPeerCIDRs": ["192.0.2.0/24"],
}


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


class SingleHopTurnTest(unittest.TestCase):
    def test_only_the_turn_servers_own_policies_give_its_pods_egress(self):
        release = render_release(
            {
                **VALUES,
                "networkPolicy.enabled": True,
                "networkPolicy.podSelectorMatchAll": True,
                "networkPolicy.egress.allowSameNamespace": True,
                "networkPolicy.calicoLogDenied.enabled": True,
            },
            namespace="turn-test",
        )
        labels = next(
            doc["spec"]["template"]["metadata"]["labels"]
            for doc in release
            if doc["kind"] == "Deployment" and doc["metadata"]["name"] == TURN
        )
        kubernetes, calico = [], []
        for doc in release:
            if doc["kind"] != "NetworkPolicy":
                continue
            spec, name = doc["spec"], doc["metadata"]["name"]
            if doc["apiVersion"].startswith("projectcalico.org/"):
                # Every chart selector is either one app or excludes dedicated pods.
                selector = spec["selector"]
                other_app = selector.startswith("app == '") and selector != f"app == '{TURN}'"
                if "Egress" in spec["types"] and not other_app \
                        and "serviceradar.io/dedicated-network-policy != 'true'" not in selector:
                    calico.append(name)
            elif "Egress" in spec["policyTypes"] and selects(spec["podSelector"], labels):
                kubernetes.append(name)

        self.assertEqual(kubernetes, [f"{TURN}-media-egress"])
        self.assertEqual(calico, [f"{TURN}-media-egress-calico"])

    def run_egress_check(self, probe_statuses: list[int], env: dict | None = None):
        """Run the rendered check; `erl` exits with each status in turn."""
        deployment = render_document(
            "templates/webrtc-turn-server.yaml", VALUES,
            namespace="turn-test", kind="Deployment",
        )
        check = deployment["spec"]["template"]["spec"]["initContainers"][0]
        self.assertEqual(check["name"], "check-egress")
        with tempfile.TemporaryDirectory(dir=os.environ.get("TEST_TMPDIR")) as tmp:
            statuses = Path(tmp) / "statuses"
            statuses.write_text("".join(f"{status}\n" for status in probe_statuses))
            # Past the last status the stub fails, which ends the check.
            stubs = {
                "erl": f'status=$(head -n 1 "{statuses}"); sed 1d "{statuses}" > "{statuses}.next"\n'
                       f'mv "{statuses}.next" "{statuses}"\nexit "${{status:-1}}"\n',
                "sleep": "exit 0\n",
            }
            for name, body in stubs.items():
                stub = Path(tmp) / name
                stub.write_text("#!/bin/sh\n" + body)
                stub.chmod(0o755)
            result = subprocess.run(
                check["command"],
                env={
                    "PATH": tmp + os.pathsep + os.defpath,
                    **(env if env is not None else {
                        "KUBERNETES_SERVICE_HOST": "192.0.2.1", "KUBERNETES_SERVICE_PORT": "443",
                    }),
                },
                capture_output=True, text=True, timeout=60,
            )
            return result, statuses.read_text().split()

    def test_the_relay_starts_once_the_kubernetes_api_is_unreachable(self):
        # 10: reachable, 11: not. A policy that takes effect late is waited for.
        result, unused = self.run_egress_check([11, 10, 11, 11, 11, 10])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("egress is restricted", result.stdout)
        self.assertEqual(unused, ["10"])

    def test_the_relay_does_not_start_while_the_kubernetes_api_is_reachable(self):
        result, _ = self.run_egress_check([10] * 5)
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn("egress is restricted", result.stdout)
        self.assertEqual(result.stderr.count("NetworkPolicy for the TURN server is not enforced"), 5)

    def test_a_probe_that_cannot_run_keeps_the_relay_down(self):
        self.assertNotEqual(self.run_egress_check([127])[0].returncode, 0)
        self.assertNotEqual(self.run_egress_check([11] * 3, env={})[0].returncode, 0)


if __name__ == "__main__":
    unittest.main()
