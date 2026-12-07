# pc-client/ui/screen_widget.py
"""Interactive iOS screen canvas powered exclusively by unified Touch Simulation."""

import time
from typing import List, Optional, Tuple

from PyQt6.QtCore import QPointF, QRect, Qt, QTimer, pyqtSignal
from PyQt6.QtGui import QColor, QFont, QImage, QMouseEvent, QPainter, QPen, QPixmap, QWheelEvent
from PyQt6.QtWidgets import QMenu, QWidget

from core.protocol import TouchAction


class ScreenWidget(QWidget):
    """Canvas powered by unified Touch Simulation (Tap, Swipe, Long Press, Pinch, Rotate, Multi-touch)."""

    gesture_cmd = pyqtSignal(str, dict)      # device_key, touch simulation payload
    multi_touch_event = pyqtSignal(str, list)  # device_key, [(fid, TouchAction, nx, ny), ...]
    key_action = pyqtSignal(str, str)        # device_key, hardware key action
    text_typed = pyqtSignal(str, str, bool)  # device_key, text, submit
    selected = pyqtSignal(str)               # device_key

    def __init__(self, device_key: str = "", title: str = "No Device", parent: Optional[QWidget] = None):
        super().__init__(parent)
        self.device_key = device_key
        self.title = title
        self._pixmap: Optional[QPixmap] = None
        self._frame_rect = QRect()
        self._pressing = False
        self._press_button: Optional[Qt.MouseButton] = None
        self._press_pos = QPointF()
        self._press_norm: Tuple[float, float] = (0.5, 0.5)
        self._press_ts: float = 0.0
        self._drag_moved = False
        self._live_dragging = False
        self._last_move_ts: float = 0.0
        self._cur_pos = QPointF()
        self._cur_norm: Tuple[float, float] = (0.5, 0.5)
        self._last_norm: Tuple[float, float] = (0.5, 0.5)
        self._pins: List[Tuple[float, float]] = []  # Multi-touch finger anchors (up to 4 + cursor finger = 5)
        self._ripple_pos: Optional[QPointF] = None
        self._ripple_alpha = 0
        self._fps_text = ""
        self._ping_text = ""
        self._is_active_selection = False

        self.setMinimumSize(220, 420)
        self.setFocusPolicy(Qt.FocusPolicy.ClickFocus)
        self.setMouseTracking(False)

        self._ripple_timer = QTimer(self)
        self._ripple_timer.timeout.connect(self._tick_ripple)

    def set_selected_border(self, active: bool) -> None:
        self._is_active_selection = active
        self.update()

    def set_stats(self, fps: float, ping_ms: Optional[float] = None) -> None:
        self._fps_text = f"{fps:.1f} FPS"
        if ping_ms is not None:
            self._ping_text = f"{ping_ms:.0f} ms"
        self.update()

    def update_image(self, img: QImage) -> None:
        if img and not img.isNull():
            self._pixmap = QPixmap.fromImage(img)
            self.update()

    def update_frame(self, jpeg_bytes: bytes) -> None:
        img = QImage.fromData(jpeg_bytes, "JPG")
        self.update_image(img)

    def clear_frame(self) -> None:
        self._pixmap = None
        self.update()

    def current_pixmap(self) -> Optional[QPixmap]:
        return self._pixmap

    def clear_multi_touch_pins(self) -> None:
        self._pins.clear()
        self.update()

    def toggle_default_multi_touch_pins(self) -> None:
        if self._pins:
            self._pins.clear()
        else:
            self._pins = [(0.35, 0.50)]
        self.update()

    def _tick_ripple(self) -> None:
        self._ripple_alpha = max(0, self._ripple_alpha - 28)
        if self._ripple_alpha <= 0:
            self._ripple_timer.stop()
            self._ripple_pos = None
        self.update()

    def _show_ripple(self, pos: QPointF) -> None:
        self._ripple_pos = pos
        self._ripple_alpha = 200
        self._ripple_timer.start(25)
        self.update()

    def _compute_target_rect(self) -> QRect:
        if not self._pixmap or self._pixmap.isNull():
            return QRect()
        pad = 8
        avail_w = max(1, self.width() - pad * 2)
        avail_h = max(1, self.height() - pad * 2 - 22)
        scaled = self._pixmap.size().scaled(avail_w, avail_h, Qt.AspectRatioMode.KeepAspectRatio)
        x = (self.width() - scaled.width()) // 2
        y = 24 + (avail_h - scaled.height()) // 2
        return QRect(x, y, scaled.width(), scaled.height())

    def _map_to_normalized(self, pos: QPointF, clamp: bool = False) -> Optional[Tuple[float, float]]:
        if self._frame_rect.isEmpty():
            return None
        nx = (pos.x() - self._frame_rect.left()) / max(1, self._frame_rect.width())
        ny = (pos.y() - self._frame_rect.top()) / max(1, self._frame_rect.height())
        if not clamp and (nx < -0.02 or nx > 1.02 or ny < -0.02 or ny > 1.02):
            return None
        return max(0.0, min(1.0, nx)), max(0.0, min(1.0, ny))

    def paintEvent(self, event) -> None:
        painter = QPainter(self)
        painter.setRenderHint(QPainter.RenderHint.Antialiasing)
        painter.setRenderHint(QPainter.RenderHint.SmoothPixmapTransform)

        painter.fillRect(self.rect(), QColor("#11151d"))

        border_color = QColor("#3b82f6") if self._is_active_selection else QColor("#242b38")
        painter.setPen(QPen(border_color, 2 if self._is_active_selection else 1))
        painter.drawRoundedRect(self.rect().adjusted(1, 1, -1, -1), 10, 10)

        painter.setPen(QColor("#e5e7eb"))
        painter.setFont(QFont("Segoe UI", 9, QFont.Weight.Bold))
        stats = "  |  ".join(x for x in (self._fps_text, self._ping_text) if x)
        pin_hint = f"   [Multi-Touch: {len(self._pins) + 1} ngón]" if self._pins else ""
        header = f"{self.title}" + (f"   ({stats})" if stats else "") + pin_hint
        painter.drawText(12, 18, header)

        if self._pixmap and not self._pixmap.isNull():
            self._frame_rect = self._compute_target_rect()
            painter.drawPixmap(self._frame_rect, self._pixmap)
            painter.setPen(QPen(QColor("#334155"), 1))
            painter.drawRect(self._frame_rect)
        else:
            self._frame_rect = QRect()
            painter.setPen(QColor("#64748b"))
            painter.setFont(QFont("Segoe UI", 10))
            painter.drawText(
                self.rect(),
                Qt.AlignmentFlag.AlignCenter,
                "Chưa có hình ảnh\nKết nối iPhone qua USB hoặc Wi-Fi",
            )

        # Draw multi-touch anchor pins
        if self._pins and not self._frame_rect.isEmpty():
            painter.setBrush(QColor(245, 158, 11, 185))
            painter.setPen(QPen(QColor(253, 224, 71, 240), 2))
            for idx, (px, py) in enumerate(self._pins, start=1):
                cx = self._frame_rect.left() + px * self._frame_rect.width()
                cy = self._frame_rect.top() + py * self._frame_rect.height()
                painter.drawEllipse(QPointF(cx, cy), 11, 11)
                painter.drawText(int(cx - 4), int(cy + 4), str(idx))

        if self._ripple_pos and self._ripple_alpha > 0:
            c = QColor(59, 130, 246, self._ripple_alpha)
            painter.setBrush(c)
            painter.setPen(QPen(QColor(147, 197, 253, self._ripple_alpha), 2))
            painter.drawEllipse(self._ripple_pos, 14, 14)

    def _build_live_chord(self, action: int, nx: float, ny: float, btn: Optional[Qt.MouseButton]) -> list:
        if btn == Qt.MouseButton.LeftButton and self._pins:
            dx = nx - self._press_norm[0]
            dy = ny - self._press_norm[1]
            chord = []
            for idx, (px, py) in enumerate(self._pins, start=1):
                tx = max(0.0, min(1.0, px + dx))
                ty = max(0.0, min(1.0, py + dy))
                chord.append((idx, int(action), tx, ty))
            chord.append((len(self._pins) + 1, int(action), nx, ny))
            return chord
        return [(1, int(action), nx, ny)]

    def mousePressEvent(self, event: QMouseEvent) -> None:
        if not self._is_active_selection:
            self.selected.emit(self.device_key)
        if not self.device_key or self._pressing:
            return

        if event.button() == Qt.MouseButton.RightButton:
            coords = self._map_to_normalized(event.position(), clamp=False)
            if not coords:
                self._show_context_menu(event.globalPosition().toPoint())
                return
            self._pressing = True
            self._press_button = Qt.MouseButton.RightButton
            self._press_pos = event.position()
            self._cur_pos = event.position()
            self._press_norm = coords
            self._cur_norm = coords
            self._press_ts = time.monotonic()
            self._last_move_ts = 0.0
            self._drag_moved = False
            self._live_dragging = False
            return

        if event.button() == Qt.MouseButton.LeftButton:
            coords = self._map_to_normalized(event.position(), clamp=False)
            if not coords:
                return
            # Shift + Left-Click toggles an anchor pin for synchronized multi-touch (2..5 fingers)
            if event.modifiers() & Qt.KeyboardModifier.ShiftModifier:
                nx, ny = coords
                # Toggle off if clicking near an existing pin
                for i, (px, py) in enumerate(self._pins):
                    if (px - nx) ** 2 + (py - ny) ** 2 < 0.0025:
                        self._pins.pop(i)
                        self.update()
                        return
                if len(self._pins) < 4:
                    self._pins.append((nx, ny))
                self.update()
                return

            self._pressing = True
            self._press_button = Qt.MouseButton.LeftButton
            self._press_pos = event.position()
            self._cur_pos = event.position()
            self._press_norm = coords
            self._cur_norm = coords
            self._last_norm = coords
            self._press_ts = time.monotonic()
            self._last_move_ts = 0.0
            self._drag_moved = False
            self._live_dragging = False

    def mouseMoveEvent(self, event: QMouseEvent) -> None:
        if not self._pressing or not self.device_key:
            return
        coords = self._map_to_normalized(event.position(), clamp=True)
        if not coords:
            return
        self._cur_pos = event.position()
        self._cur_norm = coords
        dx = event.position().x() - self._press_pos.x()
        dy = event.position().y() - self._press_pos.y()
        if not self._drag_moved:
            if (dx * dx + dy * dy) < 9.0:
                return
            self._drag_moved = True
            self._live_dragging = True
            self._last_move_ts = time.monotonic()
            self.multi_touch_event.emit(
                self.device_key,
                self._build_live_chord(TouchAction.DOWN, self._press_norm[0], self._press_norm[1], self._press_button),
            )
            self.multi_touch_event.emit(
                self.device_key,
                self._build_live_chord(TouchAction.MOVE, coords[0], coords[1], self._press_button),
            )
            return

        now = time.monotonic()
        if (now - self._last_move_ts) >= 0.011:
            self._last_move_ts = now
            self.multi_touch_event.emit(
                self.device_key,
                self._build_live_chord(TouchAction.MOVE, coords[0], coords[1], self._press_button),
            )

    def mouseReleaseEvent(self, event: QMouseEvent) -> None:
        if not self._pressing or event.button() != self._press_button or not self.device_key:
            return

        btn = self._press_button
        was_live = self._live_dragging
        self._pressing = False
        self._press_button = None
        self._live_dragging = False

        dx = event.position().x() - self._press_pos.x()
        dy = event.position().y() - self._press_pos.y()
        moved = self._drag_moved or ((dx * dx + dy * dy) >= 9.0)

        coords = self._map_to_normalized(event.position(), clamp=True)
        x1, y1 = self._press_norm
        x2, y2 = coords if coords else self._cur_norm
        elapsed_ms = int((time.monotonic() - self._press_ts) * 1000)
        self._last_norm = (x2, y2)

        if was_live:
            self.multi_touch_event.emit(self.device_key, self._build_live_chord(TouchAction.MOVE, x2, y2, btn))
            self.multi_touch_event.emit(self.device_key, self._build_live_chord(TouchAction.UP, x2, y2, btn))
            return

        if btn == Qt.MouseButton.RightButton:
            if not moved:
                if event.modifiers() & Qt.KeyboardModifier.ShiftModifier:
                    self._show_context_menu(event.globalPosition().toPoint())
                else:
                    self.key_action.emit(self.device_key, "home")
                self.update()
                return
            self.gesture_cmd.emit(self.device_key, {
                "gesture": "swipe",
                "x1": x1, "y1": y1,
                "x2": x2, "y2": y2,
                "duration_ms": max(140, min(320, elapsed_ms)),
            })
            return

        # Left Button -> Tap / Long Press / Ultra-fast flick Swipe / Multi-touch
        if not moved:
            self._show_ripple(self._press_pos)
            if self._pins:
                dur = max(65, min(2000, elapsed_ms)) if elapsed_ms >= 400 else 70
                fingers = []
                for idx, (px, py) in enumerate(self._pins, start=1):
                    fingers.append({"id": idx, "x1": px, "y1": py, "x2": px, "y2": py, "delay_ms": 0, "duration_ms": dur})
                fingers.append({"id": len(self._pins) + 1, "x1": x1, "y1": y1, "x2": x1, "y2": y1, "delay_ms": 0, "duration_ms": dur})
                self.gesture_cmd.emit(self.device_key, {
                    "gesture": "multi_touch",
                    "duration_ms": dur,
                    "fingers": fingers,
                })
            elif elapsed_ms >= 420:
                self.trigger_long_press(duration_ms=max(700, min(3000, elapsed_ms)), x=x1, y=y1)
            else:
                self.trigger_tap(x=x1, y=y1, duration_ms=65)
            return

        self.gesture_cmd.emit(self.device_key, {
            "gesture": "swipe",
            "x1": x1, "y1": y1,
            "x2": x2, "y2": y2,
            "duration_ms": max(140, min(320, elapsed_ms)),
        })

    def trigger_tap(self, x: Optional[float] = None, y: Optional[float] = None, duration_ms: int = 65) -> None:
        if not self.device_key:
            return
        nx, ny = (self._last_norm if x is None or y is None else (x, y))
        self.gesture_cmd.emit(self.device_key, {
            "gesture": "tap",
            "x": float(nx),
            "y": float(ny),
            "duration_ms": int(duration_ms),
        })

    def trigger_swipe(self, direction: str, duration_ms: int = 260) -> None:
        if not self.device_key:
            return
        presets = {
            "left": (0.82, 0.50, 0.18, 0.50),
            "right": (0.18, 0.50, 0.82, 0.50),
            "up": (0.50, 0.78, 0.50, 0.22),
            "down": (0.50, 0.22, 0.50, 0.78),
        }
        coords = presets.get(direction)
        if coords:
            self.gesture_cmd.emit(self.device_key, {
                "gesture": "swipe",
                "x1": coords[0], "y1": coords[1],
                "x2": coords[2], "y2": coords[3],
                "duration_ms": int(duration_ms),
            })

    def trigger_long_press(self, duration_ms: int = 800, x: Optional[float] = None, y: Optional[float] = None) -> None:
        if not self.device_key:
            return
        nx, ny = (self._last_norm if x is None or y is None else (x, y))
        self.gesture_cmd.emit(self.device_key, {
            "gesture": "long_press",
            "x": float(nx), "y": float(ny),
            "duration_ms": int(duration_ms),
        })

    def trigger_pinch(self, zoom_in: bool = True, cx: float = 0.5, cy: float = 0.5) -> None:
        if not self.device_key:
            return
        self.gesture_cmd.emit(self.device_key, {
            "gesture": "pinch",
            "cx": cx, "cy": cy,
            "r0": 0.05 if zoom_in else 0.23,
            "r1": 0.23 if zoom_in else 0.05,
            "duration_ms": 320,
        })

    def trigger_rotate(self, clockwise: bool = True, cx: float = 0.5, cy: float = 0.5) -> None:
        if not self.device_key:
            return
        self.gesture_cmd.emit(self.device_key, {
            "gesture": "rotate",
            "cx": cx, "cy": cy,
            "radius": 0.16,
            "angle_deg": 45.0 if clockwise else -45.0,
            "duration_ms": 350,
        })

    def wheelEvent(self, event: QWheelEvent) -> None:
        if not self.device_key or self._frame_rect.isEmpty() or self._pressing:
            return
        coords = self._map_to_normalized(event.position())
        if not coords:
            return
        nx, ny = coords
        delta = event.angleDelta().y()
        if delta == 0:
            return

        mods = event.modifiers()
        if mods & Qt.KeyboardModifier.ControlModifier:
            self.trigger_pinch(zoom_in=(delta > 0), cx=nx, cy=ny)
            return
        if mods & Qt.KeyboardModifier.AltModifier:
            self.trigger_rotate(clockwise=(delta > 0), cx=nx, cy=ny)
            return

        step = 0.22 if delta > 0 else -0.22
        ny2 = max(0.05, min(0.95, ny + step))
        self.gesture_cmd.emit(self.device_key, {
            "gesture": "swipe",
            "x1": nx, "y1": ny,
            "x2": nx, "y2": ny2,
            "duration_ms": 180,
        })

    def focusOutEvent(self, event) -> None:
        if self._pressing:
            if self._live_dragging and self.device_key:
                self.multi_touch_event.emit(
                    self.device_key,
                    self._build_live_chord(TouchAction.UP, self._cur_norm[0], self._cur_norm[1], self._press_button),
                )
            self._pressing = False
            self._press_button = None
            self._drag_moved = False
            self._live_dragging = False
            self.update()
        super().focusOutEvent(event)

    def keyPressEvent(self, event) -> None:
        if not self.device_key:
            return
        if event.key() in (Qt.Key.Key_Home, Qt.Key.Key_Escape):
            self.key_action.emit(self.device_key, "home")
            return
        txt = event.text()
        if txt and txt.isprintable():
            self.text_typed.emit(self.device_key, txt, False)
        elif event.key() in (Qt.Key.Key_Return, Qt.Key.Key_Enter):
            self.text_typed.emit(self.device_key, "", True)

    def _show_context_menu(self, global_pos) -> None:
        if not self.device_key:
            return
        menu = QMenu(self)
        act_home = menu.addAction("Home")
        act_sw = menu.addAction("App Switcher")
        act_cc = menu.addAction("Control Center")
        act_lock = menu.addAction("Lock Screen")
        act_ss = menu.addAction("iOS Screenshot")
        menu.addSeparator()
        act_lp = menu.addAction("Long Press (800ms)")
        act_pi = menu.addAction("Pinch+ (Zoom In)")
        act_po = menu.addAction("Pinch- (Zoom Out)")
        act_rcw = menu.addAction("Rotate +45°")
        act_rccw = menu.addAction("Rotate -45°")
        act_clear_pins = menu.addAction("Xóa điểm Multi-Touch")
        chosen = menu.exec(global_pos)
        key_map = {
            act_home: "home",
            act_sw: "switcher",
            act_cc: "control_center",
            act_lock: "lock",
            act_ss: "screenshot",
        }
        if chosen in key_map:
            self.key_action.emit(self.device_key, key_map[chosen])
        elif chosen == act_lp:
            self.trigger_long_press()
        elif chosen == act_pi:
            self.trigger_pinch(True)
        elif chosen == act_po:
            self.trigger_pinch(False)
        elif chosen == act_rcw:
            self.trigger_rotate(True)
        elif chosen == act_rccw:
            self.trigger_rotate(False)
        elif chosen == act_clear_pins:
            self.clear_multi_touch_pins()
