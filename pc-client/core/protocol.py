# pc-client/core/protocol.py
import json
import socket
import struct
from enum import IntEnum
from typing import Any, Dict, List, Optional, Tuple


DEFAULT_PORT = 27183
MAX_PACKET_SIZE = 32 * 1024 * 1024


class MsgType(IntEnum):
    HELLO_INFO = 0x01
    VIDEO_FRAME = 0x02
    TOUCH_EVENT = 0x10
    KEY_ACTION = 0x11
    TEXT_INPUT = 0x12
    STREAM_CONFIG = 0x13
    CLIPBOARD_SYNC = 0x14
    MULTI_TOUCH = 0x15
    GESTURE_CMD = 0x16
    VIDEO_PUSH_START = 0x20
    VIDEO_PUSH_CHUNK = 0x21
    VIDEO_PUSH_END = 0x22
    VIDEO_PUSH_ACK = 0x23
    PING = 0x30
    PONG = 0x31
    STATUS_LOG = 0x32


class TouchAction(IntEnum):
    DOWN = 0
    MOVE = 1
    UP = 2
    CANCEL = 3


def encode_packet(msg_type: int, payload: bytes = b"") -> bytes:
    body_len = 1 + len(payload)
    return struct.pack(">IB", body_len, msg_type) + payload


def encode_json_packet(msg_type: int, data: Dict[str, Any]) -> bytes:
    payload = json.dumps(data, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    return encode_packet(msg_type, payload)


def encode_touch_packet(action: int, norm_x: float, norm_y: float, finger_id: int = 1) -> bytes:
    nx = max(0.0, min(1.0, float(norm_x)))
    ny = max(0.0, min(1.0, float(norm_y)))
    payload = struct.pack("<BffB", int(action), nx, ny, int(finger_id) & 0xFF)
    return encode_packet(MsgType.TOUCH_EVENT, payload)


def encode_multi_touch_packet(fingers: List[Tuple[int, int, float, float]]) -> bytes:
    """Encode 1..5 fingers: each tuple is (finger_id, action, norm_x, norm_y)."""
    clamped = fingers[:5]
    buf = bytearray(struct.pack(">B", len(clamped)))
    for fid, act, nx, ny in clamped:
        cx = max(0.0, min(1.0, float(nx)))
        cy = max(0.0, min(1.0, float(ny)))
        buf.extend(struct.pack("<BBff", int(fid) & 0xFF, int(act) & 0xFF, cx, cy))
    return encode_packet(MsgType.MULTI_TOUCH, bytes(buf))


def encode_video_chunk_packet(transfer_id: str, chunk: bytes) -> bytes:
    id_bytes = transfer_id.encode("utf-8")
    payload = struct.pack(">H", len(id_bytes)) + id_bytes + chunk
    return encode_packet(MsgType.VIDEO_PUSH_CHUNK, payload)


def decode_video_frame(payload: bytes) -> Tuple[int, int, int, bytes]:
    if len(payload) < 5:
        raise ValueError("Video frame payload too short")
    orientation, width, height = struct.unpack(">BHH", payload[:5])
    return orientation, width, height, payload[5:]


def recv_exact(sock: socket.socket, n: int) -> Optional[bytes]:
    buf = bytearray()
    while len(buf) < n:
        try:
            chunk = sock.recv(n - len(buf))
        except (OSError, TimeoutError):
            return None
        if not chunk:
            return None
        buf.extend(chunk)
    return bytes(buf)


def recv_packet(sock: socket.socket) -> Optional[Tuple[int, bytes]]:
    hdr = recv_exact(sock, 4)
    if not hdr:
        return None
    (total_len,) = struct.unpack(">I", hdr)
    if total_len == 0 or total_len > MAX_PACKET_SIZE:
        return None
    body = recv_exact(sock, total_len)
    if not body:
        return None
    msg_type = body[0]
    return msg_type, body[1:]
