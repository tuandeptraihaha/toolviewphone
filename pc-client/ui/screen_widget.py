# pc-client/ui/screen_widget.py
"""Interactive iOS screen canvas with aspect-ratio mapping and mouse/touch injection."""

import math
import time
from typing import List, Optional, Tuple

from PyQt6.QtCore import QPointF, QRect, Qt, QTimer, pyqtSignal
from PyQt6.QtGui import QColor, QFont, QImage, QMouseEvent, QPainter, QPen, QPixmap, QWheelEvent
from PyQt6.QtWidgets import QMenu, QWidget

from core.protocol import TouchAction


class ScreenWidget(QWidget):
    touch_event = pyqtSignal(str, int, float, float)  # device_key, action, nx, ny
    multi_touch_event = pyqtSignal(str, list)         # device_key, [(fid, act, nx, ny), ...]
    gesture_cmd = pyqtSignal(str, dict)               # device_key, gesture payload
    key_action = pyqtSignal(str, str)                 # device_key, action_name
    text_typed = pyqtSignal(str, str, bool)           # device_key, text, submit
    selected = pyqtSignal(str)                        # device_key

    def __init__(self, device_key: str = "", title: str = "No Device", parent: Optional[QWidget] = None):
        super().__init__(parent)
        self.device_key = device_key
        self.title = title
        self._pixmap: Optional[QPixmap] = None
        self._frame_rect = QRect()
        self._dragging = False
        self._drag_button: Optional[Qt.MouseButton] = None
        self._press_pos = QPointF()
        self._press_norm: Tuple[float, float] = (0.5, 0.5)
        self._drag_moved = False
        self._last_norm: Tuple[float, float] = (0.5, 0.5)
        self._last_move_ts: float = 0.0
        self._wheel_busy = False
        self._ripple_pos: Optional[QPointF] = None
        self._ripple_alpha = 0
        self._multi_ripples: List[QPointF] = []
        self._anchor_norm: Optional[Tuple[float, float]] = None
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

    def _tick_ripple(self) -> None:
        self._ripple_alpha = max(0, self._ripple_alpha - 28)
        if self._ripple_alpha <= 0:
            self._ripple_timer.stop()
            self._ripple_pos = None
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

        bg = QColor("#11151d")
        painter.fillRect(self.rect(), bg)

        border_color = QColor("#3b82f6") if self._is_active_selection else QColor("#242b38")
        painter.setPen(QPen(border_color, 2 if self._is_active_selection else 1))
        painter.drawRoundedRect(self.rect().adjusted(1, 1, -1, -1), 10, 10)

        # Header bar
        painter.setPen(QColor("#e5e7eb"))
        painter.setFont(QFont("Segoe UI", 9, QFont.Weight.Bold))
        stats = "  |  ".join(x for x in (self._fps_text, self._ping_text) if x)
        header = f"{self.title}" + (f"   ({stats})" if stats else "")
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

        if self._ripple_pos and self._ripple_alpha > 0:
            c = QColor(59, 130, 246, self._ripple_alpha)
            painter.setBrush(c)
            painter.setPen(QPen(QColor(147, 197, 253, self._ripple_alpha), 2))
            painter.drawEllipse(self._ripple_pos, 14, 14)

        if self._multi_ripples and not self._frame_rect.isEmpty():
            painter.setBrush(QColor(16, 185, 129, 150))
            painter.setPen(QPen(QColor(110, 231, 183, 220), 2))
            for pt in self._multi_ripples:
                painter.drawEllipse(pt, 12, 12)

        if self._anchor_norm and not self._frame_rect.isEmpty():
            ax = self._frame_rect.left() + self._anchor_norm[0] * self._frame_rect.width()
            ay = self._frame_rect.top() + self._anchor_norm[1] * self._frame_rect.height()
            painter.setBrush(QColor(245, 158, 11, 170))
            painter.setPen(QPen(QColor(253, 224, 71, 240), 2))
            painter.drawEllipse(QPointF(ax, ay), 12, 12)

    def mousePressEvent(self, event: QMouseEvent) -> None:
        self.selected.emit(self.device_key)
        if not self.device_key or self._dragging:
            return

        if event.button() == Qt.MouseButton.RightButton:
            coords = self._map_to_normalized(event.position(), clamp=False)
            if coords:
                self._dragging = True
                self._drag_button = Qt.MouseButton.RightButton
                self._press_pos = event.position()
                self._press_norm = coords
                self._drag_moved = False
                self._last_norm = coords
                self._last_move_ts = time.monotonic()
            else:
                self._show_context_menu(event.globalPosition().toPoint())
            return

        if event.button() == Qt.MouseButton.LeftButton:
            coords = self._map_to_normalized(event.position(), clamp=False)
            if coords:
                # Shift + Left-Click toggles 2nd finger multi-touch anchor pin
                if event.modifiers() & Qt.KeyboardModifier.ShiftModifier:
                    if self._anchor_norm is not None:
                        self.touch_event.emit(self.device_key, int(TouchAction.UP), self._anchor_norm[0], self._anchor_norm[1])
                        self._anchor_norm = None
                    else:
                        self._anchor_norm = coords
                    self.update()
                    return

                self._dragging = True
                self._drag_button = Qt.MouseButton.LeftButton
                self._press_pos = event.position()
                self._press_norm = coords
                self._drag_moved = False
                self._last_norm = coords
                self._last_move_ts = time.monotonic()
                self._ripple_pos = event.position()
                self._ripple_alpha = 180
                self._ripple_timer.start(25)
                if self._anchor_norm is not None:
                    self.multi_touch_event.emit(self.device_key, [
                        (1, int(TouchAction.DOWN), self._anchor_norm[0], self._anchor_norm[1]),
                        (2, int(TouchAction.DOWN), coords[0], coords[1]),
                    ])
                else:
                    self.touch_event.emit(self.device_key, int(TouchAction.DOWN), coords[0], coords[1])

    def mouseMoveEvent(self, event: QMouseEvent) -> None:
        if not self._dragging or not self.device_key:
            return
        coords = self._map_to_normalized(event.position(), clamp=True)
        if not coords:
            return

        dx = event.position().x() - self._press_pos.x()
        dy = event.position().y() - self._press_pos.y()
        dist_sq = dx * dx + dy * dy

        if self._drag_button == Qt.MouseButton.RightButton:
            if not self._drag_moved:
                if dist_sq < 25.0:  # < 5px deadzone before right-drag swipe starts
                    return
                self._drag_moved = True
                self._ripple_pos = self._press_pos
                self._ripple_alpha = 180
                self._ripple_timer.start(25)
                self.touch_event.emit(self.device_key, int(TouchAction.DOWN), self._press_norm[0], self._press_norm[1])
        else:
            if not self._drag_moved and dist_sq < 36.0:
                return
            self._drag_moved = True

        self._last_norm = coords
        now = time.monotonic()
        if now - self._last_move_ts >= 0.014:
            self._last_move_ts = now
            self._ripple_pos = event.position()
            self._ripple_alpha = 140
            if self._drag_button == Qt.MouseButton.LeftButton and self._anchor_norm is not None:
                self.multi_touch_event.emit(self.device_key, [
                    (1, int(TouchAction.MOVE), self._anchor_norm[0], self._anchor_norm[1]),
                    (2, int(TouchAction.MOVE), coords[0], coords[1]),
                ])
            else:
                self.touch_event.emit(self.device_key, int(TouchAction.MOVE), coords[0], coords[1])

    def mouseReleaseEvent(self, event: QMouseEvent) -> None:
        if not self._dragging or not self.device_key:
            return
        if event.button() != self._drag_button:
            return

        btn = self._drag_button
        self._dragging = False
        self._drag_button = None

        if btn == Qt.MouseButton.RightButton:
            if not self._drag_moved:
                if event.modifiers() & Qt.KeyboardModifier.ShiftModifier:
                    self._show_context_menu(event.globalPosition().toPoint())
                else:
                    self.key_action.emit(self.device_key, "home")
                return
            coords = self._map_to_normalized(event.position(), clamp=True)
            nx, ny = coords if coords else self._last_norm
            self.touch_event.emit(self.device_key, int(TouchAction.MOVE), nx, ny)
            self.touch_event.emit(self.device_key, int(TouchAction.UP), nx, ny)
            return

        coords = self._map_to_normalized(event.position(), clamp=True)
        nx, ny = (coords if (self._drag_moved and coords) else (self._last_norm if self._drag_moved else self._press_norm))
        if self._anchor_norm is not None:
            self.multi_touch_event.emit(self.device_key, [
                (1, int(TouchAction.UP), self._anchor_norm[0], self._anchor_norm[1]),
                (2, int(TouchAction.UP), nx, ny),
            ])
        elif not self._drag_moved:
            self.touch_event.emit(self.device_key, int(TouchAction.UP), nx, ny)
        else:
            self.touch_event.emit(self.device_key, int(TouchAction.MOVE), nx, ny)
            self.touch_event.emit(self.device_key, int(TouchAction.UP), nx, ny)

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
                "duration_ms": duration_ms,
            })

    def trigger_long_press(self, duration_ms: int = 800) -> None:
        if not self.device_key:
            return
        nx, ny = self._last_norm
        self.gesture_cmd.emit(self.device_key, {
            "gesture": "long_press",
            "x": nx, "y": ny,
            "duration_ms": duration_ms,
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
        if not self.device_key or self._frame_rect.isEmpty() or self._dragging or self._wheel_busy:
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

        self._wheel_busy = True
        step = 0.16 if delta > 0 else -0.16
        ny2 = max(0.05, min(0.95, ny + step))
        key = self.device_key
        self.touch_event.emit(key, int(TouchAction.DOWN), nx, ny)
        for i in range(1, 5):
            frac = i / 5.0
            QTimer.singleShot(i * 12, lambda f=frac: self.touch_event.emit(key, int(TouchAction.MOVE), nx, ny + (ny2 - ny) * f))

        def finish_wheel() -> None:
            self.touch_event.emit(key, int(TouchAction.UP), nx, ny2)
            self._wheel_busy = False

        QTimer.singleShot(65, finish_wheel)

    def focusOutEvent(self, event) -> None:
        if self._dragging and self.device_key:
            self._dragging = False
            self._drag_button = None
            self.touch_event.emit(self.device_key, int(TouchAction.UP), self._last_norm[0], self._last_norm[1])
        super().focusOutEvent(event)

    def keyPressEvent(self, event) -> None:
        if not self.device_key:
            return
        if event.key() == Qt.Key.Key_Home or event.key() == Qt.Key.Key_Escape:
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
        chosen = menu.exec(global_pos)
        mapping = {
            act_home: "home",
            act_sw: "switcher",
            act_cc: "control_center",
            act_lock: "lock",
            act_ss: "screenshot",
        }
        if chosen in mapping:
            self.key_action.emit(self.device_key, mapping[chosen])
