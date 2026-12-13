#!/usr/bin/env python3
# Copyright 2026 Carver Automation Corporation.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
"""Generates vectors.json, the published sr-au-v1 golden vectors.

This is an independent implementation of the digest, written from the
specification rather than from the agent's Go code, so the vectors can catch
a mistake in either. Every NAL unit below is hand-constructed; none is taken
from a real stream.

  digest = SHA-256("sr-au-v1" || codec || n || len_1 || nal_1 || ... )

codec is the four ASCII bytes "h264" or "h265"; n and each len_i are 32-bit
big-endian unsigned integers; nal_i are the VCL NAL units (H.264 types 1-5,
H.265 types 0-31) in payload order, as received (emulation-prevention bytes
kept), without start codes or length prefixes.

Run: python3 generate.py > vectors.json
"""

import hashlib
import json
import struct

# H.264 NAL units: header byte = forbidden(0) | nal_ref_idc << 5 | type.
H264_AUD = bytes([0x09, 0xF0])
H264_SPS_A = bytes([0x67, 0x64, 0x00, 0x1F, 0xAC, 0xD9, 0x40, 0x50])
H264_PPS_A = bytes([0x68, 0xEB, 0xE3, 0xCB, 0x22, 0xC0])
H264_SPS_B = bytes([0x67, 0x42, 0xC0, 0x1E, 0x95, 0xA0, 0x14, 0x01, 0x6C])
H264_PPS_B = bytes([0x68, 0xCE, 0x3C, 0x80])
H264_SEI = bytes([0x06, 0x05, 0x04, 0x11, 0x22, 0x33, 0x44, 0x80])
H264_FILLER = bytes([0x0C, 0xFF, 0xFF, 0xFF, 0x80])
# IDR slice (type 5) with an emulation-prevention byte (00 00 03) inside.
H264_IDR = bytes([0x65, 0x88, 0x84, 0x00, 0x00, 0x03, 0x01, 0x7F, 0x3C, 0x91])
# A second slice of the same IDR picture.
H264_IDR_SLICE2 = bytes([0x65, 0x08, 0x84, 0x21, 0xA0, 0x5E])
H264_P = bytes([0x41, 0x9A, 0x24, 0x6C, 0x41, 0x0F])  # non-IDR, reference
H264_B = bytes([0x01, 0x9E, 0x42, 0x79, 0x0D, 0x58])  # non-IDR, non-reference

# H.265 NAL units: two-byte header = type << 1, then nuh_temporal_id_plus1 = 1.
def h265(nal_type, body):
    return bytes([nal_type << 1, 0x01]) + bytes(body)

H265_VPS = h265(32, [0x0C, 0x01, 0xFF, 0xFF])
H265_SPS = h265(33, [0x01, 0x01, 0x60, 0x00, 0x00])
H265_PPS = h265(34, [0xC1, 0x72, 0xB4])
H265_AUD = h265(35, [0x50])
H265_SEI = h265(39, [0x05, 0x02, 0xAB, 0xCD, 0x80])
H265_IDR = h265(19, [0xAF, 0x08, 0x00, 0x00, 0x03, 0x02, 0x40, 0x9C])  # IDR_W_RADL
H265_TRAIL_R = h265(1, [0xD0, 0x0A, 0x63, 0x18])
H265_TRAIL_N = h265(0, [0xC4, 0x11, 0x07, 0x2E])  # non-reference (B-picture)


def digest(codec, vcl_units):
    h = hashlib.sha256()
    h.update(b"sr-au-v1")
    h.update(codec)
    h.update(struct.pack(">I", len(vcl_units)))
    for nal in vcl_units:
        h.update(struct.pack(">I", len(nal)))
        h.update(nal)
    return h.hexdigest()


def annexb(*nals, long_start=True):
    out = b""
    for i, nal in enumerate(nals):
        out += (b"\x00\x00\x00\x01" if long_start or i == 0 else b"\x00\x00\x01") + nal
    return out


def length_prefixed(*nals):
    return b"".join(struct.pack(">I", len(nal)) + nal for nal in nals)


def vector(name, codec, payload_format, payload, vcl, pts=None, note=""):
    v = {
        "name": name,
        "codec": codec,
        "payload_format": payload_format,
        "payload_hex": payload.hex(),
        "digest_hex": digest(codec.encode("ascii"), vcl) if vcl else None,
        "binary_codec_digest_hex": digest({"h264": b"\x01", "h265": b"\x02"}[codec], vcl) if vcl else None,
    }
    if pts is not None:
        v["pts"] = pts
    if note:
        v["note"] = note
    return v


VECTORS = [
    vector("h264-annexb-idr", "h264", "annexb",
           annexb(H264_AUD, H264_SPS_A, H264_PPS_A, H264_SEI, H264_IDR, H264_FILLER, long_start=False),
           [H264_IDR], pts=0,
           note="AUD, SPS, PPS, SEI and filler are excluded; 3-byte start codes after the first."),
    vector("h264-annexb-idr-rewritten-parameter-sets", "h264", "annexb",
           annexb(H264_SPS_B, H264_PPS_B, H264_IDR),
           [H264_IDR], pts=0,
           note="Different SPS/PPS, no AUD or SEI: same digest as h264-annexb-idr."),
    vector("h264-avcc-idr", "h264", "avcc",
           length_prefixed(H264_SPS_A, H264_PPS_A, H264_IDR),
           [H264_IDR], pts=0,
           note="4-byte length prefixes: same digest as h264-annexb-idr."),
    vector("h264-annexb-trailing-zero-bytes", "h264", "annexb",
           b"\x00\x00\x00\x01" + H264_SPS_A + b"\x00\x00" + b"\x00\x00\x00\x01" + H264_IDR + b"\x00\x00",
           [H264_IDR], pts=0,
           note="trailing_zero_8bits between and after NAL units are not part of any NAL unit."),
    vector("h264-annexb-two-slices", "h264", "annexb",
           annexb(H264_AUD, H264_IDR, H264_IDR_SLICE2),
           [H264_IDR, H264_IDR_SLICE2], pts=3000),
    # B-frame ordering: access units in decode order I, P, B with presentation
    # order I, B, P. Each digest depends only on its own access unit.
    vector("h264-bframes-decode-order-1-I", "h264", "annexb", annexb(H264_AUD, H264_IDR), [H264_IDR], pts=0),
    vector("h264-bframes-decode-order-2-P", "h264", "annexb", annexb(H264_AUD, H264_P), [H264_P], pts=6000),
    vector("h264-bframes-decode-order-3-B", "h264", "annexb", annexb(H264_AUD, H264_B), [H264_B], pts=3000),
    vector("h264-parameter-sets-only", "h264", "annexb",
           annexb(H264_SPS_A, H264_PPS_A, H264_SEI), [],
           note="No VCL NAL unit: no digest entry."),
    vector("h265-annexb-idr", "h265", "annexb",
           annexb(H265_AUD, H265_VPS, H265_SPS, H265_PPS, H265_SEI, H265_IDR),
           [H265_IDR], pts=0,
           note="VPS, SPS, PPS, AUD and SEI are excluded."),
    vector("h265-hvcc-idr", "h265", "hvcc",
           length_prefixed(H265_VPS, H265_SPS, H265_PPS, H265_IDR),
           [H265_IDR], pts=0,
           note="4-byte length prefixes: same digest as h265-annexb-idr."),
    vector("h265-bframes-decode-order-1-I", "h265", "annexb", annexb(H265_IDR), [H265_IDR], pts=0),
    vector("h265-bframes-decode-order-2-P", "h265", "annexb", annexb(H265_TRAIL_R), [H265_TRAIL_R], pts=6000),
    vector("h265-bframes-decode-order-3-B", "h265", "annexb", annexb(H265_AUD, H265_TRAIL_N), [H265_TRAIL_N], pts=3000),
]

if __name__ == "__main__":
    print(json.dumps({"algorithm": "sr-au-v1", "vectors": VECTORS}, indent=2))
