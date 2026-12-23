"""Helpers that the Swift and the Kotlin writer share."""

HEADER = "// Generated from mobile/design/tokens.json."


def camel(name: str) -> str:
    head, *rest = name.split("_")
    return head + "".join(word.capitalize() for word in rest)


def block(opening: str, rows, closing: str = "}") -> str:
    """The rows, which may be blocks themselves, one level deeper than the opening line."""
    inner = "\n".join(rows).split("\n")
    return "\n".join([opening, *(f"    {line}" if line else "" for line in inner), closing])
