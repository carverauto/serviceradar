"""Drives the server binary over HTTP the way an app does."""

import base64
import hashlib
import http.client
import json
import os
from pathlib import Path
import socket
import struct
import subprocess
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
OPEN_ALERTS = "in:alerts status:(pending,escalated)"
# What the server answers from. Bazel runs the test in the root of the module.
DATA = Path("stubserver/data")


def challenge(verifier: str) -> str:
    return base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).decode().rstrip("=")


class _Table:
    """A table of a FlatBuffer: its slots are found through the list of offsets that it points to."""

    def __init__(self, data: bytes, place: int):
        self.data, self.place = data, place
        slots = place - struct.unpack_from("<i", data, place)[0]
        size = struct.unpack_from("<H", data, slots)[0]
        self.slots = struct.unpack_from(f"<{(size - 4) // 2}H", data, slots + 4)

    def _at(self, slot: int) -> int | None:
        return self.place + self.slots[slot] if slot < len(self.slots) and self.slots[slot] else None

    def number(self, slot: int, form: str, default=0):
        at = self._at(slot)
        return default if at is None else struct.unpack_from(form, self.data, at)[0]

    def _target(self, slot: int) -> int:
        at = self._at(slot)
        return at + struct.unpack_from("<I", self.data, at)[0]

    def table(self, slot: int) -> "_Table":
        return _Table(self.data, self._target(slot))

    def text(self, slot: int) -> str:
        at = self._target(slot)
        return self.data[at + 4 : at + 4 + struct.unpack_from("<I", self.data, at)[0]].decode()

    def tables(self, slot: int) -> list["_Table"]:
        at = self._target(slot)
        count = struct.unpack_from("<I", self.data, at)[0]
        places = (at + 4 + 4 * index for index in range(count))
        return [_Table(self.data, place + struct.unpack_from("<I", self.data, place)[0]) for place in places]

    def structs(self, slot: int, form: str) -> list[tuple]:
        at = self._target(slot)
        count, size = struct.unpack_from("<I", self.data, at)[0], struct.calcsize(form)
        return [struct.unpack_from(form, self.data, at + 4 + size * index) for index in range(count)]


def _root(data: bytes, start: int) -> _Table:
    return _Table(data, start + struct.unpack_from("<I", data, start)[0])


# Type numbers and slots from Schema.fbs and Message.fbs of https://github.com/apache/arrow/tree/main/format.
_TYPES = {(2, 64): "Int64", (3, 2): "Float64", 5: "Utf8", 6: "Boolean"}


def read_arrow(content: bytes) -> tuple[list[dict], list[list]]:
    """Reads an Arrow file with one record batch, written apart from the server's writer as a check of it."""
    assert content[:6] == content[-6:] == b"ARROW1"
    footer_length = struct.unpack_from("<i", content, len(content) - 10)[0]
    footer = _root(content, len(content) - 10 - footer_length)
    columns = []
    for field in footer.table(1).tables(1):
        number = field.number(2, "<B")
        detail = field.table(3)
        key = {2: (2, detail.number(0, "<i")), 3: (3, detail.number(0, "<h"))}.get(number, number)
        columns.append({"name": field.text(0), "type": _TYPES[key]})
    [(offset, metadata_length, _, _)] = footer.structs(3, "<qiiq")
    assert struct.unpack_from("<i", content, offset)[0] == -1
    message = _root(content, offset + 8)
    assert message.number(1, "<B") == 3
    batch = message.table(2)
    count, body = batch.number(0, "<q"), offset + metadata_length
    buffers = iter(batch.structs(2, "<qq"))

    def buffer() -> bytes:
        start, length = next(buffers)
        return content[body + start : body + start + length]

    def bit(bits: bytes, row: int) -> bool:
        return bool(bits[row // 8] >> (row % 8) & 1)

    cells = []
    for column, (length, nulls) in zip(columns, batch.structs(1, "<qq"), strict=True):
        assert length == count
        valid = buffer()
        match column["type"]:
            case "Int64" | "Float64":
                values = struct.unpack(f"<{count}{'q' if column['type'] == 'Int64' else 'd'}", buffer()[: 8 * count])
            case "Boolean":
                flags = buffer()
                values = [bit(flags, row) for row in range(count)]
            case "Utf8":
                ends, texts = struct.unpack(f"<{count + 1}i", buffer()[: 4 * (count + 1)]), buffer()
                values = [texts[ends[row] : ends[row + 1]].decode() for row in range(count)]
        cells.append([values[row] if not nulls or bit(valid, row) else None for row in range(count)])
    return columns, [list(row) for row in zip(*cells)] if cells else []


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
        ):
            with self.subTest(path=path):
                self.call(method, path, status=401)
                self.call(method, path, token="unknown", status=401)

    def test_a_token_counts_only_after_the_bearer_scheme(self):
        token = self.sign_in()["access_token"]
        for header in (token, f"Basic {token}", f"bearer {token}"):
            with self.subTest(header=header.split(" ")[0]):
                response = self.request("GET", BOOTSTRAP, headers={"Authorization": header})
                response.read()
                self.assertEqual(401, response.status)
        self.call("GET", BOOTSTRAP, token=token)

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

        kinds, layers = set(), 0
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
                            address = f"{path}/panels/{panel['id']}/layers/{layer['id']}/data"
                            self.check_layer(address, (entry["id"], panel["id"], layer["id"]), body, token)
                            layers += 1
        contract = {"value", "gauge", "availability", "series", "categories", "status_list", "table", "pivot", "map"}
        self.assertEqual(contract | {"radar", "starrocks_required"}, kinds)
        self.assertGreater(layers, 0)

    def check_layer(self, path, names, body, token):
        """Compares the answer with the file in the data directory that it is made from."""
        dashboard, panel, layer = names
        source = DATA / "layers" / dashboard / f"{panel}.{layer}"
        response = self.request("POST", path, json.dumps(body), {"Authorization": f"Bearer {token}"})
        content = response.read()
        self.assertEqual(200, response.status, path)
        self.assertEqual("application/vnd.apache.arrow.file", response.headers["Content-Type"], path)
        if source.with_name(source.name + ".arrow").exists():
            self.assertEqual(source.with_name(source.name + ".arrow").read_bytes(), content, path)
            self.assertEqual("0", response.headers["x-serviceradar-unplaced"], path)
            return
        table = json.loads(source.with_name(source.name + ".json").read_text("utf-8"))
        self.assertEqual(str(table.get("unplaced", 0)), response.headers["x-serviceradar-unplaced"], path)
        self.assertEqual((table["columns"], table["rows"]), read_arrow(content), path)

    def test_dashboards_answer_only_under_their_own_address(self):
        token = self.sign_in()["access_token"]
        body = {"variables": {}, "time": None}
        self.call("GET", f"/authored/{HOME}", status=404)
        self.call("GET", f"{DASHBOARDS}//tiles/light/2/1/1.png", token=token, status=404)
        self.call("POST", f"{DASHBOARDS}/package/{HOME}/panels/cpu/data", body, token, status=404)
        self.call("POST", f"{DASHBOARDS}/authored/site-map/panels/sites-map/data", body, token, status=404)
        self.call("POST", f"{DASHBOARDS}/package/site-map/panels/sites-map/data", body, token)

    def test_a_tile_is_a_picture(self):
        response = self.request("GET", "/tiles/light/2/1/1.png")
        content = response.read()
        self.assertEqual((200, "image/png"), (response.status, response.headers["Content-Type"]))
        self.assertEqual((b"\x89PNG\r\n\x1a\n", (256, 256)), (content[:8], struct.unpack(">II", content[16:24])))

    def test_a_fault_can_hit_every_tile(self):
        self.add_fault("/tiles/", status=503)
        for path in ("/tiles/light/2/1/1.png", "/tiles/dark/3/0/5.png"):
            self.call("GET", path, status=503)
        self.call("GET", BOOTSTRAP, status=401)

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

    def test_a_held_request_is_answered_after_the_release(self):
        self.add_fault("/tiles/", hold=True)
        connections = [http.client.HTTPConnection("127.0.0.1", self.port, timeout=20) for _ in range(2)]
        for x, connection in enumerate(connections):
            self.addCleanup(connection.close)
            connection.request("GET", f"/tiles/light/2/{x}/1.png")
        connections[0].sock.settimeout(0.5)
        with self.assertRaises(TimeoutError):
            connections[0].getresponse()
        self.call("POST", "/_stub/release")
        self.assertEqual(200, connections[1].getresponse().status)
        self.assertEqual(200, self.request("GET", "/tiles/light/2/0/1.png").status)

    def test_it_listens_on_one_loopback_address_only(self):
        # On Linux every 127.x.x.x address reaches this machine.
        with self.assertRaises(OSError):
            socket.create_connection(("127.0.0.2", self.port), timeout=5).close()

    def test_a_misspelled_fault_is_refused(self):
        self.call("POST", "/_stub/faults", {"path": "/oauth/token", "stat": 503}, status=400)


if __name__ == "__main__":
    unittest.main()
