"""The TURN relay's network isolation, over every policy of the release.

Kubernetes policies add up, so one chart-wide allow that also selects the relay
pods undoes their own policies: egress beyond the media pods and DNS, or ingress to
the status port. The chart is therefore rendered whole, under the widest chart-wide
settings.
"""

import unittest

from chart_render import render_release

TURN = "serviceradar-turn"
OWN_LABEL = "serviceradar.io/dedicated-network-policy"
VALUES = {
    "webrtc.iceCredentials.backend": "static_secret",
    "webrtc.iceCredentials.staticSecret.existingSecretName": "turn-shared-secret",
    "webrtc.turnServer.enabled": True,
    "webrtc.turnServer.externalHostname": "turn.example.com",
    "webrtc.turnServer.exposure": "service",
    "networkPolicy.enabled": True,
    "networkPolicy.podSelectorMatchAll": True,
    "networkPolicy.ingress.allowSameNamespace": True,
    "networkPolicy.egress.allowSameNamespace": True,
    "networkPolicy.egress.allowedCIDRs": ["0.0.0.0/0"],
    "networkPolicy.calicoLogDenied.enabled": True,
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


def calico_selects(selector: str, labels: dict) -> bool:
    """A single `label == 'value'` is evaluated. Anything else counts as selecting
    the relay unless it excludes pods with their own policies."""
    key, separator, value = selector.partition(" == ")
    if separator and " " not in key + value:
        return labels.get(key) == value.strip("'")
    return f"&& {OWN_LABEL} != 'true'" not in selector


class TurnRelayPoliciesTest(unittest.TestCase):
    def test_only_the_relays_own_policies_select_its_pods(self):
        release = render_release(VALUES, namespace="turn-test")
        labels = next(
            doc["spec"]["template"]["metadata"]["labels"]
            for doc in release
            if doc["kind"] == "Deployment" and doc["metadata"]["name"] == TURN
        )
        selecting = {"Egress": [], "Ingress": []}
        for doc in release:
            if doc["kind"] != "NetworkPolicy":
                continue
            spec = doc["spec"]
            if doc["apiVersion"].startswith("projectcalico.org/"):
                types, selected = spec["types"], calico_selects(spec["selector"], labels)
            else:
                types, selected = spec["policyTypes"], selects(spec["podSelector"], labels)
            for direction in types if selected else []:
                selecting[direction].append(doc["metadata"]["name"])

        self.assertCountEqual(
            selecting["Egress"], [f"{TURN}-media-egress", f"{TURN}-media-egress-calico"]
        )
        self.assertEqual(selecting["Ingress"], [f"{TURN}-ingress"])


if __name__ == "__main__":
    unittest.main()
