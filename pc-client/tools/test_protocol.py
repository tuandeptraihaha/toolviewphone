# pc-client/tools/test_protocol.py
"""End-to-end verification of protocol, touch injection, key actions, and batch multi-video upload."""

import os
import sys
import tempfile
import threading
import time
from pathlib import Path

from PyQt6.QtCore import QCoreApplication

ROOT_DIR = Path(__file__).resolve().parent.parent
if str(ROOT_DIR) not in sys.path:
    sys.path.insert(0, str(ROOT_DIR))

from core.device_client import IOSDeviceClient, VideoUploadJob
from core.protocol import TouchAction
from core.touch_sim import TouchSimulator
from tools.mock_ios_device import MockIOSServer


def run_tests() -> None:
    app = QCoreApplication([])

    port = 27999
    server = MockIOSServer(host="127.0.0.1", port=port)
    server.start()

    client = IOSDeviceClient(
        device_key="test:1",
        display_name="TestDevice",
        mode="wifi",
        host="127.0.0.1",
        port=port,
    )

    events = {"connected": False, "frames": 0, "done": [], "clip": ""}
    done_ev = threading.Event()

    def on_connected(_k, info):
        events["connected"] = info.get("name") == "Mock iPhone"

    def on_frame(_k, jpeg, w, h, _ori):
        if len(jpeg) > 100 and w == 390 and h == 844:
            events["frames"] += 1

    def on_clip(_k, txt):
        events["clip"] = txt

    def on_video_finished(_k, job_id, success, msg):
        events["done"].append((job_id, success, msg))
        if len(events["done"]) == 3:
            done_ev.set()

    client.connected.connect(on_connected)
    client.frame_received.connect(on_frame)
    client.clipboard_received.connect(on_clip)
    client.video_finished.connect(on_video_finished)
    client.start()

    # Create 3 sample .mp4 payload files for batch video push test
    tmp_files = []
    for i in range(3):
        fd, p = tempfile.mkstemp(prefix=f"test_vid_{i}_", suffix=".mp4")
        os.close(fd)
        with open(p, "wb") as f:
            f.write(os.urandom(320 * 1024 + i * 1024))
        tmp_files.append(p)

    # Pump Qt event loop briefly while connecting & streaming
    t0 = time.monotonic()
    while time.monotonic() - t0 < 1.2:
        app.processEvents()
        time.sleep(0.02)

    assert events["connected"], "Client did not receive HELLO_INFO"
    assert events["frames"] >= 2, f"Expected >=2 video frames, got {events['frames']}"

    # Send touch simulation commands, multi-touch chord, key, text, clipboard
    sim = TouchSimulator(client)
    sim.tap(0.5, 0.5)
    sim.swipe(0.8, 0.5, 0.2, 0.5)
    sim.long_press(0.5, 0.5)
    sim.pinch(zoom_in=True)
    sim.rotate(angle_deg=45.0)
    sim.multi_touch([
        {"id": 1, "x1": 0.30, "y1": 0.40, "x2": 0.20, "y2": 0.30, "delay_ms": 0, "duration_ms": 300},
        {"id": 2, "x1": 0.70, "y1": 0.60, "x2": 0.80, "y2": 0.70, "delay_ms": 0, "duration_ms": 300},
    ])
    sim.multi_touch_down([(0.4, 0.4), (0.6, 0.6)])
    sim.multi_touch_up([(0.3, 0.3), (0.7, 0.7)])
    client.send_key_action("home")
    client.send_text("hello phoneview", submit=True)
    client.send_clipboard("pc_clip_123")

    # Enqueue 3 videos (batch multi-video push)
    for idx, p in enumerate(tmp_files, start=1):
        client.enqueue_video(
            VideoUploadJob(
                job_id=f"job_{idx}",
                filepath=p,
                save_to_photos=True,
                batch_index=idx,
                batch_total=3,
            )
        )

    deadline = time.monotonic() + 8.0
    while not done_ev.is_set() and time.monotonic() < deadline:
        app.processEvents()
        time.sleep(0.02)

    client.stop()
    server.stop()

    for p in tmp_files:
        if os.path.exists(p):
            os.remove(p)

    assert done_ev.is_set(), "Timed out waiting for 3 batch videos"
    assert all(ok for _, ok, _ in events["done"]), f"Video upload failed: {events['done']}"
    assert len(server.received_videos) == 3, f"Expected 3 received videos, got {len(server.received_videos)}"
    assert len(server.touch_log) == 4, f"Expected 4 multi-touch chord events, got {server.touch_log}"
    assert "home" in server.key_log, f"Expected 'home' key action, got {server.key_log}"
    for g in ("tap", "long_press", "swipe", "pinch", "rotate", "multi_touch"):
        assert f"gesture:{g}" in server.key_log, f"Missing gesture:{g} in {server.key_log}"
    assert ("hello phoneview", True) in server.text_log, f"Expected text input, got {server.text_log}"
    assert events["clip"] == "pc_clip_123_ios", f"Expected clipboard sync, got {events['clip']}"

    print("ALL TESTS PASSED:")
    print(f"  - HELLO_INFO received: {events['connected']}")
    print(f"  - Frames streamed: {events['frames']}")
    print(f"  - Touch events: {len(server.touch_log)}")
    print(f"  - Key actions: {server.key_log}")
    print(f"  - Text inputs: {server.text_log}")
    print(f"  - Batch videos uploaded & verified (SHA-256 + size): {len(server.received_videos)}/3")


if __name__ == "__main__":
    run_tests()
