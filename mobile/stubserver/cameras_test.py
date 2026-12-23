"""Live view as a client meets it. What a wrong client does has to show in an answer or in the report."""

from datetime import datetime, timedelta, timezone
import json
import os
from pathlib import Path
import unittest

from cameras import Cameras
from errors import Rejected
import explore_rows

CONTRACTS = Path(os.environ["CONTRACTS_BUILD_FILE"]).parent
ENTRANCE = "00000000-0000-4000-8000-600000000001"
OFFLINE = "00000000-0000-4000-8000-600000000002"
UNKNOWN = "00000000-0000-4000-8000-600000000003"
TILE = {"width": 640, "height": 360}
ANSWER = "v=0\r\nm=video 9 UDP/TLS/RTP/SAVPF 96\r\na=ice-ufrag:a\r\na=ice-pwd:b\r\na=fingerprint:sha-256 AB\r\n"
CANDIDATE = {"candidate": "candidate:1 1 udp 1 192.0.2.30 50000 typ host", "sdpMid": "0", "sdpMLineIndex": 0}


def example(name: str) -> dict:
    return json.loads((CONTRACTS / f"{name}.json").read_text("utf-8"))


class CamerasTest(unittest.TestCase):
    def setUp(self):
        self.now = datetime(2026, 1, 5, 12, tzinfo=timezone.utc)
        self.cameras = Cameras(explore_rows.cameras(self.now), lambda: self.now)

    def refused(self, error, call, *arguments):
        with self.assertRaises(Rejected) as caught:
            call(*arguments)
        self.assertEqual(error, caught.exception.body["error"])
        return caught.exception

    def open(self, camera=ENTRANCE):
        return self.cameras.open_relay({"camera_source_id": camera, "tile": TILE})

    def watch(self):
        """A relay and a viewer, opened as a client has to."""
        relay = self.open()["id"]
        self.cameras.show_relay(relay)
        self.refused("relay_session_activating", self.cameras.open_viewer, relay)
        return relay, self.cameras.open_viewer(relay)["viewer_session_id"]

    def test_the_answers_are_like_those_of_the_contract(self):
        pending = self.open()
        ready = self.cameras.show_relay(pending["id"])
        self.refused("relay_session_activating", self.cameras.open_viewer, pending["id"])
        for name, answer in (
            ("camera_relay_pending", pending),
            ("camera_relay_ready", ready),
            ("camera_webrtc_session", self.cameras.open_viewer(pending["id"])),
        ):
            with self.subTest(name=name):
                expected = example(name)["data"]
                self.assertEqual(expected.keys(), answer.keys())
                for key in ("status", "playback_state", "webrtc_enabled", "signaling_state", "ice_gathering_state"):
                    self.assertEqual(expected.get(key), answer.get(key), key)
        not_available = self.refused("snapshot_not_available", self.cameras.still, UNKNOWN)
        self.assertEqual(example("camera_snapshot_not_available").keys(), not_available.body.keys())

    def test_a_viewer_has_to_wait_for_the_relay(self):
        relay = self.open()["id"]
        self.refused("relay_session_activating", self.cameras.open_viewer, relay)
        self.cameras.is_silent = True
        self.assertEqual("pending", self.cameras.show_relay(relay)["playback_state"])
        self.cameras.is_silent = False
        self.assertEqual("ready", self.cameras.show_relay(relay)["playback_state"])

    def test_more_candidates_arrive_after_the_offer(self):
        relay, viewer = self.watch()
        shown = self.cameras.show_viewer(relay, viewer)
        self.assertEqual(("complete", 2), (shown["ice_gathering_state"], len(shown["remote_ice_candidates"])))

    def test_a_relay_stays_open_until_nobody_watches(self):
        relay, viewer = self.watch()
        self.assertEqual("active", self.cameras.close_relay(relay)["status"])
        self.cameras.close_viewer(relay, viewer)
        self.assertEqual("closed", self.cameras.close_relay(relay)["status"])
        [session] = self.cameras.report()
        self.assertEqual((False, 2, [TILE]), (session["open"], session["closes"], session["opens"]))

    def test_a_camera_has_one_relay_and_a_new_one_after_it_is_closed(self):
        first = self.open()["id"]
        self.assertEqual(first, self.open()["id"])
        self.cameras.close_relay(first)
        self.assertNotEqual(first, self.open()["id"])
        self.assertEqual([(False, 2), (True, 1)], [(s["open"], len(s["opens"])) for s in self.cameras.report()])

    def test_the_report_shows_a_viewer_that_is_closed_twice(self):
        relay, viewer = self.watch()
        self.cameras.close_viewer(relay, viewer)
        self.refused("viewer_session_not_found", self.cameras.close_viewer, relay, viewer)
        [session] = self.cameras.report()
        self.assertEqual([{"id": viewer, "open": False, "closes": 2}], session["viewers"])

    def test_the_budget_counts_what_is_open_here_and_elsewhere(self):
        self.cameras.in_use_elsewhere = 15
        relay = self.open()["id"]
        self.assertEqual({"limit": 16, "in_use": 16, "available": 0}, self.cameras.budget())
        self.refused("live_budget_exhausted", self.open, UNKNOWN)
        self.cameras.close_relay(relay)
        self.open(UNKNOWN)

    def test_a_removed_or_offline_camera_does_not_open(self):
        self.refused("agent_offline", self.open, OFFLINE)
        self.cameras.remove(ENTRANCE)
        self.refused("camera_retired", self.open)
        self.refused("camera_retired", self.cameras.still, ENTRANCE)

    def test_a_session_that_ended_has_nothing_to_watch(self):
        relay, viewer = self.watch()
        self.cameras.end_live()
        self.assertEqual("failed", self.cameras.show_relay(relay)["playback_state"])
        self.refused("viewer_session_not_found", self.cameras.show_viewer, relay, viewer)
        self.refused("relay_session_not_found", self.cameras.open_viewer, relay)

    def test_without_live_view_there_is_no_viewer(self):
        self.cameras.has_live_view = False
        relay = self.open()
        self.assertFalse(relay["webrtc_enabled"])
        self.refused("webrtc_unavailable", self.cameras.open_viewer, relay["id"])

    def test_what_a_wrong_client_sends_is_refused(self):
        relay, viewer = self.watch()
        for body in (
            {"tile": TILE},
            {"camera_source_id": ENTRANCE},
            {"camera_source_id": "camera-1", "tile": TILE},
            {"camera_source_id": ENTRANCE, "tile": {"width": 0, "height": 360}},
        ):
            with self.subTest(body=body):
                self.refused("invalid_request", self.cameras.open_relay, body)
        for candidates in (None, [], ["192.0.2.30"], [CANDIDATE] * 33):
            with self.subTest(candidates=candidates and len(candidates)):
                self.refused(
                    "invalid_request", self.cameras.add_candidates, relay, viewer, {"candidates": candidates}
                )
        self.refused("invalid_request", self.cameras.answer_viewer, relay, viewer, {"answer": ANSWER})
        self.refused("webrtc_unavailable", self.cameras.answer_viewer, relay, viewer, {"sdp": "v=0"})
        self.cameras.answer_viewer(relay, viewer, {"sdp": ANSWER})
        self.cameras.add_candidates(relay, viewer, {"candidates": [CANDIDATE] * 32})

    def test_a_still_says_when_it_was_taken_or_why_there_is_none(self):
        content, headers = self.cameras.still(ENTRANCE)
        self.assertEqual((b"\xff\xd8", b"\xff\xd9"), (content[:2], content[-2:]))
        self.assertEqual(self.now - timedelta(minutes=1), datetime.fromisoformat(headers["X-Camera-Captured-At"]))
        for camera, reason, retry in ((OFFLINE, "agent_offline", "60"), (UNKNOWN, "pending", "5")):
            with self.subTest(reason=reason):
                rejection = self.refused("snapshot_not_available", self.cameras.still, camera)
                self.assertEqual((reason, retry), (rejection.body["reason"], rejection.headers["Retry-After"]))
        # It was asked for, so the next one has it.
        self.cameras.still(UNKNOWN)


if __name__ == "__main__":
    unittest.main()
