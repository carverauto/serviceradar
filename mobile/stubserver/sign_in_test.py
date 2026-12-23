"""The rules that depend on time or on a second sign-in. The rest is in stub_server_test."""

import unittest
from urllib.parse import parse_qs, urlsplit

from sign_in import ACCESS_SECONDS, CLIENT_ID, CODE_SECONDS, REDIRECT_URI, RETRY_SECONDS, Refused, SignIn, s256

VERIFIER = "a" * 43


class SignInTest(unittest.TestCase):
    def setUp(self):
        self.now = 1_000.0
        self.server = SignIn(clock=lambda: self.now)

    def code(self, installation="00000000-0000-4000-8000-0000000000aa"):
        callback = self.server.authorize(
            {
                "response_type": "code",
                "client_id": CLIENT_ID,
                "redirect_uri": REDIRECT_URI,
                "scope": "mobile",
                "code_challenge": s256(VERIFIER),
                "code_challenge_method": "S256",
                "installation_id": installation,
                "device_name": "Test phone",
            }
        )
        return parse_qs(urlsplit(callback).query)["code"][0]

    def exchange(self, code):
        return self.server.token(
            {
                "grant_type": "authorization_code",
                "client_id": CLIENT_ID,
                "redirect_uri": REDIRECT_URI,
                "code": code,
                "code_verifier": VERIFIER,
            }
        )

    def refresh(self, tokens):
        return self.server.token(
            {"grant_type": "refresh_token", "client_id": CLIENT_ID, "refresh_token": tokens["refresh_token"]}
        )

    def assert_ended(self, action, *args):
        with self.assertRaises(Refused) as refusal:
            action(*args)
        self.assertEqual("invalid_grant", refusal.exception.error)

    def test_the_challenge_matches_the_example_in_rfc_7636(self):
        self.assertEqual(
            "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM", s256("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")
        )

    def test_codes_and_access_tokens_expire(self):
        code = self.code()
        tokens = self.exchange(self.code())
        self.now += CODE_SECONDS
        self.assert_ended(self.exchange, code)
        self.assertTrue(self.server.accepts(tokens["access_token"]))
        self.now += ACCESS_SECONDS
        self.assertFalse(self.server.accepts(tokens["access_token"]))

    def test_a_lost_answer_can_be_asked_for_again_for_a_minute(self):
        first = self.exchange(self.code())
        lost = self.refresh(first)
        self.now += RETRY_SECONDS
        current = self.refresh(first)
        self.assertTrue(self.server.accepts(current["access_token"]))
        self.assert_ended(self.refresh, lost)

    def test_a_late_retry_ends_the_sign_in(self):
        first = self.exchange(self.code())
        current = self.refresh(first)
        self.now += RETRY_SECONDS + 1
        self.assert_ended(self.refresh, first)
        self.assertFalse(self.server.accepts(current["access_token"]))
        self.assert_ended(self.refresh, current)

    def test_a_spent_token_after_its_successor_was_used_ends_the_sign_in(self):
        first = self.exchange(self.code())
        current = self.refresh(self.refresh(first))
        self.assert_ended(self.refresh, first)
        self.assertFalse(self.server.accepts(current["access_token"]))

    def test_a_new_sign_in_replaces_the_one_on_the_same_phone_only(self):
        phone = self.exchange(self.code())
        tablet = self.exchange(self.code(installation="00000000-0000-4000-8000-0000000000bb"))
        self.code()
        self.assertFalse(self.server.accepts(phone["access_token"]))
        self.assertTrue(self.server.accepts(tablet["access_token"]))


if __name__ == "__main__":
    unittest.main()
