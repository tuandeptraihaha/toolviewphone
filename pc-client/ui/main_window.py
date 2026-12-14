# pc-client/ui/main_window.py
"""Main PyQt6 desktop dashboard for viewing, controlling, and pushing videos to iOS devices."""

import os
import threading
import time
from pathlib import Path
from typing import Dict, List, Optional

from PyQt6.QtCore import Qt, QTimer, pyqtSignal
from PyQt6.QtWidgets import (
    QApplication,
    QCheckBox,
    QComboBox,
    QGridLayout,
    QGroupBox,
    QHBoxLayout,
    QLabel,
    QLineEdit,
    QListWidget,
    QListWidgetItem,
    QMainWindow,
    QMessageBox,
    QPushButton,
    QScrollArea,
    QSplitter,
    QVBoxLayout,
    QWidget,
)

from core.device_client import IOSDeviceClient, VideoUploadJob, discover_lan_devices
from core.protocol import DEFAULT_PORT
from core.usbmux import USBDeviceInfo, list_usb_devices
from ui.screen_widget import ScreenWidget
from ui.video_push_panel import VideoPushPanel


DARK_STYLESHEET = """
QMainWindow, QWidget {
    background-color: #0b0f17;
    color: #e2e8f0;
    font-family: 'Segoe UI', sans-serif;
    font-size: 12px;
}
QGroupBox {
    border: 1px solid #1e293b;
    border-radius: 8px;
    margin-top: 10px;
    padding-top: 12px;
    font-weight: bold;
    color: #93c5fd;
}
QGroupBox::title {
    subcontrol-origin: margin;
    left: 10px;
    padding: 0 4px;
}
QListWidget, QTableWidget, QLineEdit, QComboBox {
    background-color: #111827;
    border: 1px solid #1f2937;
    border-radius: 6px;
    padding: 4px;
    color: #f1f5f9;
}
QHeaderView::section {
    background-color: #1e293b;
    color: #cbd5e1;
    padding: 4px;
    border: none;
}
QPushButton {
    background-color: #1e293b;
    border: 1px solid #334155;
    border-radius: 6px;
    padding: 6px 10px;
    color: #f8fafc;
}
QPushButton:hover {
    background-color: #334155;
}
QPushButton:pressed {
    background-color: #1d4ed8;
}
"""


class MainWindow(QMainWindow):
    _lan_found = pyqtSignal(list)

    def __init__(self) -> None:
        super().__init__()
        self.setWindowTitle("PhoneView iOS — Remote Control & Batch Video Push")
        self.resize(1380, 860)
        self.setStyleSheet(DARK_STYLESHEET)

        self.clients: Dict[str, IOSDeviceClient] = {}
        self.screen_widgets: Dict[str, ScreenWidget] = {}
        self.active_device_key: str = ""
        self._grid_mode: bool = False
        self._usb_cache: List[USBDeviceInfo] = []
        self._last_remote_clipboard: str = ""
        self._suppress_pc_clipboard: bool = False

        self._build_ui()
        self._lan_found.connect(self._on_lan_devices_found)
        cb = QApplication.clipboard()
        if cb is not None:
            cb.dataChanged.connect(self._on_pc_clipboard_changed)

        # Auto-refresh USB list periodically
        self._usb_timer = QTimer(self)
        self._usb_timer.timeout.connect(self.refresh_usb_devices)
        self._usb_timer.start(3500)
        self.refresh_usb_devices()

    def _build_ui(self) -> None:
        central = QWidget()
        self.setCentralWidget(central)
        root_layout = QHBoxLayout(central)
        root_layout.setContentsMargins(8, 8, 8, 8)

        splitter = QSplitter(Qt.Orientation.Horizontal)
        root_layout.addWidget(splitter)

        # --- LEFT SIDEBAR ---
        sidebar = QWidget()
        sidebar.setMinimumWidth(275)
        sidebar.setMaximumWidth(340)
        sb_layout = QVBoxLayout(sidebar)
        sb_layout.setContentsMargins(4, 4, 4, 4)
        sb_layout.setSpacing(8)

        # USB Group
        usb_box = QGroupBox("Kết Nối USB (usbmuxd)")
        usb_l = QVBoxLayout(usb_box)
        self.usb_list = QListWidget()
        self.usb_list.setMaximumHeight(95)
        self.usb_list.itemDoubleClicked.connect(self.connect_selected_usb)
        usb_l.addWidget(self.usb_list)
        usb_btns = QHBoxLayout()
        btn_scan_usb = QPushButton("Quét USB")
        btn_conn_usb = QPushButton("Kết Nối USB")
        btn_conn_usb.setStyleSheet("background-color: #1d4ed8;")
        btn_scan_usb.clicked.connect(self.refresh_usb_devices)
        btn_conn_usb.clicked.connect(self.connect_selected_usb)
        usb_btns.addWidget(btn_scan_usb)
        usb_btns.addWidget(btn_conn_usb)
        usb_l.addLayout(usb_btns)
        sb_layout.addWidget(usb_box)

        # Wi-Fi Group
        wifi_box = QGroupBox("Kết Nối Wi-Fi / LAN")
        wifi_l = QVBoxLayout(wifi_box)
        ip_row = QHBoxLayout()
        self.ip_input = QLineEdit()
        self.ip_input.setPlaceholderText("VD: 192.168.1.50 (hoặc 127.0.0.1)")
        self.port_input = QLineEdit(str(DEFAULT_PORT))
        self.port_input.setFixedWidth(64)
        ip_row.addWidget(self.ip_input, 1)
        ip_row.addWidget(self.port_input)
        wifi_l.addLayout(ip_row)

        wifi_btns = QHBoxLayout()
        btn_scan_lan = QPushButton("Tìm LAN")
        btn_conn_wifi = QPushButton("Kết Nối IP")
        btn_conn_wifi.setStyleSheet("background-color: #1d4ed8;")
        btn_scan_lan.clicked.connect(self.scan_lan_devices)
        btn_conn_wifi.clicked.connect(self.connect_wifi_manual)
        wifi_btns.addWidget(btn_scan_lan)
        wifi_btns.addWidget(btn_conn_wifi)
        wifi_l.addLayout(wifi_btns)

        self.lan_list = QListWidget()
        self.lan_list.setMaximumHeight(80)
        self.lan_list.itemDoubleClicked.connect(self.connect_selected_lan)
        wifi_l.addWidget(self.lan_list)
        sb_layout.addWidget(wifi_box)

        # Connected Devices Group
        conn_box = QGroupBox("Thiết Bị Đang Kết Nối")
        conn_l = QVBoxLayout(conn_box)
        self.conn_list = QListWidget()
        self.conn_list.currentItemChanged.connect(self._on_connected_list_changed)
        conn_l.addWidget(self.conn_list)
        conn_btns = QHBoxLayout()
        btn_disc = QPushButton("Ngắt Kết Nối")
        btn_disc.clicked.connect(self.disconnect_selected)
        conn_btns.addWidget(btn_disc)
        conn_l.addLayout(conn_btns)
        sb_layout.addWidget(conn_box, 1)

        # View & Quality Settings
        cfg_box = QGroupBox("Hiển Thị & Điều Khiển")
        cfg_l = QVBoxLayout(cfg_box)

        mode_row = QHBoxLayout()
        self.btn_mode_single = QPushButton("Xem 1 Máy")
        self.btn_mode_grid = QPushButton("Lưới Nhiều Máy")
        self.btn_mode_single.clicked.connect(lambda: self.set_grid_mode(False))
        self.btn_mode_grid.clicked.connect(lambda: self.set_grid_mode(True))
        mode_row.addWidget(self.btn_mode_single)
        mode_row.addWidget(self.btn_mode_grid)
        cfg_l.addLayout(mode_row)

        self.chk_sync_control = QCheckBox("Đồng bộ điều khiển tất cả máy")
        cfg_l.addWidget(self.chk_sync_control)

        self.chk_sync_clipboard = QCheckBox("Đồng bộ Clipboard (PC ↔ iOS)")
        self.chk_sync_clipboard.setChecked(True)
        cfg_l.addWidget(self.chk_sync_clipboard)

        q_row = QHBoxLayout()
        self.fps_combo = QComboBox()
        self.fps_combo.addItems(["15 FPS", "30 FPS", "45 FPS", "60 FPS"])
        self.fps_combo.setCurrentText("30 FPS")
        self.scale_combo = QComboBox()
        self.scale_combo.addItems(["35%", "50%", "75%", "100%"])
        self.scale_combo.setCurrentText("75%")
        self.qual_combo = QComboBox()
        self.qual_combo.addItems(["40%", "65%", "85%", "95%"])
        self.qual_combo.setCurrentText("85%")
        q_row.addWidget(self.fps_combo)
        q_row.addWidget(self.scale_combo)
        q_row.addWidget(self.qual_combo)
        cfg_l.addLayout(q_row)

        btn_apply_stream = QPushButton("Áp Dụng Chất Lượng Stream")
        btn_apply_stream.clicked.connect(self.apply_stream_config)
        cfg_l.addWidget(btn_apply_stream)

        sb_layout.addWidget(cfg_box)
        splitter.addWidget(sidebar)

        # --- CENTER VIEWPORT + CONTROLS ---
        center = QWidget()
        center_l = QVBoxLayout(center)
        center_l.setContentsMargins(4, 4, 4, 4)
        center_l.setSpacing(6)

        self.viewport_scroll = QScrollArea()
        self.viewport_scroll.setWidgetResizable(True)
        self.viewport_scroll.setStyleSheet("border: none;")
        self.viewport_container = QWidget()
        self.viewport_grid = QGridLayout(self.viewport_container)
        self.viewport_grid.setContentsMargins(4, 4, 4, 4)
        self.viewport_grid.setSpacing(8)
        self.viewport_scroll.setWidget(self.viewport_container)

        # Empty placeholder screen
        self.placeholder_screen = ScreenWidget("", "Chưa kết nối thiết bị")
        self.viewport_grid.addWidget(self.placeholder_screen, 0, 0)

        center_l.addWidget(self.viewport_scroll, 1)

        # Hardware & Text Control Bar
        hw_row = QHBoxLayout()
        hw_actions = [
            ("Home", "home"),
            ("Switcher", "switcher"),
            ("Control Center", "control_center"),
            ("Lock", "lock"),
            ("Wake", "wake"),
            ("Vol +", "vol_up"),
            ("Vol -", "vol_down"),
            ("iOS Shot", "screenshot"),
        ]
        for label, act in hw_actions:
            b = QPushButton(label)
            b.clicked.connect(lambda _=False, a=act: self.dispatch_key_action(self.active_device_key, a))
            hw_row.addWidget(b)

        btn_pc_shot = QPushButton("Lưu Ảnh PC")
        btn_pc_shot.clicked.connect(self.save_pc_screenshot)
        hw_row.addWidget(btn_pc_shot)
        center_l.addLayout(hw_row)

        gesture_row = QHBoxLayout()
        for label, direction in [("Vuốt ←", "left"), ("Vuốt →", "right"), ("Vuốt ↑", "up"), ("Vuốt ↓", "down")]:
            b = QPushButton(label)
            b.clicked.connect(lambda _=False, d=direction: self.trigger_active_swipe(d))
            gesture_row.addWidget(b)
        btn_lp = QPushButton("Long Press")
        btn_lp.setToolTip("Nhấn giữ tại vị trí vừa chạm gần nhất (800ms)")
        btn_lp.clicked.connect(self.trigger_active_long_press)
        gesture_row.addWidget(btn_lp)

        btn_pinch_in = QPushButton("Pinch+")
        btn_pinch_out = QPushButton("Pinch-")
        btn_rot_ccw = QPushButton("Xoay ⟲")
        btn_rot_cw = QPushButton("Xoay ⟳")
        btn_mt_pin = QPushButton("Multi-Touch")
        btn_pinch_in.setToolTip("Zoom In 2 ngón (Ctrl + Cuộn chuột)")
        btn_pinch_out.setToolTip("Zoom Out 2 ngón (Ctrl + Cuộn chuột)")
        btn_rot_ccw.setToolTip("Xoay 2 ngón ngược chiều (Alt + Cuộn chuột)")
        btn_rot_cw.setToolTip("Xoay 2 ngón cùng chiều (Alt + Cuộn chuột)")
        btn_mt_pin.setToolTip("Bật/Tắt điểm neo Multi-Touch (Shift + Click trái để đặt tới 4 ngón rồi kéo)")
        btn_pinch_in.clicked.connect(lambda: self.trigger_active_pinch(True))
        btn_pinch_out.clicked.connect(lambda: self.trigger_active_pinch(False))
        btn_rot_ccw.clicked.connect(lambda: self.trigger_active_rotate(False))
        btn_rot_cw.clicked.connect(lambda: self.trigger_active_rotate(True))
        btn_mt_pin.clicked.connect(self.toggle_active_multi_touch)
        for b in (btn_pinch_in, btn_pinch_out, btn_rot_ccw, btn_rot_cw, btn_mt_pin):
            gesture_row.addWidget(b)
        center_l.addLayout(gesture_row)

        txt_row = QHBoxLayout()
        self.text_input = QLineEdit()
        self.text_input.setPlaceholderText("Nhập text hoặc dán link để gửi sang iPhone...")
        self.text_input.returnPressed.connect(lambda: self.send_text_bar(submit=True))
        btn_send_txt = QPushButton("Gửi Text")
        btn_send_enter = QPushButton("Gửi + Enter")
        btn_send_txt.clicked.connect(lambda: self.send_text_bar(submit=False))
        btn_send_enter.clicked.connect(lambda: self.send_text_bar(submit=True))
        txt_row.addWidget(self.text_input, 1)
        txt_row.addWidget(btn_send_txt)
        txt_row.addWidget(btn_send_enter)
        center_l.addLayout(txt_row)

        splitter.addWidget(center)

        # --- RIGHT VIDEO PUSH PANEL ---
        self.video_panel = VideoPushPanel()
        self.video_panel.setMinimumWidth(360)
        self.video_panel.push_requested.connect(self._on_video_push_requested)
        splitter.addWidget(self.video_panel)

        splitter.setStretchFactor(0, 0)
        splitter.setStretchFactor(1, 2)
        splitter.setStretchFactor(2, 1)

        self.statusBar().showMessage("Sẵn sàng. Cắm cáp USB (hoặc nhập IP Wi-Fi) để kết nối iPhone.")

    # --- DISCOVERY & CONNECTION ---

    def refresh_usb_devices(self) -> None:
        devs = list_usb_devices(timeout=1.0)
        self._usb_cache = devs
        self.usb_list.clear()
        if not devs:
            item = QListWidgetItem("Không thấy iPhone USB (kiểm tra iTunes/cáp)")
            item.setFlags(Qt.ItemFlag.NoItemFlags)
            self.usb_list.addItem(item)
            return
        for d in devs:
            short_udid = d.serial[:10] + "..." if len(d.serial) > 10 else d.serial
            item = QListWidgetItem(f"USB #{d.device_id}  [{short_udid}]")
            item.setData(Qt.ItemDataRole.UserRole, d)
            self.usb_list.addItem(item)

    def connect_selected_usb(self) -> None:
        item = self.usb_list.currentItem()
        if not item:
            if self._usb_cache:
                dev = self._usb_cache[0]
            else:
                QMessageBox.information(self, "USB", "Không tìm thấy iPhone kết nối qua USB.")
                return
        else:
            dev = item.data(Qt.ItemDataRole.UserRole)
            if not isinstance(dev, USBDeviceInfo):
                return

        key = f"usb:{dev.device_id}"
        if key in self.clients:
            self.select_device(key)
            return

        client = IOSDeviceClient(
            device_key=key,
            display_name=f"iPhone USB #{dev.device_id}",
            mode="usb",
            port=DEFAULT_PORT,
            usb_device_id=dev.device_id,
        )
        self._register_and_start_client(client)

    def scan_lan_devices(self) -> None:
        self.statusBar().showMessage("Đang quét thiết bị PhoneView trên mạng Wi-Fi LAN...")
        port = self._parsed_port()

        def worker() -> None:
            found = discover_lan_devices(port=port, timeout=1.5)
            self._lan_found.emit(found)

        threading.Thread(target=worker, daemon=True).start()

    def _on_lan_devices_found(self, found: list) -> None:
        self.lan_list.clear()
        if not found:
            item = QListWidgetItem("Không tìm thấy thiết bị LAN nào")
            item.setFlags(Qt.ItemFlag.NoItemFlags)
            self.lan_list.addItem(item)
            self.statusBar().showMessage("Quét LAN xong: không thấy thiết bị nào.")
            return
        for d in found:
            item = QListWidgetItem(f"{d.name} ({d.ip}:{d.port}) - iOS {d.ios_version}")
            item.setData(Qt.ItemDataRole.UserRole, d)
            self.lan_list.addItem(item)
        self.statusBar().showMessage(f"Tìm thấy {len(found)} thiết bị trên Wi-Fi LAN.")

    def connect_selected_lan(self) -> None:
        item = self.lan_list.currentItem()
        if not item:
            return
        dev = item.data(Qt.ItemDataRole.UserRole)
        if not dev:
            return
        self._connect_wifi(dev.ip, dev.port, dev.name)

    def connect_wifi_manual(self) -> None:
        raw = self.ip_input.text().strip()
        if not raw:
            QMessageBox.warning(self, "Thiếu IP", "Vui lòng nhập IP của iPhone (xem trong app PhoneView trên iPhone).")
            return
        ip = raw
        port = self._parsed_port()
        if ":" in raw and raw.count(":") == 1:
            host_part, port_part = raw.split(":", 1)
            ip = host_part.strip()
            if port_part.strip().isdigit():
                p = int(port_part.strip())
                if 1 <= p <= 65535:
                    port = p
        self._connect_wifi(ip, port, f"iPhone ({ip})")

    def _connect_wifi(self, ip: str, port: int, name: str) -> None:
        key = f"wifi:{ip}:{port}"
        if key in self.clients:
            self.select_device(key)
            return
        client = IOSDeviceClient(
            device_key=key,
            display_name=name,
            mode="wifi",
            host=ip,
            port=port,
        )
        self._register_and_start_client(client)

    def _parsed_port(self) -> int:
        try:
            p = int(self.port_input.text().strip())
            if 1 <= p <= 65535:
                return p
        except ValueError:
            pass
        return DEFAULT_PORT

    def _register_and_start_client(self, client: IOSDeviceClient) -> None:
        key = client.device_key
        self.clients[key] = client

        sw = ScreenWidget(device_key=key, title=client.display_name)
        sw.gesture_cmd.connect(self.dispatch_gesture_cmd)
        sw.multi_touch_event.connect(self.dispatch_multi_touch_event)
        sw.key_action.connect(self.dispatch_key_action)
        sw.text_typed.connect(self.dispatch_text_input)
        sw.selected.connect(self.select_device)
        self.screen_widgets[key] = sw

        client.connected.connect(self._on_client_connected)
        client.disconnected.connect(self._on_client_disconnected)
        client.image_ready.connect(self._on_image_ready)
        client.fps_updated.connect(self._on_fps_updated)
        client.latency_updated.connect(self._on_latency_updated)
        client.video_progress.connect(self._on_video_progress)
        client.video_finished.connect(self._on_video_finished)
        client.log_message.connect(self._on_client_log)
        client.clipboard_received.connect(self._on_ios_clipboard_received)

        self._rebuild_connected_list()
        self.select_device(key)
        self.statusBar().showMessage(f"Đang kết nối tới {client.display_name}...")
        client.start()

    def disconnect_selected(self) -> None:
        if not self.active_device_key:
            return
        client = self.clients.get(self.active_device_key)
        if client:
            client.stop()

    def _on_client_log(self, key: str, msg: str) -> None:
        self.statusBar().showMessage(f"[{key}] Capture: {msg}")

    def _on_pc_clipboard_changed(self) -> None:
        if not self.chk_sync_clipboard.isChecked() or self._suppress_pc_clipboard:
            return
        cb = QApplication.clipboard()
        if cb is None:
            return
        text = cb.text()
        if not text or text == self._last_remote_clipboard:
            return
        self._last_remote_clipboard = text
        targets = [c for c in self.clients.values() if c.is_connected]
        if targets:
            for c in targets:
                c.send_clipboard(text)
            self.statusBar().showMessage(f"Đã đồng bộ clipboard từ PC → iPhone ({len(text)} ký tự)")

    def _on_ios_clipboard_received(self, key: str, text: str) -> None:
        if not self.chk_sync_clipboard.isChecked() or not text:
            return
        cb = QApplication.clipboard()
        if cb is None:
            return
        if cb.text() == text:
            self._last_remote_clipboard = text
            return
        self._last_remote_clipboard = text
        self._suppress_pc_clipboard = True
        try:
            cb.setText(text)
        finally:
            self._suppress_pc_clipboard = False
        self.statusBar().showMessage(f"[{key}] Đã đồng bộ clipboard từ iPhone → PC ({len(text)} ký tự)")

    def _on_client_connected(self, key: str, info: dict) -> None:
        client = self.clients.get(key)
        sw = self.screen_widgets.get(key)
        name = str(info.get("name", client.display_name if client else key))
        raw_model = str(info.get("model", ""))
        friendly = {
            "iPhone11,6": "iPhone XS Max",
            "iPhone11,4": "iPhone XS Max",
            "iPhone11,2": "iPhone XS",
            "iPhone11,8": "iPhone XR",
        }.get(raw_model, raw_model)
        ios_v = str(info.get("ios_version", ""))
        if sw:
            sw.title = f"{name} ({friendly} • iOS {ios_v})"
            sw.update()
        if client:
            fps = int(self.fps_combo.currentText().split()[0])
            scale = int(self.scale_combo.currentText().rstrip("%")) / 100.0
            qual = int(self.qual_combo.currentText().rstrip("%")) / 100.0
            client.set_stream_config(fps=fps, scale=scale, quality=qual)
        self._rebuild_connected_list()
        self._relayout_viewports()
        self.statusBar().showMessage(f"Đã kết nối: {name} ({friendly} • {key})")

    def _on_client_disconnected(self, key: str, reason: str) -> None:
        client = self.clients.pop(key, None)
        if client:
            client.deleteLater()
        sw = self.screen_widgets.pop(key, None)
        if sw:
            sw.setParent(None)
            sw.deleteLater()

        if self.active_device_key == key:
            self.active_device_key = next(iter(self.clients.keys()), "")

        self._rebuild_connected_list()
        self._relayout_viewports()
        self.statusBar().showMessage(f"Đã ngắt {key}: {reason}")

    def _on_image_ready(self, key: str) -> None:
        client = self.clients.get(key)
        sw = self.screen_widgets.get(key)
        if client and sw:
            img = client.take_latest_image()
            if img is not None:
                sw.update_image(img)

    def _on_frame_received(self, key: str, jpeg_bytes: bytes, _w: int, _h: int, _ori: int) -> None:
        sw = self.screen_widgets.get(key)
        if sw:
            sw.update_frame(jpeg_bytes)

    def _on_fps_updated(self, key: str, fps: float) -> None:
        sw = self.screen_widgets.get(key)
        if sw:
            sw.set_stats(fps=fps)

    def _on_latency_updated(self, key: str, ping_ms: float) -> None:
        sw = self.screen_widgets.get(key)
        if sw:
            fps_val = float(sw._fps_text.split()[0]) if sw._fps_text else 0.0
            sw.set_stats(fps=fps_val, ping_ms=ping_ms)

    def _rebuild_connected_list(self) -> None:
        self.conn_list.blockSignals(True)
        self.conn_list.clear()
        for key, client in self.clients.items():
            tag = "USB" if client.mode == "usb" else "Wi-Fi"
            item = QListWidgetItem(f"[{tag}] {client.display_name}")
            item.setData(Qt.ItemDataRole.UserRole, key)
            self.conn_list.addItem(item)
            if key == self.active_device_key:
                self.conn_list.setCurrentItem(item)
        self.conn_list.blockSignals(False)

    def _on_connected_list_changed(self, current: Optional[QListWidgetItem], _prev) -> None:
        if not current:
            return
        key = current.data(Qt.ItemDataRole.UserRole)
        if key:
            self.select_device(key)

    def select_device(self, key: str) -> None:
        if key not in self.clients and key != "":
            return
        changed = (key != self.active_device_key)
        self.active_device_key = key
        for k, sw in self.screen_widgets.items():
            sw.set_selected_border(k == key)
        sw = self.screen_widgets.get(key)
        if not self._grid_mode and (changed or (sw is not None and not sw.isVisible())):
            self._relayout_viewports()

    def set_grid_mode(self, grid: bool) -> None:
        self._grid_mode = grid
        self._relayout_viewports()

    def _relayout_viewports(self) -> None:
        while self.viewport_grid.count():
            item = self.viewport_grid.takeAt(0)
            w = item.widget()
            if w:
                w.hide()

        if not self.screen_widgets:
            self.viewport_grid.addWidget(self.placeholder_screen, 0, 0)
            self.placeholder_screen.show()
            return

        if not self._grid_mode:
            target_key = self.active_device_key if self.active_device_key in self.screen_widgets else next(iter(self.screen_widgets))
            sw = self.screen_widgets[target_key]
            self.viewport_grid.addWidget(sw, 0, 0)
            sw.show()
            return

        keys = list(self.screen_widgets.keys())
        cols = 2 if len(keys) <= 4 else 3
        for idx, k in enumerate(keys):
            sw = self.screen_widgets[k]
            self.viewport_grid.addWidget(sw, idx // cols, idx % cols)
            sw.show()

    # --- INPUT & STREAM CONTROL ---

    def _target_clients(self, source_key: str) -> List[IOSDeviceClient]:
        if self.chk_sync_control.isChecked():
            return [c for c in self.clients.values() if c.is_connected]
        c = self.clients.get(source_key)
        return [c] if (c and c.is_connected) else []

    def dispatch_gesture_cmd(self, source_key: str, gesture_dict: dict) -> None:
        for c in self._target_clients(source_key):
            c.send_gesture(gesture_dict)

    def dispatch_multi_touch_event(self, source_key: str, fingers: list) -> None:
        for c in self._target_clients(source_key):
            c.send_multi_touch(fingers)

    def toggle_active_multi_touch(self) -> None:
        sw = self.screen_widgets.get(self.active_device_key)
        if sw:
            sw.toggle_default_multi_touch_pins()

    def trigger_active_swipe(self, direction: str) -> None:
        sw = self.screen_widgets.get(self.active_device_key)
        if sw:
            sw.trigger_swipe(direction)

    def trigger_active_long_press(self) -> None:
        sw = self.screen_widgets.get(self.active_device_key)
        if sw:
            sw.trigger_long_press()

    def trigger_active_pinch(self, zoom_in: bool) -> None:
        sw = self.screen_widgets.get(self.active_device_key)
        if sw:
            sw.trigger_pinch(zoom_in=zoom_in)

    def trigger_active_rotate(self, clockwise: bool) -> None:
        sw = self.screen_widgets.get(self.active_device_key)
        if sw:
            sw.trigger_rotate(clockwise=clockwise)

    def dispatch_key_action(self, source_key: str, action: str) -> None:
        for c in self._target_clients(source_key):
            c.send_key_action(action)

    def dispatch_text_input(self, source_key: str, text: str, submit: bool) -> None:
        for c in self._target_clients(source_key):
            c.send_text(text, submit)

    def send_text_bar(self, submit: bool = False) -> None:
        txt = self.text_input.text()
        if not txt and not submit:
            return
        self.dispatch_text_input(self.active_device_key, txt, submit)
        self.text_input.clear()

    def apply_stream_config(self) -> None:
        fps = int(self.fps_combo.currentText().split()[0])
        scale = int(self.scale_combo.currentText().rstrip("%")) / 100.0
        qual = int(self.qual_combo.currentText().rstrip("%")) / 100.0
        for c in self.clients.values():
            c.set_stream_config(fps=fps, scale=scale, quality=qual)
        self.statusBar().showMessage(f"Đã gửi cấu hình stream: {fps} FPS, scale {scale:.2f}, quality {qual:.2f}")

    def save_pc_screenshot(self) -> None:
        sw = self.screen_widgets.get(self.active_device_key)
        if not sw or not sw.current_pixmap():
            return
        out_dir = Path("screenshots")
        out_dir.mkdir(exist_ok=True)
        fname = out_dir / f"ios_{int(time.time())}.png"
        sw.current_pixmap().save(str(fname), "PNG")
        self.statusBar().showMessage(f"Đã lưu ảnh màn hình PC tại: {fname}")

    # --- BATCH VIDEO UPLOAD ---

    def _on_video_push_requested(self, files: list, target_mode: str, save_to_photos: bool) -> None:
        if target_mode == "all":
            targets = [c for c in self.clients.values() if c.is_connected]
        else:
            c = self.clients.get(self.active_device_key)
            targets = [c] if (c and c.is_connected) else []

        if not targets:
            QMessageBox.warning(self, "Chưa kết nối", "Vui lòng kết nối ít nhất 1 iPhone trước khi đẩy video.")
            for job_id, _path in files:
                self.video_panel.on_job_finished("PC", job_id, False, "Chưa kết nối thiết bị")
            return

        total = len(files)
        for job_id, _path in files:
            self.video_panel.set_job_target_count(job_id, len(targets))
        for client in targets:
            for idx, (job_id, path) in enumerate(files, start=1):
                client.enqueue_video(
                    VideoUploadJob(
                        job_id=job_id,
                        filepath=path,
                        save_to_photos=save_to_photos,
                        batch_index=idx,
                        batch_total=total,
                    )
                )
        self.statusBar().showMessage(f"Đang đẩy {total} video lên {len(targets)} thiết bị...")

    def _on_video_progress(self, key: str, job_id: str, pct: int, text: str) -> None:
        c = self.clients.get(key)
        name = f"{c.display_name} ({key})" if c else key
        self.video_panel.on_job_progress(name, job_id, pct, text)

    def _on_video_finished(self, key: str, job_id: str, success: bool, msg: str) -> None:
        c = self.clients.get(key)
        name = f"{c.display_name} ({key})" if c else key
        self.video_panel.on_job_finished(name, job_id, success, msg)

    def closeEvent(self, event) -> None:
        for c in list(self.clients.values()):
            c.stop()
        super().closeEvent(event)
