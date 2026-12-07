# pc-client/core/device_client.py
"""Threaded TCP/USB connection manager for a single iOS device."""

import hashlib
import json
import os
import queue
import socket
import struct
import threading
import time
import uuid
from dataclasses import dataclass
from typing import Any, Dict, List, Optional

from PyQt6.QtCore import QObject, pyqtSignal
from PyQt6.QtGui import QImage

from .protocol import (
    DEFAULT_PORT,
    MsgType,
    decode_video_frame,
    encode_json_packet,
    encode_multi_touch_packet,
    encode_packet,
    encode_video_chunk_packet,
    recv_packet,
)
from .usbmux import connect_usb_port
from .video_prep import prepare_video_for_ios


CHUNK_SIZE = 64 * 1024


@dataclass
class DiscoveredDevice:
    name: str
    model: str
    ios_version: str
    ip: str
    port: int
    udid: str = ""


def discover_lan_devices(port: int = DEFAULT_PORT, timeout: float = 1.2) -> List[DiscoveredDevice]:
    """Broadcast UDP PV_DISCOVER to find Wi-Fi connected jailbroken iPhones running phoneviewd."""
    results: List[DiscoveredDevice] = []
    seen_ips = set()

    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
        sock.settimeout(timeout)
        sock.sendto(b"PV_DISCOVER", ("255.255.255.255", port))

        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            remaining = max(0.05, deadline - time.monotonic())
            sock.settimeout(remaining)
            try:
                data, addr = sock.recvfrom(4096)
            except TimeoutError:
                break
            except OSError:
                break

            ip = addr[0]
            if ip in seen_ips:
                continue
            try:
                info = json.loads(data.decode("utf-8"))
                seen_ips.add(ip)
                results.append(
                    DiscoveredDevice(
                        name=str(info.get("name", "iPhone")),
                        model=str(info.get("model", "iPhone")),
                        ios_version=str(info.get("ios_version", "")),
                        ip=ip,
                        port=int(info.get("port", port)),
                        udid=str(info.get("udid", "")),
                    )
                )
            except Exception:
                continue
    finally:
        sock.close()
    return results


@dataclass
class VideoUploadJob:
    job_id: str
    filepath: str
    save_to_photos: bool = True
    batch_index: int = 1
    batch_total: int = 1


class IOSDeviceClient(QObject):
    connected = pyqtSignal(str, dict)
    disconnected = pyqtSignal(str, str)
    frame_received = pyqtSignal(str, bytes, int, int, int)
    image_ready = pyqtSignal(str)
    fps_updated = pyqtSignal(str, float)
    latency_updated = pyqtSignal(str, float)
    video_progress = pyqtSignal(str, str, int, str)  # device_key, job_id, pct, status_text
    video_finished = pyqtSignal(str, str, bool, str)  # device_key, job_id, success, message
    log_message = pyqtSignal(str, str)
    clipboard_received = pyqtSignal(str, str)  # device_key, text

    def __init__(
        self,
        device_key: str,
        display_name: str,
        mode: str,  # "usb" or "wifi"
        host: str = "127.0.0.1",
        port: int = DEFAULT_PORT,
        usb_device_id: int = 0,
        parent: Optional[QObject] = None,
    ):
        super().__init__(parent)
        self.device_key = device_key
        self.display_name = display_name
        self.mode = mode
        self.host = host
        self.port = port
        self.usb_device_id = usb_device_id

        self.device_info: Dict[str, Any] = {}
        self._sock: Optional[socket.socket] = None
        self._send_lock = threading.Lock()
        self._running = False
        self._upload_queue: "queue.Queue[Optional[VideoUploadJob]]" = queue.Queue()
        self._pending_acks: Dict[str, threading.Event] = {}
        self._ack_results: Dict[str, Dict[str, Any]] = {}
        self._ack_lock = threading.Lock()
        self._img_lock = threading.Lock()
        self._latest_image: Optional[QImage] = None
        self._image_pending = False

        self._rx_thread: Optional[threading.Thread] = None
        self._upload_thread: Optional[threading.Thread] = None
        self._ping_thread: Optional[threading.Thread] = None

    @property
    def is_connected(self) -> bool:
        return self._running and self._sock is not None

    def take_latest_image(self) -> Optional[QImage]:
        with self._img_lock:
            img = self._latest_image
            self._latest_image = None
            self._image_pending = False
            return img

    def start(self) -> None:
        if self._running:
            return
        self._running = True
        self._rx_thread = threading.Thread(target=self._connect_and_read_loop, daemon=True)
        self._rx_thread.start()

    def stop(self) -> None:
        self._running = False
        self._upload_queue.put(None)
        if self._sock is not None:
            try:
                self._sock.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            try:
                self._sock.close()
            except OSError:
                pass
            self._sock = None

    def _send_raw(self, data: bytes) -> bool:
        sock = self._sock
        if not sock or not self._running:
            return False
        with self._send_lock:
            try:
                sock.sendall(data)
                return True
            except OSError:
                return False

    def send_multi_touch(self, fingers: list) -> None:
        self._send_raw(encode_multi_touch_packet(fingers))

    def send_gesture(self, gesture_dict: Dict[str, Any]) -> None:
        self._send_raw(encode_json_packet(MsgType.GESTURE_CMD, gesture_dict))

    def send_key_action(self, action: str) -> None:
        self._send_raw(encode_json_packet(MsgType.KEY_ACTION, {"action": action}))

    def send_text(self, text: str, submit: bool = False) -> None:
        self._send_raw(encode_json_packet(MsgType.TEXT_INPUT, {"text": text, "submit": submit}))

    def send_clipboard(self, text: str) -> None:
        self._send_raw(encode_json_packet(MsgType.CLIPBOARD_SYNC, {"text": text}))

    def set_stream_config(self, fps: int, scale: float, quality: float) -> None:
        self._send_raw(
            encode_json_packet(
                MsgType.STREAM_CONFIG,
                {"fps": int(fps), "scale": float(scale), "quality": float(quality)},
            )
        )

    def enqueue_video(self, job: VideoUploadJob) -> None:
        self._upload_queue.put(job)

    def _connect_and_read_loop(self) -> None:
        reason = "Disconnected"
        try:
            if self.mode == "usb":
                self._sock = connect_usb_port(self.usb_device_id, self.port, timeout=5.0)
            else:
                s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
                s.settimeout(5.0)
                s.connect((self.host, self.port))
                s.settimeout(None)
                self._sock = s
            self._sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        except Exception as exc:
            self._running = False
            self.disconnected.emit(self.device_key, f"Connection failed: {exc}")
            return

        self._upload_thread = threading.Thread(target=self._upload_worker, daemon=True)
        self._upload_thread.start()
        self._ping_thread = threading.Thread(target=self._ping_worker, daemon=True)
        self._ping_thread.start()

        fps_count = 0
        fps_t0 = time.monotonic()

        try:
            while self._running and self._sock is not None:
                pkt = recv_packet(self._sock)
                if pkt is None:
                    reason = "Connection closed by device"
                    break
                msg_type, payload = pkt

                if msg_type == MsgType.HELLO_INFO:
                    try:
                        info = json.loads(payload.decode("utf-8"))
                    except Exception:
                        info = {}
                    self.device_info = info
                    if info.get("name"):
                        self.display_name = str(info["name"])
                    self.connected.emit(self.device_key, info)

                elif msg_type == MsgType.VIDEO_FRAME:
                    try:
                        ori, w, h, jpeg_bytes = decode_video_frame(payload)
                        img = QImage.fromData(jpeg_bytes, "JPG")
                        if not img.isNull():
                            should_emit = False
                            with self._img_lock:
                                self._latest_image = img
                                if not self._image_pending:
                                    self._image_pending = True
                                    should_emit = True
                            if should_emit:
                                self.image_ready.emit(self.device_key)
                        if self.receivers(self.frame_received) > 0:
                            self.frame_received.emit(self.device_key, jpeg_bytes, w, h, ori)
                        fps_count += 1
                        now = time.monotonic()
                        if now - fps_t0 >= 1.0:
                            self.fps_updated.emit(self.device_key, fps_count / (now - fps_t0))
                            fps_count = 0
                            fps_t0 = now
                    except Exception:
                        pass

                elif msg_type == MsgType.VIDEO_PUSH_ACK:
                    try:
                        ack = json.loads(payload.decode("utf-8"))
                    except Exception:
                        ack = {}
                    tid = str(ack.get("transfer_id", ""))
                    with self._ack_lock:
                        self._ack_results[tid] = ack
                        ev = self._pending_acks.get(tid)
                        if ev:
                            ev.set()

                elif msg_type == MsgType.PONG:
                    if len(payload) == 8:
                        (t_sent,) = struct.unpack(">d", payload)
                        rtt_ms = (time.monotonic() - t_sent) * 1000.0
                        self.latency_updated.emit(self.device_key, max(0.0, rtt_ms))

                elif msg_type == MsgType.STATUS_LOG:
                    try:
                        d = json.loads(payload.decode("utf-8"))
                        msg = str(d.get("message", ""))
                        if msg:
                            self.log_message.emit(self.device_key, msg)
                    except Exception:
                        pass

                elif msg_type == MsgType.CLIPBOARD_SYNC:
                    try:
                        d = json.loads(payload.decode("utf-8"))
                        txt = d.get("text")
                        if isinstance(txt, str) and txt:
                            self.clipboard_received.emit(self.device_key, txt)
                    except Exception:
                        pass
        except Exception as exc:
            reason = str(exc)
        finally:
            self._running = False
            self._upload_queue.put(None)
            if self._sock is not None:
                try:
                    self._sock.close()
                except OSError:
                    pass
                self._sock = None
            self.disconnected.emit(self.device_key, reason)

    def _ping_worker(self) -> None:
        while self._running:
            time.sleep(2.0)
            if not self._running:
                break
            ts_bytes = struct.pack(">d", time.monotonic())
            self._send_raw(encode_packet(MsgType.PING, ts_bytes))

    def _upload_worker(self) -> None:
        while self._running:
            job = self._upload_queue.get()
            if job is None:
                break
            if not self._running:
                self.video_progress.emit(self.device_key, job.job_id, 0, "Mất kết nối thiết bị")
                self.video_finished.emit(self.device_key, job.job_id, False, "Mất kết nối thiết bị")
                continue
            self._execute_upload_job(job)
            if self._running and job.batch_total > 1:
                time.sleep(0.15)
        while not self._upload_queue.empty():
            try:
                rem = self._upload_queue.get_nowait()
            except queue.Empty:
                break
            if rem is not None:
                self.video_progress.emit(self.device_key, rem.job_id, 0, "Mất kết nối thiết bị")
                self.video_finished.emit(self.device_key, rem.job_id, False, "Mất kết nối thiết bị")

    def _execute_upload_job(self, job: VideoUploadJob) -> None:
        temp_created = False
        ready_path = job.filepath
        try:
            self.video_progress.emit(self.device_key, job.job_id, 0, "Preparing video...")
            ready_path, temp_created, target_name = prepare_video_for_ios(
                job.filepath,
                progress_cb=lambda msg: self.video_progress.emit(self.device_key, job.job_id, 5, msg),
            )

            file_size = os.path.getsize(ready_path)
            sha256_hex = self._compute_sha256(ready_path)
            transfer_id = uuid.uuid4().hex

            ev = threading.Event()
            with self._ack_lock:
                self._pending_acks[transfer_id] = ev

            start_pkt = encode_json_packet(
                MsgType.VIDEO_PUSH_START,
                {
                    "transfer_id": transfer_id,
                    "filename": target_name,
                    "size": file_size,
                    "sha256": sha256_hex,
                    "save_to_photos": job.save_to_photos,
                    "batch_index": job.batch_index,
                    "batch_total": job.batch_total,
                },
            )
            if not self._send_raw(start_pkt):
                raise RuntimeError("Socket disconnected before upload start")

            sent = 0
            with open(ready_path, "rb") as f:
                while self._running:
                    chunk = f.read(CHUNK_SIZE)
                    if not chunk:
                        break
                    if not self._send_raw(encode_video_chunk_packet(transfer_id, chunk)):
                        raise RuntimeError("Socket disconnected during upload")
                    sent += len(chunk)
                    pct = int((sent / max(1, file_size)) * 95)
                    self.video_progress.emit(
                        self.device_key,
                        job.job_id,
                        pct,
                        f"Uploading {sent / (1024 * 1024):.1f}/{max(0.1, file_size / (1024 * 1024)):.1f} MB",
                    )
                    if self.mode != "usb":
                        time.sleep(0.002)

            self.video_progress.emit(self.device_key, job.job_id, 97, "Saving to iOS Photos...")
            if not self._send_raw(encode_json_packet(MsgType.VIDEO_PUSH_END, {"transfer_id": transfer_id})):
                raise RuntimeError("Socket disconnected on upload finish")

            if not ev.wait(timeout=120.0):
                raise TimeoutError("Timed out waiting for iPhone save confirmation")

            with self._ack_lock:
                ack = self._ack_results.pop(transfer_id, {})
                self._pending_acks.pop(transfer_id, None)

            if ack.get("status") == "saved":
                self.video_progress.emit(self.device_key, job.job_id, 100, "Saved to Photos")
                self.video_finished.emit(self.device_key, job.job_id, True, ack.get("message", "Saved"))
            else:
                msg = ack.get("message", "Import failed on iPhone")
                self.video_progress.emit(self.device_key, job.job_id, 0, f"Error: {msg}")
                self.video_finished.emit(self.device_key, job.job_id, False, msg)

        except Exception as exc:
            self.video_progress.emit(self.device_key, job.job_id, 0, f"Failed: {exc}")
            self.video_finished.emit(self.device_key, job.job_id, False, str(exc))
        finally:
            if temp_created and ready_path and os.path.exists(ready_path):
                try:
                    os.remove(ready_path)
                except OSError:
                    pass

    @staticmethod
    def _compute_sha256(path: str) -> str:
        h = hashlib.sha256()
        with open(path, "rb") as f:
            while True:
                blk = f.read(1024 * 1024)
                if not blk:
                    break
                h.update(blk)
        return h.hexdigest()
