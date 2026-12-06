# pc-client/core/touch_sim.py
"""High-level Touch Simulation API (Tap, Swipe, Long Press, Pinch, Rotate, Multi-touch)."""

from typing import List, Tuple

from .device_client import IOSDeviceClient
from .protocol import TouchAction


class TouchSimulator:
    """Programmatic touch simulator targeting one or more connected iOS devices."""

    def __init__(self, client: IOSDeviceClient):
        self.client = client

    def tap(self, x: float, y: float, duration_ms: int = 60) -> None:
        self.client.send_gesture({"gesture": "tap", "x": float(x), "y": float(y), "duration_ms": int(duration_ms)})

    def long_press(self, x: float, y: float, duration_ms: int = 800) -> None:
        self.client.send_gesture({"gesture": "long_press", "x": float(x), "y": float(y), "duration_ms": int(duration_ms)})

    def swipe(self, x1: float, y1: float, x2: float, y2: float, duration_ms: int = 280) -> None:
        self.client.send_gesture({
            "gesture": "swipe",
            "x1": float(x1),
            "y1": float(y1),
            "x2": float(x2),
            "y2": float(y2),
            "duration_ms": int(duration_ms),
        })

    def swipe_direction(self, direction: str, duration_ms: int = 260) -> None:
        presets = {
            "left": (0.82, 0.50, 0.18, 0.50),
            "right": (0.18, 0.50, 0.82, 0.50),
            "up": (0.50, 0.78, 0.50, 0.22),
            "down": (0.50, 0.22, 0.50, 0.78),
        }
        coords = presets.get(direction.lower())
        if coords:
            self.swipe(*coords, duration_ms=duration_ms)

    def pinch(self, cx: float = 0.5, cy: float = 0.5, zoom_in: bool = True, duration_ms: int = 320) -> None:
        self.client.send_gesture({
            "gesture": "pinch",
            "cx": float(cx),
            "cy": float(cy),
            "r0": 0.05 if zoom_in else 0.23,
            "r1": 0.23 if zoom_in else 0.05,
            "duration_ms": int(duration_ms),
        })

    def rotate(
        self,
        cx: float = 0.5,
        cy: float = 0.5,
        angle_deg: float = 45.0,
        radius: float = 0.16,
        duration_ms: int = 350,
    ) -> None:
        self.client.send_gesture({
            "gesture": "rotate",
            "cx": float(cx),
            "cy": float(cy),
            "radius": float(radius),
            "angle_deg": float(angle_deg),
            "duration_ms": int(duration_ms),
        })

    def multi_touch(self, fingers: List[Tuple[int, int, float, float]]) -> None:
        """Send simultaneous multi-touch coordinates: [(finger_id, TouchAction, nx, ny), ...]."""
        self.client.send_multi_touch(fingers)

    def multi_touch_down(self, points: List[Tuple[float, float]]) -> None:
        self.client.send_multi_touch([(i + 1, int(TouchAction.DOWN), x, y) for i, (x, y) in enumerate(points[:5])])

    def multi_touch_move(self, points: List[Tuple[float, float]]) -> None:
        self.client.send_multi_touch([(i + 1, int(TouchAction.MOVE), x, y) for i, (x, y) in enumerate(points[:5])])

    def multi_touch_up(self, points: List[Tuple[float, float]]) -> None:
        self.client.send_multi_touch([(i + 1, int(TouchAction.UP), x, y) for i, (x, y) in enumerate(points[:5])])
