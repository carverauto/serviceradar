"""What the server answers with an error status. The text goes to the app."""


class NotFound(Exception):
    pass


class BadRequest(Exception):
    pass


class Rejected(Exception):
    """An answer that has a code, and a sentence or other fields about it."""

    def __init__(self, status: int, error: str, message: str | None = None, headers: dict | None = None, **fields):
        super().__init__(error)
        self.status = status
        self.body = {"error": error} | ({"message": message} if message else {}) | fields
        self.headers = headers or {}


def invalid_request(message: str | None = None) -> Rejected:
    return Rejected(400, "invalid_request", message)
