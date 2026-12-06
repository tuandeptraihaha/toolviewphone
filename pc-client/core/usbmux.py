# pc-client/core/usbmux.py
"""Pure-Python usbmuxd plist client for Windows (127.0.0.1:27015) and Unix (/var/run/usbmuxd)."""

import os
import plistlib
import socket
import struct
import sys
from dataclasses import dataclass
from typing import Any, Dict, List, Optional


USBMUX_HOST = "127.0.0.1"
USBMUX_PORT = 27015
USBMUX_UNIX_PATH = "/var/run/usbmuxd"
USBMUX_PROTO_PLIST = 1
USBMUX_MSG_PLIST = 8


@dataclass
class USBDeviceInfo:
    device_id: int
    serial: str
    product_id: int
    connection_type: str


class UsbmuxError(RuntimeError):
    pass


def _open_usbmux_socket(timeout: float = 3.0) -> socket.socket:
    if sys.platform != "win32" and os.path.exists(USBMUX_UNIX_PATH):
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.settimeout(timeout)
        sock.connect(USBMUX_UNIX_PATH)
        return sock

    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    sock.settimeout(timeout)
    sock.connect((USBMUX_HOST, USBMUX_PORT))
    return sock


def _recv_exact(sock: socket.socket, n: int) -> bytes:
    buf = bytearray()
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise UsbmuxError("usbmuxd closed connection")
        buf.extend(chunk)
    return bytes(buf)


def _send_plist(sock: socket.socket, payload: Dict[str, Any], tag: int = 1) -> None:
    body = plistlib.dumps(payload, fmt=plistlib.FMT_XML)
    header = struct.pack("<IIII", 16 + len(body), USBMUX_PROTO_PLIST, USBMUX_MSG_PLIST, tag)
    sock.sendall(header + body)


def _recv_plist(sock: socket.socket) -> Dict[str, Any]:
    hdr = _recv_exact(sock, 16)
    length, version, msg_type, _tag = struct.unpack("<IIII", hdr)
    if length < 16:
        raise UsbmuxError(f"Invalid usbmuxd packet length: {length}")
    body = _recv_exact(sock, length - 16)
    if msg_type != USBMUX_MSG_PLIST:
        raise UsbmuxError(f"Unexpected usbmuxd message type: {msg_type}")
    obj = plistlib.loads(body)
    if not isinstance(obj, dict):
        raise UsbmuxError("Unexpected non-dict plist from usbmuxd")
    return obj


def _base_request(msg_type: str, **extra: Any) -> Dict[str, Any]:
    req: Dict[str, Any] = {
        "MessageType": msg_type,
        "ClientVersionString": "PhoneView-1.0",
        "ProgName": "PhoneView",
        "kLibUSBMuxVersion": 3,
    }
    req.update(extra)
    return req


def list_usb_devices(timeout: float = 2.0) -> List[USBDeviceInfo]:
    """Return currently attached USB iOS devices via Apple Mobile Device Service."""
    try:
        sock = _open_usbmux_socket(timeout=timeout)
    except OSError:
        return []

    devices: List[USBDeviceInfo] = []
    try:
        _send_plist(sock, _base_request("ListDevices"), tag=1)
        resp = _recv_plist(sock)
        for item in resp.get("DeviceList", []):
            props = item.get("Properties", {})
            if props.get("ConnectionType", "USB") != "USB":
                continue
            devices.append(
                USBDeviceInfo(
                    device_id=int(props.get("DeviceID", item.get("DeviceID", 0))),
                    serial=str(props.get("SerialNumber", "")),
                    product_id=int(props.get("ProductID", 0)),
                    connection_type=str(props.get("ConnectionType", "USB")),
                )
            )
    except Exception:
        return []
    finally:
        try:
            sock.close()
        except OSError:
            pass
    return devices


def connect_usb_port(device_id: int, port: int = 27183, timeout: float = 5.0) -> socket.socket:
    """Open a tunnelled TCP socket to `port` on the specified USB iOS device."""
    sock = _open_usbmux_socket(timeout=timeout)
    try:
        # usbmuxd expects PortNumber in network byte order (htons)
        net_port = socket.htons(int(port))
        _send_plist(
            sock,
            _base_request("Connect", DeviceID=int(device_id), PortNumber=net_port),
            tag=2,
        )
        resp = _recv_plist(sock)
        if resp.get("MessageType") == "Result":
            err_num = int(resp.get("Number", -1))
            if err_num != 0:
                raise UsbmuxError(f"usbmuxd Connect failed with code {err_num} (is phoneviewd running on iPhone?)")
        sock.settimeout(None)
        return sock
    except Exception:
        try:
            sock.close()
        except OSError:
            pass
        raise
