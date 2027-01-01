#!/usr/bin/env python3
"""HTTP video streamer for a mounted USB drive, discoverable via DLNA/UPnP SSDP."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import platform
import signal
import socket
import struct
import subprocess
import sys
import threading
import time
import uuid
import xml.etree.ElementTree as ElementTree
import zlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import Any, Dict, List, Optional, Tuple
from urllib.parse import unquote, urlparse
from xml.sax.saxutils import escape

VIDEO_EXTENSIONS = {".mp4", ".mkv", ".avi", ".m4v", ".mov", ".webm", ".wmv"}
SKIP_DIR_NAMES = {
    ".spotlight-v100",
    ".fseventsd",
    ".trashes",
    "system volume information",
    "$recycle.bin",
    "found.000",
}
MIME_TYPES = {
    ".mp4": "video/mp4",
    ".m4v": "video/mp4",
    ".mov": "video/quicktime",
    ".mkv": "video/x-matroska",
    ".webm": "video/webm",
    ".avi": "video/x-msvideo",
    ".wmv": "video/x-ms-wmv",
}
SERVICE_NAME = "videoipad-streamer"
DEFAULT_IDLE_SUSPEND_SECONDS = 300
DEFAULT_PORT = 8765
SSDP_ADDR = "239.255.255.250"
SSDP_PORT = 1900
SERVER_ID = "Linux/1.0 UPnP/1.0 videoipad-streamer/1.0"
CONTENT_DIRECTORY = "urn:schemas-upnp-org:service:ContentDirectory:1"
CONNECTION_MANAGER = "urn:schemas-upnp-org:service:ConnectionManager:1"
# OP=01: byte ranges are supported. CI=0: the file is sent without transcoding.
DLNA_FEATURES = "DLNA.ORG_OP=01;DLNA.ORG_CI=0;DLNA.ORG_FLAGS=01700000000000000000000000000000"


def lan_ip() -> str:
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        sock.connect(("8.8.8.8", 80))
        return sock.getsockname()[0]
    except OSError:
        return "127.0.0.1"
    finally:
        sock.close()


def load_or_create_uuid(path: str) -> str:
    if os.path.exists(path):
        value = open(path, "r", encoding="utf-8").read().strip()
        if value:
            return value
    value = str(uuid.uuid4())
    with open(path, "w", encoding="utf-8") as handle:
        handle.write(value + "\n")
    return value


def read_vint(handle, keep_marker: bool = False) -> Optional[int]:
    first = handle.read(1)
    if not first:
        return None
    lead = first[0]
    mask = 0x80
    length = 1
    while length <= 8 and (lead & mask) == 0:
        mask >>= 1
        length += 1
    if length > 8:
        raise ValueError("invalid EBML integer")
    rest = handle.read(length - 1)
    if len(rest) != length - 1:
        return None
    if keep_marker:
        value = lead
        for byte in rest:
            value = (value << 8) | byte
        return value
    value = lead & (mask - 1)
    for byte in rest:
        value = (value << 8) | byte
    if value == (1 << (7 * length)) - 1:
        return -1
    return value


def probe_mkv(path: str) -> Dict[str, Any]:
    result = {
        "lengthMs": None,
        "speechLanguages": [],
        "captionLanguages": [],
    }
    with open(path, "rb") as handle:
        while True:
            element_id = read_vint(handle, keep_marker=True)
            size = read_vint(handle, keep_marker=False)
            if element_id is None or size is None:
                break
            if element_id != 0x18538067:
                if size < 0:
                    break
                handle.seek(size, os.SEEK_CUR)
                continue
            segment_end = handle.tell() + size if size >= 0 else None
            timecode_scale = 1_000_000
            duration = None
            while segment_end is None or handle.tell() < segment_end:
                child_id = read_vint(handle, keep_marker=True)
                child_size = read_vint(handle, keep_marker=False)
                if child_id is None or child_size is None:
                    break
                data_start = handle.tell()
                if child_id == 0x1549A966 and child_size >= 0:
                    end = data_start + child_size
                    while handle.tell() < end:
                        info_id = read_vint(handle, keep_marker=True)
                        info_size = read_vint(handle, keep_marker=False)
                        if info_id is None or info_size is None or info_size < 0:
                            break
                        raw = handle.read(info_size)
                        if info_id == 0x2AD7B1:
                            timecode_scale = int.from_bytes(raw, "big")
                        elif info_id == 0x4489 and info_size in (4, 8):
                            duration = struct.unpack(">d" if info_size == 8 else ">f", raw)[0]
                elif child_id == 0x1654AE6B and child_size >= 0:
                    end = data_start + child_size
                    speech = []
                    captions = []
                    while handle.tell() < end:
                        track_id = read_vint(handle, keep_marker=True)
                        track_size = read_vint(handle, keep_marker=False)
                        if track_id is None or track_size is None or track_size < 0:
                            break
                        if track_id != 0xAE:
                            handle.seek(track_size, os.SEEK_CUR)
                            continue
                        track_end = handle.tell() + track_size
                        track_type = None
                        language = "eng"
                        while handle.tell() < track_end:
                            field_id = read_vint(handle, keep_marker=True)
                            field_size = read_vint(handle, keep_marker=False)
                            if field_id is None or field_size is None or field_size < 0:
                                break
                            raw = handle.read(field_size)
                            if field_id == 0x83:
                                track_type = int.from_bytes(raw, "big")
                            elif field_id == 0x22B59C:
                                language = raw.decode("utf-8", "replace").rstrip("\x00") or "eng"
                        if track_type == 2 and language not in speech:
                            speech.append(language)
                        elif track_type == 17 and language not in captions:
                            captions.append(language)
                    result["speechLanguages"] = speech
                    result["captionLanguages"] = captions
                elif child_id == 0x1F43B675:
                    break
                elif child_size >= 0:
                    handle.seek(data_start + child_size)
                else:
                    break
            if duration is not None:
                result["lengthMs"] = int(duration * timecode_scale / 1_000_000.0)
            return result
    return result


def _mp4_boxes(handle, end: int):
    while handle.tell() + 8 <= end:
        start = handle.tell()
        header = handle.read(8)
        if len(header) < 8:
            return
        size, box_type = struct.unpack(">I4s", header)
        header_size = 8
        if size == 1:
            large = handle.read(8)
            if len(large) < 8:
                return
            size = struct.unpack(">Q", large)[0]
            header_size = 16
        elif size == 0:
            size = end - start
        if size < header_size:
            return
        yield box_type.decode("latin1"), start + header_size, start + size
        handle.seek(start + size)


def probe_mp4(path: str) -> Dict[str, Any]:
    result = {
        "lengthMs": None,
        "speechLanguages": [],
        "captionLanguages": [],
    }
    file_size = os.path.getsize(path)
    with open(path, "rb") as handle:
        for box_type, data_start, data_end in _mp4_boxes(handle, file_size):
            if box_type != "moov":
                continue
            handle.seek(data_start)
            for child_type, child_start, child_end in _mp4_boxes(handle, data_end):
                if child_type == "mvhd":
                    handle.seek(child_start)
                    version = handle.read(1)
                    handle.read(3)
                    if version == b"\x01":
                        handle.read(16)
                        timescale = struct.unpack(">I", handle.read(4))[0]
                        duration = struct.unpack(">Q", handle.read(8))[0]
                    else:
                        handle.read(8)
                        timescale = struct.unpack(">I", handle.read(4))[0]
                        duration = struct.unpack(">I", handle.read(4))[0]
                    if timescale:
                        result["lengthMs"] = int(duration * 1000 / timescale)
                elif child_type == "trak":
                    handler = None
                    language = None
                    handle.seek(child_start)
                    for trak_type, trak_start, trak_end in _mp4_boxes(handle, child_end):
                        if trak_type != "mdia":
                            continue
                        handle.seek(trak_start)
                        for mdia_type, mdia_start, mdia_end in _mp4_boxes(handle, trak_end):
                            if mdia_type == "mdhd":
                                handle.seek(mdia_start)
                                version = handle.read(1)
                                handle.read(3)
                                if version == b"\x01":
                                    handle.read(16)
                                else:
                                    handle.read(8)
                                handle.read(4)  # timescale
                                handle.read(8 if version == b"\x01" else 4)
                                packed = struct.unpack(">H", handle.read(2))[0]
                                chars = [
                                    chr(((packed >> 10) & 0x1F) + 0x60),
                                    chr(((packed >> 5) & 0x1F) + 0x60),
                                    chr((packed & 0x1F) + 0x60),
                                ]
                                language = "".join(chars).strip() or None
                            elif mdia_type == "hdlr":
                                handle.seek(mdia_start + 8)
                                handler = handle.read(4).decode("latin1", "replace")
                    if handler == "soun" and language and language not in result["speechLanguages"]:
                        result["speechLanguages"].append(language)
                    if handler in ("sbtl", "text", "subt") and language and language not in result["captionLanguages"]:
                        result["captionLanguages"].append(language)
            return result
    return result


def probe_video(path: str) -> Dict[str, Any]:
    extension = os.path.splitext(path)[1].lower()
    try:
        if extension in {".mkv", ".webm"}:
            return probe_mkv(path)
        if extension in {".mp4", ".m4v", ".mov"}:
            return probe_mp4(path)
    except Exception as error:
        return {
            "lengthMs": None,
            "speechLanguages": [],
            "captionLanguages": [],
            "probeError": str(error),
        }
    return {"lengthMs": None, "speechLanguages": [], "captionLanguages": []}


def video_id_for(relative_path: str) -> str:
    return hashlib.sha1(relative_path.encode("utf-8")).hexdigest()[:16]


def state_paths(video_path: str) -> Tuple[str, str]:
    directory = os.path.dirname(video_path)
    name = os.path.basename(video_path)
    return (
        os.path.join(directory, f".{name}.json"),
        os.path.join(directory, f".{name}"),
    )


def default_state() -> Dict[str, Any]:
    return {
        "progressMs": 0,
        "captionOff": False,
        "captionLanguage": None,
        "captionTitle": None,
        "speechLanguage": None,
    }


def read_state(video_path: str) -> Dict[str, Any]:
    state = default_state()
    json_path, legacy_path = state_paths(video_path)
    if os.path.exists(json_path):
        try:
            with open(json_path, "r", encoding="utf-8") as handle:
                loaded = json.load(handle)
            if isinstance(loaded, dict):
                state.update({key: loaded.get(key, state[key]) for key in state})
                state["progressMs"] = int(state.get("progressMs") or 0)
                state["captionOff"] = bool(state.get("captionOff"))
        except (OSError, ValueError, TypeError, json.JSONDecodeError):
            pass
        return state
    if os.path.exists(legacy_path):
        try:
            raw = open(legacy_path, "r", encoding="utf-8").read().strip()
            state["progressMs"] = int(raw)
        except (OSError, ValueError):
            pass
    return state


def write_state(video_path: str, update: Dict[str, Any]) -> Dict[str, Any]:
    state = read_state(video_path)
    if "progressMs" in update and update["progressMs"] is not None:
        state["progressMs"] = max(0, int(update["progressMs"]))
    if "captionOff" in update and update["captionOff"] is not None:
        state["captionOff"] = bool(update["captionOff"])
    if "captionLanguage" in update:
        language = update["captionLanguage"]
        state["captionLanguage"] = None if language in (None, "") else str(language)
    if "captionTitle" in update:
        title = update["captionTitle"]
        state["captionTitle"] = None if title in (None, "") else str(title)
    if "speechLanguage" in update:
        language = update["speechLanguage"]
        state["speechLanguage"] = None if language in (None, "") else str(language)
    json_path, legacy_path = state_paths(video_path)
    with open(json_path, "w", encoding="utf-8") as handle:
        json.dump(state, handle, indent=2)
        handle.write("\n")
    with open(legacy_path, "w", encoding="utf-8") as handle:
        handle.write(f"{state['progressMs']}\n")
    return state


def is_hidden(name: str) -> bool:
    return name.startswith(".")


def file_size(path: str) -> Optional[int]:
    try:
        return os.path.getsize(path)
    except OSError:
        return None


def read_chunked_body(stream) -> bytes:
    chunks: List[bytes] = []
    while True:
        line = stream.readline()
        if not line:
            break
        size_token = line.split(b";", 1)[0].strip()
        if not size_token:
            continue
        size = int(size_token, 16)
        if size == 0:
            while True:
                trailer = stream.readline()
                if trailer in (b"", b"\r\n", b"\n"):
                    break
            break
        chunks.append(stream.read(size))
        stream.read(2)
    return b"".join(chunks)


class UsbLibrary:
    def __init__(
        self,
        forced_mount: Optional[str] = None,
        device: Optional[str] = None,
        idle_suspend_seconds: int = DEFAULT_IDLE_SUSPEND_SECONDS,
    ):
        self.forced_mount = forced_mount
        self.device = device
        self.idle_suspend_seconds = max(0, idle_suspend_seconds)
        self.lock = threading.RLock()
        self.mount_point: Optional[str] = None
        self.volume_name: Optional[str] = None
        self.device_node: Optional[str] = None
        self.videos: Dict[str, Dict[str, Any]] = {}
        self.last_error: Optional[str] = None
        self.open_media: List[Any] = []
        self.media_blocked = False
        self.hold_unmounted = False
        self.suspended = False
        self.last_activity = time.monotonic()
        self._suspend_warned = False

    def register_media(self, handle: Any) -> None:
        with self.lock:
            if self.media_blocked:
                handle.close()
                raise RuntimeError("USB media is released for unmount.")
            self.open_media.append(handle)

    def unregister_media(self, handle: Any) -> None:
        with self.lock:
            if handle in self.open_media:
                self.open_media.remove(handle)

    def release_media(self) -> int:
        with self.lock:
            self.media_blocked = True
            handles = list(self.open_media)
            self.open_media = []
        closed = 0
        for handle in handles:
            try:
                handle.close()
                closed += 1
            except OSError:
                pass
        return closed

    def allow_media(self) -> None:
        with self.lock:
            self.media_blocked = False

    def note_activity(self) -> None:
        with self.lock:
            self.last_activity = time.monotonic()

    def wake_for_request(self) -> None:
        with self.lock:
            blocked = self.media_blocked
            suspended = self.suspended
            device = self.device_node or self.device
        if blocked:
            return
        if suspended:
            self._resume_usb(device)
            with self.lock:
                self.suspended = False
        self.note_activity()
        if suspended:
            self.refresh()

    def maybe_suspend(self) -> None:
        if self.idle_suspend_seconds <= 0 or platform.system() != "Linux":
            return
        with self.lock:
            if (
                self.suspended
                or self.media_blocked
                or self.hold_unmounted
                or self.open_media
                or not self.mount_point
            ):
                return
            idle_for = time.monotonic() - self.last_activity
            if idle_for < self.idle_suspend_seconds:
                return
            device = self.device_node or self.device
        try:
            os.sync()
            self._suspend_usb(device)
        except Exception as error:
            if not self._suspend_warned:
                print(f"USB suspend skipped: {error}")
                self._suspend_warned = True
            return
        with self.lock:
            self.suspended = True
            self.last_error = None
        print(f"Suspended {device or 'USB drive'} after {self.idle_suspend_seconds}s idle.")

    def refresh(self) -> None:
        with self.lock:
            if self.media_blocked:
                return
            if self.suspended:
                device = self.device or self.device_node
                if device and not os.path.exists(device):
                    self.mount_point = None
                    self.volume_name = None
                    self.device_node = None
                    self.videos = {}
                    self.suspended = False
                    self.hold_unmounted = False
                return
        mount = self._find_mount()
        with self.lock:
            if mount is None:
                self.mount_point = None
                self.volume_name = None
                self.device_node = None
                self.videos = {}
                self.suspended = False
                return
            mount_point, volume_name, device_node = mount
            changed = mount_point != self.mount_point
            self.mount_point = mount_point
            self.volume_name = volume_name
            self.device_node = device_node
            if changed or not self.videos:
                self.videos = self._scan(mount_point)
                self.last_activity = time.monotonic()
            # Keep the cached library while idle. Walking the USB every few
            # seconds prevents suspend and heats the drive.

    def status(self) -> Dict[str, Any]:
        with self.lock:
            return {
                "service": SERVICE_NAME,
                "mounted": self.mount_point is not None,
                "suspended": self.suspended,
                "volumeName": self.volume_name,
                "mountPoint": self.mount_point,
                "device": self.device_node or self.device,
                "videoCount": len(self.videos),
                "error": self.last_error,
            }

    def list_videos(self, base_url: str) -> List[Dict[str, Any]]:
        self.wake_for_request()
        with self.lock:
            items = []
            for video in self.videos.values():
                state = read_state(video["path"])
                relative = video.get("relativePath") or video["name"]
                items.append(
                    {
                        "id": video["id"],
                        "name": video["name"],
                        "path": relative.replace("\\", "/"),
                        "format": video["format"],
                        "lengthMs": video["lengthMs"],
                        "progressMs": state["progressMs"],
                        "captionOff": state["captionOff"],
                        "captionLanguage": state["captionLanguage"],
                        "captionTitle": state["captionTitle"],
                        "speechLanguage": state["speechLanguage"],
                        "speechLanguages": video["speechLanguages"],
                        "captionLanguages": video["captionLanguages"],
                        "url": f"{base_url}/media/{video['id']}",
                    }
                )
            items.sort(key=lambda item: item["path"].lower())
            return items

    def cached_videos(self) -> List[Dict[str, Any]]:
        """Return the scanned library without touching or waking the USB drive."""
        with self.lock:
            return [dict(video) for video in self.videos.values()]

    def get_video(self, video_id: str) -> Optional[Dict[str, Any]]:
        with self.lock:
            video = self.videos.get(video_id)
            return dict(video) if video else None

    def update_state(self, video_id: str, payload: Dict[str, Any]) -> Optional[Dict[str, Any]]:
        self.wake_for_request()
        video = self.get_video(video_id)
        if video is None:
            return None
        return write_state(video["path"], payload)

    def unmount(self) -> Dict[str, Any]:
        self.wake_for_request()
        with self.lock:
            if not self.mount_point:
                # A previous release may have blocked refresh. Leave the library
                # able to see the drive again when it is mounted later.
                self.media_blocked = False
                raise RuntimeError("No USB drive is mounted.")
            mount_point = self.mount_point
            device_node = self.device_node
            volume_name = self.volume_name
        self.release_media()
        time.sleep(0.3)
        try:
            system = platform.system()
            if system == "Darwin":
                target = device_node or mount_point
                subprocess.check_call(["diskutil", "unmount", target])
                try:
                    subprocess.check_call(["diskutil", "eject", target])
                except subprocess.CalledProcessError:
                    pass
            else:
                target = self.device or device_node
                if not target:
                    subprocess.check_call(["umount", mount_point])
                else:
                    self._linux_unmount(target)
        except Exception:
            self.allow_media()
            raise
        with self.lock:
            self.mount_point = None
            self.volume_name = None
            self.device_node = None
            self.videos = {}
            self.last_error = None
            self.media_blocked = False
            self.hold_unmounted = True
            self.suspended = False
        return {"unmounted": True, "volumeName": volume_name}

    def _refresh_state_only(self) -> None:
        alive = {}
        for video_id, video in self.videos.items():
            if os.path.exists(video["path"]):
                alive[video_id] = video
        if len(alive) != len(self.videos) and self.mount_point:
            self.videos = self._scan(self.mount_point)
        else:
            self.videos = alive

    def _scan(self, mount_point: str) -> Dict[str, Dict[str, Any]]:
        found: Dict[str, Dict[str, Any]] = {}
        for root, dirs, files in os.walk(mount_point):
            dirs[:] = [
                name
                for name in dirs
                if not is_hidden(name) and name.lower() not in SKIP_DIR_NAMES
            ]
            for name in files:
                if is_hidden(name):
                    continue
                extension = os.path.splitext(name)[1].lower()
                if extension not in VIDEO_EXTENSIONS:
                    continue
                path = os.path.join(root, name)
                relative = os.path.relpath(path, mount_point).replace("\\", "/")
                probe = probe_video(path)
                video_id = video_id_for(relative)
                found[video_id] = {
                    "id": video_id,
                    "name": name,
                    "relativePath": relative,
                    "path": path,
                    "format": extension.lstrip("."),
                    "size": file_size(path),
                    "lengthMs": probe.get("lengthMs"),
                    "speechLanguages": probe.get("speechLanguages") or [],
                    "captionLanguages": probe.get("captionLanguages") or [],
                }
        return found

    def _find_mount(self) -> Optional[Tuple[str, str, Optional[str]]]:
        if self.forced_mount:
            if os.path.isdir(self.forced_mount):
                return self.forced_mount, os.path.basename(self.forced_mount.rstrip("/")), self.device
            return None
        if self.device:
            return self._find_linux_device_mount(self.device)
        system = platform.system()
        if system == "Darwin":
            return self._find_darwin_mount()
        return self._find_linux_mount()

    def _find_darwin_mount(self) -> Optional[Tuple[str, str, Optional[str]]]:
        volumes = "/Volumes"
        if not os.path.isdir(volumes):
            return None
        for name in sorted(os.listdir(volumes)):
            path = os.path.join(volumes, name)
            if not os.path.isdir(path) or name in {"Macintosh HD", "Recovery"}:
                continue
            info = self._diskutil_info(path)
            if not info:
                continue
            protocol = info.get("Protocol", "")
            removable = info.get("Removable Media", "")
            location = info.get("Device Location", "")
            if protocol != "USB" and "Removable" not in removable and location != "External":
                continue
            if info.get("Device Location") == "Internal":
                continue
            if "disk image" in info.get("Protocol", "").lower():
                continue
            node = info.get("Device Node")
            return path, info.get("Volume Name") or name, node
        return None

    def _diskutil_info(self, path: str) -> Dict[str, str]:
        try:
            output = subprocess.check_output(["diskutil", "info", path], text=True)
        except (subprocess.CalledProcessError, FileNotFoundError):
            return {}
        info = {}
        for line in output.splitlines():
            if ":" not in line:
                continue
            key, value = line.split(":", 1)
            info[key.strip()] = value.strip()
        if info.get("Protocol") == "Disk Image":
            return {}
        return info

    def _find_linux_mount(self) -> Optional[Tuple[str, str, Optional[str]]]:
        candidates = []
        user = os.environ.get("USER") or os.environ.get("LOGNAME") or ""
        for root in filter(None, [f"/media/{user}", "/media", f"/run/media/{user}", "/mnt"]):
            if not os.path.isdir(root):
                continue
            for name in sorted(os.listdir(root)):
                path = os.path.join(root, name)
                if os.path.ismount(path):
                    candidates.append(path)
        if os.path.ismount("/mnt/usb"):
            candidates.append("/mnt/usb")
        for path in candidates:
            return path, os.path.basename(path.rstrip("/")), self._linux_device_for(path)
        return None

    def _linux_device_for(self, mount_point: str) -> Optional[str]:
        try:
            with open("/proc/mounts", "r", encoding="utf-8") as handle:
                for line in handle:
                    parts = line.split()
                    if len(parts) >= 2 and self._decode_mount(parts[1]) == mount_point:
                        return parts[0]
        except OSError:
            return None
        return None

    def _decode_mount(self, value: str) -> str:
        return (
            value.replace("\\040", " ")
            .replace("\\011", "\t")
            .replace("\\012", "\n")
            .replace("\\134", "\\")
        )

    def _linux_mounts_for_device(self, device: str) -> List[str]:
        mounts: List[str] = []
        try:
            real_device = os.path.realpath(device)
        except OSError:
            real_device = device
        try:
            with open("/proc/mounts", "r", encoding="utf-8") as handle:
                for line in handle:
                    parts = line.split()
                    if len(parts) < 2:
                        continue
                    source = parts[0]
                    try:
                        source_real = os.path.realpath(source)
                    except OSError:
                        source_real = source
                    if source == device or source_real == real_device:
                        mounts.append(self._decode_mount(parts[1]))
        except OSError:
            return []
        return mounts

    def _find_linux_device_mount(self, device: str) -> Optional[Tuple[str, str, Optional[str]]]:
        if not os.path.exists(device):
            self.hold_unmounted = False
            return None
        mounts = self._linux_mounts_for_device(device)
        if mounts:
            self.hold_unmounted = False
        elif self.hold_unmounted:
            return None
        else:
            self._try_linux_mount(device)
            mounts = self._linux_mounts_for_device(device)
        if not mounts:
            return None
        preferred = [path for path in mounts if path.startswith("/media/")]
        mount_point = preferred[0] if preferred else mounts[0]
        volume_name = os.path.basename(mount_point.rstrip("/")) or device
        return mount_point, volume_name, device

    def _try_linux_mount(self, device: str) -> None:
        try:
            subprocess.check_call(
                ["udisksctl", "mount", "-b", device, "--no-user-interaction"],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
        except (subprocess.CalledProcessError, FileNotFoundError):
            pass

    def _linux_unmount(self, device: str) -> None:
        if self._linux_mounts_for_device(device):
            try:
                subprocess.check_call(["udisksctl", "unmount", "-b", device, "--no-user-interaction"])
            except (subprocess.CalledProcessError, FileNotFoundError):
                pass
        for mount_point in list(self._linux_mounts_for_device(device)):
            try:
                subprocess.check_call(["umount", mount_point])
            except subprocess.CalledProcessError:
                subprocess.check_call(["sudo", "-n", "umount", mount_point])
        remaining = self._linux_mounts_for_device(device)
        if remaining:
            raise RuntimeError(f"{device} is still mounted at {', '.join(remaining)}")

    def _usb_power_dir(self, device: Optional[str]) -> Optional[str]:
        if not device:
            return None
        name = os.path.basename(os.path.realpath(device))
        current = os.path.realpath(f"/sys/class/block/{name}")
        while current and current != "/":
            if os.path.exists(os.path.join(current, "idVendor")) and os.path.isdir(
                os.path.join(current, "power")
            ):
                return os.path.join(current, "power")
            parent = os.path.dirname(current)
            if parent == current:
                break
            current = parent
        return None

    def _write_sysfs(self, path: str, value: str) -> None:
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(value)

    def _read_sysfs(self, path: str) -> str:
        with open(path, "r", encoding="utf-8") as handle:
            return handle.read().strip()

    def _suspend_usb(self, device: Optional[str]) -> None:
        power_dir = self._usb_power_dir(device)
        if power_dir is None:
            raise RuntimeError(f"No USB power control for {device}")
        delay_ms = max(1000, self.idle_suspend_seconds * 1000)
        delay_path = os.path.join(power_dir, "autosuspend_delay_ms")
        if os.path.exists(delay_path):
            self._write_sysfs(delay_path, str(delay_ms))
        self._write_sysfs(os.path.join(power_dir, "control"), "auto")
        # Ask the kernel to suspend now that the idle timeout has already elapsed.
        if os.path.exists(delay_path):
            self._write_sysfs(delay_path, "0")

    def _resume_usb(self, device: Optional[str]) -> None:
        power_dir = self._usb_power_dir(device)
        if power_dir is None:
            return
        try:
            self._write_sysfs(os.path.join(power_dir, "control"), "on")
        except OSError:
            # File I/O also resumes an autosuspended USB device.
            return
        delay_path = os.path.join(power_dir, "autosuspend_delay_ms")
        if os.path.exists(delay_path):
            try:
                self._write_sysfs(delay_path, str(max(1000, self.idle_suspend_seconds * 1000)))
            except OSError:
                pass
        status_path = os.path.join(power_dir, "runtime_status")
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            try:
                status = self._read_sysfs(status_path)
            except OSError:
                return
            if status in {"active", "unsupported"}:
                return
            time.sleep(0.1)


class UpnpError(Exception):
    def __init__(self, code: int, description: str):
        super().__init__(description)
        self.code = code
        self.description = description


# Service descriptions: action -> [(argument, direction, related state variable)].
CONTENT_DIRECTORY_ACTIONS = {
    "GetSearchCapabilities": [("SearchCaps", "out", "SearchCapabilities")],
    "GetSortCapabilities": [("SortCaps", "out", "SortCapabilities")],
    "GetSystemUpdateID": [("Id", "out", "SystemUpdateID")],
    "Browse": [
        ("ObjectID", "in", "A_ARG_TYPE_ObjectID"),
        ("BrowseFlag", "in", "A_ARG_TYPE_BrowseFlag"),
        ("Filter", "in", "A_ARG_TYPE_Filter"),
        ("StartingIndex", "in", "A_ARG_TYPE_Index"),
        ("RequestedCount", "in", "A_ARG_TYPE_Count"),
        ("SortCriteria", "in", "A_ARG_TYPE_SortCriteria"),
        ("Result", "out", "A_ARG_TYPE_Result"),
        ("NumberReturned", "out", "A_ARG_TYPE_Count"),
        ("TotalMatches", "out", "A_ARG_TYPE_Count"),
        ("UpdateID", "out", "A_ARG_TYPE_UpdateID"),
    ],
    "X_GetFeatureList": [("FeatureList", "out", "A_ARG_TYPE_Featurelist")],
}
CONTENT_DIRECTORY_VARIABLES = {
    "SearchCapabilities": "string",
    "SortCapabilities": "string",
    "SystemUpdateID": "ui4",
    "A_ARG_TYPE_ObjectID": "string",
    "A_ARG_TYPE_BrowseFlag": "string",
    "A_ARG_TYPE_Filter": "string",
    "A_ARG_TYPE_Index": "ui4",
    "A_ARG_TYPE_Count": "ui4",
    "A_ARG_TYPE_SortCriteria": "string",
    "A_ARG_TYPE_Result": "string",
    "A_ARG_TYPE_UpdateID": "ui4",
    "A_ARG_TYPE_Featurelist": "string",
}
CONNECTION_MANAGER_ACTIONS = {
    "GetProtocolInfo": [
        ("Source", "out", "SourceProtocolInfo"),
        ("Sink", "out", "SinkProtocolInfo"),
    ],
    "GetCurrentConnectionIDs": [("ConnectionIDs", "out", "CurrentConnectionIDs")],
    "GetCurrentConnectionInfo": [
        ("ConnectionID", "in", "A_ARG_TYPE_ConnectionID"),
        ("RcsID", "out", "A_ARG_TYPE_RcsID"),
        ("AVTransportID", "out", "A_ARG_TYPE_AVTransportID"),
        ("ProtocolInfo", "out", "A_ARG_TYPE_ProtocolInfo"),
        ("PeerConnectionManager", "out", "A_ARG_TYPE_ConnectionManager"),
        ("PeerConnectionID", "out", "A_ARG_TYPE_ConnectionID"),
        ("Direction", "out", "A_ARG_TYPE_Direction"),
        ("Status", "out", "A_ARG_TYPE_ConnectionStatus"),
    ],
}
CONNECTION_MANAGER_VARIABLES = {
    "SourceProtocolInfo": "string",
    "SinkProtocolInfo": "string",
    "CurrentConnectionIDs": "string",
    "A_ARG_TYPE_ConnectionID": "i4",
    "A_ARG_TYPE_RcsID": "i4",
    "A_ARG_TYPE_AVTransportID": "i4",
    "A_ARG_TYPE_ProtocolInfo": "string",
    "A_ARG_TYPE_ConnectionManager": "string",
    "A_ARG_TYPE_Direction": "string",
    "A_ARG_TYPE_ConnectionStatus": "string",
}
VARIABLE_CHOICES = {
    "A_ARG_TYPE_BrowseFlag": ["BrowseMetadata", "BrowseDirectChildren"],
    "A_ARG_TYPE_Direction": ["Input", "Output"],
    "A_ARG_TYPE_ConnectionStatus": [
        "OK",
        "ContentFormatMismatch",
        "InsufficientBandwidth",
        "UnreliableChannel",
        "Unknown",
    ],
}
EVENTED_VARIABLES = {
    "SystemUpdateID",
    "SourceProtocolInfo",
    "SinkProtocolInfo",
    "CurrentConnectionIDs",
}


def service_description(actions: Dict[str, Any], variables: Dict[str, str]) -> str:
    parts = [
        '<?xml version="1.0" encoding="utf-8"?>',
        '<scpd xmlns="urn:schemas-upnp-org:service-1-0">',
        "<specVersion><major>1</major><minor>0</minor></specVersion><actionList>",
    ]
    for action, arguments in actions.items():
        parts.append(f"<action><name>{action}</name><argumentList>")
        for name, direction, variable in arguments:
            parts.append(
                f"<argument><name>{name}</name><direction>{direction}</direction>"
                f"<relatedStateVariable>{variable}</relatedStateVariable></argument>"
            )
        parts.append("</argumentList></action>")
    parts.append("</actionList><serviceStateTable>")
    for name, data_type in variables.items():
        evented = "yes" if name in EVENTED_VARIABLES else "no"
        parts.append(f'<stateVariable sendEvents="{evented}"><name>{name}</name><dataType>{data_type}</dataType>')
        choices = VARIABLE_CHOICES.get(name)
        if choices:
            values = "".join(f"<allowedValue>{choice}</allowedValue>" for choice in choices)
            parts.append(f"<allowedValueList>{values}</allowedValueList>")
        parts.append("</stateVariable>")
    parts.append("</serviceStateTable></scpd>")
    return "".join(parts)


def xml_text(value: Any) -> str:
    text = "".join(char for char in str(value) if char >= " " or char in "\t\n\r")
    return escape(text, {'"': "&quot;"})


def media_type(extension: str, samsung: bool = False) -> str:
    # Samsung TVs list Matroska files only under their own MIME name.
    if samsung and extension == "mkv":
        return "video/x-mkv"
    return MIME_TYPES.get("." + extension, "application/octet-stream")


def dlna_duration(length_ms: int) -> str:
    seconds, millis = divmod(int(length_ms), 1000)
    return f"{seconds // 3600}:{seconds % 3600 // 60:02d}:{seconds % 60:02d}.{millis:03d}"


class ContentTree:
    """The USB folder tree as UPnP objects. The root object ID is always "0"."""

    def __init__(self, videos: List[Dict[str, Any]], base_url: str, samsung: bool = False):
        self.base_url = base_url
        self.samsung = samsung
        self.folders: Dict[str, str] = {"0": ""}
        self.videos: Dict[str, Dict[str, Any]] = {}
        self.subfolders: Dict[str, List[str]] = {"": []}
        self.items: Dict[str, List[Dict[str, Any]]] = {"": []}
        for video in sorted(videos, key=lambda item: item["relativePath"].lower()):
            folder = ""
            for name in video["relativePath"].split("/")[:-1]:
                parent = folder
                folder = f"{parent}/{name}" if parent else name
                if folder not in self.subfolders:
                    self.subfolders[folder] = []
                    self.items[folder] = []
                    self.subfolders[parent].append(folder)
                    self.folders[self.folder_id(folder)] = folder
            self.items[folder].append(video)
            self.videos["v-" + video["id"]] = video
        # Changes whenever the library changes, so TVs know to reload it.
        self.update_id = zlib.crc32("".join(sorted(self.videos)).encode("utf-8"))

    @staticmethod
    def folder_id(folder: str) -> str:
        return "d-" + video_id_for(folder) if folder else "0"

    def browse(self, object_id: str, flag: str, start: int, count: int) -> Tuple[str, int, int]:
        if object_id not in self.folders and object_id not in self.videos:
            raise UpnpError(701, "No such object")
        if flag == "BrowseMetadata":
            if object_id in self.folders:
                entries = [self._container(self.folders[object_id])]
            else:
                entries = [self._item(self.videos[object_id])]
            return self._didl(entries), 1, 1
        if flag != "BrowseDirectChildren":
            raise UpnpError(402, "Invalid Args")
        if object_id not in self.folders:
            return self._didl([]), 0, 0
        folder = self.folders[object_id]
        children: List[Any] = [*self.subfolders[folder], *self.items[folder]]
        page = children[start : start + count] if count else children[start:]
        entries = [
            self._container(child) if isinstance(child, str) else self._item(child) for child in page
        ]
        return self._didl(entries), len(entries), len(children)

    def _container(self, folder: str) -> str:
        parent = self.folder_id(folder.rpartition("/")[0]) if folder else "-1"
        title = folder.rpartition("/")[2] or "videoipad streamer"
        children = len(self.subfolders[folder]) + len(self.items[folder])
        return (
            f'<container id="{self.folder_id(folder)}" parentID="{parent}" restricted="1" '
            f'searchable="0" childCount="{children}"><dc:title>{xml_text(title)}</dc:title>'
            "<upnp:class>object.container.storageFolder</upnp:class></container>"
        )

    def _item(self, video: Dict[str, Any]) -> str:
        parent = self.folder_id(video["relativePath"].rpartition("/")[0])
        extension = video["format"]
        attributes = f'protocolInfo="http-get:*:{media_type(extension, self.samsung)}:{DLNA_FEATURES}"'
        if video.get("size") is not None:
            attributes += f' size="{video["size"]}"'
        if video.get("lengthMs"):
            attributes += f' duration="{dlna_duration(video["lengthMs"])}"'
        url = xml_text(f"{self.base_url}/media/{video['id']}.{extension}")
        return (
            f'<item id="v-{video["id"]}" parentID="{parent}" restricted="1">'
            f"<dc:title>{xml_text(os.path.splitext(video['name'])[0])}</dc:title>"
            "<upnp:class>object.item.videoItem</upnp:class>"
            f"<res {attributes}>{url}</res></item>"
        )

    @staticmethod
    def _didl(entries: List[str]) -> str:
        return (
            '<DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" '
            'xmlns:dc="http://purl.org/dc/elements/1.1/" '
            'xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/">' + "".join(entries) + "</DIDL-Lite>"
        )


def parse_soap(body: bytes) -> Tuple[str, str, Dict[str, str]]:
    """Return the service type, action name, and arguments of a SOAP request."""
    try:
        envelope = ElementTree.fromstring(body)
    except ElementTree.ParseError:
        raise UpnpError(402, "Invalid Args")
    soap_body = envelope.find("{http://schemas.xmlsoap.org/soap/envelope/}Body")
    if soap_body is None or len(soap_body) == 0:
        raise UpnpError(401, "Invalid Action")
    service, _, action = soap_body[0].tag.lstrip("{").rpartition("}")
    return service, action, {child.tag.rpartition("}")[2]: child.text or "" for child in soap_body[0]}


def soap_envelope(content: str) -> bytes:
    return (
        '<?xml version="1.0" encoding="utf-8"?>\n'
        '<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" '
        's:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">'
        f"<s:Body>{content}</s:Body></s:Envelope>"
    ).encode("utf-8")


class Trace:
    """Full DLNA request log. Active while its file exists, so no restart is needed."""

    MAX_BYTES = 5 * 1024 * 1024

    def __init__(self, path: str):
        self.path = path
        self.lock = threading.Lock()

    def write(self, peer: str, title: str, content: Any = "") -> None:
        if isinstance(content, bytes):
            content = content.decode("utf-8", "replace")
        try:
            with self.lock:
                if not os.path.exists(self.path) or os.path.getsize(self.path) > self.MAX_BYTES:
                    return
                with open(self.path, "a", encoding="utf-8") as output:
                    output.write(f"=== {time.strftime('%H:%M:%S')} {peer} {title}\n{content.strip()}\n\n")
        except OSError:
            pass


TRACE = Trace(os.path.join(os.path.dirname(os.path.abspath(__file__)), "dlna_trace.log"))


class StreamerServer(ThreadingHTTPServer):
    def __init__(self, address, handler, library: UsbLibrary, device_uuid: str, port: int):
        super().__init__(address, handler)
        self.library = library
        self.device_uuid = device_uuid
        self.port = port
        self.lan_ip = lan_ip()
        self.clients = []
        self.clients_lock = threading.Lock()

    def register_client(self, connection) -> None:
        with self.clients_lock:
            self.clients.append(connection)

    def unregister_client(self, connection) -> None:
        with self.clients_lock:
            if connection in self.clients:
                self.clients.remove(connection)

    def close_stream_clients(self, keep=None) -> None:
        with self.clients_lock:
            clients = [connection for connection in self.clients if connection is not keep]
        for connection in clients:
            try:
                connection.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            try:
                connection.close()
            except OSError:
                pass

    def release_usb(self, keep=None) -> Dict[str, Any]:
        closed = self.library.release_media()
        try:
            self.close_stream_clients(keep=keep)
            time.sleep(0.2)
        finally:
            self.library.allow_media()
        return {"released": True, "closedHandles": closed}


class StreamerHandler(BaseHTTPRequestHandler):
    server: StreamerServer
    # TVs expect HTTP/1.1. Every response still closes its connection.
    protocol_version = "HTTP/1.1"

    def setup(self) -> None:
        super().setup()
        self.server.register_client(self.connection)

    def finish(self) -> None:
        try:
            super().finish()
        finally:
            self.server.unregister_client(self.connection)

    def log_message(self, format: str, *args) -> None:
        print("[%s] %s" % (self.log_date_time_string(), format % args))

    def version_string(self) -> str:
        return SERVER_ID

    def parse_request(self) -> bool:
        self.path = ""
        valid = super().parse_request()
        if valid:
            self._trace("request", f"{self.requestline}\n{self.headers}")
        return valid

    def _trace(self, title: str, content: Any) -> None:
        # The iPad API is left out, except for SOAP sent there by a TV with an old device.xml.
        headers = getattr(self, "headers", None)
        if not self.path.startswith("/api/") or (headers and headers.get("SOAPACTION")):
            TRACE.write(f"{self.client_address[0]}:{self.client_address[1]}", title, content)

    def end_headers(self) -> None:
        self.send_header("Connection", "close")
        self._trace("response", b"".join(getattr(self, "_headers_buffer", [])))
        super().end_headers()

    def do_SUBSCRIBE(self) -> None:
        # TVs subscribe before browsing. Accept it; they re-browse to see changes.
        self.send_response(200)
        self.send_header("SID", self.headers.get("SID") or f"uuid:{uuid.uuid4()}")
        self.send_header("TIMEOUT", "Second-1800")
        self.send_header("Content-Length", "0")
        self.end_headers()

    def do_UNSUBSCRIBE(self) -> None:
        self.send_response(200)
        self.send_header("Content-Length", "0")
        self.end_headers()

    def do_HEAD(self) -> None:
        self._dispatch(send_body=False)

    def do_GET(self) -> None:
        self._dispatch(send_body=True)

    def do_PUT(self) -> None:
        self._dispatch(send_body=True)

    def do_POST(self) -> None:
        self._dispatch(send_body=True)

    def _dispatch(self, send_body: bool) -> None:
        parsed = urlparse(self.path)
        path = unquote(parsed.path)
        try:
            if path in ("/", "/index.html"):
                self._send_html(self._status_page(), send_body)
            elif path == "/device.xml":
                self._send_bytes(self._device_xml().encode("utf-8"), "text/xml; charset=utf-8", send_body)
            elif path == "/dlna/ContentDirectory.xml":
                self._send_xml(
                    service_description(CONTENT_DIRECTORY_ACTIONS, CONTENT_DIRECTORY_VARIABLES), send_body
                )
            elif path == "/dlna/ConnectionManager.xml":
                self._send_xml(
                    service_description(CONNECTION_MANAGER_ACTIONS, CONNECTION_MANAGER_VARIABLES), send_body
                )
            elif path.startswith("/dlna/control/") and self.command == "POST":
                self._handle_soap()
            elif path == "/api/status":
                self._send_json(self._status_payload(), send_body)
            elif path == "/api/videos":
                self.server.library.wake_for_request()
                self._send_json({"videos": self.server.library.list_videos(self._base_url())}, send_body)
            elif path == "/api/release" and self.command == "POST":
                self._send_json(self.server.release_usb(keep=self.connection), send_body)
            elif path == "/api/unmount" and self.command == "POST":
                self.server.library.release_media()
                try:
                    self.server.close_stream_clients(keep=self.connection)
                    payload = self.server.library.unmount()
                except Exception:
                    self.server.library.allow_media()
                    raise
                self._send_json(payload, send_body)
            elif path.startswith("/api/videos/") and path.endswith("/state"):
                video_id = path[len("/api/videos/") : -len("/state")]
                self._handle_state(video_id, send_body)
            elif path.startswith("/api/videos/"):
                video_id = path[len("/api/videos/") :]
                self._handle_video_info(video_id, send_body)
            elif path.startswith("/media/"):
                # TVs get URLs with a file extension, the iPad app without one.
                video_id = path[len("/media/") :].partition(".")[0]
                self._handle_media(video_id, send_body)
            else:
                self._send_json({"error": "Not found"}, send_body, status=404)
        except (BrokenPipeError, ConnectionResetError, ConnectionAbortedError):
            return
        except RuntimeError as error:
            self._send_json({"error": str(error)}, send_body, status=409)
        except subprocess.CalledProcessError as error:
            self._send_json({"error": f"Unmount failed: {error}"}, send_body, status=500)
        except Exception as error:
            try:
                self._send_json({"error": str(error)}, send_body, status=500)
            except (BrokenPipeError, ConnectionResetError, ConnectionAbortedError):
                return

    def _handle_state(self, video_id: str, send_body: bool) -> None:
        self.server.library.wake_for_request()
        video = self.server.library.get_video(video_id)
        if video is None:
            self._send_json({"error": "Unknown video"}, send_body, status=404)
            return
        if self.command in ("PUT", "POST"):
            payload = self._read_json()
            state = self.server.library.update_state(video_id, payload)
            self._send_json(state, send_body)
            return
        self._send_json(read_state(video["path"]), send_body)

    def _handle_video_info(self, video_id: str, send_body: bool) -> None:
        videos = {item["id"]: item for item in self.server.library.list_videos(self._base_url())}
        video = videos.get(video_id)
        if video is None:
            self._send_json({"error": "Unknown video"}, send_body, status=404)
            return
        self._send_json(video, send_body)

    def _handle_media(self, video_id: str, send_body: bool) -> None:
        self.server.library.wake_for_request()
        video = self.server.library.get_video(video_id)
        if video is None or not os.path.exists(video["path"]):
            self._send_json({"error": "Unknown video"}, send_body=True, status=404)
            return
        if self.server.library.media_blocked:
            self._send_json({"error": "USB media is released for unmount."}, send_body=True, status=409)
            return
        self._send_file(video["path"], media_type(video["format"], self._is_samsung()), send_body)

    def _is_samsung(self) -> bool:
        agent = " ".join(
            self.headers.get(name) or "" for name in ("User-Agent", "X-AV-Client-Info")
        ).lower()
        return "samsung" in agent or "sec_hhp" in agent

    def _handle_soap(self) -> None:
        try:
            service, action, arguments = parse_soap(self._read_body())
            if service == CONTENT_DIRECTORY:
                values = self._content_directory(action, arguments)
            elif service == CONNECTION_MANAGER:
                values = self._connection_manager(action)
            else:
                raise UpnpError(401, "Invalid Action")
        except UpnpError as error:
            fault = (
                "<s:Fault><faultcode>s:Client</faultcode><faultstring>UPnPError</faultstring><detail>"
                f'<UPnPError xmlns="urn:schemas-upnp-org:control-1-0"><errorCode>{error.code}</errorCode>'
                f"<errorDescription>{error.description}</errorDescription></UPnPError></detail></s:Fault>"
            )
            self._send_bytes(soap_envelope(fault), 'text/xml; charset="utf-8"', True, status=500)
            return
        body = "".join(f"<{name}>{xml_text(value)}</{name}>" for name, value in values.items())
        response = f'<u:{action}Response xmlns:u="{service}">{body}</u:{action}Response>'
        self._send_bytes(soap_envelope(response), 'text/xml; charset="utf-8"', True)

    def _content_directory(self, action: str, arguments: Dict[str, str]) -> Dict[str, Any]:
        if action == "GetSearchCapabilities":
            return {"SearchCaps": ""}
        if action == "GetSortCapabilities":
            return {"SortCaps": ""}
        if action == "X_GetFeatureList":
            # Samsung asks which container holds videos.
            return {
                "FeatureList": '<Features xmlns="urn:schemas-upnp-org:av:avs">'
                '<Feature name="samsung.com_BASICVIEW" version="1">'
                '<container id="0" type="object.item.videoItem"/></Feature></Features>'
            }
        tree = ContentTree(self.server.library.cached_videos(), self._base_url(), self._is_samsung())
        if action == "GetSystemUpdateID":
            return {"Id": tree.update_id}
        if action != "Browse":
            raise UpnpError(401, "Invalid Action")
        try:
            start = max(0, int(arguments.get("StartingIndex") or 0))
            count = max(0, int(arguments.get("RequestedCount") or 0))
        except ValueError:
            raise UpnpError(402, "Invalid Args")
        result, returned, total = tree.browse(
            arguments.get("ObjectID", ""), arguments.get("BrowseFlag", ""), start, count
        )
        return {
            "Result": result,
            "NumberReturned": returned,
            "TotalMatches": total,
            "UpdateID": tree.update_id,
        }

    def _connection_manager(self, action: str) -> Dict[str, Any]:
        if action == "GetProtocolInfo":
            types = sorted({*MIME_TYPES.values(), "video/x-mkv"})
            return {"Source": ",".join(f"http-get:*:{name}:*" for name in types), "Sink": ""}
        if action == "GetCurrentConnectionIDs":
            return {"ConnectionIDs": "0"}
        if action == "GetCurrentConnectionInfo":
            return {
                "RcsID": -1,
                "AVTransportID": -1,
                "ProtocolInfo": "",
                "PeerConnectionManager": "",
                "PeerConnectionID": -1,
                "Direction": "Output",
                "Status": "OK",
            }
        raise UpnpError(401, "Invalid Action")

    def _status_payload(self) -> Dict[str, Any]:
        payload = self.server.library.status()
        payload.update(
            {
                "name": "videoipad streamer",
                "hostname": socket.gethostname(),
                "uuid": self.server.device_uuid,
                "baseUrl": self._base_url(),
                "httpPort": self.server.port,
            }
        )
        return payload

    def _base_url(self) -> str:
        host = self.headers.get("Host")
        if host:
            return f"http://{host}"
        return f"http://{self.server.lan_ip}:{self.server.port}"

    def _device_xml(self) -> str:
        base = self._base_url()
        friendly = escape("videoipad streamer")
        uuid_value = escape(self.server.device_uuid)
        return f"""<?xml version="1.0"?>
<root xmlns="urn:schemas-upnp-org:device-1-0" xmlns:dlna="urn:schemas-dlna-org:device-1-0">
  <specVersion><major>1</major><minor>0</minor></specVersion>
  <device>
    <dlna:X_DLNADOC>DMS-1.50</dlna:X_DLNADOC>
    <deviceType>urn:schemas-upnp-org:device:MediaServer:1</deviceType>
    <friendlyName>{friendly}</friendlyName>
    <manufacturer>videoipad</manufacturer>
    <modelName>USB HTTP streamer</modelName>
    <modelNumber>1</modelNumber>
    <UDN>uuid:{uuid_value}</UDN>
    <presentationURL>{escape(base)}/</presentationURL>
    <serviceList>
      <service>
        <serviceType>urn:schemas-upnp-org:service:ContentDirectory:1</serviceType>
        <serviceId>urn:upnp-org:serviceId:ContentDirectory</serviceId>
        <controlURL>/dlna/control/ContentDirectory</controlURL>
        <eventSubURL>/dlna/event/ContentDirectory</eventSubURL>
        <SCPDURL>/dlna/ContentDirectory.xml</SCPDURL>
      </service>
      <service>
        <serviceType>urn:schemas-upnp-org:service:ConnectionManager:1</serviceType>
        <serviceId>urn:upnp-org:serviceId:ConnectionManager</serviceId>
        <controlURL>/dlna/control/ConnectionManager</controlURL>
        <eventSubURL>/dlna/event/ConnectionManager</eventSubURL>
        <SCPDURL>/dlna/ConnectionManager.xml</SCPDURL>
      </service>
    </serviceList>
  </device>
</root>
"""

    def _status_page(self) -> str:
        status = self._status_payload()
        videos = self.server.library.list_videos(self._base_url())
        rows = "".join(
            f"<li>{escape(item['name'])} · {escape(item['format'])} · {item['lengthMs'] or '?'} ms · "
            f"<a href='{escape(item['url'])}'>stream</a></li>"
            for item in videos
        ) or "<li>No videos. Waiting for a USB drive.</li>"
        if status.get("suspended"):
            mounted = "suspended"
        elif status["mounted"]:
            mounted = "mounted"
        else:
            mounted = "waiting for USB"
        return f"""<!doctype html>
<html><head><meta charset="utf-8"><title>videoipad streamer</title></head>
<body>
<h1>videoipad streamer</h1>
<p>Status: {mounted} {escape(str(status.get("volumeName") or ""))}</p>
<p><a href="/api/status">/api/status</a> · <a href="/api/videos">/api/videos</a> · <a href="/device.xml">/device.xml</a></p>
<ul>{rows}</ul>
</body></html>
"""

    def _read_body(self) -> bytes:
        encoding = (self.headers.get("Transfer-Encoding") or "").lower()
        if "chunked" in encoding:
            body = read_chunked_body(self.rfile)
        else:
            length = int(self.headers.get("Content-Length") or 0)
            body = self.rfile.read(length) if length else b""
        self._trace("request body", body)
        return body

    def _read_json(self) -> Dict[str, Any]:
        raw = self._read_body() or b"{}"
        payload = json.loads(raw.decode("utf-8"))
        if not isinstance(payload, dict):
            raise ValueError("JSON object required")
        return payload

    def _send_json(self, payload: Any, send_body: bool, status: int = 200) -> None:
        data = json.dumps(payload, indent=2).encode("utf-8")
        self._send_bytes(data, "application/json; charset=utf-8", send_body, status)

    def _send_xml(self, xml: str, send_body: bool) -> None:
        self._send_bytes(xml.encode("utf-8"), 'text/xml; charset="utf-8"', send_body)

    def _send_html(self, html: str, send_body: bool) -> None:
        self._send_bytes(html.encode("utf-8"), "text/html; charset=utf-8", send_body)

    def _send_bytes(self, data: bytes, content_type: str, send_body: bool, status: int = 200) -> None:
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Access-Control-Allow-Origin", "*")
        self.end_headers()
        if send_body and self.command != "HEAD":
            self._trace("response body", data)
            self.wfile.write(data)

    def _send_file(self, path: str, content_type: str, send_body: bool) -> None:
        size = os.path.getsize(path)
        start = 0
        end = size - 1
        status = 200
        range_header = self.headers.get("Range")
        if range_header and range_header.startswith("bytes=") and size > 0:
            spec = range_header.split("=", 1)[1].split(",")[0].strip()
            left, _, right = spec.partition("-")
            if left:
                start = int(left)
                end = int(right) if right else size - 1
            elif right:
                suffix = int(right)
                start = max(size - suffix, 0)
                end = size - 1
            if start >= size or start < 0 or end < start:
                self.send_response(416)
                self.send_header("Content-Range", f"bytes */{size}")
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            end = min(end, size - 1)
            status = 206
        length = 0 if size == 0 else end - start + 1
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("transferMode.dlna.org", "Streaming")
        self.send_header("contentFeatures.dlna.org", DLNA_FEATURES)
        self.send_header("Content-Length", str(length))
        self.send_header("Access-Control-Allow-Origin", "*")
        if status == 206:
            self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
        self.end_headers()
        if not send_body or self.command == "HEAD" or length == 0:
            return
        handle = open(path, "rb")
        self.server.library.register_media(handle)
        try:
            handle.seek(start)
            remaining = length
            while remaining > 0:
                chunk = handle.read(min(1024 * 1024, remaining))
                if not chunk:
                    break
                self.wfile.write(chunk)
                remaining -= len(chunk)
        finally:
            self.server.library.unregister_media(handle)
            try:
                handle.close()
            except OSError:
                pass


class SsdpAdvertiser(threading.Thread):
    def __init__(self, http_port: int, device_uuid: str):
        super().__init__(daemon=True)
        self.http_port = http_port
        self.device_uuid = device_uuid
        self.stop_event = threading.Event()
        self.sock: Optional[socket.socket] = None

    def run(self) -> None:
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM, socket.IPPROTO_UDP)
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        try:
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEPORT, 1)
        except (AttributeError, OSError):
            pass
        sock.bind(("", SSDP_PORT))
        membership = socket.inet_aton(SSDP_ADDR) + socket.inet_aton("0.0.0.0")
        sock.setsockopt(socket.IPPROTO_IP, socket.IP_ADD_MEMBERSHIP, membership)
        sock.settimeout(1.0)
        self.sock = sock
        last_notify = 0.0
        # Makes TVs drop a description cached from an earlier run.
        self._notify_byebye()
        self.stop_event.wait(1.0)
        while not self.stop_event.is_set():
            now = time.time()
            if now - last_notify >= 30:
                self._notify_alive()
                last_notify = now
            try:
                data, addr = sock.recvfrom(65535)
            except socket.timeout:
                continue
            except OSError:
                break
            text = data.decode("utf-8", "replace")
            if not text.upper().startswith("M-SEARCH"):
                continue
            headers = {}
            for line in text.splitlines():
                if ":" in line:
                    key, value = line.split(":", 1)
                    headers[key.strip().lower()] = value.strip()
            target = headers.get("st", "ssdp:all")
            answered = self._matches(target)
            TRACE.write(addr[0], f"discovery ({'answered' if answered else 'ignored'})", text)
            if answered:
                self._reply(addr, target)

    def stop(self) -> None:
        self.stop_event.set()
        try:
            self._notify_byebye()
        except OSError:
            pass
        if self.sock is not None:
            self.sock.close()

    def _matches(self, target: str) -> bool:
        wanted = {
            "ssdp:all",
            "upnp:rootdevice",
            f"uuid:{self.device_uuid}",
            "urn:schemas-upnp-org:device:MediaServer:1",
            CONTENT_DIRECTORY,
            CONNECTION_MANAGER,
        }
        return target in wanted

    def _location(self) -> str:
        return f"http://{lan_ip()}:{self.http_port}/device.xml"

    def _usn(self, target: str) -> str:
        if target == "upnp:rootdevice":
            return f"uuid:{self.device_uuid}::upnp:rootdevice"
        if target.startswith("uuid:"):
            return f"uuid:{self.device_uuid}"
        return f"uuid:{self.device_uuid}::{target}"

    def _reply(self, addr, target: str) -> None:
        st = target if target != "ssdp:all" else "urn:schemas-upnp-org:device:MediaServer:1"
        message = (
            "HTTP/1.1 200 OK\r\n"
            "CACHE-CONTROL: max-age=1800\r\n"
            "EXT:\r\n"
            f"LOCATION: {self._location()}\r\n"
            f"SERVER: {SERVER_ID}\r\n"
            f"ST: {st}\r\n"
            f"USN: {self._usn(st)}\r\n"
            "\r\n"
        )
        if self.sock is not None:
            self.sock.sendto(message.encode("utf-8"), addr)
            if target == "ssdp:all":
                for extra in (
                    "upnp:rootdevice",
                    f"uuid:{self.device_uuid}",
                    CONTENT_DIRECTORY,
                    CONNECTION_MANAGER,
                ):
                    extra_message = message.replace(f"ST: {st}", f"ST: {extra}").replace(
                        f"USN: {self._usn(st)}", f"USN: {self._usn(extra)}"
                    )
                    self.sock.sendto(extra_message.encode("utf-8"), addr)

    def _notify(self, nts: str) -> None:
        targets = [
            "upnp:rootdevice",
            f"uuid:{self.device_uuid}",
            "urn:schemas-upnp-org:device:MediaServer:1",
            CONTENT_DIRECTORY,
            CONNECTION_MANAGER,
        ]
        sender = socket.socket(socket.AF_INET, socket.SOCK_DGRAM, socket.IPPROTO_UDP)
        sender.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_TTL, 4)
        try:
            for target in targets:
                message = (
                    "NOTIFY * HTTP/1.1\r\n"
                    f"HOST: {SSDP_ADDR}:{SSDP_PORT}\r\n"
                    "CACHE-CONTROL: max-age=1800\r\n"
                    f"LOCATION: {self._location()}\r\n"
                    f"NT: {target}\r\n"
                    f"NTS: {nts}\r\n"
                    f"SERVER: {SERVER_ID}\r\n"
                    f"USN: {self._usn(target)}\r\n"
                    "\r\n"
                )
                sender.sendto(message.encode("utf-8"), (SSDP_ADDR, SSDP_PORT))
        finally:
            sender.close()

    def _notify_alive(self) -> None:
        self._notify("ssdp:alive")

    def _notify_byebye(self) -> None:
        self._notify("ssdp:byebye")


def watch_library(library: UsbLibrary, stop_event: threading.Event) -> None:
    while not stop_event.is_set():
        try:
            library.refresh()
            library.maybe_suspend()
            library.last_error = None
        except Exception as error:
            library.last_error = str(error)
        stop_event.wait(2.0)


def main() -> None:
    parser = argparse.ArgumentParser(description="USB HTTP video streamer with DLNA discovery")
    parser.add_argument("--host", default="0.0.0.0")
    parser.add_argument("--port", type=int, default=DEFAULT_PORT)
    parser.add_argument("--mount", help="Use this mount point instead of waiting for USB")
    parser.add_argument("--device", help="Wait for this Linux block device, for example /dev/sdb1")
    parser.add_argument(
        "--idle-suspend-seconds",
        type=int,
        default=DEFAULT_IDLE_SUSPEND_SECONDS,
        help="Suspend the video USB drive after this many idle seconds. 0 disables suspend.",
    )
    args = parser.parse_args()
    # Under systemd stdout is a pipe; write each line to the journal at once.
    sys.stdout.reconfigure(line_buffering=True)

    script_dir = os.path.dirname(os.path.abspath(__file__))
    device_uuid = load_or_create_uuid(os.path.join(script_dir, ".streamer_uuid"))
    library = UsbLibrary(
        forced_mount=args.mount,
        device=args.device,
        idle_suspend_seconds=args.idle_suspend_seconds,
    )
    library.refresh()

    stop_event = threading.Event()
    watcher = threading.Thread(target=watch_library, args=(library, stop_event), daemon=True)
    watcher.start()

    advertiser = SsdpAdvertiser(args.port, device_uuid)
    advertiser.start()

    httpd = StreamerServer((args.host, args.port), StreamerHandler, library, device_uuid, args.port)
    print(f"videoipad streamer on http://{lan_ip()}:{args.port}/")
    if library.mount_point:
        print(f"USB mounted at {library.mount_point}")
    elif args.device:
        print(f"Waiting for {args.device} to be mounted...")
    else:
        print("Waiting for a USB drive...")

    def handle_sigterm(signum, frame):
        # systemd stops the service with SIGTERM; leave through the normal shutdown.
        raise KeyboardInterrupt

    signal.signal(signal.SIGTERM, handle_sigterm)
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        print("\nStopping")
    finally:
        stop_event.set()
        advertiser.stop()
        httpd.server_close()


if __name__ == "__main__":
    main()
