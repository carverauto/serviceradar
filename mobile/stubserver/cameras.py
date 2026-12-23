"""Stills, and live view up to the point where the video would start to flow.

The relay sessions behave as the server's do where a wrong client would notice: a relay is not ready
at once, a second request for a camera gets the relay that is open, and a relay stays open as long
as somebody watches it. A session that a client forgets stays in the report.
"""

from collections.abc import Callable
from dataclasses import dataclass, field
from datetime import datetime, timedelta, timezone
from uuid import UUID, uuid4

import camera_picture
from errors import Rejected, invalid_request

LIMIT = 16
MOST_CANDIDATES = 32
FULL = "You are already watching as many live cameras as you are allowed. Close one to open another."
_FINGERPRINT = ":".join(["AB"] * 32)
# Nothing answers at this address, so an app stays at "Connecting".
_CANDIDATE = "candidate:{0} 1 UDP 2122252543 192.0.2.2{0} 40000 typ host"
_OFFER = f"""v=0
o=- 1 0 IN IP4 127.0.0.1
s=-
t=0 0
a=group:BUNDLE 0
a=msid-semantic:WMS *
m=video 9 UDP/TLS/RTP/SAVPF 96
c=IN IP4 0.0.0.0
a=mid:0
a=sendonly
a=msid:camera video
a=rtcp-mux
a=setup:actpass
a=ice-ufrag:exmp
a=ice-pwd:example-ice-password-000
a=ice-options:trickle
a=fingerprint:sha-256 {_FINGERPRINT}
a=rtpmap:96 H264/90000
a=fmtp:96 level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=42e01f
a=rtcp-fb:96 nack
a=rtcp-fb:96 nack pli
""".replace("\n", "\r\n")


@dataclass
class Viewer:
    id: str
    is_open: bool = True
    closes: int = 0

    def report(self) -> dict:
        return {"id": self.id, "open": self.is_open, "closes": self.closes}


@dataclass
class Relay:
    id: str
    camera: dict
    started_at: datetime
    status: str = "opening"
    # The sizes that the client asked a picture for, one for each time.
    opens: list[dict | None] = field(default_factory=list)
    closes: int = 0
    refused_viewer: bool = False
    viewers: list[Viewer] = field(default_factory=list)

    @property
    def is_open(self) -> bool:
        return self.status in ("opening", "active")

    def report(self) -> dict:
        return {
            "id": self.id,
            "camera_source_id": self.camera["id"],
            "open": self.is_open,
            "opens": self.opens,
            "closes": self.closes,
            "viewers": [viewer.report() for viewer in self.viewers],
        }


class Cameras:
    def __init__(self, rows: list[dict], clock: Callable[[], datetime] = lambda: datetime.now(timezone.utc)):
        """The rows are those of the queries. A camera that is removed leaves them."""
        self._rows = rows
        self._removed: set[str] = set()
        self._clock = clock
        self._relays: list[Relay] = []
        self._asked_for_still: set[str] = set()
        # Live sessions that the user has in a browser.
        self.in_use_elsewhere = 0
        self.has_live_view = True
        # No camera sends anything, so a relay never gets ready.
        self.is_silent = False

    def remove(self, id) -> None:
        self._rows.remove(self._camera(id))
        self._removed.add(id)

    def end_live(self) -> None:
        """The cameras stop sending. What the client closes later was still its to close."""
        for relay in self._relays:
            if relay.is_open:
                relay.status = "failed"
                for viewer in relay.viewers:
                    viewer.is_open = False

    def report(self) -> list[dict]:
        """Every relay session since the reset, from the first one."""
        return [relay.report() for relay in self._relays]

    def still(self, id: str) -> tuple[bytes, dict[str, str]]:
        """The JPEG and its headers."""
        if _uuid(id, "camera_source_id") in self._removed:
            raise Rejected(409, "camera_retired", "This camera was removed, so it has no snapshot.")
        camera = self._camera(id)
        if camera["availability_status"] == "unavailable":
            raise _no_still("agent_offline", 60, camera)
        # The server has no still of a camera with an unknown state, and has to ask it for one first.
        if camera["availability_status"] is None and id not in self._asked_for_still:
            self._asked_for_still.add(id)
            raise _no_still("pending", 5, camera)
        taken = self._clock() - timedelta(minutes=1)
        return camera_picture.still(taken.second % camera_picture.COLUMNS, taken.minute), {
            "Content-Type": "image/jpeg",
            "Cache-Control": "private, no-store",
            "X-Camera-Captured-At": _written(taken),
            "X-Camera-Image-Source": "cache",
        }

    def budget(self) -> dict:
        in_use = self.in_use_elsewhere + sum(relay.is_open for relay in self._relays)
        return {"limit": LIMIT, "in_use": in_use, "available": max(LIMIT - in_use, 0)}

    def open_relay(self, body: dict) -> dict:
        id, tile = _uuid(body.get("camera_source_id"), "camera_source_id"), body.get("tile")
        if tile is None:
            _uuid(body.get("stream_profile_id"), "stream_profile_id")
        elif not isinstance(tile, dict) or not all(_is_size(tile.get(side)) for side in ("width", "height")):
            raise invalid_request("tile must have a positive integer width and height")
        if id in self._removed:
            message = "This camera was removed, so it has no live view. Its retained recordings stay available."
            raise Rejected(409, "camera_retired", message)
        camera = self._camera(id)
        if camera["availability_status"] == "unavailable":
            raise Rejected(409, "agent_offline", "assigned agent is offline")
        relay = next((relay for relay in self._relays if relay.is_open and relay.camera is camera), None)
        if relay is None:
            if not self.budget()["available"]:
                raise Rejected(409, "live_budget_exhausted", FULL)
            relay = Relay(str(uuid4()), camera, self._clock())
            self._relays.append(relay)
        relay.opens.append(tile)
        return self._relay_answer(relay)

    def show_relay(self, id: str) -> dict:
        relay = self._relay(id)
        if relay.status == "opening" and not self.is_silent:
            relay.status = "active"
        return self._relay_answer(relay)

    def close_relay(self, id: str) -> dict:
        relay = self._relay(id)
        relay.closes += 1
        if relay.is_open and not any(viewer.is_open for viewer in relay.viewers):
            relay.status = "closed"
        return self._relay_answer(relay)

    def open_viewer(self, relay_id: str) -> dict:
        relay = self._relay(relay_id)
        if not self.has_live_view:
            raise Rejected(422, "webrtc_unavailable", "camera relay webrtc playback is unavailable")
        # Right after the relay is ready, the part that signals may not know it yet.
        if relay.status == "opening" or (relay.is_open and not relay.refused_viewer):
            relay.refused_viewer = relay.status == "active"
            raise Rejected(409, "relay_session_activating", "relay session is still activating")
        if not relay.is_open:
            raise Rejected(404, "relay_session_not_found", "relay session was not found")
        viewer = Viewer(str(uuid4()))
        relay.viewers.append(viewer)
        return _viewer_answer(relay, viewer, "offer_created", "gathering", 1) | {
            "transport": "membrane_webrtc",
            "signaling_path": _signaling_path(relay),
            "ice_servers": [],
            "ice_credentials": "not_configured",
        }

    def show_viewer(self, relay_id: str, id: str) -> dict:
        relay, viewer = self._viewer(relay_id, id)
        return _viewer_answer(relay, viewer, "offer_created", "complete", 2)

    def answer_viewer(self, relay_id: str, id: str, body: dict) -> dict:
        sdp = body.get("sdp")
        if not isinstance(sdp, str) or not sdp.strip():
            raise invalid_request("sdp is required")
        relay, viewer = self._viewer(relay_id, id)
        lines = sdp.splitlines()
        needed = ("m=video ", "a=ice-ufrag:", "a=ice-pwd:", "a=fingerprint:")
        if lines[0] != "v=0" or not all(any(line.startswith(start) for line in lines) for start in needed):
            raise Rejected(422, "webrtc_unavailable", "the answer is not a WebRTC session description")
        return _viewer_answer(relay, viewer, "answer_applied", "complete", 2)

    def add_candidates(self, relay_id: str, id: str, body: dict) -> dict:
        candidates = body.get("candidates")
        if not isinstance(candidates, list) or not candidates:
            raise invalid_request("candidates must be a non-empty list")
        if len(candidates) > MOST_CANDIDATES:
            raise invalid_request(f"candidates exceeds maximum batch size of {MOST_CANDIDATES}")
        if not all(isinstance(item, dict) and isinstance(item.get("candidate"), str) for item in candidates):
            raise invalid_request("candidate is required")
        relay, viewer = self._viewer(relay_id, id)
        return _viewer_answer(relay, viewer, "candidate_buffered", "complete", 2)

    def close_viewer(self, relay_id: str, id: str) -> dict:
        for viewer in self._relay(relay_id).viewers:
            # Also one that is closed, so that the report shows a client that closes twice.
            viewer.closes += viewer.id == id
        relay, viewer = self._viewer(relay_id, id)
        viewer.is_open = False
        ids = {"relay_session_id": relay.id, "viewer_session_id": viewer.id}
        return ids | {"signaling_state": "closed", "close_reason": "viewer closed"}

    def _camera(self, id) -> dict:
        camera = next((row for row in self._rows if row["id"] == id), None)
        if camera is None:
            raise Rejected(404, "not_found")
        return camera

    def _relay(self, id: str) -> Relay:
        relay = next((relay for relay in self._relays if relay.id == id), None)
        if relay is None:
            raise Rejected(404, "relay_session_not_found", "relay session was not found")
        return relay

    def _viewer(self, relay_id: str, id: str) -> tuple[Relay, Viewer]:
        relay = self._relay(relay_id)
        viewer = next((viewer for viewer in relay.viewers if viewer.id == id and viewer.is_open), None)
        if viewer is None:
            raise Rejected(404, "viewer_session_not_found", "webrtc viewer session was not found")
        return relay, viewer

    def _relay_answer(self, relay: Relay) -> dict:
        is_ready, now = relay.status == "active", _written(self._clock())
        transports = ["websocket_h264_annexb_webcodecs", "websocket_h264_annexb_jmuxer_mse"]
        live = {
            "webrtc_enabled": self.has_live_view,
            "webrtc_playback_transport": "membrane_webrtc" if self.has_live_view else None,
            "webrtc_signaling_path": _signaling_path(relay) if self.has_live_view else None,
            "webrtc_ice_servers": [],
            "available_playback_transports": ["membrane_webrtc"] * self.has_live_view + transports,
            "preferred_playback_transport": "membrane_webrtc" if self.has_live_view else transports[0],
            "playback_codec_hint": "h264",
            "playback_container_hint": "annexb",
            "playback_transport_requirements": {
                transports[0]: ["websocket", "webcodecs", "video_decoder"],
                transports[1]: ["websocket", "media_source", "mse_h264"],
            },
        }
        return live | {
            "id": relay.id,
            "camera_source_id": relay.camera["id"],
            "stream_profile_id": relay.camera["stream_profiles"][0]["id"],
            "agent_id": "agent-site01",
            "gateway_id": "gateway-site01",
            "status": relay.status,
            "playback_state": {"opening": "pending", "active": "ready"}.get(relay.status, relay.status),
            "viewer_count": sum(viewer.is_open for viewer in relay.viewers),
            "lease_expires_at": _written(self._clock() + timedelta(seconds=30)),
            "media_ingest_id": "media-1" if is_ready else None,
            "viewer_stream_path": f"/v1/camera-relay-sessions/{relay.id}/stream",
            "termination_kind": {"closed": "viewer_idle", "failed": "failure"}.get(relay.status),
            "close_reason": "viewer disconnected" if relay.status == "closed" else None,
            "failure_reason": "upstream_closed" if relay.status == "failed" else None,
            "inserted_at": _written(relay.started_at),
            "updated_at": now,
        }


def _viewer_answer(relay: Relay, viewer: Viewer, state: str, gathering: str, candidates: int) -> dict:
    return {
        "relay_session_id": relay.id,
        "viewer_session_id": viewer.id,
        "signaling_state": state,
        "ice_gathering_state": gathering,
        "offer_sdp": _OFFER,
        "remote_ice_candidates": [
            {"candidate": _CANDIDATE.format(n), "sdpMid": "0", "sdpMLineIndex": 0} for n in range(1, candidates + 1)
        ],
        "expires_at": _written(relay.started_at + timedelta(minutes=1)),
    }


def _signaling_path(relay: Relay) -> str:
    return f"/api/camera-relay-sessions/{relay.id}/webrtc/session"


def _no_still(reason: str, retry_after: int, camera: dict) -> Rejected:
    status = camera["availability_status"]
    headers = {"Retry-After": str(retry_after), "Cache-Control": "private, no-store"}
    return Rejected(404, "snapshot_not_available", headers=headers, reason=reason, availability_status=status)


def _uuid(value, name: str) -> str:
    if value is None:
        raise invalid_request(f"{name} is required")
    try:
        return str(UUID(value))
    except (AttributeError, TypeError, ValueError):
        raise invalid_request(f"{name} must be a valid UUID") from None


def _is_size(value) -> bool:
    return isinstance(value, int) and not isinstance(value, bool) and value > 0


def _written(time: datetime) -> str:
    return time.strftime("%Y-%m-%dT%H:%M:%S.%fZ")
