"""A player gets the video of its window, and nothing else."""

from datetime import datetime, timedelta, timezone
import json
import os
from pathlib import Path
import re
import struct
import unittest
from urllib.parse import parse_qsl, urlsplit

from errors import Rejected
import explore_rows
from recordings import Recordings
from sign_in import Grant

CONTRACTS = Path(os.environ["CONTRACTS_BUILD_FILE"]).parent
ENTRANCE = "00000000-0000-4000-8000-600000000001"
GATE = "00000000-0000-4000-8000-600000000002"
LONG_GAP = "00000000-0000-4000-8000-600000000005"
NEVER_RECORDED = "00000000-0000-4000-8000-600000000006"
PROFILE = "00000000-0000-4000-8000-700000000001"


def us(hour: int, minute: int = 0, second: int = 0) -> int:
    return int(datetime(2026, 1, 5, hour, minute, second, tzinfo=timezone.utc).timestamp()) * 1_000_000


def boxes(content: bytes) -> dict[bytes, bytes]:
    """The parts of an MP4 file or box, by their names."""
    found, at = {}, 0
    while at < len(content):
        size, name = struct.unpack_from(">I4s", content, at)
        found[name] = content[at + 8 : at + size]
        at += size
    return found


class RecordingsTest(unittest.TestCase):
    def setUp(self):
        self.now = datetime(2026, 1, 5, 12, 15, tzinfo=timezone.utc)
        self.grant = Grant("00000000-0000-4000-8000-0000000000aa")
        self.recordings = Recordings(explore_rows.cameras(self.now), lambda: self.now)

    def refused(self, error, call, *arguments):
        with self.assertRaises(Rejected) as caught:
            call(*arguments)
        self.assertEqual(error, caught.exception.body["error"])
        return caught.exception

    def timeline(self, start, end, camera=ENTRANCE):
        return self.recordings.timeline(camera, {"from_us": str(start), "to_us": str(end), "bucket_count": "4"})

    def play(self, start, end):
        window = {"from_us": start, "to_us": end, "stream_profile_id": PROFILE}
        return self.recordings.playback(ENTRANCE, window, self.grant)["playlist_path"]

    def get(self, address, camera=ENTRANCE):
        """Fetches an address as a player does, for this camera."""
        url = urlsplit(address)
        path = url.path.removeprefix(f"/api/mobile/v1/media/cameras/{ENTRANCE}/").split("/")
        return self.recordings.media(camera, path, dict(parse_qsl(url.query)))[0]

    def test_a_timeline_is_like_that_of_the_contract(self):
        expected = json.loads((CONTRACTS / "camera_timeline.json").read_text("utf-8"))["data"]
        answer = self.timeline(us(10), us(11))
        self.assertEqual(expected.keys(), answer.keys())
        for part in ("buckets", "blocks", "gaps"):
            self.assertEqual(expected[part][0].keys(), answer[part][0].keys(), part)

    def test_a_timeline_has_the_gap_of_each_hour_and_ends_now(self):
        answer = self.timeline(us(11), us(14))
        spans = [(block["timeline_start_us"], block["timeline_end_us"]) for block in answer["blocks"]]
        expected = [us(11), us(11, 10), us(11, 30), us(11, 40), us(11, 50), us(12)]
        self.assertEqual(expected, [start for start, _ in spans])
        self.assertEqual(us(12, 10), spans[-1][1])
        self.assertEqual([(us(11, 20), us(11, 30))], [(gap["start_us"], gap["end_us"]) for gap in answer["gaps"]])
        self.assertEqual(
            [["local_only", "gap"], ["local_only"], ["not_scheduled"], ["not_scheduled"]],
            [bucket["states"] for bucket in answer["buckets"]],
        )

    def test_a_day_has_a_long_and_a_short_gap(self):
        gaps = self.timeline(us(0), us(23), LONG_GAP)["gaps"]
        self.assertEqual(
            [(us(2), us(4, 10), "source_unavailable"), (us(6, 30), us(6, 40), "run_stopped")],
            [(gap["start_us"], gap["end_us"], gap["reason"]) for gap in gaps],
        )

    def test_a_gap_that_goes_on_ends_with_the_window(self):
        self.now = self.now.replace(hour=3)
        [gap] = self.timeline(us(0), us(23), LONG_GAP)["gaps"]
        self.assertEqual((None, us(23), True), (gap["end_us"], gap["effective_end_us"], gap["open?"]))

    def test_a_camera_may_have_no_recordings(self):
        answer = self.timeline(us(0), us(23), NEVER_RECORDED)
        self.assertEqual(([], []), (answer["blocks"], answer["gaps"]))
        window = {"from_us": us(11), "to_us": us(12)}
        self.refused("recording_unavailable", self.recordings.playback, NEVER_RECORDED, window, self.grant)

    def test_every_picture_of_a_window_fits_to_the_one_before(self):
        # From the end of a block, over the gap, into the next one.
        lines = self.get(self.play(us(11, 19, 50), us(11, 30, 6))).decode().splitlines()
        starts, expected = [], None
        for number, line in enumerate(lines):
            if line.startswith("#EXT-X-DISCONTINUITY"):
                expected = None
            if line.startswith("#EXT-X-PROGRAM-DATE-TIME:"):
                starts.append(line.partition(":")[2])
            if line.startswith("blocks/"):
                length = float(re.fullmatch(r"#EXTINF:([\d.]+),", lines[number - 1])[1])
                start, milliseconds = self.check_fragment(self.get(line))
                self.assertEqual(length * 1000, milliseconds)
                self.assertEqual(expected if expected is not None else start, start)
                expected = start + milliseconds
        self.assertEqual(["2026-01-05T11:19:48.000000Z", "2026-01-05T11:30:00.000000Z"], starts)
        [address] = re.findall(r'#EXT-X-MAP:URI="([^"]+)"', "\n".join(lines))
        self.assertEqual({b"ftyp", b"moov"}, boxes(self.get(address)).keys())

    def check_fragment(self, content) -> tuple[int, int]:
        """Returns its start and its length in milliseconds."""
        parts = boxes(content)
        track = boxes(boxes(parts[b"moof"])[b"traf"])
        count, offset = struct.unpack_from(">Ii", track[b"trun"], 4)
        samples = list(struct.iter_unpack(">III", track[b"trun"][12:]))
        self.assertEqual(count, len(samples))
        self.assertEqual(sum(size for _, size, _ in samples), len(parts[b"mdat"]))
        for _, size, _ in samples:
            [unit] = struct.unpack_from(">I", content, offset)
            self.assertEqual(size, unit + 4)
            offset += size
        [start] = struct.unpack(">Q", track[b"tfdt"][4:])
        return start, sum(length for length, _, _ in samples)

    def test_a_ticket_is_for_one_camera_one_window_and_one_sign_in(self):
        address = self.play(us(11), us(11, 10))
        playlist = self.get(address).decode()
        first = next(line for line in playlist.splitlines() if line.startswith("blocks/"))
        outside = self.timeline(us(11, 10), us(11, 20))["blocks"][0]["entry_id"]
        refused = [
            self.refused("media_ticket_refused", self.get, address, GATE),
            self.refused("media_ticket_refused", self.get, address + "x"),
            self.refused("media_ticket_refused", self.get, first.partition("?")[0]),
            self.refused("media_ticket_refused", self.get, re.sub(r"blocks/[^/]+", f"blocks/{outside}", first)),
        ]
        self.grant.is_open = False
        refused.append(self.refused("media_ticket_refused", self.get, address))
        # Nobody can tell from the answer what was wrong.
        self.assertEqual([(403, {"error": "media_ticket_refused"})] * 5, [(r.status, r.body) for r in refused])

    def test_a_ticket_ends_and_a_new_one_works(self):
        first = self.play(us(11), us(11, 10))
        self.now += timedelta(minutes=15)
        self.refused("media_ticket_refused", self.get, first)
        second = self.play(us(11), us(11, 10))
        self.get(second)
        self.recordings.expire_tickets()
        self.refused("media_ticket_refused", self.get, second)
        self.get(self.play(us(11), us(11, 10)))

    def test_a_window_needs_a_recording_and_an_end(self):
        self.refused("recording_unavailable", self.play, us(11, 20), us(11, 30))
        self.refused("recording_window_not_satisfiable", self.play, us(10), us(11, 1))
        self.refused("recording_window_not_satisfiable", self.play, us(11), us(11))
        self.refused("invalid_request", self.play, "today", us(11))
        self.refused("recording_not_found", self.recordings.playback, GATE, {"stream_profile_id": PROFILE}, self.grant)

    def test_a_block_has_a_thumbnail(self):
        early, late = (block["entry_id"] for block in self.timeline(us(11), us(11, 20))["blocks"])
        self.assertNotEqual(self.recordings.thumbnail(ENTRANCE, early), self.recordings.thumbnail(ENTRANCE, late))
        self.refused("thumbnail_not_found", self.recordings.thumbnail, GATE, early)


if __name__ == "__main__":
    unittest.main()
