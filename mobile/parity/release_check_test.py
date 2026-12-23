"""The release check, on invented lists and with a local server in place of GitHub."""

import datetime
import http.server
import json
import os
import threading
import unittest
from unittest import mock
import urllib.error

import release_check

DONE = {"state": "done", "ui_tests": []}
PLANNED = {"state": "planned", "issue": 1}
EXCEPTION = {
    "state": "exception",
    "approval": "https://github.com/carverauto/serviceradar/issues/1#issuecomment-2",
    "review_by": "2027-01-31",
}
IN_TIME = datetime.date(2027, 1, 31)


class ReleaseCheckTest(unittest.TestCase):
    def problems(self, ios: dict, android: dict, today=IN_TIME, author=release_check.PRODUCT_OWNER) -> list[str]:
        document = {"features": [{"id": "dashboards.search", "ios": ios, "android": android}]}
        return release_check.problems(document, today, {"2": author}.__getitem__)

    def test_equal_apps_and_approved_exceptions_are_released(self):
        for ios, android in ((DONE, DONE), (PLANNED, PLANNED), (DONE, EXCEPTION), (EXCEPTION, PLANNED)):
            with self.subTest(ios=ios["state"], android=android["state"]):
                self.assertEqual([], self.problems(ios, android))

    def test_a_gap_is_refused(self):
        self.assertEqual(["dashboards.search, android: planned, but done on ios"], self.problems(DONE, PLANNED))
        self.assertEqual(["dashboards.search, ios: planned, but done on android"], self.problems(PLANNED, DONE))

    def test_a_planned_feature_needs_an_issue(self):
        self.assertIn("without an issue", self.problems(PLANNED, {**PLANNED, "issue": None})[0])

    def test_an_exception_ends_with_its_review_date(self):
        found = self.problems(DONE, EXCEPTION, today=IN_TIME + datetime.timedelta(days=1))
        self.assertEqual(["dashboards.search, android: the exception was to be reviewed by 2027-01-31"], found)

    def test_only_the_product_owner_approves(self):
        self.assertIn("someone-else wrote the approval", self.problems(DONE, EXCEPTION, author="someone-else")[0])
        pending = {**EXCEPTION, "state": "exception_pending", "approval": None}
        self.assertIn("has not approved", self.problems(DONE, pending)[0])


class CommentAuthorTest(unittest.TestCase):
    def test_the_author_comes_from_the_comment_in_this_repository(self):
        class GitHub(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                is_known = self.path == "/repos/carverauto/serviceradar/issues/comments/2"
                self.send_response(200 if is_known else 404)
                self.end_headers()
                self.wfile.write(json.dumps({"user": {"login": "example"}}).encode())

            def log_message(self, *_):
                pass

        server = http.server.HTTPServer(("127.0.0.1", 0), GitHub)
        self.addCleanup(server.server_close)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.shutdown)
        with mock.patch.dict(os.environ, {"GITHUB_API_URL": f"http://127.0.0.1:{server.server_port}"}):
            self.assertEqual("example", release_check.comment_author("2"))
            # A deleted comment approves nothing.
            with self.assertRaises(urllib.error.HTTPError):
                release_check.comment_author("3")


if __name__ == "__main__":
    unittest.main()
