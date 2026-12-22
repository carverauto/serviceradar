"""What the server answers with an error status. The text goes to the app."""


class NotFound(Exception):
    pass


class BadRequest(Exception):
    pass
