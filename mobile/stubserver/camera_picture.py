"""What the invented cameras see: colour bars, and two light boxes that move.

The upper box takes one step with each picture. The lower one takes a step every three minutes,
so that two times of a recording look different. No photo and no recording of a real place is in it.
"""

from functools import cache
import struct

# A cell is a square of 16 pixels in one colour. The last row is cut to give 16:9.
CELL = 16
COLUMNS, ROWS = 20, 12
WIDTH, HEIGHT = 320, 180
_BOX = (235, 128, 128)
# White, yellow, cyan, green, magenta, red and blue, at three quarters of full brightness, as Y, Cb and Cr.
_BARS = ((180, 128, 128), (162, 44, 142), (131, 156, 44), (112, 72, 58), (84, 184, 198), (65, 100, 212), (35, 212, 114))

Color = tuple[int, int, int]


@cache
def cells(step: int, minute: int) -> list[Color]:
    """Row by row, for a step from 0 to 19 and a minute of the hour."""
    boxes = {(row, step) for row in (4, 5)} | {(row, minute // 3) for row in (8, 9)}
    return [
        _BOX if (row, column) in boxes else _BARS[column * len(_BARS) // COLUMNS]
        for row in range(ROWS)
        for column in range(COLUMNS)
    ]


@cache
def still(step: int, minute: int) -> bytes:
    """A JPEG. Each of its blocks of 8 pixels has one colour, so it holds nothing but averages."""
    colors = cells(step, minute)
    blocks = [
        colors[y * 8 // CELL * COLUMNS + x * 8 // CELL]
        for y in range((HEIGHT + 7) // 8)
        for x in range(WIDTH // 8)
    ]
    return jpeg(WIDTH, HEIGHT, blocks)


def jpeg(width: int, height: int, blocks: list[Color]) -> bytes:
    # An average is stored as 8 times its distance from the middle. Divided by 8, it is that distance.
    quantization = b"\0" + bytes([8]) * 64
    # The sizes 0 to 8 have codes of 4 bits, which are the numbers themselves.
    averages = b"\x00" + bytes([0, 0, 0, 9]) + bytes(12) + bytes(range(9))
    # The only other code, one 0, ends a block.
    ends = b"\x10" + bytes([1]) + bytes(15) + b"\0"
    components = b"".join(bytes([number, 0x11, 0]) for number in (1, 2, 3))
    frame = struct.pack(">BHHB", 8, height, width, 3) + components
    scan = bytes([3, 1, 0, 2, 0, 3, 0, 0, 63, 0])

    bits, before = [], (128, 128, 128)
    for color in blocks:
        for value, last in zip(color, before):
            change = value - last
            size = abs(change).bit_length()
            bits.append(f"{size:04b}")
            if size:
                bits.append(f"{change if change > 0 else change + (1 << size) - 1:0{size}b}")
            bits.append("0")
        before = color
    text = "".join(bits)
    text += "1" * (-len(text) % 8)
    content = int(text, 2).to_bytes(len(text) // 8).replace(b"\xff", b"\xff\0")

    segments = (0xDB, quantization), (0xC0, frame), (0xC4, averages), (0xC4, ends), (0xDA, scan)
    head = b"".join(struct.pack(">BBH", 0xFF, marker, len(data) + 2) + data for marker, data in segments)
    return b"\xff\xd8" + head + content + b"\xff\xd9"
