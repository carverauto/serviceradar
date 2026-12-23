"""An invented recording, as H.264 in fragmented MP4: the pictures of camera_picture.

No encoder runs. A cell is a macroblock, as plain samples or, in the first picture of a fragment,
as a copy of the one above. The copies keep the picture small: Android's player leaves out one that
is over half of its raw size, and shows nothing. Each further picture has only the cells that changed.
"""

from functools import cache
import re
import struct

from camera_picture import CELL, COLUMNS, HEIGHT, ROWS, WIDTH, Color, cells

PICTURES_PER_SECOND = 5
# One round of the upper box.
FRAGMENT_SECONDS = COLUMNS // PICTURES_PER_SECOND
_MILLISECONDS = 1000 // PICTURES_PER_SECOND


class _Bits:
    def __init__(self):
        self._done = bytearray()
        self._bits = ""

    def write(self, *fields: str) -> "_Bits":
        self._bits += "".join(fields)
        return self

    def align(self) -> "_Bits":
        self._bits += "0" * (-len(self._bits) % 8)
        self._done += int(self._bits or "0", 2).to_bytes(len(self._bits) // 8)
        self._bits = ""
        return self

    def samples(self, color: Color) -> "_Bits":
        """One macroblock of 16 by 16 samples of brightness, and 8 by 8 of each colour difference."""
        self.align()
        y, cb, cr = color
        self._done += bytes([y]) * 256 + bytes([cb]) * 64 + bytes([cr]) * 64
        return self

    def unit(self, kind: int) -> bytes:
        """A NAL unit with this first byte. Nothing inside may look like the start of another one."""
        self.write("1").align()
        return bytes([kind]) + re.sub(rb"\0\0(?=[\0-\3])", b"\0\0\3", bytes(self._done))


def _number(value: int) -> str:
    """An Exp-Golomb code, as ue(v) in the standard."""
    digits = f"{value + 1:b}"
    return "0" * (len(digits) - 1) + digits


def _sequence_parameters() -> bytes:
    hidden_rows = (ROWS * CELL - HEIGHT) // 2
    return (
        _Bits()
        # Constrained baseline profile, level 3.
        .write(f"{66:08b}", "11000000", f"{30:08b}", _number(0))
        # Frame numbers up to 15, pictures shown in the order they are stored, one reference.
        .write(_number(0), _number(2), _number(1), "0")
        .write(_number(COLUMNS - 1), _number(ROWS - 1), "1", "1")
        .write("1", _number(0), _number(0), _number(0), _number(hidden_rows), "0")
        .unit(0x67)
    )


def _picture_parameters() -> bytes:
    # The 1 near the end lets each picture switch the deblocking filter off.
    return _Bits().write(_number(0) * 2, "00", _number(0) * 3, "000", _number(0) * 3, "100").unit(0x68)


def _is_copy(colors: list[Color], at: int) -> bool:
    return at >= COLUMNS and colors[at] == colors[at - COLUMNS]


def _no_correction(colors: list[Color], at: int) -> str:
    """The code for no coefficients. It depends on how many the cells above and to the left have: plain ones count 16."""
    neighbours = [at - COLUMNS] + ([at - 1] if at % COLUMNS else [])
    return "1" if all(_is_copy(colors, near) for near in neighbours) else "000011"


def _whole_picture(colors: list[Color]) -> bytes:
    bits = _Bits().write(_number(0), _number(7), _number(0), "0000", _number(0), "00", _number(0), _number(1))
    for at, color in enumerate(colors):
        if _is_copy(colors, at):
            # Predicted from above without a correction, for brightness and colour.
            bits.write(_number(1), _number(2), _number(0), _no_correction(colors, at))
        else:
            bits.write(_number(25)).samples(color)
    return bits.unit(0x65)


def _changes(number: int, before: list[Color], colors: list[Color]) -> bytes:
    bits = _Bits().write(_number(0), _number(5), _number(0), f"{number % 16:04b}", "000", _number(0), _number(1))
    same = 0
    for old, new in zip(before, colors):
        if old == new:
            same += 1
        else:
            bits.write(_number(same), _number(5 + 25)).samples(new)
            same = 0
    if same:
        bits.write(_number(same))
    return bits.unit(0x41)


@cache
def _pictures(minute: int) -> tuple[bytes, ...]:
    """One fragment."""
    shown = [cells(step, minute) for step in range(COLUMNS)]
    units = [_whole_picture(shown[0])]
    units += [_changes(number, shown[number - 1], shown[number]) for number in range(1, COLUMNS)]
    return tuple(struct.pack(">I", len(unit)) + unit for unit in units)


def _box(kind: str, *parts: bytes) -> bytes:
    content = b"".join(parts)
    return struct.pack(">I4s", len(content) + 8, kind.encode()) + content


def _full_box(kind: str, version: int, flags: int, *parts: bytes) -> bytes:
    return _box(kind, struct.pack(">I", version << 24 | flags), *parts)


@cache
def init() -> bytes:
    sequence, picture = _sequence_parameters(), _picture_parameters()
    matrix = struct.pack(">9I", 0x10000, 0, 0, 0, 0x10000, 0, 0, 0, 0x40000000)
    configuration = _box(
        "avcC",
        b"\1" + sequence[1:4] + b"\xff",
        b"\xe1" + struct.pack(">H", len(sequence)) + sequence,
        b"\1" + struct.pack(">H", len(picture)) + picture,
    )
    entry = _box(
        "avc1",
        struct.pack(">6xH16xHHIIIH32xHh", 1, WIDTH, HEIGHT, 0x480000, 0x480000, 0, 1, 24, -1),
        configuration,
    )
    table = _box(
        "stbl",
        _full_box("stsd", 0, 0, struct.pack(">I", 1), entry),
        *(_full_box(kind, 0, 0, bytes(4)) for kind in ("stts", "stsc")),
        _full_box("stsz", 0, 0, bytes(8)),
        _full_box("stco", 0, 0, bytes(4)),
    )
    # The file itself has the samples.
    data = _box("dinf", _full_box("dref", 0, 0, struct.pack(">I", 1), _full_box("url ", 0, 1)))
    media = _box(
        "mdia",
        # In milliseconds, and in no language.
        _full_box("mdhd", 0, 0, struct.pack(">IIIIHH", 0, 0, 1000, 0, 0x55C4, 0)),
        _full_box("hdlr", 0, 0, struct.pack(">4x4s12x", b"vide"), b"video\0"),
        _box("minf", _full_box("vmhd", 0, 1, bytes(8)), data, table),
    )
    size = struct.pack(">II", WIDTH << 16, HEIGHT << 16)
    track = _full_box("tkhd", 0, 3, struct.pack(">IIIII8xHHHH", 0, 0, 1, 0, 0, 0, 0, 0, 0), matrix, size)
    times = struct.pack(">IIIIIH10x", 0, 0, 1000, 0, 0x10000, 0x100)
    # The last number is the next free track.
    movie = _full_box("mvhd", 0, 0, times, matrix, bytes(24), struct.pack(">I", 2))
    return _box("ftyp", b"iso6", bytes(4), b"iso6mp41") + _box(
        "moov",
        movie,
        _box("trak", track, media),
        _box("mvex", _full_box("trex", 0, 0, struct.pack(">IIIII", 1, 1, 0, 0, 0))),
    )


def fragment(number: int, start: int, minute: int) -> bytes:
    """The fragment that starts so many seconds into the recording, at this minute of the hour."""
    pictures = _pictures(minute)

    def head(offset: int) -> bytes:
        # The first sample stands for itself, and the others need the one before them.
        samples = b"".join(
            struct.pack(">III", _MILLISECONDS, len(picture), 0x2000000 if first else 0x1010000)
            for first, picture in ((at == 0, picture) for at, picture in enumerate(pictures))
        )
        track = _box(
            "traf",
            _full_box("tfhd", 0, 0x20000, struct.pack(">I", 1)),
            _full_box("tfdt", 1, 0, struct.pack(">Q", start * 1000)),
            _full_box("trun", 0, 0x701, struct.pack(">Ii", len(pictures), offset), samples),
        )
        return _box("moof", _full_box("mfhd", 0, 0, struct.pack(">I", number)), track)

    return head(len(head(0)) + 8) + _box("mdat", *pictures)
