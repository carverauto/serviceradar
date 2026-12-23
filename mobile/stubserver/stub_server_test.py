"""Drives the server binary over HTTP the way an app does."""

import base64
import hashlib
import http.client
import json
import os
import socket
import struct
import subprocess
import time
import unittest
from urllib.parse import parse_qs, urlencode, urlsplit

REDIRECT_URI = "com.serviceradar.mobile:/oauth/callback"
CLIENT = {"client_id": "serviceradar-mobile"}
VERIFIER = "stub-server-test-verifier-with-enough-characters"
HOME = "00000000-0000-4000-8000-000000000002"
SITE01 = "00000000-0000-4000-8000-000000000010"
BOOTSTRAP = "/api/mobile/v1/bootstrap"
DASHBOARDS = "/api/mobile/v1/dashboards"
ALERT = "/api/mobile/v1/alerts/00000000-0000-4000-8000-300000000001"
ENTRANCE = "00000000-0000-4000-8000-600000000001"
RELAYS = "/api/camera-relay-sessions"
OPEN_ALERTS = "in:alerts status:(pending,escalated)"


def challenge(verifier: str) -> str:
    return base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).decode().rstrip("=")


class StubServerTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.process = subprocess.Popen([os.path.abspath(os.environ["STUB_SERVER"])], stdout=subprocess.PIPE, text=True)
        cls.addClassCleanup(cls.stop)
        cls.port = int(cls.process.stdout.readline())

    @classmethod
    def stop(cls):
        cls.process.terminate()
        cls.process.wait()
        cls.process.stdout.close()

    def setUp(self):
        self.call("POST", "/_stub/reset")

    def request(self, method, path, body=None, headers=None):
        connection = http.client.HTTPConnection("127.0.0.1", self.port, timeout=20)
        self.addCleanup(connection.close)
        connection.request(method, path, body, headers or {})
        return connection.getresponse()

    def call(self, method, path, body=None, token=None, status=200):
        """Sends JSON, or a form to /oauth, and returns the decoded answer."""
        encode = urlencode if path.startswith("/oauth/") else json.dumps
        encoded = None if body is None else encode(body)
        response = self.request(method, path, encoded, {"Authorization": f"Bearer {token}"} if token else {})
        content = response.read()
        self.assertEqual(status, response.status, path)
        return json.loads(content) if content else None

    def authorize(self, **changes):
        """Returns the query of the callback that the browser is sent to."""
        params = {
            "response_type": "code",
            "redirect_uri": REDIRECT_URI,
            "scope": "mobile",
            "state": "state 1",
            "code_challenge": challenge(VERIFIER),
            "code_challenge_method": "S256",
            "installation_id": "00000000-0000-4000-8000-0000000000aa",
            "device_name": "Test phone",
        }
        response = self.request("GET", "/oauth/authorize?" + urlencode(CLIENT | params | changes))
        self.assertEqual(302, response.status)
        target, _, query = response.headers["Location"].partition("?")
        self.assertEqual(REDIRECT_URI, target)
        return {name: value for name, [value] in parse_qs(query).items()}

    def exchange(self, code, verifier=VERIFIER, status=200):
        form = {"grant_type": "authorization_code", "code": code, "redirect_uri": REDIRECT_URI}
        return self.call("POST", "/oauth/token", CLIENT | form | {"code_verifier": verifier}, status=status)

    def refresh(self, tokens, status=200):
        form = {"grant_type": "refresh_token", "refresh_token": tokens["refresh_token"]}
        return self.call("POST", "/oauth/token", CLIENT | form, status=status)

    def sign_in(self):
        return self.exchange(self.authorize()["code"])

    def add_fault(self, path, **fault):
        self.call("POST", "/_stub/faults", {"path": path} | fault)

    def test_sign_in_refresh_and_sign_out(self):
        discovery = self.call("GET", "/.well-known/serviceradar/mobile")
        self.assertEqual((True, REDIRECT_URI), (discovery["sign_in"]["available"], discovery["oauth"]["redirect_uri"]))

        callback = self.authorize()
        self.assertEqual("state 1", callback["state"])
        first = self.exchange(callback["code"])
        self.assertEqual("invalid_grant", self.exchange(callback["code"], status=400)["error"])
        self.assertEqual(
            "operator@example.com", self.call("GET", BOOTSTRAP, token=first["access_token"])["user"]["email"]
        )

        second = self.refresh(first)
        self.assertNotEqual(first["refresh_token"], second["refresh_token"])
        self.call("GET", BOOTSTRAP, token=second["access_token"])

        self.call("POST", "/oauth/revoke", CLIENT | {"token": second["refresh_token"]})
        self.call("GET", BOOTSTRAP, token=second["access_token"], status=401)
        self.assertEqual("invalid_grant", self.refresh(second, status=400)["error"])

    def test_a_code_needs_the_verifier_of_its_own_challenge(self):
        code = self.authorize()["code"]
        self.assertEqual("invalid_grant", self.exchange(code, verifier=VERIFIER + "x", status=400)["error"])
        self.exchange(code)

    def test_authorize_checks_what_the_app_sends(self):
        for change, error in (
            ({"code_challenge_method": "plain"}, "invalid_request"),
            ({"code_challenge": "short"}, "invalid_request"),
            ({"scope": "read"}, "invalid_scope"),
            ({"installation_id": "phone"}, "invalid_request"),
            ({"device_name": " "}, "invalid_request"),
        ):
            with self.subTest(change=change):
                callback = self.authorize(**change)
                self.assertEqual((error, "state 1"), (callback["error"], callback["state"]))
                self.assertNotIn("code", callback)

    def test_authorize_never_redirects_to_an_unknown_address(self):
        for change in ({"redirect_uri": "https://host01.example.com/"}, {"client_id": "other"}):
            with self.subTest(change=change):
                params = {"response_type": "code", "redirect_uri": REDIRECT_URI} | CLIENT | change
                self.call("GET", "/oauth/authorize?" + urlencode(params), status=400)

    def test_every_api_path_needs_a_token(self):
        for method, path in (
            ("GET", BOOTSTRAP),
            ("GET", DASHBOARDS),
            ("POST", "/api/query"),
            ("GET", "/api/srql/catalog"),
            ("POST", f"{ALERT}/resolve"),
            ("GET", f"/api/cameras/{ENTRANCE}/snapshot"),
            ("POST", RELAYS),
            ("POST", f"/api/mobile/v1/cameras/{ENTRANCE}/playback"),
        ):
            with self.subTest(path=path):
                self.call(method, path, status=401)
                self.call(method, path, token="unknown", status=401)

    def test_browsing_reaches_every_dashboard_and_panel(self):
        token = self.sign_in()["access_token"]
        pending, seen = [None], []
        while pending:
            folder = pending.pop()
            page = 0
            while page is not None:
                query = urlencode({"page": page} | ({"folder": folder} if folder else {}))
                level = self.call("GET", f"{DASHBOARDS}?{query}", token=token)
                pending += [child["id"] for child in level["folders"]]
                seen += [(entry, entry["folder_id"]) for entry in level["dashboards"] + level["templates"]]
                page = level["next_page"]

        kinds = set()
        for entry, folder in seen:
            if entry["type"] == "package" and not entry["native"]:
                continue
            path = f"{DASHBOARDS}/{entry['type']}/{entry['id']}"
            definition = self.call("GET", path + (f"?folder={folder}" if folder else ""), token=token)
            self.assertEqual(entry["title"], definition["title"])
            for panel in definition["panels"]:
                body = {"folder": folder, "variables": {}, "time": None}
                answer = self.call("POST", f"{path}/panels/{panel['id']}/data", body, token=token)
                self.assertEqual((panel["id"], panel["type"]), (answer["panel_id"], answer["type"]))
                self.assertNotEqual(answer["data"] is None, answer["error"] is None)
                kinds.add(answer["data"]["kind"] if answer["data"] else answer["error"]["code"])
                if panel["type"] == "map":
                    for layer in answer["data"]["layers"]:
                        if layer["type"] in ("scatterplot", "text", "line", "arc"):
                            self.check_layer(f"{path}/panels/{panel['id']}/layers/{layer['id']}/data", body, token)
        contract = {"value", "gauge", "availability", "series", "categories", "status_list", "table", "pivot", "map"}
        self.assertEqual(contract | {"radar", "starrocks_required"}, kinds)

    def check_layer(self, path, body, token):
        response = self.request("POST", path, json.dumps(body), {"Authorization": f"Bearer {token}"})
        content = response.read()
        self.assertEqual("application/vnd.apache.arrow.file", response.headers["Content-Type"], path)
        self.assertEqual((b"ARROW1", b"ARROW1"), (content[:6], content[-6:]), path)

    def test_a_tile_is_a_picture(self):
        response = self.request("GET", "/tiles/light/2/1/1.png")
        content = response.read()
        self.assertEqual("image/png", response.headers["Content-Type"])
        self.assertEqual((b"\x89PNG\r\n\x1a\n", (256, 256)), (content[:8], struct.unpack(">II", content[16:24])))

    def test_a_favourite_shows_everywhere_until_a_reset(self):
        def favourites():
            token = self.sign_in()["access_token"]
            return [entry["title"] for entry in self.call("GET", DASHBOARDS, token=token)["favorites"]]

        before = favourites()
        token = self.sign_in()["access_token"]
        self.call("POST", f"{DASHBOARDS}/favorite", {"type": "authored", "id": HOME, "favorite": False}, token)
        self.assertEqual((["SITE01 overview"], []), (before, favourites()))
        token = self.sign_in()["access_token"]
        self.assertFalse(self.call("GET", f"{DASHBOARDS}/authored/{HOME}", token=token)["favorite"])
        found = self.call("GET", f"{DASHBOARDS}/search?q=site01", token=token)
        self.assertEqual([False], [entry["favorite"] for entry in found["dashboards"]])
        self.assertEqual([SITE01], [folder["id"] for folder in found["folders"]])
        self.call("POST", "/_stub/reset")
        self.assertEqual(before, favourites())

    def query(self, text, token, **options):
        return self.call("POST", "/api/query", {"query": text, "limit": 100} | options, token)

    def test_query_pages(self):
        token = self.sign_in()["access_token"]
        first = self.query("in:devices sort:hostname:asc", token)
        second = self.query("in:devices sort:hostname:asc", token, cursor=first["pagination"]["next_cursor"])
        self.assertEqual("host20.example.com", first["results"][-1]["hostname"])
        self.assertEqual("host21.example.com", second["results"][0]["hostname"])

    def test_flows_come_with_starrocks_until_a_reset(self):
        def flows(status):
            token = self.sign_in()["access_token"]
            answer = self.call("POST", "/api/query", {"query": "in:flows time:last_1h"}, token, status)
            [feature] = [f for f in self.call("GET", BOOTSTRAP, token=token)["features"] if f["id"] == "flows"]
            return feature["available"], bool(answer.get("results"))

        self.assertEqual((False, False), flows(status=400))
        self.call("POST", "/_stub/starrocks")
        self.assertEqual((True, True), flows(status=200))
        self.call("POST", "/_stub/reset")
        self.assertEqual((False, False), flows(status=400))

    def test_a_changed_alert_stays_so_until_a_reset(self):
        def first_open():
            return self.query(OPEN_ALERTS, self.sign_in()["access_token"])["results"][0]["id"]

        self.assertEqual(ALERT.split("/")[-1], first_open())
        answer = self.call("POST", f"{ALERT}/acknowledge", {}, self.sign_in()["access_token"])
        self.assertEqual((True, "acknowledged"), (answer["applied"], answer["alert"]["status"]))
        self.assertNotEqual(ALERT.split("/")[-1], first_open())
        self.call("POST", "/_stub/reset")
        self.assertEqual(ALERT.split("/")[-1], first_open())

    def test_a_story_reaches_an_app_that_is_signed_in(self):
        token = self.sign_in()["access_token"]

        def state():
            found = self.query('in:devices stats:"count() as devices by availability"', token)["results"]
            permissions = self.call("GET", BOOTSTRAP, token=token)["permissions"]
            return [row["devices"] for row in found], "observability.alerts.view" in permissions

        before = state()
        self.call("POST", "/_stub/story", {"name": "outage"})
        self.assertEqual(([200, 12, 2], True), state())
        self.call("POST", "/_stub/story", {"name": "outrage"}, status=400)
        self.assertEqual(([200, 12, 2], True), state())
        self.call("POST", "/_stub/story", {"name": "only_cameras"})
        permissions = self.call("GET", BOOTSTRAP, token=token)["permissions"]
        self.assertTrue(all(name.startswith("devices.cameras.") for name in permissions))
        self.call("POST", "/_stub/story", {"name": "default"})
        self.assertEqual(before, state())

    def test_a_story_with_more_cameras_has_their_pictures_and_recordings(self):
        headers = {"Authorization": f"Bearer {self.sign_in()['access_token']}"}
        last = "/api/cameras/00000000-0000-4000-8000-600000002339"
        self.assertEqual(404, self.request("GET", f"{last}/snapshot", headers=headers).status)
        self.call("POST", "/_stub/story", {"name": "very_many"})
        self.assertEqual(200, self.request("GET", f"{last}/snapshot", headers=headers).status)
        self.assertEqual(200, self.request("GET", f"{last}/timeline?from_us=0&to_us=1", headers=headers).status)

    def test_a_camera_opens_signals_and_closes(self):
        token = self.sign_in()["access_token"]
        still = self.request("GET", f"/api/cameras/{ENTRANCE}/snapshot", headers={"Authorization": f"Bearer {token}"})
        self.assertEqual((200, "image/jpeg"), (still.status, still.headers["Content-Type"]))
        self.assertIsNotNone(still.headers["X-Camera-Captured-At"])

        tile = {"width": 640, "height": 360}
        relay = self.call("POST", RELAYS, {"camera_source_id": ENTRANCE, "tile": tile}, token, 201)["data"]
        path = f"{RELAYS}/{relay['id']}"
        self.assertEqual("ready", self.call("GET", path, token=token)["data"]["playback_state"])
        signaling = relay["webrtc_signaling_path"]
        self.call("POST", signaling, {}, token, 409)
        viewer = self.call("POST", signaling, {}, token, 201)["data"]
        watching = f"{signaling}/{viewer['viewer_session_id']}"
        # Its own offer has all that an answer needs.
        self.call("POST", f"{watching}/answer", {"sdp": viewer["offer_sdp"]}, token)
        self.call("POST", f"{watching}/candidates", {"candidates": viewer["remote_ice_candidates"]}, token)
        self.call("GET", watching, token=token)

        def is_open():
            [session] = self.call("GET", "/_stub/live")["sessions"]
            return session["open"], [seen["open"] for seen in session["viewers"]]

        self.assertEqual((True, [True]), is_open())
        self.call("DELETE", watching, token=token)
        self.call("POST", f"{path}/close", {}, token)
        self.assertEqual((False, [False]), is_open())

    def test_only_the_ticket_opens_a_recording_and_no_log_has_it(self):
        token = self.sign_in()["access_token"]
        now = int(time.time()) * 1_000_000
        window = {"from_us": str(now - 2 * 3_600_000_000), "to_us": str(now)}
        timeline = self.call("GET", f"/api/cameras/{ENTRANCE}/timeline?{urlencode(window)}", token=token)["data"]
        block = timeline["blocks"][0]
        window = {"from_us": block["timeline_start_us"], "to_us": block["timeline_end_us"]}
        playback = f"/api/mobile/v1/cameras/{ENTRANCE}/playback"
        path = self.call("POST", playback, window, token, 201)["data"]["playlist_path"]
        response = self.request("GET", path)
        self.assertEqual((200, "application/vnd.apple.mpegurl"), (response.status, response.headers["Content-Type"]))
        self.call("GET", path.partition("?")[0], token=token, status=403)
        self.assertNotIn("media_token", json.dumps(self.call("GET", "/_stub/requests")))

        self.call("POST", "/_stub/tickets/expire")
        self.assertEqual({"error": "media_ticket_refused"}, self.call("GET", path, status=403))

    def test_the_cameras_can_change_until_a_reset(self):
        def seen():
            token = self.sign_in()["access_token"]
            features = self.call("GET", BOOTSTRAP, token=token)["features"]
            [live] = [feature["reason"] for feature in features if feature["id"] == "camera_live_view"]
            return live, len(self.query(f'in:camera_sources id:"{ENTRANCE}"', token)["results"])

        before = seen()
        self.assertEqual((None, 1), before)
        token = self.sign_in()["access_token"]
        relay = self.call("POST", RELAYS, {"camera_source_id": ENTRANCE, "tile": {"width": 1, "height": 1}}, token, 201)
        self.call("POST", "/_stub/live/end")
        path = f"{RELAYS}/{relay['data']['id']}"
        self.assertEqual("failed", self.call("GET", path, token=token)["data"]["playback_state"])
        self.call("POST", "/_stub/cameras/remove", {"camera_source_id": ENTRANCE})
        self.call("POST", "/_stub/live", {"available": False})
        self.assertEqual(("webrtc_disabled", 0), seen())
        self.call("POST", "/_stub/reset")
        self.assertEqual((before, []), (seen(), self.call("GET", "/_stub/live")["sessions"]))

    def test_the_editor_gets_words_that_the_queries_know(self):
        self.call("POST", "/_stub/starrocks")
        token = self.sign_in()["access_token"]
        catalog = self.call("GET", "/api/srql/catalog", token=token)
        for entity, words in catalog["entities"].items():
            if entity == "timeseries_metrics":
                continue
            for field in words["fields"]["filter"]:
                with self.subTest(entity=entity, field=field):
                    self.query(f"in:{entity} {field}:x", token)

    def test_a_fault_can_be_for_the_queries_of_one_entity(self):
        token = self.sign_in()["access_token"]
        self.add_fault("/api/query in:logs", status=503, times=1)
        self.query("in:devices", token)
        self.call("POST", "/api/query", {"query": "time:last_1h in:logs"}, token, status=503)
        self.query("in:logs", token)

    def test_a_fault_can_be_for_one_page(self):
        token = self.sign_in()["access_token"]
        self.add_fault("/api/query in:logs cursor:20", status=503, times=1)
        self.query("in:logs", token)
        self.query("in:devices", token, cursor="20")
        self.call("POST", "/api/query", {"query": "in:logs", "cursor": "20"}, token, status=503)
        self.query("in:logs", token, cursor="20")

    def test_a_dropped_action_was_done(self):
        token = self.sign_in()["access_token"]
        self.add_fault(f"{ALERT}/resolve", drop=True, times=1)
        with self.assertRaises(http.client.RemoteDisconnected):
            self.call("POST", f"{ALERT}/resolve", {}, token)
        self.assertFalse(self.call("POST", f"{ALERT}/resolve", {}, token)["applied"])

    def test_a_test_can_see_what_was_asked(self):
        token = self.sign_in()["access_token"]
        self.add_fault("/api/query", status=503)
        self.call("POST", "/api/query", {"query": "in:logs"}, token, status=503)
        self.call("GET", f"{DASHBOARDS}?page=0", token=token)
        requests = self.call("GET", "/_stub/requests")["requests"]
        self.assertEqual(
            [
                {"method": "GET", "path": "/oauth/authorize"},
                {"method": "POST", "path": "/oauth/token"},
                {"method": "POST", "path": "/api/query", "query": {}, "body": {"query": "in:logs"}},
                {"method": "GET", "path": DASHBOARDS, "query": {"page": "0"}, "body": None},
            ],
            requests,
        )
        self.call("POST", "/_stub/reset")
        self.assertEqual([], self.call("GET", "/_stub/requests")["requests"])

    def test_bad_requests_and_unknown_names(self):
        token = self.sign_in()["access_token"]
        panel = f"{DASHBOARDS}/authored/{HOME}/panels/cpu/data"
        self.call("POST", panel, {"time": "yesterday"}, token, status=400)
        self.call("POST", panel, {"variables": {"limit": 10}}, token, status=400)
        self.call("POST", "/api/query", {"query": "devices"}, token, status=400)
        self.call("GET", f"{DASHBOARDS}?folder=..%2Fbootstrap", token=token, status=404)
        self.call("GET", f"{DASHBOARDS}/authored/missing", token=token, status=404)
        self.call("GET", "/api/admin/users", token=token, status=404)

    def test_a_status_fault_answers_without_doing_the_work(self):
        tokens = self.sign_in()
        self.add_fault("/oauth/token", status=503, error="temporarily_unavailable", retry_after=7, times=1)
        response = self.request("POST", "/oauth/token", "")
        self.assertEqual((503, "7"), (response.status, response.headers["Retry-After"]))
        self.call("GET", BOOTSTRAP, token=tokens["access_token"])
        self.refresh(tokens)

    def test_a_dropped_answer_is_lost_after_the_work(self):
        token = self.sign_in()["access_token"]
        self.add_fault(f"{DASHBOARDS}/favorite", drop=True, times=1)
        with self.assertRaises(http.client.RemoteDisconnected):
            self.call("POST", f"{DASHBOARDS}/favorite", {"type": "authored", "id": HOME, "favorite": False}, token)
        self.assertEqual([], self.call("GET", DASHBOARDS, token=token)["favorites"])

    def test_a_delay_holds_back_only_its_own_path(self):
        self.add_fault(BOOTSTRAP, delay_ms=300_000)
        connection = http.client.HTTPConnection("127.0.0.1", self.port, timeout=0.5)
        self.addCleanup(connection.close)
        connection.request("GET", BOOTSTRAP)
        with self.assertRaises(TimeoutError):
            connection.getresponse()
        self.call("GET", "/.well-known/serviceradar/mobile")

    def test_it_listens_on_one_loopback_address_only(self):
        # On Linux every 127.x.x.x address reaches this machine.
        with self.assertRaises(OSError):
            socket.create_connection(("127.0.0.2", self.port), timeout=5).close()

    def test_a_misspelled_fault_is_refused(self):
        self.call("POST", "/_stub/faults", {"path": "/oauth/token", "stat": 503}, status=400)


if __name__ == "__main__":
    unittest.main()
