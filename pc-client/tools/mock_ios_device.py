# pc-client/tools/mock_ios_device.py
"""Local mock iOS device server implementing the PVProtocol for desktop UI testing."""

import hashlib
import io
import json
import os
import socket
import struct
import sys
import tempfile
import threading
import time
from pathlib import Path

from PIL import Image, ImageDraw

ROOT_DIR = Path(__file__).resolve().parent.parent
if str(ROOT_DIR) not in sys.path:
    sys.path.insert(0, str(ROOT_DIR))

from core.protocol import DEFAULT_PORT, MsgType, encode_json_packet, encode_packet, recv_packet


class MockIOSServer:
    def __init__(self, host: str = "127.0.0.1", port: int = DEFAULT_PORT):
        self.host = host
        self.port = port
        self._sock: socket.socket | None = None
        self._running = False
        self.touch_log = []
        self.key_log = []
        self.text_log = []
        self.received_videos = []
        self._transfers = {}
        self._tmp_dir = tempfile.mkdtemp(prefix="pv_mock_ios_")
        self._fps = 15
        self._last_touch = (0.5, 0.5)

    def start(self) -> None:
        self._sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self._sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self._sock.bind((self.host, self.port))
        self._sock.listen(4)
        self._running = True
        threading.Thread(target=self._accept_loop, daemon=True).start()

    def stop(self) -> None:
        self._running = False
        if self._sock:
            try:
                self._sock.close()
            except OSError:
                pass

    def _accept_loop(self) -> None:
        while self._running and self._sock:
            try:
                cfd, _ = self._sock.accept()
            except OSError:
                break
            threading.Thread(target=self._handle_client, args=(cfd,), daemon=True).start()

    def _render_frame(self, tick: int) -> bytes:
        w, h = 390, 844
        img = Image.new("RGB", (w, h), (18, 24, 38))
        draw = ImageDraw.Draw(img)
        draw.rectangle([20, 40, w - 20, 120], fill=(37, 99, 235), outline=(96, 165, 250))
        draw.text((36, 68), f"Mock iPhone 15 Pro  |  Frame #{tick}", fill=(255, 255, 255))
        draw.text((36, 150), f"Videos received: {len(self.received_videos)}", fill=(148, 163, 184))
        draw.text((36, 180), f"Last key: {self.key_log[-1] if self.key_log else 'none'}", fill=(148, 163, 184))
        tx = int(self._last_touch[0] * w)
        ty = int(self._last_touch[1] * h)
        draw.ellipse([tx - 16, ty - 16, tx + 16, ty + 16], outline=(56, 189, 248), width=3)
        buf = io.BytesIO()
        img.save(buf, format="JPEG", quality=70)
        return buf.getvalue()

    def _handle_client(self, cfd: socket.socket) -> None:
        send_lock = threading.Lock()
        active = [True]

        def send_pkt(data: bytes) -> bool:
            if not active[0]:
                return False
            with send_lock:
                try:
                    cfd.sendall(data)
                    return True
                except OSError:
                    active[0] = False
                    return False

        hello = encode_json_packet(
            MsgType.HELLO_INFO,
            {
                "name": "Mock iPhone",
                "model": "iPhone16,1",
                "ios_version": "16.5.0",
                "width": 1179,
                "height": 2556,
                "fps": self._fps,
            },
        )
        send_pkt(hello)

        def stream_loop() -> None:
            tick = 0
            while self._running and active[0]:
                tick += 1
                jpeg = self._render_frame(tick)
                payload = struct.pack(">BHH", 1, 390, 844) + jpeg
                if not send_pkt(encode_packet(MsgType.VIDEO_FRAME, payload)):
                    break
                time.sleep(1.0 / max(1, self._fps))

        threading.Thread(target=stream_loop, daemon=True).start()

        while self._running and active[0]:
            pkt = recv_packet(cfd)
            if pkt is None:
                break
            mtype, payload = pkt
            if mtype == MsgType.TOUCH_EVENT and len(payload) >= 10:
                act, nx, ny, fid = struct.unpack("<BffB", payload[:10])
                self.touch_log.append((act, round(nx, 3), round(ny, 3), fid))
                self._last_touch = (nx, ny)
            elif mtype == MsgType.MULTI_TOUCH and len(payload) >= 11:
                cnt = payload[0]
                for i in range(cnt):
                    off = 1 + i * 10
                    if off + 10 <= len(payload):
                        fid, act, nx, ny = struct.unpack("<BBff", payload[off : off + 10])
                        self.touch_log.append((act, round(nx, 3), round(ny, 3), fid))
            elif mtype == MsgType.KEY_ACTION:
                d = json.loads(payload.decode("utf-8"))
                self.key_log.append(d.get("action"))
            elif mtype == MsgType.TEXT_INPUT:
                d = json.loads(payload.decode("utf-8"))
                self.text_log.append((d.get("text"), d.get("submit")))
            elif mtype == MsgType.STREAM_CONFIG:
                d = json.loads(payload.decode("utf-8"))
                self._fps = int(d.get("fps", self._fps))
            elif mtype == MsgType.VIDEO_PUSH_START:
                d = json.loads(payload.decode("utf-8"))
                tid = d["transfer_id"]
                dest = os.path.join(self._tmp_dir, f"{tid}_{d['filename']}")
                self._transfers[tid] = {
                    "path": dest,
                    "fh": open(dest, "wb"),
                    "expected_size": int(d.get("size", 0)),
                    "sha256": d.get("sha256", ""),
                    "filename": d["filename"],
                }
            elif mtype == MsgType.VIDEO_PUSH_CHUNK and len(payload) >= 2:
                (id_len,) = struct.unpack(">H", payload[:2])
                tid = payload[2 : 2 + id_len].decode("utf-8")
                chunk = payload[2 + id_len :]
                st = self._transfers.get(tid)
                if st:
                    st["fh"].write(chunk)
            elif mtype == MsgType.VIDEO_PUSH_END:
                d = json.loads(payload.decode("utf-8"))
                tid = d["transfer_id"]
                st = self._transfers.pop(tid, None)
                if st:
                    st["fh"].close()
                    actual_sha = hashlib.sha256(Path(st["path"]).read_bytes()).hexdigest()
                    actual_size = os.path.getsize(st["path"])
                    ok = (actual_size == st["expected_size"]) and (
                        not st["sha256"] or actual_sha == st["sha256"]
                    )
                    if ok:
                        self.received_videos.append(st["path"])
                    send_pkt(
                        encode_json_packet(
                            MsgType.VIDEO_PUSH_ACK,
                            {
                                "transfer_id": tid,
                                "status": "saved" if ok else "error",
                                "message": "Mock saved to Photos" if ok else "Checksum/size mismatch",
                            },
                        )
                    )
            elif mtype == MsgType.PING:
                send_pkt(encode_packet(MsgType.PONG, payload))
            elif mtype == MsgType.CLIPBOARD_SYNC:
                d = json.loads(payload.decode("utf-8"))
                txt = d.get("text", "")
                self.text_log.append(("clip:" + txt, False))
                send_pkt(encode_json_packet(MsgType.CLIPBOARD_SYNC, {"text": txt + "_ios"}))
            elif mtype == MsgType.GESTURE_CMD:
                d = json.loads(payload.decode("utf-8"))
                self.key_log.append("gesture:" + str(d.get("gesture", "")))

        active[0] = False
        try:
            cfd.close()
        except OSError:
            pass


if __name__ == "__main__":
    srv = MockIOSServer()
    srv.start()
    print(f"Mock iOS device listening on 127.0.0.1:{DEFAULT_PORT}. Press Ctrl+C to stop.")
    try:
        while True:
            time.sleep(1)
    except KeyboardInterrupt:
        srv.stop()
