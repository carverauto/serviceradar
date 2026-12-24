"""A ServiceRadar installation for UI tests: stub_server.py [--data DIR] [--port N]

It listens on 127.0.0.1 only and prints its port, alone on the first line. Sign-in needs no
user: /oauth/authorize goes straight back to the app with a code. With --sign-in-page it shows a
page with a link "Allow" first, because browsers open an app only after a tap. With --certificate
and --key it answers https, which is all the apps accept.

Five endpoints are for the test itself:

  POST /_stub/faults    makes requests to one path fail:
      {"path": "/oauth/token",  all queries have one path, so "/api/query in:logs" is that of the logs
                                and "/api/query in:logs cursor:20" that of their page at this cursor;
                                "/tiles/" is every tile
       "delay_ms": 500,          wait before answering
       "hold": true,             wait for /_stub/release before answering
       "status": 503,            answer this instead of doing the work
       "error": "invalid_grant", the error code in that answer
       "retry_after": 5,         the Retry-After header of that answer
       "drop": true,             do the work, then close the connection without an answer
       "times": 1}               how many requests; without it, every one until a reset
  POST /_stub/release   ends the faults with "hold", and answers what they hold. A reset does it too.
  GET  /_stub/requests  the requests since the reset, from the first one, also those that failed:
      {"requests": [{"method": "POST", "path": "/api/query", "query": {}, "body": {"query": "in:logs"}}]}
      Those that are not to /api/ hold secrets, and have only a method and a path.
  POST /_stub/starrocks gives the installation StarRocks, and with it flows, until a reset
  POST /_stub/reset     forgets the faults, sessions, favourites, requests and what was done to alerts
"""

import argparse
from dataclasses import dataclass, field
from datetime import datetime
from html import escape
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import socket
import ssl
import sys
import threading
import time
from urllib.parse import parse_qsl, urlsplit

from catalog import Catalog
from errors import BadRequest, NotFound
from explore import Explore
from sign_in import Refused, SignIn
import srql
from tiles import tile

DASHBOARDS = "/api/mobile/v1/dashboards"
QUERY = "/api/query"
# The tiles of the background, at an address of their own like those of a tile server.
TILES = "/tiles/"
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
    hold: bool = False
    status: int | None = None
    error: str = "stub_fault"
    retry_after: int | None = None
    drop: bool = False
    times: int | None = None
    released: threading.Event = field(default_factory=threading.Event, init=False)

    def reply(self) -> Reply:
        headers = {} if self.retry_after is None else {"Retry-After": str(self.retry_after)}
        return Reply(self.status, {"error": self.error}, headers)


class Installation:
    """What the server remembers between requests. Handlers run in threads of their own."""

    def __init__(self, data: Path, asks: bool):
        self._data = data
        self._asks = asks
        self._lock = threading.Lock()
        self._faults: list[Fault] = []
        self._holds: list[Fault] = []
        self.reset()

    def reset(self):
        self.release()
        with self._lock:
            self._sign_in = SignIn()
            self._catalog = Catalog(self._data)
            self._explore = Explore()
            self._faults = []
            self._requests: list[dict] = []

    def add_starrocks(self):
        with self._lock:
            self._catalog.has_starrocks = self._explore.has_starrocks = True

    def add_fault(self, fault: Fault):
        with self._lock:
            self._faults.append(fault)
            if fault.hold:
                self._holds.append(fault)

    def release(self):
        with self._lock:
            for fault in self._holds:
                fault.released.set()
            self._holds = []
            self._faults = [fault for fault in self._faults if not fault.hold]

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
                if path.startswith("/api/") and not self._sign_in.accepts(bearer):
                    return Reply(401, {"error": "unauthorized", "message": "Invalid or missing authentication"})
                return self._route(method, path, query, body)
            except Refused as refusal:
                return Reply(refusal.status, {"error": refusal.error, "error_description": refusal.description})
            except NotFound:
                return Reply(404, {"error": "not_found"})
            except BadRequest as problem:
                return Reply(400, {"error": str(problem)})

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
        if path.startswith(TILES):
            match method, path.removeprefix(TILES).split("/"):
                case "GET", [("light" | "dark") as theme, _, _, _]:
                    return Reply(200, tile(theme), {"Content-Type": "image/png"})
            raise NotFound
        if not path.startswith(DASHBOARDS + "/"):
            raise NotFound
        match method, path.removeprefix(DASHBOARDS + "/").split("/"):
            case "GET", [("authored" | "package") as kind, dashboard]:
                return Reply(200, catalog.definition(kind, dashboard))
            case "POST", [("authored" | "package") as kind, dashboard, "panels", panel, "data"]:
                return Reply(200, catalog.panel(kind, dashboard, panel, parse_json(body)))
            case "POST", ["package", dashboard, "panels", panel, "layers", layer, "data"]:
                content, unplaced = catalog.layer(dashboard, panel, layer, parse_json(body))
                headers = {"x-serviceradar-truncated": "false", "x-serviceradar-unplaced": str(unplaced)}
                return Reply(200, content, headers | {"Content-Type": "application/vnd.apache.arrow.file"})
        raise NotFound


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

    def do_GET(self):
        self._handle(b"")

    def do_POST(self):
        self._handle(self.rfile.read(int(self.headers.get("Content-Length", 0))))

    def _handle(self, body: bytes):
        url = urlsplit(self.path)
        if self.server.logs_paths:
            # With milliseconds, to compare it with the steps of a test.
            now = datetime.now().isoformat(sep=" ", timespec="milliseconds")
            print(f"{now} {self.command} {url.path}", file=sys.stderr, flush=True)
        if url.path.startswith("/_stub/"):
            return self._send(self._control(url.path, body))

        installation = self.server.installation
        request = {"method": self.command, "path": url.path}
        paths = {url.path}
        if url.path.startswith(TILES):
            paths.add(TILES)
        if url.path.startswith("/api/"):
            content = read_json(body)
            request |= {"query": dict(parse_qsl(url.query)), "body": content}
            if url.path == QUERY and content:
                queries = f"{QUERY} in:{srql.entity(str(content.get('query')))}"
                paths |= {queries, f"{queries} cursor:{content.get('cursor')}"}
        installation.record(request)
        fault = installation.take_fault(paths) or Fault(url.path)
        time.sleep(fault.delay_ms / 1000)
        if fault.hold:
            fault.released.wait()
        if fault.status:
            reply = fault.reply()
        else:
            scheme, _, bearer = self.headers.get("Authorization", "").partition(" ")
            if scheme != "Bearer":
                bearer = ""
            reply = installation.answer(self.command, url.path, dict(parse_qsl(url.query)), body, bearer)
        if fault.drop:
            self.connection.shutdown(socket.SHUT_RDWR)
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
                case "POST", "/_stub/release":
                    self.server.installation.release()
                case "POST", "/_stub/reset":
                    self.server.installation.reset()
                case _:
                    return Reply(404, {"error": "not_found"})
        except (BadRequest, TypeError) as problem:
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

    def log_message(self, *_):
        """Request lines hold authorization codes, so at most their paths are logged."""


class StubServer(ThreadingHTTPServer):
    daemon_threads = True
    # A phone opens several connections at once.
    request_queue_size = 32

    def __init__(self, port: int, installation: Installation, tls: ssl.SSLContext | None, logs_paths: bool):
        super().__init__(("127.0.0.1", port), Handler)
        self.installation = installation
        self.logs_paths = logs_paths
        if tls:
            # The handshake is left to the thread of the request, so that no client can hold up the others.
            self.socket = tls.wrap_socket(self.socket, server_side=True, do_handshake_on_connect=False)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--data", type=Path, default=Path(__file__).parent / "data")
    parser.add_argument("--port", type=int, default=0)
    parser.add_argument("--sign-in-page", action="store_true")
    parser.add_argument("--log-paths", action="store_true")
    parser.add_argument("--certificate", type=Path)
    parser.add_argument("--key", type=Path)
    options = parser.parse_args()
    tls = None
    if options.certificate:
        tls = ssl.create_default_context(ssl.Purpose.CLIENT_AUTH)
        tls.load_cert_chain(options.certificate, options.key)
    server = StubServer(options.port, Installation(options.data, options.sign_in_page), tls, options.log_paths)
    print(server.server_port, flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
