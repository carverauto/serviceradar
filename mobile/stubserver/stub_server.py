"""A ServiceRadar installation for UI tests: stub_server.py [--data DIR] [--port N] [--story NAME]

It listens on 127.0.0.1 only and prints its port, alone on the first line. Sign-in needs no
user: /oauth/authorize goes straight back to the app with a code. With --sign-in-page it shows a
page with a link "Allow" first, because browsers open an app only after a tap. With --certificate
and --key it answers https, which is all the apps accept. --log-connections writes the log that
connections.py describes to the standard error.

These endpoints are for the test itself:

  POST /_stub/faults    makes requests to one path fail:
      {"path": "/oauth/token",  all queries have one path, so "/api/query in:logs" is that of the logs
                                and "/api/query in:logs cursor:20" that of their page at this cursor
       "delay_ms": 500,          wait before answering
       "status": 503,            answer this instead of doing the work
       "error": "invalid_grant", the error code in that answer
       "retry_after": 5,         the Retry-After header of that answer
       "drop": true,             do the work, then close the connection without an answer
       "times": 1}               how many requests; without it, every one until a reset
  GET  /_stub/requests  the requests since the reset, from the first one, also those that failed:
      {"requests": [{"method": "POST", "path": "/api/query", "query": {}, "body": {"query": "in:logs"}}]}
      Those that are not to /api/ hold secrets, and have only a method and a path.
  POST /_stub/starrocks gives the installation StarRocks, and with it flows, until a reset
  POST /_stub/reset     forgets the faults, sessions, favourites, requests and what was done to alerts and cameras,
                        and goes back to the first story
  POST /_stub/story     tells another story, as if it happened now: {"name": "outage"}
      The user stays signed in, so an open app shows it when it asks again: after a minute, or when the user
      pulls the page down. Choosing a story again starts it from the beginning.
        default       the 45 hosts and 32 alerts that the UI tests know. --story chooses another one to begin with
        outage        12 of 214 devices went offline at Porto 17 minutes ago, and nobody acknowledged it.
                      Acknowledge, Snooze and Resolve do what they do on a real installation
        calm          everything is online, and no alert is open
        devices       as outage, for the pages of devices: core-sw-02 has 48 ports with faults, acc-sw-09 has none,
                      db-02 has an agent, badge-srv-04 sends no data any more, and of meter-01 nothing was ever heard
        fault         one access point is offline
        unknown       two devices send no data any more, and everything else is online
        warnings      no device is offline, and two warnings are open
        three_sites   71 devices are offline at 3 sites, with a critical alert for each
        very_many     312 of the 1,940 devices at Lisbon are offline, of 12,480 at 140 sites. 318 alerts are open,
                      and 24 more are snoozed. It has 2,340 cameras, and only this story has other cameras
        no_sites      as outage, but no device has a site
        one_site      64 devices at one site, all online
        empty         no devices and no alerts
        only_cameras  the user may see the cameras and nothing else. The apps ask for the rights at their start and
                      when they come back to the front
      A server that cannot be reached is a fault with "drop", and a slow one has a "delay_ms".

      curl --insecure --data '{"name": "calm"}' https://localhost:8443/_stub/story

SITE01 gate 05 has a long and a short gap in its recordings, and gates 06 and 22 were never recorded. Gate 22 is
offline and still has a picture, from before it stopped.

And for the cameras. No video flows over WebRTC, so live view stays at "Connecting":

  GET  /_stub/live      every live session since the reset. A test proves with it that the app closed all it opened:
      {"sessions": [{"id": "...", "camera_source_id": "...", "open": false, "closes": 1,
                     "opens": [{"width": 1280, "height": 720}],
                     "viewers": [{"id": "...", "open": false, "closes": 1}]}]}
  POST /_stub/live      changes live view, by the names that are in the body:
      {"available": false,      whether the installation offers live view
       "silent": true}          no relay gets ready as long as this is so
  POST /_stub/live/end          the live sessions end, as when a camera stops
  POST /_stub/cameras/remove    {"camera_source_id": "..."} takes a camera away
  POST /_stub/tickets/expire    ends the tickets for recordings that were given out
"""

import argparse
from dataclasses import dataclass, field
from html import escape
from http.server import BaseHTTPRequestHandler
import json
from pathlib import Path
import socket
import ssl
import threading
import time
from urllib.parse import parse_qsl, urlsplit

from cameras import Cameras
from catalog import Catalog
from connections import ConnectionServer
from errors import BadRequest, NotFound, Rejected
from explore import Explore
from recordings import Recordings
from sign_in import Grant, Refused, SignIn
import srql
import story
from tiles import tile

DASHBOARDS = "/api/mobile/v1/dashboards"
QUERY = "/api/query"
RELAYS = "/api/camera-relay-sessions"
MEDIA = "/api/mobile/v1/media/cameras/"
# What the apps open in the browser.
WEB_PAGES = (
    *("/alerts/", "/cameras/", "/dashboard/", "/dashboards/", "/devices/", "/events/", "/logs/"),
    "/observability/traces/",
)


@dataclass
class Reply:
    status: int
    # JSON, the HTML of a page, or a file with the type that is in the headers.
    body: dict | str | bytes | None = None
    headers: dict[str, str] = field(default_factory=dict)


@dataclass
class Fault:
    path: str
    delay_ms: int = 0
    status: int | None = None
    error: str = "stub_fault"
    retry_after: int | None = None
    drop: bool = False
    times: int | None = None

    def reply(self) -> Reply:
        headers = {} if self.retry_after is None else {"Retry-After": str(self.retry_after)}
        return Reply(self.status, {"error": self.error}, headers)


class Installation:
    """What the server remembers between requests. Handlers run in threads of their own."""

    def __init__(self, data: Path, asks: bool, story: str):
        self._data = data
        self._asks = asks
        self._story = story
        self._lock = threading.Lock()
        self.reset()

    def reset(self):
        with self._lock:
            self._sign_in = SignIn()
            self._catalog = Catalog(self._data)
            self._explore = Explore(name=self._story)
            self._catalog.only_cameras = self._explore.only_cameras
            self._cameras = Cameras(self._explore.cameras)
            self._recordings = Recordings(self._explore.cameras)
            self._faults: list[Fault] = []
            self._requests: list[dict] = []

    def add_starrocks(self):
        with self._lock:
            self._catalog.has_starrocks = self._explore.has_starrocks = True

    def tell(self, name: str):
        with self._lock:
            self._explore.tell(name)
            self._catalog.only_cameras = self._explore.only_cameras
            self._cameras.know(self._explore.cameras)
            self._recordings.know(self._explore.cameras)

    def live(self) -> list[dict]:
        with self._lock:
            return self._cameras.report()

    def change_live(self, available: bool | None = None, silent: bool | None = None):
        with self._lock:
            if available is not None:
                self._catalog.has_live_view = self._cameras.has_live_view = available
            if silent is not None:
                self._cameras.is_silent = silent

    def end_live(self):
        with self._lock:
            self._cameras.end_live()

    def remove_camera(self, camera_source_id: str):
        with self._lock:
            self._cameras.remove(camera_source_id)

    def expire_tickets(self):
        with self._lock:
            self._recordings.expire_tickets()

    def add_fault(self, fault: Fault):
        with self._lock:
            self._faults.append(fault)

    @property
    def requests(self) -> list[dict]:
        with self._lock:
            return list(self._requests)

    def record(self, request: dict):
        with self._lock:
            self._requests.append(request)

    def take_fault(self, paths: set[str]) -> Fault | None:
        with self._lock:
            fault = next((fault for fault in self._faults if fault.path in paths), None)
            if fault and fault.times is not None:
                fault.times -= 1
                if fault.times <= 0:
                    self._faults.remove(fault)
            return fault

    def answer(self, method: str, path: str, query: dict, body: bytes, bearer: str) -> Reply:
        with self._lock:
            try:
                if method == "GET" and path.startswith(MEDIA):
                    # A player sends no token of the app. The ticket in the address counts, and nothing else.
                    camera, *rest = path.removeprefix(MEDIA).split("/")
                    content, content_type = self._recordings.media(camera, rest, query)
                    return Reply(200, content, {"Content-Type": content_type, "Cache-Control": "private, no-store"})
                grant = self._sign_in.grant(bearer)
                if path.startswith("/api/") and not grant:
                    return Reply(401, {"error": "unauthorized", "message": "Invalid or missing authentication"})
                return self._camera_route(method, path, query, body, grant) or self._route(method, path, query, body)
            except Refused as refusal:
                return Reply(refusal.status, {"error": refusal.error, "error_description": refusal.description})
            except Rejected as rejection:
                return Reply(rejection.status, rejection.body, rejection.headers)
            except NotFound:
                return Reply(404, {"error": "not_found"})
            except BadRequest as problem:
                return Reply(400, {"error": str(problem)})

    def _camera_route(self, method, path, query, body, grant: Grant | None) -> Reply | None:
        """Nil for all other paths."""
        cameras, recordings = self._cameras, self._recordings
        match method, path.removeprefix("/api/").split("/"):
            case "GET", ["cameras", id, "snapshot"]:
                return Reply(200, *cameras.still(id))
            case "GET", ["cameras", id, "timeline"]:
                return data(recordings.timeline(id, query))
            case "GET", ["cameras", id, "timeline", "thumbnails", "block", block]:
                headers = {"Content-Type": "image/jpeg", "Cache-Control": "private, max-age=300"}
                return Reply(200, recordings.thumbnail(id, block), headers)
            case "POST", ["mobile", "v1", "cameras", id, "playback"]:
                return data(recordings.playback(id, parse_json(body), grant), 201)
        if not path.startswith(RELAYS):
            return None
        match method, path.removeprefix(RELAYS).split("/")[1:]:
            case "POST", []:
                return data(cameras.open_relay(parse_json(body)), 201)
            case "GET", [relay]:
                return data(cameras.show_relay(relay))
            case "POST", [relay, "close"]:
                return data(cameras.close_relay(relay))
            case "POST", [relay, "webrtc", "session"]:
                return data(cameras.open_viewer(relay), 201)
            case "GET", [relay, "webrtc", "session", viewer]:
                return data(cameras.show_viewer(relay, viewer))
            case "DELETE", [relay, "webrtc", "session", viewer]:
                return data(cameras.close_viewer(relay, viewer))
            case "POST", [relay, "webrtc", "session", viewer, "answer"]:
                return data(cameras.answer_viewer(relay, viewer, parse_json(body)))
            case "POST", [relay, "webrtc", "session", viewer, "candidates"]:
                return data(cameras.add_candidates(relay, viewer, parse_json(body)))
        return None

    def _route(self, method, path, query, body) -> Reply:
        catalog = self._catalog
        match method, path:
            case "GET", "/.well-known/serviceradar/mobile":
                return Reply(200, catalog.discovery())
            case "GET", "/oauth/authorize":
                callback = self._sign_in.authorize(query)
                if self._asks:
                    # The link covers the page, because Chrome does not always tell an Android test where it is.
                    link = f'<a href="{escape(callback)}" style="position: fixed; inset: 0; padding: 6em 1em">Allow</a>'
                    return Reply(200, page("Sign in to the example", link))
                return Reply(302, headers={"Location": callback})
            case "POST", "/oauth/token":
                return Reply(200, self._sign_in.token(parse_form(body)), {"Cache-Control": "no-store"})
            case "POST", "/oauth/revoke":
                self._sign_in.revoke(parse_form(body))
                return Reply(200)
            case "GET", "/api/mobile/v1/bootstrap":
                return Reply(200, catalog.bootstrap())
            case "GET", "/api/mobile/v1/dashboards":
                return Reply(200, catalog.folder(query.get("folder"), query.get("page", "0")))
            case "GET", "/api/mobile/v1/dashboards/search":
                return Reply(200, catalog.search(query.get("q", "")))
            case "POST", "/api/mobile/v1/dashboards/favorite":
                return Reply(200, catalog.set_favorite(parse_json(body)))
            case "POST", "/api/query":
                return Reply(200, self._explore.query(parse_json(body)))
            case "GET", "/api/srql/catalog":
                return Reply(200, self._explore.catalog())
        if method == "GET" and path.startswith(WEB_PAGES):
            # The path is the title, because Android sometimes gets no more than that of a page.
            return Reply(200, page(escape(path), "ServiceRadar in the browser"))
        match method, path.split("/"):
            case "POST", ["", "api", "mobile", "v1", "alerts", alert, action]:
                return Reply(200, self._explore.change_alert(alert, action, parse_json(body)))
        match method, path.removeprefix(DASHBOARDS + "/").split("/"):
            case "GET", [("authored" | "package") as kind, dashboard]:
                return Reply(200, catalog.definition(kind, dashboard))
            case "POST", ["authored" | "package", dashboard, "panels", panel, "data"]:
                return Reply(200, catalog.panel(dashboard, panel, parse_json(body)))
            case "POST", ["package", dashboard, "panels", panel, "layers", layer, "data"]:
                content, unplaced = catalog.layer(dashboard, panel, layer, parse_json(body))
                headers = {"x-serviceradar-truncated": "false", "x-serviceradar-unplaced": str(unplaced)}
                return Reply(200, content, headers | {"Content-Type": "application/vnd.apache.arrow.file"})
            case "GET", ["", "tiles", ("light" | "dark") as theme, _, _, _]:
                return Reply(200, tile(theme), {"Content-Type": "image/png"})
        raise NotFound


def data(content: dict, status: int = 200) -> Reply:
    return Reply(status, {"data": content})


def page(title: str, content: str) -> str:
    return (
        '<!doctype html><html lang="en"><meta name="viewport" content="width=device-width">'
        f"<title>{title}</title><h1>{title}</h1><p>{content}</p></html>"
    )


def parse_form(body: bytes) -> dict[str, str]:
    return dict(parse_qsl(body.decode("utf-8", "replace")))


def parse_json(body: bytes) -> dict:
    value = read_json(body)
    if value is None:
        raise BadRequest("expected a JSON object")
    return value


def read_json(body: bytes) -> dict | None:
    try:
        value = json.loads(body)
    except ValueError:
        return None
    return value if isinstance(value, dict) else None


class Handler(BaseHTTPRequestHandler):
    server: "StubServer"
    # Keeps connections open between requests, as a real installation does.
    protocol_version = "HTTP/1.1"
    # The head and the body of an answer are two writes. The second must not wait for the client.
    disable_nagle_algorithm = True

    def do_GET(self):
        self._handle()

    def do_DELETE(self):
        self._handle()

    def do_POST(self):
        self._handle()

    def _handle(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        url = urlsplit(self.path)
        self.server.note(self.client_address, f"{self.command} {url.path}")
        if url.path.startswith("/_stub/"):
            return self._send(self._control(url.path, body))

        installation = self.server.installation
        request = {"method": self.command, "path": url.path}
        paths = {url.path}
        if url.path.startswith("/api/"):
            content = read_json(body)
            query = {name: value for name, value in parse_qsl(url.query) if name != "media_token"}
            request |= {"query": query, "body": content}
            if url.path == QUERY and content:
                queries = f"{QUERY} in:{srql.entity(str(content.get('query')))}"
                paths |= {queries, f"{queries} cursor:{content.get('cursor')}"}
        installation.record(request)
        fault = installation.take_fault(paths) or Fault(url.path)
        time.sleep(fault.delay_ms / 1000)
        if fault.status:
            reply = fault.reply()
        else:
            bearer = self.headers.get("Authorization", "").removeprefix("Bearer ")
            reply = installation.answer(self.command, url.path, dict(parse_qsl(url.query)), body, bearer)
        if fault.drop:
            self.connection.shutdown(socket.SHUT_RDWR)
            self.close_connection = True
        else:
            self._send(reply)

    def _control(self, path: str, body: bytes) -> Reply:
        try:
            match self.command, path:
                case "POST", "/_stub/faults":
                    self.server.installation.add_fault(Fault(**parse_json(body)))
                case "GET", "/_stub/requests":
                    return Reply(200, {"requests": self.server.installation.requests})
                case "POST", "/_stub/starrocks":
                    self.server.installation.add_starrocks()
                case "POST", "/_stub/story":
                    self.server.installation.tell(**parse_json(body))
                case "GET", "/_stub/live":
                    return Reply(200, {"sessions": self.server.installation.live()})
                case "POST", "/_stub/live":
                    self.server.installation.change_live(**parse_json(body))
                case "POST", "/_stub/live/end":
                    self.server.installation.end_live()
                case "POST", "/_stub/cameras/remove":
                    self.server.installation.remove_camera(**parse_json(body))
                case "POST", "/_stub/tickets/expire":
                    self.server.installation.expire_tickets()
                case "POST", "/_stub/reset":
                    self.server.installation.reset()
                case _:
                    return Reply(404, {"error": "not_found"})
        except (BadRequest, Rejected, TypeError) as problem:
            return Reply(400, {"error": str(problem)})
        return Reply(200)

    def _send(self, reply: Reply):
        match reply.body:
            case None:
                body, content_type = b"", "application/json"
            case bytes():
                body, content_type = reply.body, "application/octet-stream"
            case str():
                body, content_type = reply.body.encode(), "text/html; charset=utf-8"
            case _:
                body, content_type = json.dumps(reply.body).encode(), "application/json"
        self.send_response(reply.status)
        for name, value in ({"Content-Type": content_type} | reply.headers).items():
            self.send_header(name, value)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
        self.server.note(self.client_address, f"answered {reply.status}")

    def log_message(self, *_):
        """Request lines hold authorization codes. The log of the connections has only their paths."""


class StubServer(ConnectionServer):
    def __init__(self, port: int, installation: Installation, tls: ssl.SSLContext | None, logs: bool):
        super().__init__(port, Handler, tls, logs)
        self.installation = installation


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--data", type=Path, default=Path(__file__).parent / "data")
    parser.add_argument("--port", type=int, default=0)
    parser.add_argument("--story", choices=story.NAMES, default=story.DEFAULT)
    parser.add_argument("--sign-in-page", action="store_true")
    parser.add_argument("--log-connections", action="store_true")
    parser.add_argument("--certificate", type=Path)
    parser.add_argument("--key", type=Path)
    options = parser.parse_args()
    tls = None
    if options.certificate:
        tls = ssl.create_default_context(ssl.Purpose.CLIENT_AUTH)
        tls.load_cert_chain(options.certificate, options.key)
    installation = Installation(options.data, options.sign_in_page, options.story)
    server = StubServer(options.port, installation, tls, options.log_connections)
    print(server.server_port, flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
