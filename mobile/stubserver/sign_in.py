"""Mobile sign-in as the server does it: PKCE codes, rotating refresh tokens, revocation.

One grant is one sign-in on one phone. A refresh token works once. The one before it works
again for 60 seconds while its successor is unused, and that retry replaces the successor.
Any other use of a spent token ends the grant.
"""

import base64
from dataclasses import dataclass
import hashlib
import re
import secrets
import time
from urllib.parse import urlencode
import uuid

CLIENT_ID = "serviceradar-mobile"
REDIRECT_URI = "com.serviceradar.mobile:/oauth/callback"
SCOPE = "mobile"
ACCESS_SECONDS = 3600
CODE_SECONDS = 600
RETRY_SECONDS = 60


class Refused(Exception):
    def __init__(self, status: int, error: str, description: str):
        super().__init__(error)
        self.status = status
        self.error = error
        self.description = description


@dataclass
class Grant:
    installation_id: str
    is_open: bool = True


@dataclass
class Code:
    grant: Grant
    challenge: str
    expires_at: float


@dataclass
class RefreshToken:
    grant: Grant
    spent_at: float | None = None
    successor: "RefreshToken | None" = None

    def allows_retry(self, now: float) -> bool:
        return (
            self.successor is not None
            and self.successor.spent_at is None
            and now - self.spent_at <= RETRY_SECONDS
        )


@dataclass
class AccessToken:
    grant: Grant
    expires_at: float


class SignIn:
    def __init__(self, clock=time.time):
        self._clock = clock
        self._grants: list[Grant] = []
        self._codes: dict[str, Code] = {}
        self._refresh_tokens: dict[str, RefreshToken] = {}
        self._access_tokens: dict[str, AccessToken] = {}

    def authorize(self, params: dict[str, str]) -> str:
        """Agrees for the user. Returns the address to send the browser to."""
        if params.get("client_id") != CLIENT_ID:
            raise _invalid_request("Unsupported client_id")
        if params.get("response_type") != "code":
            raise _invalid_request("Only response_type=code is supported")
        if params.get("redirect_uri") != REDIRECT_URI:
            raise _invalid_request("redirect_uri is not registered for this client")

        if problem := _authorization_problem(params):
            error, description = problem
            return _callback(params, error=error, error_description=description)

        installation_id = params["installation_id"].lower()
        for grant in self._grants:
            if grant.installation_id == installation_id:
                grant.is_open = False
        grant = Grant(installation_id)
        self._grants.append(grant)
        code = secrets.token_urlsafe(32)
        self._codes[code] = Code(grant, params["code_challenge"], self._clock() + CODE_SECONDS)
        return _callback(params, code=code)

    def token(self, form: dict[str, str]) -> dict:
        if form.get("client_id") != CLIENT_ID:
            raise _invalid_client()
        match form.get("grant_type"):
            case "authorization_code":
                return self._exchange(form)
            case "refresh_token":
                return self._refresh(form)
            case _:
                raise Refused(400, "unsupported_grant_type", "This grant type is not supported")

    def revoke(self, form: dict[str, str]) -> None:
        """An unknown token is not an error (RFC 7009)."""
        if form.get("client_id") != CLIENT_ID:
            raise _invalid_client()
        value = _required(form, "token")
        token = self._refresh_tokens.get(value) or self._access_tokens.get(value)
        if token:
            token.grant.is_open = False

    def grant(self, access_token: str) -> Grant | None:
        """The sign-in that this token still stands for."""
        token = self._access_tokens.get(access_token)
        is_valid = token is not None and token.grant.is_open and self._clock() < token.expires_at
        return token.grant if is_valid else None

    def _exchange(self, form):
        value, verifier = _required(form, "code"), _required(form, "code_verifier")
        code = self._codes.get(value)
        if (
            code is None
            or not code.grant.is_open
            or self._clock() >= code.expires_at
            or _required(form, "redirect_uri") != REDIRECT_URI
            or not secrets.compare_digest(s256(verifier), code.challenge)
        ):
            raise _invalid_grant()
        del self._codes[value]
        answer, _ = self._issue(code.grant)
        return answer

    def _refresh(self, form):
        token = self._refresh_tokens.get(_required(form, "refresh_token"))
        if token is None or not token.grant.is_open:
            raise _invalid_grant()
        now = self._clock()
        if token.spent_at is None:
            token.spent_at = now
        elif token.allows_retry(now):
            token.successor.spent_at = now
        else:
            token.grant.is_open = False
            raise _invalid_grant()
        answer, token.successor = self._issue(token.grant)
        return answer

    def _issue(self, grant):
        access, refresh = secrets.token_urlsafe(32), secrets.token_urlsafe(32)
        self._access_tokens[access] = AccessToken(grant, self._clock() + ACCESS_SECONDS)
        self._refresh_tokens[refresh] = RefreshToken(grant)
        answer = {
            "access_token": access,
            "token_type": "Bearer",
            "expires_in": ACCESS_SECONDS,
            "refresh_token": refresh,
            "scope": SCOPE,
        }
        return answer, self._refresh_tokens[refresh]


def s256(verifier: str) -> str:
    return base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()


def _authorization_problem(params) -> tuple[str, str] | None:
    # A SHA-256 digest is always 43 characters in this alphabet.
    if params.get("code_challenge_method") != "S256" or not re.fullmatch(
        r"[A-Za-z0-9_-]{43}", params.get("code_challenge", "")
    ):
        return "invalid_request", "PKCE S256 code_challenge is required"
    if params.get("scope") != SCOPE:
        return "invalid_scope", "scope must be mobile"
    try:
        uuid.UUID(params.get("installation_id", ""))
    except ValueError:
        return "invalid_request", "installation_id must be a UUID"
    name = params.get("device_name", "").strip()
    if not name.isprintable() or not 1 <= len(name) <= 120:
        return "invalid_request", "device_name must be 1 to 120 printable characters"
    return None


def _callback(params, **answer) -> str:
    if "state" in params:
        answer["state"] = params["state"]
    return f"{REDIRECT_URI}?{urlencode(answer)}"


def _required(form, name) -> str:
    if not form.get(name):
        raise _invalid_request(f"{name} is required")
    return form[name]


def _invalid_request(description):
    return Refused(400, "invalid_request", description)


def _invalid_client():
    return Refused(401, "invalid_client", "Invalid client")


def _invalid_grant():
    return Refused(400, "invalid_grant", "Invalid or expired authorization grant")
