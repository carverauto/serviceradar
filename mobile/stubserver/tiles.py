"""An invented background map: every tile is one picture of land with streets."""

from functools import cache
import struct
import zlib

_SIZE = 256
_COLORS = {"light": ((232, 226, 212), (255, 255, 255)), "dark": ((38, 44, 58), (74, 84, 108))}


@cache
def tile(theme: str) -> bytes:
    """A PNG. Streets continue in the next tile."""
    rows = b"".join(
        # Each line of a PNG starts with its filter.
        b"\0" + bytes(_is_street(x, y) for x in range(_SIZE))
        for y in range(_SIZE)
    )
    palette = b"".join(bytes(color) for color in _COLORS[theme])
    header = struct.pack(">IIBBBBB", _SIZE, _SIZE, 8, 3, 0, 0, 0)
    chunks = (b"IHDR", header), (b"PLTE", palette), (b"IDAT", zlib.compress(rows)), (b"IEND", b"")
    return b"\x89PNG\r\n\x1a\n" + b"".join(map(_chunk, chunks))


def _is_street(x: int, y: int) -> bool:
    return x % 64 < 3 or y % 64 < 3 or (x + y) % 128 < 4


def _chunk(chunk: tuple[bytes, bytes]) -> bytes:
    kind, content = chunk
    return struct.pack(">I", len(content)) + kind + content + struct.pack(">I", zlib.crc32(kind + content))
