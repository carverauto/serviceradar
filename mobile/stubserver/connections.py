"""The connections of the stub server, and a log that shows how far each one got.

A line is the time, the port of the client and what happened:

  connected          the server has accepted it
  said hello         the first message of the client for TLS is here
  secured            the client has accepted the certificate, so it can send requests
  GET /api/query     a request, without its parameters, because they can hold secrets
  answered 200
  closed             the client has left, or asked for the end with its request
  failed: ...        the network or TLS has ended it
"""

from datetime import datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import ssl
import sys


class ConnectionServer(ThreadingHTTPServer):
    daemon_threads = True
    # A phone opens several connections at once.
    request_queue_size = 32

    def __init__(self, port: int, handler: type[BaseHTTPRequestHandler], tls: ssl.SSLContext | None, logs: bool):
        super().__init__(("127.0.0.1", port), handler)
        self._logs = logs
        if tls:
            # OpenSSL calls it for every client, also for one that sends no name.
            tls.sni_callback = lambda connection, *_: self.note(connection.getpeername(), "said hello")
            self.socket = tls.wrap_socket(self.socket, server_side=True, do_handshake_on_connect=False)

    def note(self, client: tuple[str, int], text: str):
        if self._logs:
            # One write, so that the lines of two threads do not mix.
            sys.stderr.write(f"{datetime.now():%H:%M:%S.%f}"[:-3] + f" {client[1]} {text}\n")
            sys.stderr.flush()

    def get_request(self):
        connection, client = super().get_request()
        self.note(client, "connected")
        return connection, client

    def finish_request(self, request, client_address):
        # In the thread of the connection, so that no client can hold up the others.
        if isinstance(request, ssl.SSLSocket):
            request.do_handshake()
            self.note(client_address, "secured")
        super().finish_request(request, client_address)
        self.note(client_address, "closed")

    def handle_error(self, request, client_address):
        problem = sys.exception()
        if isinstance(problem, OSError):
            self.note(client_address, f"failed: {problem!r}")
        else:
            super().handle_error(request, client_address)
