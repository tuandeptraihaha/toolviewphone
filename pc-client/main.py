# pc-client/main.py
"""Entry point for PhoneView iOS Desktop Controller."""

import sys
from pathlib import Path

from PyQt6.QtWidgets import QApplication

# Ensure local imports resolve regardless of working directory
ROOT_DIR = Path(__file__).resolve().parent
if str(ROOT_DIR) not in sys.path:
    sys.path.insert(0, str(ROOT_DIR))

from ui.main_window import MainWindow


def main() -> int:
    app = QApplication(sys.argv)
    app.setApplicationName("PhoneView iOS")
    win = MainWindow()
    win.show()
    return app.exec()


if __name__ == "__main__":
    raise SystemExit(main())
