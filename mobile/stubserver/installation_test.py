"""A client that trusts only the authority of the installation can use it, also for the sign-in page."""

import base64
import hashlib
import html
import http.client
import json
from pathlib import Path
import re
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
        process, cls.port = installation.start(directory, Path(scratch.name) / "log", port=0)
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


if __name__ == "__main__":
    unittest.main()
