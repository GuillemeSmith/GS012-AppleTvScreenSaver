"""Lightweight LAN-only media server for Apple TV (Google Drive Cloud, Web UI, WebDAV, M3U)."""

from __future__ import annotations

import argparse
import base64
import copy
from email.utils import formatdate
import hashlib
import hmac
from http import HTTPStatus
from http.cookies import SimpleCookie
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import ipaddress
import json
import mimetypes
import os
from pathlib import Path
import secrets
import signal
import socket
import sys
import threading
import time
from typing import Any
import urllib.parse
import xml.sax.saxutils as xmlutils

from qrcode_svg import generate_qr_svg
from storage import GoogleDriveStorageBackend, parse_range_header

BASE_DIR = Path(__file__).resolve().parent
STATIC_DIR = BASE_DIR / "static"

MAX_PIN_FAILURES = 5
PIN_WINDOW_SEC = 60.0
SESSION_TTL_SEC = 30 * 24 * 3600
MAX_UPLOAD_BYTES = 10 * 1024 * 1024 * 1024  # 10 GiB


def clean_ip_string(ip_str: str) -> str:
    ip = (ip_str or "").strip()
    if "%" in ip:
        ip = ip.split("%", 1)[0]
    if ip.lower().startswith("::ffff:"):
        ip = ip[7:]
    return ip


def is_local_network_ip(ip_str: str) -> bool:
    """Allow only loopback, private LAN (RFC1918/RFC4193/Docker), or link-local addresses."""
    try:
        addr = ipaddress.ip_address(clean_ip_string(ip_str))
    except ValueError:
        return False
    return bool(addr.is_private or addr.is_loopback or addr.is_link_local)


_LAN_IP_LOCK = threading.Lock()
_LAN_IP_CACHE: tuple[str, float] = ("", 0.0)


def detect_lan_ip() -> str:
    """Best-effort detection of the host's primary Wi-Fi / LAN IPv4 address (cached 60s)."""
    global _LAN_IP_CACHE
    now = time.monotonic()
    with _LAN_IP_LOCK:
        cached_ip, cached_ts = _LAN_IP_CACHE
        if cached_ip and now - cached_ts < 60.0:
            return cached_ip

    detected = "127.0.0.1"
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
            s.settimeout(0.5)
            s.connect(("192.0.2.1", 80))
            ip = s.getsockname()[0]
            if ip and not ip.startswith("127."):
                detected = ip
    except OSError:
        pass
    if detected == "127.0.0.1":
        try:
            hostname = socket.gethostname()
            for info in socket.getaddrinfo(hostname, None, socket.AF_INET):
                ip = info[4][0]
                if ip and not ip.startswith("127."):
                    detected = ip
                    break
        except OSError:
            pass

    with _LAN_IP_LOCK:
        _LAN_IP_CACHE = (detected, time.monotonic())
    return detected


def hash_pin(pin: str, salt: str) -> str:
    return hashlib.sha256(f"{salt}:{pin}".encode("utf-8")).hexdigest()


class ConfigManager:
    """Thread-safe persistent JSON configuration manager."""

    def __init__(self, data_dir: Path, initial_pin_override: str | None = None) -> None:
        self.data_dir = Path(data_dir)
        self.data_dir.mkdir(parents=True, exist_ok=True)
        self.config_path = self.data_dir / "config.json"
        self._lock = threading.RLock()
        self._config = self._load_or_init(initial_pin_override)

    def _load_or_init(self, initial_pin_override: str | None) -> dict[str, Any]:
        medias_dir = self.data_dir / "medias"
        if medias_dir.is_dir():
            try:
                medias_dir.rmdir()
            except OSError:
                pass
        if self.config_path.exists():
            try:
                with open(self.config_path, "r", encoding="utf-8") as fp:
                    cfg = json.load(fp)
                if isinstance(cfg, dict):
                    cfg["storage_mode"] = "gdrive"
                    cfg.pop("local_dir", None)
                    cfg.setdefault("port", 8090)
                    cfg.setdefault("require_pin_for_read", False)
                    cfg.setdefault(
                        "slideshow",
                        {
                            "photo_duration_sec": 5,
                            "shuffle": True,
                            "mute_videos": False,
                            "show_clock": True,
                            "show_qr_on_tv": False,
                            "layout_mode": "mosaic",
                        },
                    )
                    if isinstance(cfg.get("slideshow"), dict):
                        cfg["slideshow"].setdefault("layout_mode", "mosaic")
                    cfg.setdefault(
                        "gdrive",
                        {
                            "client_id": "",
                            "client_secret": "",
                            "folder_name": "AppleTV-Souvenirs",
                        },
                    )
                    if not cfg.get("session_secret"):
                        cfg["session_secret"] = secrets.token_hex(32)
                    if not cfg.get("pin_hash") or not cfg.get("pin_salt"):
                        pin = initial_pin_override or "1234"
                        salt = secrets.token_hex(16)
                        cfg["pin_salt"] = salt
                        cfg["pin_hash"] = hash_pin(pin, salt)
                        cfg["pin_is_default"] = pin == "1234"
                    self._write_atomic(cfg)
                    return cfg
            except Exception:
                pass

        pin = initial_pin_override or "1234"
        salt = secrets.token_hex(16)
        cfg: dict[str, Any] = {
            "storage_mode": "gdrive",
            "port": 8090,
            "require_pin_for_read": False,
            "pin_salt": salt,
            "pin_hash": hash_pin(pin, salt),
            "pin_is_default": pin == "1234",
            "session_secret": secrets.token_hex(32),
            "slideshow": {
                "photo_duration_sec": 5,
                "shuffle": True,
                "mute_videos": False,
                "show_clock": True,
                "show_qr_on_tv": False,
                "layout_mode": "mosaic",
            },
            "gdrive": {
                "client_id": "",
                "client_secret": "",
                "folder_name": "AppleTV-Souvenirs",
            },
        }
        self._write_atomic(cfg)
        return cfg

    def _write_atomic(self, cfg: dict[str, Any]) -> None:
        tmp = self.config_path.with_suffix(".json.tmp")
        with open(tmp, "w", encoding="utf-8") as fp:
            json.dump(cfg, fp, indent=2, ensure_ascii=False)
            fp.flush()
        os.replace(tmp, self.config_path)

    def get(self) -> dict[str, Any]:
        with self._lock:
            return copy.deepcopy(self._config)

    def get_readonly(self) -> dict[str, Any]:
        with self._lock:
            return self._config

    def save(self, new_cfg: dict[str, Any]) -> None:
        with self._lock:
            self._config = copy.deepcopy(new_cfg)
            self._write_atomic(self._config)


class PinAuthManager:
    """PIN verification, HMAC session cookies, and per-IP brute-force rate limiting."""

    COOKIE_NAME = "atv_session"

    def __init__(self, config_mgr: ConfigManager) -> None:
        self._cfg = config_mgr
        self._fail_lock = threading.Lock()
        self._failures: dict[str, list[float]] = {}

    def is_rate_limited(self, ip: str) -> bool:
        now = time.monotonic()
        key = clean_ip_string(ip)
        with self._fail_lock:
            timestamps = [t for t in self._failures.get(key, []) if now - t < PIN_WINDOW_SEC]
            if timestamps:
                self._failures[key] = timestamps
            else:
                self._failures.pop(key, None)
            return len(timestamps) >= MAX_PIN_FAILURES

    def record_failure(self, ip: str) -> None:
        now = time.monotonic()
        key = clean_ip_string(ip)
        with self._fail_lock:
            timestamps = [t for t in self._failures.get(key, []) if now - t < PIN_WINDOW_SEC]
            timestamps.append(now)
            self._failures[key] = timestamps

    def clear_failures(self, ip: str) -> None:
        key = clean_ip_string(ip)
        with self._fail_lock:
            self._failures.pop(key, None)

    def verify_pin(self, pin: str) -> bool:
        cfg = self._cfg.get_readonly()
        candidate = hash_pin(pin or "", cfg["pin_salt"])
        return hmac.compare_digest(candidate, cfg["pin_hash"])

    def change_pin(self, new_pin: str) -> None:
        cfg = self._cfg.get()
        salt = secrets.token_hex(16)
        cfg["pin_salt"] = salt
        cfg["pin_hash"] = hash_pin(new_pin, salt)
        cfg["pin_is_default"] = False
        cfg["session_secret"] = secrets.token_hex(32)
        self._cfg.save(cfg)

    def create_session_token(self) -> str:
        cfg = self._cfg.get_readonly()
        exp = int(time.time()) + SESSION_TTL_SEC
        secret = cfg["session_secret"].encode("utf-8")
        sig = hmac.new(secret, str(exp).encode("ascii"), hashlib.sha256).hexdigest()
        return f"{exp}.{sig}"

    def verify_session_token(self, token: str | None) -> bool:
        if not token or "." not in token:
            return False
        exp_str, sig = token.split(".", 1)
        try:
            exp = int(exp_str)
        except ValueError:
            return False
        if exp < int(time.time()):
            return False
        cfg = self._cfg.get_readonly()
        secret = cfg["session_secret"].encode("utf-8")
        expected = hmac.new(secret, exp_str.encode("ascii"), hashlib.sha256).hexdigest()
        return hmac.compare_digest(sig, expected)

    def is_request_authenticated(self, headers: Any, client_ip: str, allow_basic: bool = False) -> bool:
        cookie_hdr = headers.get("Cookie")
        if cookie_hdr:
            cookie = SimpleCookie()
            try:
                cookie.load(cookie_hdr)
                morsel = cookie.get(self.COOKIE_NAME)
                if morsel and self.verify_session_token(morsel.value):
                    return True
            except Exception:
                pass

        if allow_basic:
            auth_hdr = headers.get("Authorization") or ""
            if auth_hdr.lower().startswith("basic "):
                if self.is_rate_limited(client_ip):
                    return False
                try:
                    raw = base64.b64decode(auth_hdr[6:].strip()).decode("utf-8", errors="replace")
                    _, password = raw.split(":", 1) if ":" in raw else ("", raw)
                    if self.verify_pin(password):
                        self.clear_failures(client_ip)
                        return True
                    self.record_failure(client_ip)
                except Exception:
                    pass
        return False


class AppContext:
    """Shared application state across HTTP handler threads."""

    def __init__(self, config_mgr: ConfigManager, port: int) -> None:
        self.config_mgr = config_mgr
        self.port = port
        self.auth = PinAuthManager(config_mgr)
        self.gdrive_backend = GoogleDriveStorageBackend(
            config_mgr.get,
            config_mgr.save,
            config_readonly_getter=config_mgr.get_readonly,
        )

    def active_backend(self) -> GoogleDriveStorageBackend:
        return self.gdrive_backend


class MediaHTTPServer(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True

    def __init__(self, server_address: tuple[str, int], RequestHandlerClass: Any, ctx: AppContext) -> None:
        self.ctx = ctx
        super().__init__(server_address, RequestHandlerClass)


class LANOnlyMediaHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    disable_nagle_algorithm = True
    timeout = 30
    server: MediaHTTPServer

    def log_message(self, format: str, *args: Any) -> None:
        # Suppress routine 200 polling/thumbnail/static logs to keep Raspberry Pi CPU/log I/O near zero
        if len(args) >= 2 and str(args[1]) in ("200", "304"):
            req = str(args[0])
            if req.startswith(("GET /api/status", "GET /api/media", "GET /api/thumb/", "GET /static/")):
                return
        sys.stderr.write(f"[{self.client_address[0]}] {format % args}\n")

    def _ctx(self) -> AppContext:
        return self.server.ctx

    def _enforce_lan(self) -> bool:
        client_ip = self.client_address[0]
        if not is_local_network_ip(client_ip):
            self._send_json(
                HTTPStatus.FORBIDDEN,
                {"error": "Accès refusé : serveur réservé uniquement au réseau Wi-Fi local."},
            )
            return False
        return True

    def _read_json_body(self, max_bytes: int = 1024 * 1024) -> dict[str, Any]:
        length_hdr = self.headers.get("Content-Length")
        if not length_hdr:
            return {}
        length = int(length_hdr)
        if length <= 0 or length > max_bytes:
            raise ValueError("Corps de requête invalide ou trop volumineux.")
        raw = self.rfile.read(length)
        data = json.loads(raw.decode("utf-8"))
        if not isinstance(data, dict):
            raise ValueError("JSON attendu sous forme d'objet.")
        return data

    def _send_bytes(
        self,
        status: int,
        data: bytes,
        content_type: str,
        extra_headers: dict[str, str] | None = None,
        head_only: bool = False,
    ) -> None:
        try:
            self.send_response(status)
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(len(data)))
            self.send_header("X-Content-Type-Options", "nosniff")
            if extra_headers:
                for k, v in extra_headers.items():
                    self.send_header(k, v)
            self.end_headers()
            if not head_only and data:
                self.wfile.write(data)
        except (BrokenPipeError, ConnectionResetError, ConnectionAbortedError):
            pass

    def _send_json(
        self,
        status: int,
        payload: Any,
        extra_headers: dict[str, str] | None = None,
    ) -> None:
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        headers = {"Cache-Control": "no-store"}
        if extra_headers:
            headers.update(extra_headers)
        self._send_bytes(status, body, "application/json; charset=utf-8", headers)

    def _require_write_auth(self) -> bool:
        ctx = self._ctx()
        if not ctx.auth.is_request_authenticated(self.headers, self.client_address[0], allow_basic=False):
            self._send_json(HTTPStatus.UNAUTHORIZED, {"error": "Code PIN requis.", "auth_required": True})
            return False
        return True

    def _require_read_auth_if_enabled(self, webdav: bool = False) -> bool:
        ctx = self._ctx()
        cfg = ctx.config_mgr.get_readonly()
        if not cfg.get("require_pin_for_read", False):
            return True
        if ctx.auth.is_request_authenticated(self.headers, self.client_address[0], allow_basic=webdav):
            return True
        if webdav:
            self._send_bytes(
                HTTPStatus.UNAUTHORIZED,
                b"PIN required",
                "text/plain; charset=utf-8",
                {"WWW-Authenticate": 'Basic realm="AppleTV Souvenirs"'},
            )
        else:
            self._send_json(HTTPStatus.UNAUTHORIZED, {"error": "Code PIN requis.", "auth_required": True})
        return False

    def _serve_static(self, rel_path: str, head_only: bool = False) -> None:
        base = STATIC_DIR.resolve()
        target = (base / rel_path).resolve()
        try:
            target.relative_to(base)
        except ValueError:
            self._send_bytes(HTTPStatus.NOT_FOUND, b"Not found", "text/plain")
            return
        if not target.is_file():
            self._send_bytes(HTTPStatus.NOT_FOUND, b"Not found", "text/plain")
            return
        mime, _ = mimetypes.guess_type(target.name)
        if not mime:
            mime = "application/octet-stream"
        if mime.startswith("text/") or mime in ("application/javascript", "image/svg+xml"):
            mime = f"{mime}; charset=utf-8"
        data = target.read_bytes()
        self._send_bytes(HTTPStatus.OK, data, mime, {"Cache-Control": "no-cache"}, head_only=head_only)

    def _stream_item(self, item_id: str, head_only: bool = False) -> None:
        ctx = self._ctx()
        backend = ctx.active_backend()
        if not backend.is_connected():
            self._send_bytes(HTTPStatus.NOT_FOUND, b"Not found", "text/plain", head_only=head_only)
            return
        range_hdr = self.headers.get("Range")

        if head_only:
            item = backend.get_by_id(item_id)
            if not item:
                self._send_bytes(HTTPStatus.NOT_FOUND, b"Not found", "text/plain", head_only=True)
                return
            total_size = int(item.get("size") or 0)
            headers: dict[str, str] = {
                "Content-Type": item["mime_type"],
                "Accept-Ranges": "bytes",
                "ETag": f'"{item["id"]}"',
                "Last-Modified": formatdate(item["mtime"], usegmt=True),
                "Cache-Control": "private, max-age=86400",
            }
            status = 200
            if range_hdr and total_size > 0:
                parsed = parse_range_header(range_hdr, total_size)
                if parsed == "invalid":
                    status = 416
                    headers["Content-Range"] = f"bytes */{total_size}"
                    headers["Content-Length"] = "0"
                elif parsed is not None:
                    start, end = parsed
                    status = 206
                    headers["Content-Range"] = f"bytes {start}-{end}/{total_size}"
                    headers["Content-Length"] = str(end - start + 1)
                else:
                    headers["Content-Length"] = str(total_size)
            else:
                headers["Content-Length"] = str(total_size)

            try:
                self.send_response(status)
                for k, v in headers.items():
                    self.send_header(k, v)
                self.end_headers()
            except (BrokenPipeError, ConnectionResetError, ConnectionAbortedError):
                pass
            return

        opened = backend.open_stream(item_id, range_hdr)
        if opened is None:
            self._send_bytes(HTTPStatus.NOT_FOUND, b"Not found", "text/plain", head_only=head_only)
            return

        status, headers, chunk_iter = opened
        try:
            self.send_response(status)
            for k, v in headers.items():
                if v != "":
                    self.send_header(k, v)
            self.end_headers()
            if not head_only and status in (200, 206):
                for chunk in chunk_iter:
                    self.wfile.write(chunk)
        except (BrokenPipeError, ConnectionResetError, ConnectionAbortedError):
            pass
        finally:
            close_fn = getattr(chunk_iter, "close", None)
            if callable(close_fn):
                try:
                    close_fn()
                except Exception:
                    pass

    def _build_status_payload(self) -> dict[str, Any]:
        ctx = self._ctx()
        cfg = ctx.config_mgr.get_readonly()
        lan_ip = detect_lan_ip()
        host_header = self.headers.get("Host")
        if host_header and not host_header.startswith("127.") and not host_header.startswith("localhost"):
            base_url = f"http://{host_header}"
        else:
            base_url = f"http://{lan_ip}:{ctx.port}"
        lan_url = f"http://{lan_ip}:{ctx.port}"
        gd = cfg.get("gdrive", {})
        is_connected = ctx.gdrive_backend.is_connected()
        folder_id = str(gd.get("folder_id") or "") if is_connected else ""
        folder_url = f"https://drive.google.com/drive/folders/{folder_id}" if folder_id else ""
        scope_mode = str(gd.get("scope_mode") or "app_only") if is_connected else "full"
        is_authed = ctx.auth.is_request_authenticated(self.headers, self.client_address[0])
        can_read = (not cfg.get("require_pin_for_read", False)) or is_authed
        direct_token = ctx.gdrive_backend.get_direct_access_token() if (is_connected and can_read) else None
        return {
            "lan_ip": lan_ip,
            "port": ctx.port,
            "base_url": base_url,
            "lan_url": lan_url,
            "webdav_url": f"{lan_url}/webdav/",
            "playlist_url": f"{lan_url}/playlist.m3u",
            "tv_url": f"{lan_url}/tv",
            "storage_mode": "gdrive",
            "configured_storage_mode": "gdrive",
            "gdrive_connected": is_connected,
            "gdrive_folder_name": gd.get("folder_name", "AppleTV-Souvenirs"),
            "gdrive_folder_id": folder_id,
            "gdrive_folder_url": folder_url,
            "gdrive_scope_mode": scope_mode,
            "gdrive_needs_reauth": bool(is_connected and scope_mode != "full"),
            "gdrive_direct_token": direct_token,
            "gdrive_client_id_set": bool(gd.get("client_id")),
            "authenticated": is_authed,
            "pin_is_default": bool(cfg.get("pin_is_default", False)),
            "require_pin_for_read": bool(cfg.get("require_pin_for_read", False)),
            "slideshow": cfg.get("slideshow", {}),
        }

    def _send_webdav_propfind(self, req_path: str) -> None:
        if not self._require_read_auth_if_enabled(webdav=True):
            return

        # Consume optional XML body cleanly
        cl = int(self.headers.get("Content-Length") or "0")
        if cl > 0 and cl < 262144:
            self.rfile.read(cl)

        depth = (self.headers.get("Depth") or "1").strip()
        ctx = self._ctx()
        backend = ctx.active_backend()

        is_root_dav = req_path in ("/", "")
        is_webdav_collection = req_path in ("/webdav", "/webdav/")

        def make_prop_response(href: str, displayname: str, is_dir: bool, size: int = 0, mime: str = "", mtime: float = 0.0, etag: str = "") -> str:
            esc_href = xmlutils.escape(href)
            esc_name = xmlutils.escape(displayname)
            last_mod = formatdate(mtime or time.time(), usegmt=True)
            if is_dir:
                return (
                    "<D:response>"
                    f"<D:href>{esc_href}</D:href>"
                    "<D:propstat>"
                    "<D:prop>"
                    f"<D:displayname>{esc_name}</D:displayname>"
                    "<D:resourcetype><D:collection/></D:resourcetype>"
                    f"<D:getlastmodified>{last_mod}</D:getlastmodified>"
                    "</D:prop>"
                    "<D:status>HTTP/1.1 200 OK</D:status>"
                    "</D:propstat>"
                    "</D:response>"
                )
            return (
                "<D:response>"
                f"<D:href>{esc_href}</D:href>"
                "<D:propstat>"
                "<D:prop>"
                f"<D:displayname>{esc_name}</D:displayname>"
                "<D:resourcetype/>"
                f"<D:getcontentlength>{size}</D:getcontentlength>"
                f"<D:getcontenttype>{xmlutils.escape(mime)}</D:getcontenttype>"
                f"<D:getlastmodified>{last_mod}</D:getlastmodified>"
                f"<D:getetag>{xmlutils.escape(etag)}</D:getetag>"
                "</D:prop>"
                "<D:status>HTTP/1.1 200 OK</D:status>"
                "</D:propstat>"
                "</D:response>"
            )

        if is_root_dav or is_webdav_collection:
            prefix = "/" if is_root_dav else "/webdav/"
            responses = [make_prop_response(prefix, "AppleTV Souvenirs", is_dir=True)]
            if depth != "0" and backend.is_connected():
                for item in backend.list_items():
                    quoted = urllib.parse.quote(item["name"])
                    href = f"{prefix}{quoted}"
                    etag = f'"{item["id"]}-{int(item["mtime"])}"'
                    responses.append(
                        make_prop_response(
                            href=href,
                            displayname=item["name"],
                            is_dir=False,
                            size=item["size"],
                            mime=item["mime_type"],
                            mtime=item["mtime"],
                            etag=etag,
                        )
                    )
            xml_body = (
                '<?xml version="1.0" encoding="utf-8"?>'
                '<D:multistatus xmlns:D="DAV:">'
                + "".join(responses)
                + "</D:multistatus>"
            ).encode("utf-8")
            self._send_bytes(
                207,
                xml_body,
                'application/xml; charset="utf-8"',
                {"DAV": "1, 2"},
            )
            return

        # Single item PROPFIND under /webdav/<name> or /<name>
        if not backend.is_connected():
            self._send_bytes(HTTPStatus.NOT_FOUND, b"Not found", "text/plain")
            return
        raw_name = req_path[len("/webdav/") :] if req_path.startswith("/webdav/") else req_path.lstrip("/")
        name = urllib.parse.unquote(raw_name)
        item = backend.get_by_name(name)
        if not item:
            self._send_bytes(HTTPStatus.NOT_FOUND, b"Not found", "text/plain")
            return
        prefix = "/webdav/" if req_path.startswith("/webdav/") else "/"
        href = f"{prefix}{urllib.parse.quote(item['name'])}"
        etag = f'"{item["id"]}-{int(item["mtime"])}"'
        xml_body = (
            '<?xml version="1.0" encoding="utf-8"?>'
            '<D:multistatus xmlns:D="DAV:">'
            + make_prop_response(
                href=href,
                displayname=item["name"],
                is_dir=False,
                size=item["size"],
                mime=item["mime_type"],
                mtime=item["mtime"],
                etag=etag,
            )
            + "</D:multistatus>"
        ).encode("utf-8")
        self._send_bytes(207, xml_body, 'application/xml; charset="utf-8"', {"DAV": "1, 2"})

    def do_OPTIONS(self) -> None:
        if not self._enforce_lan():
            return
        self._send_bytes(
            HTTPStatus.OK,
            b"",
            "text/plain",
            {
                "DAV": "1, 2",
                "Allow": "OPTIONS, GET, HEAD, PROPFIND",
                "MS-Author-Via": "DAV",
            },
        )

    def do_PROPFIND(self) -> None:
        if not self._enforce_lan():
            return
        parsed = urllib.parse.urlsplit(self.path)
        self._send_webdav_propfind(parsed.path)

    def do_HEAD(self) -> None:
        self._handle_get_or_head(head_only=True)

    def do_GET(self) -> None:
        self._handle_get_or_head(head_only=False)

    def _handle_get_or_head(self, head_only: bool) -> None:
        if not self._enforce_lan():
            return

        parsed = urllib.parse.urlsplit(self.path)
        path = parsed.path
        qs = urllib.parse.parse_qs(parsed.query)
        ctx = self._ctx()

        if path == "/":
            self._serve_static("index.html", head_only=head_only)
            return
        if path in ("/tv", "/tv/"):
            if not self._require_read_auth_if_enabled():
                return
            self._serve_static("tv.html", head_only=head_only)
            return
        if path.startswith("/static/"):
            rel = path[len("/static/") :]
            self._serve_static(rel, head_only=head_only)
            return

        if path == "/api/status":
            self._send_json(HTTPStatus.OK, self._build_status_payload())
            return

        if path == "/api/qr.svg":
            text = (qs.get("text") or [f"http://{detect_lan_ip()}:{ctx.port}"])[0]
            try:
                svg = generate_qr_svg(text)
            except ValueError:
                svg = generate_qr_svg(f"http://{detect_lan_ip()}:{ctx.port}")
            self._send_bytes(HTTPStatus.OK, svg.encode("utf-8"), "image/svg+xml; charset=utf-8", head_only=head_only)
            return

        if path == "/api/media":
            if not self._require_read_auth_if_enabled():
                return
            backend = ctx.active_backend()
            if not backend.is_connected():
                self._send_json(
                    HTTPStatus.OK,
                    {
                        "items": [],
                        "total_count": 0,
                        "total_size": 0,
                        "storage_mode": "gdrive",
                        "gdrive_connected": False,
                    },
                )
                return
            if (qs.get("refresh") or [""])[0] in ("1", "true"):
                backend.invalidate_cache()
            try:
                items = backend.list_items()
            except Exception as exc:
                self._send_json(HTTPStatus.BAD_GATEWAY, {"error": str(exc)})
                return
            total_size = sum(i["size"] for i in items)
            self._send_json(
                HTTPStatus.OK,
                {
                    "items": items,
                    "total_count": len(items),
                    "total_size": total_size,
                    "storage_mode": "gdrive",
                    "gdrive_connected": True,
                },
            )
            return

        if path.startswith("/api/thumb/"):
            if not self._require_read_auth_if_enabled():
                return
            backend = ctx.active_backend()
            if not backend.is_connected():
                self._send_bytes(HTTPStatus.NOT_FOUND, b"No thumbnail", "text/plain", head_only=head_only)
                return
            item_id = urllib.parse.unquote(path[len("/api/thumb/") :]).split("/")[0]
            try:
                req_size = max(220, min(2160, int((qs.get("size") or ["480"])[0])))
            except (TypeError, ValueError):
                req_size = 480
            res = backend.get_thumbnail(item_id, size=req_size)
            if res:
                data, mime = res
                self._send_bytes(HTTPStatus.OK, data, mime, {"Cache-Control": "private, max-age=3600"}, head_only=head_only)
                return
            self._send_bytes(HTTPStatus.NOT_FOUND, b"No thumbnail", "text/plain", head_only=head_only)
            return

        if path.startswith("/media/"):
            if not self._require_read_auth_if_enabled():
                return
            item_id = urllib.parse.unquote(path[len("/media/") :]).split("/")[0]
            self._stream_item(item_id, head_only=head_only)
            return

        if path == "/playlist.m3u":
            if not self._require_read_auth_if_enabled(webdav=True):
                return
            backend = ctx.active_backend()
            items = backend.list_items() if backend.is_connected() else []
            host = self.headers.get("Host") or f"{detect_lan_ip()}:{ctx.port}"
            lines = ["#EXTM3U"]
            for item in items:
                quoted = urllib.parse.quote(item["name"])
                lines.append(f"#EXTINF:-1,{item['name']}")
                lines.append(f"http://{host}/media/{urllib.parse.quote(item['id'])}/{quoted}")
            m3u_bytes = ("\n".join(lines) + "\n").encode("utf-8")
            self._send_bytes(
                HTTPStatus.OK,
                m3u_bytes,
                "audio/x-mpegurl; charset=utf-8",
                {"Content-Disposition": 'inline; filename="playlist.m3u"'},
                head_only=head_only,
            )
            return

        if path == "/api/settings":
            if not self._require_write_auth():
                return
            cfg = ctx.config_mgr.get_readonly()
            gd = cfg.get("gdrive", {})
            is_connected = ctx.gdrive_backend.is_connected()
            folder_id = str(gd.get("folder_id") or "") if is_connected else ""
            folder_url = f"https://drive.google.com/drive/folders/{folder_id}" if folder_id else ""
            scope_mode = str(gd.get("scope_mode") or "app_only") if is_connected else "full"
            self._send_json(
                HTTPStatus.OK,
                {
                    "storage_mode": "gdrive",
                    "require_pin_for_read": bool(cfg.get("require_pin_for_read", False)),
                    "pin_is_default": bool(cfg.get("pin_is_default", False)),
                    "slideshow": cfg.get("slideshow", {}),
                    "gdrive": {
                        "client_id": gd.get("client_id", ""),
                        "has_client_secret": bool(gd.get("client_secret")),
                        "folder_name": gd.get("folder_name", "AppleTV-Souvenirs"),
                        "folder_id": folder_id,
                        "folder_url": folder_url,
                        "connected": is_connected,
                        "scope_mode": scope_mode,
                        "needs_reauth": bool(is_connected and scope_mode != "full"),
                    },
                },
            )
            return

        if path == "/api/gdrive/callback":
            code = (qs.get("code") or [""])[0]
            err = (qs.get("error") or [""])[0]
            if err:
                html_err = f"<html><body style='font-family:sans-serif;padding:2rem'><h2>Autorisation annulée</h2><p>{xmlutils.escape(err)}</p></body></html>"
                self._send_bytes(HTTPStatus.BAD_REQUEST, html_err.encode("utf-8"), "text/html; charset=utf-8")
                return
            if code and ctx.auth.is_request_authenticated(self.headers, self.client_address[0]):
                try:
                    host = self.headers.get("Host") or f"localhost:{ctx.port}"
                    redirect_uri = f"http://{host}/api/gdrive/callback"
                    ctx.gdrive_backend.exchange_auth_code(code, redirect_uri)
                    self._send_bytes(
                        HTTPStatus.FOUND,
                        b"",
                        "text/plain",
                        {"Location": "/?gdrive=connected"},
                    )
                    return
                except Exception as exc:
                    html_fail = f"<html><body style='font-family:sans-serif;padding:2rem'><h2>Erreur Google Drive</h2><p>{xmlutils.escape(str(exc))}</p></body></html>"
                    self._send_bytes(HTTPStatus.BAD_REQUEST, html_fail.encode("utf-8"), "text/html; charset=utf-8")
                    return
            # Otherwise display code cleanly so user can copy-paste into Settings
            html_ok = (
                "<!doctype html><html lang='fr'><head><meta charset='utf-8'><title>Code Google Drive</title></head>"
                "<body style='font-family:system-ui,sans-serif;max-width:560px;margin:3rem auto;padding:1.5rem;background:#0f172a;color:#f8fafc;border-radius:12px'>"
                "<h2>Code d'autorisation Google prêt</h2>"
                "<p>Copiez ce code et collez-le dans <strong>Réglages → Google Drive</strong> :</p>"
                f"<textarea readonly onclick='this.select()' style='width:100%;height:80px;font-size:14px;padding:10px;border-radius:8px'>{xmlutils.escape(code)}</textarea>"
                "</body></html>"
            )
            self._send_bytes(HTTPStatus.OK, html_ok.encode("utf-8"), "text/html; charset=utf-8")
            return

        # WebDAV file GET/HEAD (/webdav/<filename> or fallback /<filename>)
        if path in ("/webdav", "/webdav/"):
            if not self._require_read_auth_if_enabled(webdav=True):
                return
            backend = ctx.active_backend()
            items = backend.list_items() if backend.is_connected() else []
            listing = "\n".join(f"<li><a href='/webdav/{urllib.parse.quote(i['name'])}'>{xmlutils.escape(i['name'])}</a></li>" for i in items)
            html_dir = f"<!doctype html><html><meta charset='utf-8'><body><h2>AppleTV Souvenirs WebDAV</h2><ul>{listing}</ul></body></html>"
            self._send_bytes(HTTPStatus.OK, html_dir.encode("utf-8"), "text/html; charset=utf-8", head_only=head_only)
            return

        if path.startswith("/webdav/") or (path.count("/") == 1 and not path.startswith("/api/")):
            backend = ctx.active_backend()
            if not backend.is_connected():
                self._send_bytes(HTTPStatus.NOT_FOUND, b"Not found", "text/plain", head_only=head_only)
                return
            raw_name = path[len("/webdav/") :] if path.startswith("/webdav/") else path.lstrip("/")
            item = backend.get_by_name(urllib.parse.unquote(raw_name))
            if item:
                if not self._require_read_auth_if_enabled(webdav=True):
                    return
                self._stream_item(item["id"], head_only=head_only)
                return

        self._send_bytes(HTTPStatus.NOT_FOUND, b"Not found", "text/plain", head_only=head_only)

    def do_POST(self) -> None:
        if not self._enforce_lan():
            return
        parsed = urllib.parse.urlsplit(self.path)
        path = parsed.path
        ctx = self._ctx()
        client_ip = self.client_address[0]

        if path == "/api/auth/login":
            if ctx.auth.is_rate_limited(client_ip):
                self._send_json(
                    HTTPStatus.TOO_MANY_REQUESTS,
                    {"error": "Trop de tentatives. Réessayez dans 60 secondes."},
                )
                return
            try:
                body = self._read_json_body()
            except ValueError as exc:
                self._send_json(HTTPStatus.BAD_REQUEST, {"error": str(exc)})
                return
            pin = str(body.get("pin", ""))
            if not ctx.auth.verify_pin(pin):
                ctx.auth.record_failure(client_ip)
                self._send_json(HTTPStatus.UNAUTHORIZED, {"error": "Code PIN incorrect."})
                return

            ctx.auth.clear_failures(client_ip)
            token = ctx.auth.create_session_token()
            cookie_val = (
                f"{PinAuthManager.COOKIE_NAME}={token}; HttpOnly; SameSite=Strict; "
                f"Path=/; Max-Age={SESSION_TTL_SEC}"
            )
            self._send_json(
                HTTPStatus.OK,
                {"authenticated": True},
                {"Set-Cookie": cookie_val},
            )
            return

        if path == "/api/auth/logout":
            cookie_val = f"{PinAuthManager.COOKIE_NAME}=; HttpOnly; SameSite=Strict; Path=/; Max-Age=0"
            self._send_json(HTTPStatus.OK, {"authenticated": False}, {"Set-Cookie": cookie_val})
            return

        if path == "/api/auth/change-pin":
            if not self._require_write_auth():
                return
            try:
                body = self._read_json_body()
            except ValueError as exc:
                self._send_json(HTTPStatus.BAD_REQUEST, {"error": str(exc)})
                return
            current_pin = str(body.get("current_pin", ""))
            new_pin = str(body.get("new_pin", "")).strip()
            if not ctx.auth.verify_pin(current_pin):
                self._send_json(HTTPStatus.UNAUTHORIZED, {"error": "Code PIN actuel incorrect."})
                return
            if not (4 <= len(new_pin) <= 12):
                self._send_json(HTTPStatus.BAD_REQUEST, {"error": "Le code PIN doit contenir entre 4 et 12 caractères."})
                return
            ctx.auth.change_pin(new_pin)
            token = ctx.auth.create_session_token()
            cookie_val = (
                f"{PinAuthManager.COOKIE_NAME}={token}; HttpOnly; SameSite=Strict; "
                f"Path=/; Max-Age={SESSION_TTL_SEC}"
            )
            self._send_json(HTTPStatus.OK, {"ok": True, "pin_is_default": False}, {"Set-Cookie": cookie_val})
            return

        if path == "/api/settings":
            if not self._require_write_auth():
                return
            try:
                body = self._read_json_body()
            except ValueError as exc:
                self._send_json(HTTPStatus.BAD_REQUEST, {"error": str(exc)})
                return
            cfg = ctx.config_mgr.get()
            cfg["storage_mode"] = "gdrive"
            cfg.pop("local_dir", None)

            if "require_pin_for_read" in body:
                cfg["require_pin_for_read"] = bool(body["require_pin_for_read"])

            if isinstance(body.get("slideshow"), dict):
                ss = cfg.setdefault("slideshow", {})
                incoming = body["slideshow"]
                if "photo_duration_sec" in incoming:
                    try:
                        dur = int(incoming["photo_duration_sec"])
                        ss["photo_duration_sec"] = max(2, min(120, dur))
                    except (TypeError, ValueError):
                        pass
                for flag in ("shuffle", "mute_videos", "show_clock", "show_qr_on_tv"):
                    if flag in incoming:
                        ss[flag] = bool(incoming[flag])
                if incoming.get("layout_mode") in ("mosaic", "single"):
                    ss["layout_mode"] = incoming["layout_mode"]

            folder_spec = ""
            if "gdrive_folder" in body and isinstance(body["gdrive_folder"], str):
                folder_spec = body["gdrive_folder"].strip()

            gd = cfg.setdefault("gdrive", {})
            cur_name = str(gd.get("folder_name") or "").strip()
            cur_id = str(gd.get("folder_id") or "").strip()
            needs_live_folder_switch = bool(
                folder_spec
                and ctx.gdrive_backend.is_connected()
                and folder_spec not in (cur_name, cur_id)
            )
            if folder_spec and not ctx.gdrive_backend.is_connected():
                gd["folder_name"] = folder_spec

            ctx.config_mgr.save(cfg)
            if needs_live_folder_switch:
                try:
                    ctx.gdrive_backend.set_folder(folder_spec)
                except (ValueError, RuntimeError) as exc:
                    self._send_json(HTTPStatus.BAD_REQUEST, {"error": str(exc)})
                    return

            self._send_json(HTTPStatus.OK, {"ok": True, "status": self._build_status_payload()})
            return

        if path in ("/api/gdrive/device-start", "/api/gdrive/auth-start"):
            if not self._require_write_auth():
                return
            try:
                body = self._read_json_body()
                cfg = ctx.config_mgr.get_readonly()
                gd = cfg.get("gdrive", {})
                client_id = str(body.get("client_id") or gd.get("client_id") or "").strip()
                client_secret = str(body.get("client_secret") or gd.get("client_secret") or "").strip()
                folder_name = str(body.get("folder_name") or gd.get("folder_name") or "AppleTV-Souvenirs").strip()
                host = self.headers.get("Host") or f"localhost:{ctx.port}"
                if host.startswith("localhost") or host.startswith("127.0.0.1"):
                    redirect_uri = f"http://{host}/api/gdrive/callback"
                else:
                    redirect_uri = f"http://localhost:{ctx.port}/api/gdrive/callback"
                result = ctx.gdrive_backend.start_auth(
                    client_id,
                    client_secret,
                    folder_name,
                    redirect_uri,
                    full_access=True,
                )
                self._send_json(HTTPStatus.OK, result)
            except Exception as exc:
                self._send_json(HTTPStatus.BAD_REQUEST, {"error": str(exc)})
            return

        if path == "/api/gdrive/device-poll":
            if not self._require_write_auth():
                return
            try:
                result = ctx.gdrive_backend.poll_device_auth()
                self._send_json(HTTPStatus.OK, result)
            except Exception as exc:
                self._send_json(HTTPStatus.BAD_REQUEST, {"status": "error", "error": str(exc)})
            return

        if path == "/api/gdrive/exchange-code":
            if not self._require_write_auth():
                return
            try:
                body = self._read_json_body()
                code = str(body.get("code", "")).strip()
                host = self.headers.get("Host") or f"localhost:{ctx.port}"
                redirect_uri = str(body.get("redirect_uri") or f"http://{host}/api/gdrive/callback")
                result = ctx.gdrive_backend.exchange_auth_code(code, redirect_uri)
                self._send_json(HTTPStatus.OK, result)
            except Exception as exc:
                self._send_json(HTTPStatus.BAD_REQUEST, {"error": str(exc)})
            return

        if path == "/api/gdrive/disconnect":
            if not self._require_write_auth():
                return
            ctx.gdrive_backend.disconnect()
            self._send_json(HTTPStatus.OK, {"ok": True})
            return

        self._send_json(HTTPStatus.NOT_FOUND, {"error": "Route inconnue."})

    def do_PUT(self) -> None:
        if not self._enforce_lan():
            return
        parsed = urllib.parse.urlsplit(self.path)
        if parsed.path != "/api/upload":
            self._send_json(HTTPStatus.NOT_FOUND, {"error": "Route inconnue."})
            return
        if not self._require_write_auth():
            return

        backend = self._ctx().active_backend()
        if not backend.is_connected():
            self.close_connection = True
            self._send_json(
                HTTPStatus.BAD_REQUEST,
                {
                    "error": "Connectez d'abord votre dossier Google Drive dans ⚙️ Réglages (aucun fichier n'est stocké sur le Raspberry Pi)."
                },
            )
            return

        length_hdr = self.headers.get("Content-Length")
        if not length_hdr:
            self._send_json(HTTPStatus.LENGTH_REQUIRED, {"error": "En-tête Content-Length requis."})
            return
        try:
            content_length = int(length_hdr)
        except ValueError:
            self._send_json(HTTPStatus.BAD_REQUEST, {"error": "Content-Length invalide."})
            return
        if content_length <= 0 or content_length > MAX_UPLOAD_BYTES:
            self._send_json(HTTPStatus.BAD_REQUEST, {"error": "Taille de fichier invalide."})
            return

        qs = urllib.parse.parse_qs(parsed.query)
        filename = (qs.get("name") or [""])[0] or f"media_{int(time.time())}.jpg"
        mime_type = self.headers.get("Content-Type")

        try:
            item = backend.save_stream(filename, mime_type, self.rfile, content_length)
            self._send_json(HTTPStatus.CREATED, {"ok": True, "item": item})
        except ValueError as exc:
            self._send_json(HTTPStatus.BAD_REQUEST, {"error": str(exc)})
        except Exception as exc:
            self._send_json(HTTPStatus.INTERNAL_SERVER_ERROR, {"error": str(exc)})

    def do_DELETE(self) -> None:
        if not self._enforce_lan():
            return
        parsed = urllib.parse.urlsplit(self.path)
        if not parsed.path.startswith("/api/media/"):
            self._send_json(HTTPStatus.NOT_FOUND, {"error": "Route inconnue."})
            return
        if not self._require_write_auth():
            return

        backend = self._ctx().active_backend()
        if not backend.is_connected():
            self._send_json(HTTPStatus.BAD_REQUEST, {"error": "Google Drive n'est pas connecté."})
            return

        item_id = urllib.parse.unquote(parsed.path[len("/api/media/") :]).split("/")[0]
        try:
            deleted = backend.delete(item_id)
        except Exception as exc:
            self._send_json(HTTPStatus.INTERNAL_SERVER_ERROR, {"error": str(exc)})
            return
        if not deleted:
            self._send_json(HTTPStatus.NOT_FOUND, {"error": "Fichier introuvable."})
            return
        self._send_json(HTTPStatus.OK, {"ok": True})


def read_ha_options() -> dict[str, Any]:
    options_path = Path("/data/options.json")
    if options_path.is_file():
        try:
            with open(options_path, "r", encoding="utf-8") as fp:
                data = json.load(fp)
            if isinstance(data, dict):
                return data
        except Exception:
            pass
    return {}


def main() -> None:
    parser = argparse.ArgumentParser(description="Apple TV Souvenirs - Serveur Média Local")
    parser.add_argument("--port", type=int, default=None, help="Port d'écoute HTTP")
    parser.add_argument("--data-dir", type=str, default=None, help="Dossier de données persistantes")
    args = parser.parse_args()

    ha_opts = read_ha_options()
    data_dir = Path(
        args.data_dir
        or os.environ.get("DATA_DIR")
        or ("/data" if Path("/data/options.json").is_file() else str(BASE_DIR / "data"))
    )
    initial_pin = str(ha_opts.get("initial_pin") or "").strip() or None
    config_mgr = ConfigManager(data_dir, initial_pin_override=initial_pin)
    cfg = config_mgr.get()

    port = int(
        args.port
        or os.environ.get("PORT")
        or ha_opts.get("port")
        or cfg.get("port")
        or 8090
    )

    ctx = AppContext(config_mgr, port)
    server = MediaHTTPServer(("", port), LANOnlyMediaHandler, ctx)

    lan_ip = detect_lan_ip()
    print("=" * 60, flush=True)
    print("  Apple TV Souvenirs - Serveur Média Wi-Fi Local", flush=True)
    print(f"  Interface Web : http://{lan_ip}:{port}", flush=True)
    print(f"  Mode TV       : http://{lan_ip}:{port}/tv", flush=True)
    print(f"  WebDAV        : http://{lan_ip}:{port}/webdav/", flush=True)
    print(f"  Playlist M3U  : http://{lan_ip}:{port}/playlist.m3u", flush=True)
    print(f"  Stockage      : Google Drive Cloud (0 Mo local)", flush=True)
    print("=" * 60, flush=True)

    def _shutdown(signum: int, frame: Any) -> None:
        threading.Thread(target=server.shutdown, daemon=True).start()

    for sig_name in ("SIGINT", "SIGTERM"):
        sig = getattr(signal, sig_name, None)
        if sig is not None:
            try:
                signal.signal(sig, _shutdown)
            except Exception:
                pass

    try:
        server.serve_forever()
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
