# pc-client/ui/video_push_panel.py
"""Single & multi-video batch uploader panel with drag-and-drop and live progress."""

import os
import uuid
from dataclasses import dataclass
from pathlib import Path
from typing import Dict, List, Optional

from PyQt6.QtCore import Qt, pyqtSignal
from PyQt6.QtGui import QDragEnterEvent, QDropEvent
from PyQt6.QtWidgets import (
    QAbstractItemView,
    QCheckBox,
    QComboBox,
    QFileDialog,
    QHBoxLayout,
    QHeaderView,
    QLabel,
    QProgressBar,
    QPushButton,
    QTableWidget,
    QTableWidgetItem,
    QVBoxLayout,
    QWidget,
)

from core.video_prep import SUPPORTED_VIDEO_EXTS, is_supported_video


@dataclass
class QueueItem:
    job_id: str
    filepath: str
    device_key: str
    device_name: str
    row_index: int


class VideoPushPanel(QWidget):
    # Emitted when user clicks Push: list of (job_id, filepath, target_mode, save_to_photos)
    push_requested = pyqtSignal(list, str, bool)

    def __init__(self, parent: Optional[QWidget] = None):
        super().__init__(parent)
        self.setAcceptDrops(True)
        self._queued_files: List[str] = []
        self._active_rows: Dict[str, int] = {}
        self._job_target_counts: Dict[str, int] = {}
        self._job_device_pct: Dict[str, Dict[str, int]] = {}
        self._job_device_results: Dict[str, Dict[str, tuple]] = {}
        self._build_ui()

    def _build_ui(self) -> None:
        layout = QVBoxLayout(self)
        layout.setContentsMargins(10, 10, 10, 10)
        layout.setSpacing(8)

        title = QLabel("Đẩy Video Lên iPhone (1 hoặc Nhiều Video)")
        title.setStyleSheet("font-size: 14px; font-weight: bold; color: #f8fafc;")
        layout.addWidget(title)

        hint = QLabel("Kéo thả 1 hoặc nhiều file video (.mp4, .mov, .m4v, .mkv, .avi...) vào đây")
        hint.setWordWrap(True)
        hint.setStyleSheet(
            "color: #94a3b8; border: 1px dashed #334155; border-radius: 8px; padding: 10px; background: #0f172a;"
        )
        hint.setAlignment(Qt.AlignmentFlag.AlignCenter)
        layout.addWidget(hint)

        btn_row = QHBoxLayout()
        self.btn_add_one = QPushButton("+ Chọn 1 Video")
        self.btn_add_many = QPushButton("+ Chọn Nhiều Video")
        self.btn_add_dir = QPushButton("+ Chọn Thư Mục")
        self.btn_add_one.clicked.connect(self._pick_single_video)
        self.btn_add_many.clicked.connect(self._pick_multi_videos)
        self.btn_add_dir.clicked.connect(self._pick_folder)
        btn_row.addWidget(self.btn_add_one)
        btn_row.addWidget(self.btn_add_many)
        btn_row.addWidget(self.btn_add_dir)
        layout.addLayout(btn_row)

        opts_row = QHBoxLayout()
        opts_row.addWidget(QLabel("Đẩy tới:"))
        self.target_combo = QComboBox()
        self.target_combo.addItem("Máy đang chọn", "selected")
        self.target_combo.addItem("TẤT CẢ máy đang kết nối", "all")
        opts_row.addWidget(self.target_combo, 1)

        self.chk_photos = QCheckBox("Lưu vào Ảnh (Camera Roll)")
        self.chk_photos.setChecked(True)
        opts_row.addWidget(self.chk_photos)
        layout.addLayout(opts_row)

        self.table = QTableWidget(0, 4)
        self.table.setHorizontalHeaderLabels(["File Video", "Dung Lượng", "Tiến Độ", "Trạng Thái"])
        self.table.horizontalHeader().setSectionResizeMode(0, QHeaderView.ResizeMode.Stretch)
        self.table.horizontalHeader().setSectionResizeMode(1, QHeaderView.ResizeMode.ResizeToContents)
        self.table.horizontalHeader().setSectionResizeMode(2, QHeaderView.ResizeMode.Fixed)
        self.table.setColumnWidth(2, 110)
        self.table.horizontalHeader().setSectionResizeMode(3, QHeaderView.ResizeMode.Stretch)
        self.table.setSelectionBehavior(QAbstractItemView.SelectionBehavior.SelectRows)
        self.table.setEditTriggers(QAbstractItemView.EditTrigger.NoEditTriggers)
        layout.addWidget(self.table, 1)

        action_row = QHBoxLayout()
        self.btn_clear_done = QPushButton("Xóa Đã Xong")
        self.btn_clear_all = QPushButton("Xóa Danh Sách")
        self.btn_push = QPushButton("Đẩy Video Lên Phone")
        self.btn_push.setStyleSheet(
            "background-color: #2563eb; color: white; font-weight: bold; padding: 8px 14px; border-radius: 6px;"
        )
        self.btn_clear_done.clicked.connect(self._clear_done)
        self.btn_clear_all.clicked.connect(self._clear_all)
        self.btn_push.clicked.connect(self._start_push)

        action_row.addWidget(self.btn_clear_done)
        action_row.addWidget(self.btn_clear_all)
        action_row.addStretch(1)
        action_row.addWidget(self.btn_push)
        layout.addLayout(action_row)

        self.summary_label = QLabel("Sẵn sàng: 0 video trong hàng đợi")
        self.summary_label.setStyleSheet("color: #94a3b8; font-size: 12px;")
        layout.addWidget(self.summary_label)

    def dragEnterEvent(self, event: QDragEnterEvent) -> None:
        if event.mimeData().hasUrls():
            event.acceptProposedAction()

    def dropEvent(self, event: QDropEvent) -> None:
        paths: List[str] = []
        for url in event.mimeData().urls():
            local = url.toLocalFile()
            if not local:
                continue
            if os.path.isdir(local):
                for entry in sorted(os.listdir(local)):
                    full = os.path.join(local, entry)
                    if os.path.isfile(full) and is_supported_video(full):
                        paths.append(full)
            elif os.path.isfile(local) and is_supported_video(local):
                paths.append(local)
        if paths:
            self.add_files(paths)

    def _video_filter(self) -> str:
        exts = " ".join(f"*{e}" for e in sorted(SUPPORTED_VIDEO_EXTS))
        return f"Video Files ({exts});;All Files (*.*)"

    def _pick_single_video(self) -> None:
        path, _ = QFileDialog.getOpenFileName(self, "Chọn 1 Video", "", self._video_filter())
        if path:
            self.add_files([path])

    def _pick_multi_videos(self) -> None:
        paths, _ = QFileDialog.getOpenFileNames(self, "Chọn Nhiều Video", "", self._video_filter())
        if paths:
            self.add_files(paths)

    def _pick_folder(self) -> None:
        folder = QFileDialog.getExistingDirectory(self, "Chọn Thư Mục Chứa Video")
        if not folder:
            return
        paths = []
        for entry in sorted(os.listdir(folder)):
            full = os.path.join(folder, entry)
            if os.path.isfile(full) and is_supported_video(full):
                paths.append(full)
        if paths:
            self.add_files(paths)

    def add_files(self, paths: List[str]) -> None:
        existing = set(self._queued_files)
        added = 0
        for p in paths:
            norm = os.path.abspath(p)
            if norm not in existing and os.path.isfile(norm):
                existing.add(norm)
                self._queued_files.append(norm)
                self._append_queued_row(norm)
                added += 1
        self._update_summary()

    def _append_queued_row(self, path: str) -> None:
        row = self.table.rowCount()
        self.table.insertRow(row)
        size_mb = os.path.getsize(path) / (1024 * 1024)

        name_item = QTableWidgetItem(Path(path).name)
        name_item.setData(Qt.ItemDataRole.UserRole, path)
        name_item.setData(Qt.ItemDataRole.UserRole + 1, "pending")

        size_item = QTableWidgetItem(f"{size_mb:.1f} MB")
        size_item.setTextAlignment(Qt.AlignmentFlag.AlignRight | Qt.AlignmentFlag.AlignVCenter)

        bar = QProgressBar()
        bar.setRange(0, 100)
        bar.setValue(0)

        status_item = QTableWidgetItem("Chờ đẩy")

        self.table.setItem(row, 0, name_item)
        self.table.setItem(row, 1, size_item)
        self.table.setCellWidget(row, 2, bar)
        self.table.setItem(row, 3, status_item)

    def _start_push(self) -> None:
        pending_files: List[tuple] = []
        for row in range(self.table.rowCount()):
            item = self.table.item(row, 0)
            if not item:
                continue
            state = item.data(Qt.ItemDataRole.UserRole + 1)
            if state in ("pending", "failed"):
                path = item.data(Qt.ItemDataRole.UserRole)
                job_id = uuid.uuid4().hex[:12]
                item.setData(Qt.ItemDataRole.UserRole + 1, "running")
                item.setData(Qt.ItemDataRole.UserRole + 2, job_id)
                self._active_rows[job_id] = row
                self.table.item(row, 3).setText("Đang xếp hàng...")
                pending_files.append((job_id, path))

        if not pending_files:
            return

        mode = str(self.target_combo.currentData())
        save_to_photos = self.chk_photos.isChecked()
        self.push_requested.emit(pending_files, mode, save_to_photos)

    def set_job_target_count(self, job_id: str, count: int) -> None:
        self._job_target_counts[job_id] = max(1, count)
        self._job_device_pct[job_id] = {}
        self._job_device_results[job_id] = {}

    def on_job_progress(self, device_name: str, job_id: str, pct: int, text: str) -> None:
        row = self._active_rows.get(job_id)
        if row is None or row >= self.table.rowCount():
            return
        pct_map = self._job_device_pct.setdefault(job_id, {})
        pct_map[device_name] = max(0, min(100, pct))
        target_n = max(1, self._job_target_counts.get(job_id, 1))
        avg_pct = sum(pct_map.values()) // target_n

        bar = self.table.cellWidget(row, 2)
        if isinstance(bar, QProgressBar):
            bar.setValue(max(0, min(100, avg_pct)))
        status_item = self.table.item(row, 3)
        if status_item:
            status_item.setText(f"[{device_name}] {text}")

    def on_job_finished(self, device_name: str, job_id: str, success: bool, message: str) -> None:
        row = self._active_rows.get(job_id)
        if row is None or row >= self.table.rowCount():
            return

        res_map = self._job_device_results.setdefault(job_id, {})
        res_map[device_name] = (success, message)
        target_n = max(1, self._job_target_counts.get(job_id, 1))

        if len(res_map) < target_n:
            status_item = self.table.item(row, 3)
            if status_item:
                status_item.setText(f"{len(res_map)}/{target_n} máy xong ({device_name}: {'OK' if success else 'Lỗi'})")
            return

        all_ok = all(ok for ok, _ in res_map.values())
        ok_cnt = sum(1 for ok, _ in res_map.values() if ok)
        item = self.table.item(row, 0)
        if item:
            item.setData(Qt.ItemDataRole.UserRole + 1, "done" if all_ok else "failed")
        bar = self.table.cellWidget(row, 2)
        if isinstance(bar, QProgressBar):
            bar.setValue(100 if all_ok else 0)
        status_item = self.table.item(row, 3)
        if status_item:
            if target_n == 1:
                prefix = "OK" if all_ok else "Lỗi"
                status_item.setText(f"[{device_name}] {prefix}: {message}")
            else:
                status_item.setText(f"Hoàn tất {ok_cnt}/{target_n} máy")
        self._update_summary()

    def _clear_done(self) -> None:
        kept_files: List[str] = []
        for row in range(self.table.rowCount() - 1, -1, -1):
            item = self.table.item(row, 0)
            if item and item.data(Qt.ItemDataRole.UserRole + 1) == "done":
                self.table.removeRow(row)
            elif item:
                kept_files.append(item.data(Qt.ItemDataRole.UserRole))
        self._queued_files = list(reversed(kept_files))
        self._rebuild_row_index_map()
        self._update_summary()

    def _clear_all(self) -> None:
        self.table.setRowCount(0)
        self._queued_files.clear()
        self._active_rows.clear()
        self._job_target_counts.clear()
        self._job_device_pct.clear()
        self._job_device_results.clear()
        self._update_summary()

    def _rebuild_row_index_map(self) -> None:
        self._active_rows.clear()
        for row in range(self.table.rowCount()):
            item = self.table.item(row, 0)
            if item:
                jid = item.data(Qt.ItemDataRole.UserRole + 2)
                if jid:
                    self._active_rows[jid] = row

    def _update_summary(self) -> None:
        total = self.table.rowCount()
        done = 0
        for row in range(total):
            item = self.table.item(row, 0)
            if item and item.data(Qt.ItemDataRole.UserRole + 1) == "done":
                done += 1
        self.summary_label.setText(f"Hàng đợi: {total} video  |  Hoàn thành: {done}/{total}")
