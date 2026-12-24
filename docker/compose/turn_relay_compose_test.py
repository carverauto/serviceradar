"""The Compose TURN relay reaches core-elx and nothing else.

Compose has no NetworkPolicy. What keeps an internet-facing relay away from the
database and the other services is the network it is attached to, and what it could
leak is what it mounts. Both are single lines that an unrelated edit can change.
"""

import unittest
from pathlib import Path

import yaml

REPO = Path(__file__).resolve().parents[2]
RELAY = "turn-relay"


class TurnRelayComposeTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.services = yaml.safe_load((REPO / "docker-compose.yml").read_text())["services"]
        cls.relay = cls.services[RELAY]

    def environment(self, service):
        return dict(entry.split("=", 1) for entry in self.services[service]["environment"])

    def test_shares_a_network_with_core_elx_only(self):
        members = {
            name
            for name, service in self.services.items()
            if set(service.get("networks", ["default"])) & set(self.relay["networks"])
        }
        self.assertEqual(members, {RELAY, "core-elx"})
        self.assertNotIn("network_mode", self.relay)

    def test_publishes_the_client_ports_only(self):
        self.assertCountEqual(
            self.relay["ports"], ["3478:3478/udp", "3478:3478/tcp", "5349:5349/tcp"]
        )

    def test_mounts_only_its_secret_and_certificate_read_only(self):
        self.assertCountEqual(
            self.relay["volumes"],
            [
                "webrtc-turn-secret:/etc/serviceradar/webrtc-turn:ro",
                "${TURN_TLS_DIR:-webrtc-turn-tls}:/etc/serviceradar/webrtc-turn-tls:ro",
            ],
        )

    def test_admits_the_ports_core_elx_binds(self):
        relay = self.environment(RELAY)
        media = f"{relay['TURN_RELAY_MEDIA_PORT_MIN']}-{relay['TURN_RELAY_MEDIA_PORT_MAX']}"
        self.assertEqual(
            self.environment("core-elx")["SERVICERADAR_WEBRTC_MEDIA_PORT_RANGE"],
            f"${{TURN_EXTERNAL_HOSTNAME:+{media}}}",
        )

    def test_core_elx_collects_its_status_when_the_relay_is_set_up(self):
        self.assertEqual(
            self.environment("core-elx")["SERVICERADAR_WEBRTC_RELAY_STATUS_ADDRESS"],
            f"${{TURN_EXTERNAL_HOSTNAME:+{RELAY}:9478}}",
        )
        # The status names the relay by its host name, which defaults to a new
        # container id after every recreation.
        self.assertEqual(self.relay["hostname"], RELAY)

    def test_is_off_in_the_default_stack(self):
        self.assertEqual(self.relay["profiles"], ["turn"])


if __name__ == "__main__":
    unittest.main()
