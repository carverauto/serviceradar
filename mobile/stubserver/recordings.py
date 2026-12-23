"""Recordings of the cameras: the timeline, tickets, playlists and the video itself.

Every camera was recorded for the last seven days, from the start of an hour to 20 minutes past it
and from half past to the end, in blocks of ten minutes. The rest of each hour is a gap.
"""

from collections.abc import Callable
from dataclasses import dataclass
from datetime import datetime, timedelta, timezone
import re
import secrets
from urllib.parse import quote
from uuid import UUID, uuid5

import camera_picture
import camera_video
from errors import Rejected, invalid_request
from sign_in import Grant

SECOND = 1_000_000
BLOCK = 600
HOUR = 3600
# The seconds of an hour between which nothing is recorded.
GAP = (1200, 1800)
DAYS = 7
TICKET_SECONDS = 15 * 60
_FRAGMENT = camera_video.FRAGMENT_SECONDS
_IDS = UUID("00000000-0000-4000-8000-000000000000")


@dataclass
class Ticket:
    grant: Grant
    camera: str
    profile: str
    start_us: int
    end_us: int
    expires_at: float


class Recordings:
    def __init__(self, rows: list[dict], clock: Callable[[], datetime] = lambda: datetime.now(timezone.utc)):
        # A camera keeps its recordings when it is removed.
        self._profiles = {row["id"]: row["stream_profiles"][0]["id"] for row in rows}
        self._clock = clock
        self._tickets: dict[str, Ticket] = {}

    def expire_tickets(self) -> None:
        for ticket in self._tickets.values():
            ticket.expires_at = 0

    def timeline(self, camera: str, query: dict[str, str]) -> dict:
        profile = self._profile(camera, query.get("stream_profile_id"))
        start, end = _window(query, timedelta(days=31))
        count = _integer(query.get("bucket_count", "120"))
        if not 1 <= count <= 1440:
            raise invalid_request()
        blocks = [self._block(camera, profile, at) for at in self._blocks(start, end)]
        gaps = [_gap(camera, profile, at) for at in self._gaps(start, end)]
        return {
            "camera_source_id": camera,
            "stream_profile_id": query.get("stream_profile_id"),
            "from_us": start,
            "to_us": end,
            "bucket_count": count,
            "scheduled_continuous?": True,
            "time_basis": "received",
            "time_uncertainty": "unmeasured",
            "buckets": [_bucket(n, start, end, count, blocks, gaps) for n in range(count)],
            "blocks": blocks,
            "gaps": gaps,
            "holds": [],
            "reanchors": [],
        }

    def thumbnail(self, camera: str, id: str) -> bytes:
        self._profile(camera, None)
        at = self._block_start(camera, id.removesuffix(".jpg"))
        if at is None:
            raise Rejected(404, "thumbnail_not_found")
        return camera_picture.still(0, at // 60 % 60)

    def playback(self, camera: str, body: dict, grant: Grant) -> dict:
        """What starts playback: the address of a playlist, with a ticket for it."""
        profile = self._profile(camera, body.get("stream_profile_id"))
        start, end = _window(body, timedelta(hours=1))
        if not self._blocks(start, end):
            raise Rejected(409, "recording_unavailable")
        token, expires = secrets.token_urlsafe(32), self._clock() + timedelta(seconds=TICKET_SECONDS)
        self._tickets[token] = Ticket(grant, camera, profile, start, end, expires.timestamp())
        return {
            "playlist_path": f"/api/mobile/v1/media/cameras/{camera}/playlist.m3u8?media_token={quote(token)}",
            "expires_at": expires.strftime("%Y-%m-%dT%H:%M:%SZ"),
            "from_us": start,
            "to_us": end,
        }

    def media(self, camera: str, path: list[str], query: dict[str, str]) -> tuple[bytes, str]:
        """A playlist or a piece of video, and its type. Only the ticket counts."""
        token = query.get("media_token", "")
        ticket = self._tickets.get(token)
        now = self._clock().timestamp()
        if ticket is None or ticket.camera != camera or not ticket.grant.is_open or now >= ticket.expires_at:
            raise _refused()
        if path == ["playlist.m3u8"]:
            return self._playlist(ticket, token).encode(), "application/vnd.apple.mpegurl"
        match path:
            case ["blocks", block, "init"]:
                number = None
            case ["blocks", block, "fragments", index] if re.fullmatch(r"\d{1,4}", index):
                number = int(index)
            case _:
                raise invalid_request()
        at = self._block_start(camera, block)
        if at is None or at not in self._blocks(ticket.start_us, ticket.end_us):
            raise _refused()
        if number is None:
            return camera_video.init(), "video/mp4"
        if number >= BLOCK // _FRAGMENT:
            raise Rejected(404, "recording_not_found")
        start = at + number * _FRAGMENT
        return camera_video.fragment(number + 1, start - _run_start(at), start // 60 % 60), "video/mp4"

    def _playlist(self, ticket: Ticket, token: str) -> str:
        """Fragment by fragment, as far as they touch the window."""
        lines = ["#EXTM3U", "#EXT-X-VERSION:7", "#EXT-X-PLAYLIST-TYPE:VOD", f"#EXT-X-TARGETDURATION:{_FRAGMENT}"]
        lines.append("#EXT-X-MEDIA-SEQUENCE:0")
        before = None
        for block in self._blocks(ticket.start_us, ticket.end_us):
            address = f"blocks/{_block_id(ticket.camera, block)}"
            token_part = f"?source=auto&media_token={quote(token)}"
            for number, at in enumerate(range(block, block + BLOCK, _FRAGMENT)):
                if (at + _FRAGMENT) * SECOND <= ticket.start_us or at * SECOND >= ticket.end_us:
                    continue
                if before is None:
                    lines.append(f'#EXT-X-MAP:URI="{address}/init{token_part}"')
                elif at != before + _FRAGMENT:
                    lines.append("#EXT-X-DISCONTINUITY")
                if before is None or at != before + _FRAGMENT:
                    time = datetime.fromtimestamp(at, timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ")
                    lines.append(f"#EXT-X-PROGRAM-DATE-TIME:{time}")
                lines += [f"#EXTINF:{_FRAGMENT}.000000000,", f"{address}/fragments/{number}{token_part}"]
                before = at
        return "\n".join([*lines, "#EXT-X-ENDLIST"]) + "\n"

    def _profile(self, camera: str, asked: str | None) -> str:
        profile = self._profiles.get(camera)
        if profile is None or asked not in (None, profile):
            raise Rejected(404, "recording_not_found")
        return profile

    def _times(self) -> range:
        """The start of every ten minutes that are over and still kept."""
        now = int(self._clock().timestamp())
        return range((now - DAYS * 86400) // BLOCK * BLOCK, now // BLOCK * BLOCK, BLOCK)

    def _blocks(self, start_us: int, end_us: int) -> list[int]:
        """When the recorded blocks start that touch this window, in seconds."""
        first = start_us // SECOND // BLOCK * BLOCK
        times = range(first, -(-end_us // SECOND), BLOCK)
        return [at for at in times if at in self._times() and not GAP[0] <= at % HOUR < GAP[1]]

    def _gaps(self, start_us: int, end_us: int) -> list[int]:
        times = range(start_us // SECOND // HOUR * HOUR + GAP[0], -(-end_us // SECOND), HOUR)
        ends = GAP[1] - GAP[0]
        return [at for at in times if (at + ends) * SECOND > start_us and at in self._times()]

    def _block_start(self, camera: str, id: str) -> int | None:
        return next((at for at in self._times() if at % HOUR not in range(*GAP) and _block_id(camera, at) == id), None)

    def _block(self, camera: str, profile: str, at: int) -> dict:
        run = _run_start(at)
        return {
            "id": _block_id(camera, at),
            "entry_id": _block_id(camera, at),
            "recording_block_id": str(uuid5(_IDS, f"recording {camera} {at}")),
            "camera_source_id": camera,
            "stream_profile_id": profile,
            "storage_id": str(uuid5(_IDS, "storage")),
            "block_key": f"block-{at}",
            "clock_epoch": "epoch-1",
            "run_id": f"run-{run}",
            "anchor_id": f"anchor-{run}",
            "timeline_start_us": at * SECOND,
            "timeline_end_us": (at + BLOCK) * SECOND,
            "media_start_ns": (at - run) * 1_000_000_000,
            "media_end_ns": (at - run + BLOCK) * 1_000_000_000,
            "fragment_count": BLOCK // _FRAGMENT,
            "media_bytes": 18_000_000,
            "local_state": "present",
            "archive_state": "not_required",
            "archive_deleted_reason": None,
            "copy_state": "local_only",
            "playable?": True,
            "provisional?": False,
            "reanchored?": False,
            "contiguous_with_previous?": at != run and at - BLOCK in self._times(),
            "time_basis": "received",
            "time_uncertainty": "unmeasured",
            "time_uncertainty_us": None,
            "hold_summary": {
                "pinned_copy": None,
                "hold_count": 0,
                "kinds": [],
                "hold_ids": [],
                "archive_missing?": False,
            },
        }


def _gap(camera: str, profile: str, at: int) -> dict:
    end = at + GAP[1] - GAP[0]
    return {
        "id": str(uuid5(_IDS, f"gap {camera} {at}")),
        "camera_source_id": camera,
        "stream_profile_id": profile,
        "storage_id": str(uuid5(_IDS, "storage")),
        "run_id": f"run-{_run_start(at - BLOCK)}",
        "clock_epoch": "epoch-1",
        "start_us": at * SECOND,
        "end_us": end * SECOND,
        "effective_end_us": end * SECOND,
        "open?": False,
        "media_gap_ns": None,
        "reason": "source_unavailable",
        "detail_class": None,
        "time_basis": "received",
        "time_uncertainty": "unmeasured",
    }


def _bucket(number: int, start_us: int, end_us: int, count: int, blocks: list[dict], gaps: list[dict]) -> dict:
    start = start_us + number * (end_us - start_us) // count
    end = start_us + (number + 1) * (end_us - start_us) // count
    has_blocks = [block for block in blocks if block["timeline_start_us"] < end and block["timeline_end_us"] > start]
    has_gaps = [gap for gap in gaps if gap["start_us"] < end and gap["end_us"] > start]
    states = ["local_only"] * bool(has_blocks) + ["gap"] * bool(has_gaps) or ["not_scheduled"]
    return {
        "index": number,
        "start_us": start,
        "end_us": end,
        "state": states[0],
        "states": states,
        "block_count": len(has_blocks),
        "gap_count": len(has_gaps),
        "gap_reasons": ["source_unavailable"] * bool(has_gaps),
        "provisional?": False,
        "reanchored?": False,
        "held?": False,
    }


def _run_start(at: int) -> int:
    """A run goes over the full hour, from half past to 20 minutes past."""
    return (at - GAP[1]) // HOUR * HOUR + GAP[1]


def _block_id(camera: str, at: int) -> str:
    return str(uuid5(_IDS, f"{camera} {at}"))


def _window(values: dict, longest: timedelta) -> tuple[int, int]:
    start, end = _integer(values.get("from_us")), _integer(values.get("to_us"))
    if start < 0 or end <= start or end - start > longest / timedelta(microseconds=1):
        raise Rejected(416, "recording_window_not_satisfiable")
    return start, end


def _integer(value) -> int:
    """From a query it is text, from a body a number."""
    if isinstance(value, str) and re.fullmatch(r"\d{1,16}", value):
        return int(value)
    if isinstance(value, int) and not isinstance(value, bool):
        return value
    raise invalid_request()


def _refused() -> Rejected:
    return Rejected(403, "media_ticket_refused")
