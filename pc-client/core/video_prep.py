# pc-client/core/video_prep.py
"""Video validation and optional transcoding/remuxing for iOS Camera Roll compatibility."""

import os
import tempfile
from pathlib import Path
from typing import Callable, Optional, Tuple


IOS_NATIVE_EXTS = {".mp4", ".mov", ".m4v"}
SUPPORTED_VIDEO_EXTS = {".mp4", ".mov", ".m4v", ".mkv", ".avi", ".webm", ".flv", ".ts", ".wmv"}


def is_supported_video(path: str) -> bool:
    return Path(path).suffix.lower() in SUPPORTED_VIDEO_EXTS


def prepare_video_for_ios(
    src_path: str,
    progress_cb: Optional[Callable[[str], None]] = None,
) -> Tuple[str, bool, str]:
    """
    Ensure the video is in an iOS Photos-compatible container (.mp4/.mov/.m4v).
    Returns: (ready_file_path, is_temp_file, target_filename)
    """
    src = Path(src_path)
    if not src.exists() or not src.is_file():
        raise FileNotFoundError(f"File not found: {src_path}")

    ext = src.suffix.lower()
    if ext in IOS_NATIVE_EXTS:
        return str(src), False, src.name

    # Transcode/remux non-native container using PyAV if installed
    try:
        import av
    except ImportError as exc:
        raise RuntimeError(
            f"Format '{ext}' needs PyAV ('av') to convert to .mp4 for iOS Photos."
        ) from exc

    if progress_cb:
        progress_cb(f"Converting {src.name} -> MP4...")

    tmp_fd, tmp_path = tempfile.mkstemp(prefix="pv_conv_", suffix=".mp4")
    os.close(tmp_fd)
    target_name = f"{src.stem}.mp4"

    in_container = av.open(str(src))
    out_container = av.open(tmp_path, mode="w", format="mp4")
    try:
        in_v = next((s for s in in_container.streams if s.type == "video"), None)
        in_a = next((s for s in in_container.streams if s.type == "audio"), None)
        if in_v is None:
            raise RuntimeError("No video stream found in file")

        out_v = out_container.add_stream("libx264", rate=in_v.average_rate or 30)
        out_v.width = in_v.width - (in_v.width % 2)
        out_v.height = in_v.height - (in_v.height % 2)
        out_v.pix_fmt = "yuv420p"

        out_a = None
        if in_a is not None:
            out_a = out_container.add_stream("aac", rate=in_a.rate or 44100)

        for packet in in_container.demux([s for s in (in_v, in_a) if s is not None]):
            if packet.stream.type == "video":
                for frame in packet.decode():
                    for p in out_v.encode(frame):
                        out_container.mux(p)
            elif packet.stream.type == "audio" and out_a is not None:
                for frame in packet.decode():
                    for p in out_a.encode(frame):
                        out_container.mux(p)

        for p in out_v.encode():
            out_container.mux(p)
        if out_a is not None:
            for p in out_a.encode():
                out_container.mux(p)
    except Exception:
        out_container.close()
        in_container.close()
        if os.path.exists(tmp_path):
            os.remove(tmp_path)
        raise

    out_container.close()
    in_container.close()
    return tmp_path, True, target_name
