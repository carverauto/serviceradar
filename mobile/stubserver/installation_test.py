"""A client that trusts only the authority of the installation can use it, and the log shows how far each got."""

import base64
import hashlib
import html
import http.client
import json
from pathlib import Path
import re
import socket
import ssl
import tempfile
import unittest
from urllib.parse import parse_qs, urlencode

import installation

REDIRECT_URI = "com.serviceradar.mobile:/oauth/callback"
VERIFIER = "installation-test-verifier-with-enough-characters"


class InstallationTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        scratch = tempfile.TemporaryDirectory()
        cls.addClassCleanup(scratch.cleanup)
        directory = Path(scratch.name) / "installation"
        installation.make_certificates(directory)
        cls.log = Path(scratch.name) / "log"
        process, cls.port = installation.start(directory, cls.log, port=0)
        cls.addClassCleanup(process.stdout.close)
        cls.addClassCleanup(process.wait)
        cls.addClassCleanup(process.terminate)
        cls.tls = ssl.create_default_context(cafile=installation.authority(directory))

    def request(self, host, method, path, form=None):
        connection = http.client.HTTPSConnection(host, self.port, timeout=20, context=self.tls)
        self.addCleanup(connection.close)
        headers = {"Content-Type": "application/x-www-form-urlencoded"} if form else {}
        connection.request(method, path, form and urlencode(form), headers)
        response = connection.getresponse()
        self.assertEqual(200, response.status)
        return response.read().decode()

    def test_the_link_on_the_sign_in_page_carries_a_code_that_works(self):
        challenge = base64.urlsafe_b64encode(hashlib.sha256(VERIFIER.encode()).digest()).decode().rstrip("=")
        client = {"client_id": "serviceradar-mobile", "redirect_uri": REDIRECT_URI}
        # The tests save the two names as two installations.
        for host in ("localhost", "127.0.0.1"):
            with self.subTest(host=host):
                question = client | {
                    "response_type": "code",
                    "scope": "mobile",
                    "state": 'state "1" & more',
                    "code_challenge": challenge,
                    "code_challenge_method": "S256",
                    "installation_id": "00000000-0000-4000-8000-0000000000aa",
                    "device_name": "Test phone",
                }
                page = self.request(host, "GET", "/oauth/authorize?" + urlencode(question))
                link = html.unescape(re.search(r'<a href="([^"]*)"[^>]*>Allow</a>', page)[1])
                target, _, query = link.partition("?")
                self.assertEqual(REDIRECT_URI, target)
                answer = parse_qs(query)
                self.assertEqual([question["state"]], answer["state"])

                form = client | {"grant_type": "authorization_code", "code": answer["code"][0]}
                tokens = self.request(host, "POST", "/oauth/token", form | {"code_verifier": VERIFIER})
                self.assertIn("access_token", json.loads(tokens))

    def logged(self, client):
        """What the log says about the connection from this port."""
        lines = (line.split(" ", 2) for line in self.log.read_text().splitlines())
        return [text for _, port, text in lines if port == str(client)]

    def test_requests_share_a_connection_and_the_log_has_no_secret(self):
        connection = http.client.HTTPSConnection("127.0.0.1", self.port, timeout=20, context=self.tls)
        self.addCleanup(connection.close)
        connection.connect()
        connected = connection.sock
        client = connected.getsockname()[1]
        connection.request("GET", "/oauth/authorize?code=secret")
        connection.getresponse().read()
        connection.request("DELETE", "/api/query", '{"query": "secret"}', {"Authorization": "Bearer secret"})
        connection.getresponse().read()
        connection.request("POST", "/_stub/reset", headers={"Connection": "close"})
        response = connection.getresponse()
        # The server closes a connection after it has written to the log.
        self.assertEqual(b"", connected.recv(1))
        self.assertEqual(200, response.status)
        steps = ["connected", "said hello", "secured", "GET /oauth/authorize", "answered 400"]
        steps += ["DELETE /api/query", "answered 401", "POST /_stub/reset", "answered 200", "closed"]
        self.assertEqual(steps, self.logged(client))

    def test_the_log_shows_a_client_that_never_accepts_the_certificate(self):
        incoming, outgoing = ssl.MemoryBIO(), ssl.MemoryBIO()
        with self.assertRaises(ssl.SSLWantReadError):
            self.tls.wrap_bio(incoming, outgoing, server_hostname="localhost").do_handshake()
        with socket.create_connection(("127.0.0.1", self.port), timeout=20) as connection:
            client = connection.getsockname()[1]
            connection.sendall(outgoing.read())
            self.assertTrue(connection.recv(1))
            self.assertEqual(["connected", "said hello"], self.logged(client))
            connection.shutdown(socket.SHUT_WR)
            while connection.recv(4096):
                pass
        *steps, end = self.logged(client)
        self.assertEqual(["connected", "said hello"], steps)
        self.assertRegex(end, "^failed: SSL")


if __name__ == "__main__":
    unittest.main()
