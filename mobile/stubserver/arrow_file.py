"""Writes the Arrow files in which a server sends the rows of a map layer.

They have the form that the apps accept: one record batch, uncompressed. The numbers of slots and types are
from File.fbs, Message.fbs and Schema.fbs of https://github.com/apache/arrow/tree/main/format.
"""

import struct

_MAGIC = b"ARROW1"
_V5 = 4
_SCHEMA, _RECORD_BATCH = 1, 3


def arrow_file(columns: list[dict], rows: list[list]) -> bytes:
    """`columns` have a name and a type: Boolean, Int64, Float64 or Utf8. A cell can be None."""
    body, buffers, nodes = b"", b"", b""
    for index, column in enumerate(columns):
        cells = [row[index] for row in rows]
        nodes += struct.pack("<qq", len(cells), cells.count(None))
        for buffer in [_bits([cell is not None for cell in cells]), *_values(column["type"], cells)]:
            buffers += struct.pack("<qq", len(body), len(buffer))
            body += _padded(buffer)

    def batch(message):
        parts = message.structs(nodes, 16), message.structs(buffers, 16)
        return message.table((0, "<q", len(rows)), (1, "offset", parts[0]), (2, "offset", parts[1]))

    schema = _message(_SCHEMA, lambda message: _schema(message, columns), 0)
    record_batch = _message(_RECORD_BATCH, batch, len(body))
    start = _padded(_MAGIC) + schema
    footer = _Flat()
    blocks = footer.structs(struct.pack("<qiiq", len(start), len(record_batch), 0, len(body)), 24)
    footer_schema = _schema(footer, columns)
    end = footer.finish(footer.table((0, "<h", _V5), (1, "offset", footer_schema), (3, "offset", blocks)))
    end_of_messages = struct.pack("<iI", -1, 0)
    return start + record_batch + body + end_of_messages + end + struct.pack("<i", len(end)) + _MAGIC


def _values(kind: str, cells: list) -> list[bytes]:
    match kind:
        case "Boolean":
            return [_bits(cells)]
        case "Int64":
            return [struct.pack(f"<{len(cells)}q", *(0 if cell is None else cell for cell in cells))]
        case "Float64":
            return [struct.pack(f"<{len(cells)}d", *(0.0 if cell is None else cell for cell in cells))]
        case "Utf8":
            texts = [("" if cell is None else cell).encode() for cell in cells]
            ends = [0]
            for text in texts:
                ends.append(ends[-1] + len(text))
            return [struct.pack(f"<{len(ends)}i", *ends), b"".join(texts)]
    raise ValueError(f"unknown type {kind}")


def _bits(values: list) -> bytes:
    """The first value is the lowest bit of the first byte."""
    return bytes(
        sum(1 << bit for bit, value in enumerate(values[start : start + 8]) if value)
        for start in range(0, len(values), 8)
    )


def _padded(content: bytes) -> bytes:
    return content + bytes(-len(content) % 8)


def _message(kind: int, header, body_length: int) -> bytes:
    message = _Flat()
    fields = (0, "<h", _V5), (1, "<B", kind), (2, "offset", header(message)), (3, "<q", body_length)
    content = _padded(message.finish(message.table(*fields)))
    return struct.pack("<ii", -1, len(content)) + content


def _schema(message: "_Flat", columns: list[dict]) -> int:
    fields = [_field(message, column["name"], column["type"]) for column in columns]
    return message.table((1, "offset", message.offsets(fields)))


def _field(message: "_Flat", name: str, kind: str) -> int:
    number, details = {
        "Int64": (2, [(0, "<i", 64), (1, "<B", 1)]),
        "Float64": (3, [(0, "<h", 2)]),
        "Utf8": (5, []),
        "Boolean": (6, []),
    }[kind]
    parts = message.text(name), message.table(*details), message.offsets([])
    return message.table(
        *((0, "offset", parts[0]), (1, "<B", 1), (2, "<B", number), (3, "offset", parts[1]), (5, "offset", parts[2]))
    )


class _Flat:
    """A FlatBuffer. It grows towards its start, so the place of a part is its distance from the end."""

    def __init__(self):
        self._content = b""

    def text(self, text: str) -> int:
        content = text.encode()
        self._add(content + b"\0", 4)
        return self._add(struct.pack("<I", len(content)), 4)

    def structs(self, content: bytes, size: int) -> int:
        self._add(content, 8)
        return self._add(struct.pack("<I", len(content) // size), 4)

    def offsets(self, places: list[int]) -> int:
        self._add(b"", 4)
        for place in reversed(places):
            self._add_offset(place)
        return self._add(struct.pack("<I", len(places)), 4)

    def table(self, *fields: tuple) -> int:
        """Each field is its slot, its format and its value. The format "offset" is the place of another part."""
        end = len(self._content)
        places = {}
        for slot, form, value in fields:
            places[slot] = self._add_offset(value) if form == "offset" else self._add_number(form, value)
        slots = [places.get(slot, 0) for slot in range(max(places, default=-1) + 1)]
        # The table starts with the distance to the list of its slots, which is right before it.
        self._add(b"", 4)
        size = 4 + 2 * len(slots)
        # Two bytes more keep that distance and the start of the list even.
        gap = size % 4
        table = self._add(struct.pack("<i", size + gap), 4)
        listed = [table - place if place else 0 for place in slots]
        self._add(struct.pack(f"<{2 + len(slots)}H", size, table - end, *listed) + bytes(gap), 2)
        return table

    def finish(self, root: int) -> bytes:
        self._content = bytes((-len(self._content) - 4) % 8) + self._content
        self._add_offset(root)
        return self._content

    def _add_number(self, form: str, value) -> int:
        return self._add(struct.pack(form, value), struct.calcsize(form))

    def _add_offset(self, place: int) -> int:
        self._add(b"", 4)
        return self._add(struct.pack("<I", len(self._content) + 4 - place), 4)

    def _add(self, content: bytes, alignment: int) -> int:
        padding = bytes((-len(self._content) - len(content)) % alignment)
        self._content = content + padding + self._content
        return len(self._content)
