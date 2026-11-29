"""Storage backends for Apple TV local media server (Local folder & Google Drive)."""

from __future__ import annotations

import base64
from collections import OrderedDict
from datetime import datetime, timezone
from email.utils import formatdate
import hashlib
import http.client
import json
import mimetypes
import os
from pathlib import Path
import re
import threading
import time
from typing import Any, Iterator
import urllib.error
import urllib.parse
import urllib.request

CHUNK_SIZE = 262144

IMAGE_EXTENSIONS = {
    ".jpg",
    ".jpeg",
    ".png",
    ".webp",
    ".gif",
    ".bmp",
    ".heic",
    ".heif",
    ".avif",
}

VIDEO_EXTENSIONS = {
    ".mp4",
    ".mov",
    ".m4v",
    ".webm",
    ".mkv",
    ".avi",
}

SUPPORTED_EXTENSIONS = IMAGE_EXTENSIONS | VIDEO_EXTENSIONS

DRIVE_SCOPE_FULL = "https://www.googleapis.com/auth/drive"
DRIVE_SCOPE_FILE = "https://www.googleapis.com/auth/drive.file"
DRIVE_SCOPE = DRIVE_SCOPE_FULL


def register_mime_types() -> None:
    """Register modern photo/video MIME types missing on some OSes."""
    extra = {
        ".heic": "image/heic",
        ".heif": "image/heif",
        ".webp": "image/webp",
        ".avif": "image/avif",
        ".mov": "video/quicktime",
        ".m4v": "video/x-m4v",
        ".mkv": "video/x-matroska",
        ".mp4": "video/mp4",
        ".webm": "video/webm",
        ".avi": "video/x-msvideo",
    }
    for ext, mime in extra.items():
        mimetypes.add_type(mime, ext)


register_mime_types()


def _extract_media_dimensions(file_obj: dict[str, Any], kind: str) -> tuple[int, int, str]:
    """Extract (width, height, orientation) from Google Drive media metadata."""
    meta_key = "imageMediaMetadata" if kind == "image" else "videoMediaMetadata"
    meta = file_obj.get(meta_key)
    if not isinstance(meta, dict):
        return 0, 0, "unknown"
    try:
        width = int(meta.get("width") or 0)
        height = int(meta.get("height") or 0)
    except (TypeError, ValueError):
        return 0, 0, "unknown"

    if kind == "image":
        try:
            rotation = int(meta.get("rotation") or 0)
        except (TypeError, ValueError):
            rotation = 0
        if rotation in (1, 3, 90, 270):
            width, height = height, width

    if width <= 0 or height <= 0:
        return 0, 0, "unknown"
    if height > width * 1.05:
        orientation = "portrait"
    elif width >= height * 1.05:
        orientation = "landscape"
    else:
        orientation = "square"
    return width, height, orientation


def guess_media_info(filename: str, fallback_mime: str | None = None) -> tuple[str, str] | None:
    """Return (kind, mime_type) if filename/mime is a supported image or video, else None."""
    ext = Path(filename).suffix.lower()
    if ext in IMAGE_EXTENSIONS:
        mime = mimetypes.guess_type(filename)[0] or fallback_mime or "image/jpeg"
        return "image", mime
    if ext in VIDEO_EXTENSIONS:
        mime = mimetypes.guess_type(filename)[0] or fallback_mime or "video/mp4"
        return "video", mime
    if fallback_mime:
        lower_mime = fallback_mime.lower().split(";")[0].strip()
        if lower_mime.startswith("image/"):
            return "image", lower_mime
        if lower_mime.startswith("video/"):
            return "video", lower_mime
    return None


def sanitize_filename(filename: str) -> str:
    """Sanitize an uploaded filename while preserving its extension and accents."""
    raw = urllib.parse.unquote(filename or "").strip()
    # Keep only the final path component
    raw = raw.replace("\\", "/").split("/")[-1]
    # Strip control characters and forbidden filesystem characters
    raw = re.sub(r'[\x00-\x1f<>:"/\\|?*]+', "_", raw)
    raw = raw.lstrip(". ").strip()
    if not raw:
        raw = f"media_{int(time.time())}.jpg"
    stem = Path(raw).stem.strip(" .") or f"media_{int(time.time())}"
    ext = Path(raw).suffix.lower()
    if not ext or ext not in SUPPORTED_EXTENSIONS:
        # Preserve extension if present, otherwise default safe
        ext = ext if ext else ".bin"
    # Cap length safely
    if len(stem) > 120:
        stem = stem[:120]
    return f"{stem}{ext}"


def parse_range_header(range_header: str | None, total_size: int) -> tuple[int, int] | None | str:
    """Parse an HTTP Range header.

    Returns:
        None if no Range header.
        "invalid" if Range header is malformed or unsatisfiable (416).
        (start, end) inclusive byte range otherwise.
    """
    if not range_header:
        return None
    header = range_header.strip()
    if not header.lower().startswith("bytes="):
        return "invalid"
    spec = header[6:].split(",")[0].strip()
    if "-" not in spec or total_size <= 0:
        return "invalid"
    start_str, end_str = spec.split("-", 1)
    start_str = start_str.strip()
    end_str = end_str.strip()
    try:
        if start_str == "":
            # Suffix byte-range: bytes=-N
            suffix = int(end_str)
            if suffix <= 0:
                return "invalid"
            start = max(0, total_size - suffix)
            end = total_size - 1
        else:
            start = int(start_str)
            if start < 0 or start >= total_size:
                return "invalid"
            if end_str == "":
                end = total_size - 1
            else:
                end = min(int(end_str), total_size - 1)
                if end < start:
                    return "invalid"
        return (start, end)
    except ValueError:
        return "invalid"


def encode_local_id(filename: str) -> str:
    return base64.urlsafe_b64encode(filename.encode("utf-8")).decode("ascii").rstrip("=")


def decode_local_id(item_id: str) -> str | None:
    try:
        padded = item_id + "=" * (-len(item_id) % 4)
        name = base64.urlsafe_b64decode(padded.encode("ascii")).decode("utf-8")
        if "/" in name or "\\" in name or name in ("", ".", ".."):
            return None
        return name
    except Exception:
        return None


class LocalStorageBackend:
    """Stores photos and videos in a local directory (or Google Drive Desktop sync folder)."""

    mode = "local"

    def __init__(self, directory: Path) -> None:
        self.directory = Path(directory)
        self.directory.mkdir(parents=True, exist_ok=True)
        self._lock = threading.Lock()

    def set_directory(self, directory: Path) -> None:
        with self._lock:
            self.directory = Path(directory)
            self.directory.mkdir(parents=True, exist_ok=True)

    def _safe_path(self, filename: str) -> Path | None:
        if not filename or "/" in filename or "\\" in filename or filename.startswith("."):
            return None
        base = self.directory.resolve()
        candidate = (base / filename).resolve()
        try:
            candidate.relative_to(base)
        except ValueError:
            return None
        if candidate == base:
            return None
        return candidate

    def list_items(self) -> list[dict[str, Any]]:
        items: list[dict[str, Any]] = []
        base = self.directory
        if not base.exists():
            return items
        try:
            entries = list(base.iterdir())
        except OSError:
            return items

        for entry in entries:
            if not entry.is_file() or entry.name.startswith(".") or entry.name.endswith(".part"):
                continue
            info = guess_media_info(entry.name)
            if not info:
                continue
            kind, mime_type = info
            try:
                st = entry.stat()
            except OSError:
                continue
            items.append(
                {
                    "id": encode_local_id(entry.name),
                    "name": entry.name,
                    "kind": kind,
                    "mime_type": mime_type,
                    "size": st.st_size,
                    "mtime": float(st.st_mtime),
                    "width": 0,
                    "height": 0,
                    "orientation": "unknown",
                }
            )
        items.sort(key=lambda x: x["mtime"], reverse=True)
        return items

    def get_by_id(self, item_id: str) -> dict[str, Any] | None:
        filename = decode_local_id(item_id)
        if not filename:
            return None
        return self.get_by_name(filename)

    def get_by_name(self, name: str) -> dict[str, Any] | None:
        path = self._safe_path(name)
        if not path or not path.is_file():
            return None
        info = guess_media_info(path.name)
        if not info:
            return None
        kind, mime_type = info
        try:
            st = path.stat()
        except OSError:
            return None
        return {
            "id": encode_local_id(path.name),
            "name": path.name,
            "kind": kind,
            "mime_type": mime_type,
            "size": st.st_size,
            "mtime": float(st.st_mtime),
            "width": 0,
            "height": 0,
            "orientation": "unknown",
        }

    def save_stream(
        self,
        filename: str,
        mime_type: str | None,
        rfile: Any,
        content_length: int,
    ) -> dict[str, Any]:
        clean = sanitize_filename(filename)
        info = guess_media_info(clean, mime_type)
        if not info:
            # Map common fallback extension from mime_type if filename lacked one
            if mime_type and mime_type.startswith("image/"):
                ext = mimetypes.guess_extension(mime_type) or ".jpg"
                clean = f"{Path(clean).stem}{ext}"
                info = guess_media_info(clean, mime_type)
            elif mime_type and mime_type.startswith("video/"):
                ext = mimetypes.guess_extension(mime_type) or ".mp4"
                clean = f"{Path(clean).stem}{ext}"
                info = guess_media_info(clean, mime_type)
        if not info:
            raise ValueError("Format de fichier non supporté (photos et vidéos uniquement).")

        kind, resolved_mime = info
        with self._lock:
            self.directory.mkdir(parents=True, exist_ok=True)
            stem = Path(clean).stem
            ext = Path(clean).suffix
            candidate_name = clean
            counter = 1
            while (self.directory / candidate_name).exists() or (
                self.directory / f".{candidate_name}.part"
            ).exists():
                candidate_name = f"{stem}_{counter}{ext}"
                counter += 1
            target_path = self.directory / candidate_name
            part_path = self.directory / f".{candidate_name}.part"

        bytes_remaining = content_length
        try:
            with open(part_path, "wb") as out:
                while bytes_remaining > 0:
                    chunk = rfile.read(min(CHUNK_SIZE, bytes_remaining))
                    if not chunk:
                        raise EOFError("Connexion interrompue pendant le transfert.")
                    out.write(chunk)
                    bytes_remaining -= len(chunk)
                out.flush()
            os.replace(part_path, target_path)
        except Exception:
            try:
                if part_path.exists():
                    part_path.unlink()
            except OSError:
                pass
            raise

        st = target_path.stat()
        return {
            "id": encode_local_id(target_path.name),
            "name": target_path.name,
            "kind": kind,
            "mime_type": resolved_mime,
            "size": st.st_size,
            "mtime": float(st.st_mtime),
        }

    def open_stream(
        self,
        item_id: str,
        range_header: str | None = None,
    ) -> tuple[int, dict[str, str], Iterator[bytes]] | None:
        filename = decode_local_id(item_id)
        if not filename:
            return None
        path = self._safe_path(filename)
        if not path or not path.is_file():
            return None
        info = guess_media_info(path.name)
        if not info:
            return None
        _, mime_type = info
        st = path.stat()
        total_size = st.st_size
        etag = f'"{hashlib.sha1(f"{path.name}:{st.st_size}:{st.st_mtime_ns}".encode()).hexdigest()}"'
        last_mod = formatdate(st.st_mtime, usegmt=True)

        parsed = parse_range_header(range_header, total_size)
        if parsed == "invalid":
            headers = {
                "Content-Range": f"bytes */{total_size}",
                "Accept-Ranges": "bytes",
                "Content-Length": "0",
            }
            return 416, headers, iter(())

        if parsed is None:
            start, end = 0, total_size - 1
            status = 200
            headers = {
                "Content-Type": mime_type,
                "Content-Length": str(total_size),
                "Accept-Ranges": "bytes",
                "ETag": etag,
                "Last-Modified": last_mod,
                "Cache-Control": "private, max-age=86400",
            }
        else:
            start, end = parsed
            length = end - start + 1
            status = 206
            headers = {
                "Content-Type": mime_type,
                "Content-Length": str(length),
                "Content-Range": f"bytes {start}-{end}/{total_size}",
                "Accept-Ranges": "bytes",
                "ETag": etag,
                "Last-Modified": last_mod,
                "Cache-Control": "private, max-age=86400",
            }

        def chunk_iter() -> Iterator[bytes]:
            remaining = (end - start + 1) if total_size > 0 else 0
            if remaining <= 0:
                return
            with open(path, "rb") as fp:
                fp.seek(start)
                while remaining > 0:
                    data = fp.read(min(CHUNK_SIZE, remaining))
                    if not data:
                        break
                    remaining -= len(data)
                    yield data

        return status, headers, chunk_iter()

    def delete(self, item_id: str) -> bool:
        filename = decode_local_id(item_id)
        if not filename:
            return False
        path = self._safe_path(filename)
        if not path or not path.is_file():
            return False
        path.unlink()
        return True


class GoogleDriveStorageBackend:
    """Streams photos and videos directly to/from a dedicated Google Drive folder (0 MB local)."""

    mode = "gdrive"

    def __init__(self, config_getter: Any, config_saver: Any) -> None:
        self._get_cfg = config_getter
        self._save_cfg = config_saver
        self._token_lock = threading.Lock()
        self._cache_lock = threading.Lock()
        self._pool_lock = threading.Lock()
        self._conn_pool: dict[str, list[http.client.HTTPSConnection]] = {}
        self._items_cache: list[dict[str, Any]] = []
        self._items_cache_ts: float = 0.0
        self._thumb_links: dict[str, str] = {}
        self._thumb_cache: OrderedDict[str, tuple[bytes, str]] = OrderedDict()
        self._pending_device: dict[str, Any] | None = None

    def _checkout_conn(self, host: str, timeout: int = 60) -> http.client.HTTPSConnection:
        with self._pool_lock:
            bucket = self._conn_pool.get(host)
            if bucket:
                return bucket.pop()
        return http.client.HTTPSConnection(host, timeout=timeout)

    def _checkin_conn(self, host: str, conn: http.client.HTTPSConnection) -> None:
        try:
            with self._pool_lock:
                bucket = self._conn_pool.setdefault(host, [])
                if len(bucket) < 6:
                    bucket.append(conn)
                    return
        except Exception:
            pass
        try:
            conn.close()
        except Exception:
            pass

    def is_connected(self) -> bool:
        cfg = self._get_cfg().get("gdrive", {})
        return bool(cfg.get("refresh_token") and cfg.get("folder_id"))

    def invalidate_cache(self) -> None:
        with self._cache_lock:
            self._items_cache_ts = 0.0

    def _http_json(
        self,
        method: str,
        url: str,
        headers: dict[str, str] | None = None,
        body: bytes | None = None,
        timeout: int = 30,
    ) -> tuple[int, dict[str, Any]]:
        req = urllib.request.Request(url, data=body, method=method)
        if headers:
            for k, v in headers.items():
                req.add_header(k, v)
        try:
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                raw = resp.read().decode("utf-8")
                return resp.status, json.loads(raw) if raw else {}
        except urllib.error.HTTPError as err:
            raw = err.read().decode("utf-8", errors="replace")
            try:
                parsed = json.loads(raw) if raw else {"error": raw}
            except json.JSONDecodeError:
                parsed = {"error": raw}
            return err.code, parsed

    def _form_post(self, url: str, params: dict[str, str]) -> tuple[int, dict[str, Any]]:
        encoded = urllib.parse.urlencode(params).encode("utf-8")
        return self._http_json(
            "POST",
            url,
            headers={"Content-Type": "application/x-www-form-urlencoded"},
            body=encoded,
        )

    def start_auth(
        self,
        client_id: str,
        client_secret: str,
        folder_name: str,
        redirect_uri: str,
        full_access: bool = True,
    ) -> dict[str, Any]:
        client_id = client_id.strip()
        client_secret = client_secret.strip()
        folder_name = (folder_name or "AppleTV-Souvenirs").strip() or "AppleTV-Souvenirs"
        if not client_id or not client_secret:
            raise ValueError("Client ID et Client Secret Google requis.")

        cfg = self._get_cfg()
        gd = cfg.setdefault("gdrive", {})
        gd["client_id"] = client_id
        gd["client_secret"] = client_secret
        gd["folder_name"] = folder_name
        gd["full_access_requested"] = bool(full_access)
        gd["last_redirect_uri"] = redirect_uri
        self._save_cfg(cfg)

        chosen_scope = DRIVE_SCOPE_FULL if full_access else DRIVE_SCOPE_FILE
        detail = ""

        if not full_access:
            status, resp = self._form_post(
                "https://oauth2.googleapis.com/device/code",
                {"client_id": client_id, "scope": chosen_scope},
            )
            if status == 200 and resp.get("device_code"):
                self._pending_device = {
                    "device_code": resp["device_code"],
                    "interval": int(resp.get("interval", 5)),
                    "expires_at": time.time() + int(resp.get("expires_in", 1800)),
                }
                return {
                    "mode": "device",
                    "verification_url": resp.get("verification_url", "https://www.google.com/device"),
                    "user_code": resp.get("user_code", ""),
                    "interval": int(resp.get("interval", 5)),
                    "expires_in": int(resp.get("expires_in", 1800)),
                }
            detail = resp.get("error_description") or resp.get("error") or ""

        auth_params = urllib.parse.urlencode(
            {
                "client_id": client_id,
                "redirect_uri": redirect_uri,
                "response_type": "code",
                "scope": chosen_scope,
                "access_type": "offline",
                "prompt": "consent",
            }
        )
        return {
            "mode": "auth_code",
            "auth_url": f"https://accounts.google.com/o/oauth2/v2/auth?{auth_params}",
            "redirect_uri": redirect_uri,
            "detail": detail,
        }

    def poll_device_auth(self) -> dict[str, Any]:
        if not self._pending_device:
            return {"status": "error", "error": "Aucune demande d'autorisation en cours."}
        if time.time() > self._pending_device["expires_at"]:
            self._pending_device = None
            return {"status": "expired", "error": "Le code a expiré, veuillez recommencer."}

        cfg = self._get_cfg()
        gd = cfg.get("gdrive", {})
        status, resp = self._form_post(
            "https://oauth2.googleapis.com/token",
            {
                "client_id": gd.get("client_id", ""),
                "client_secret": gd.get("client_secret", ""),
                "device_code": self._pending_device["device_code"],
                "grant_type": "urn:ietf:params:oauth:grant-type:device_code",
            },
        )
        if status == 200 and resp.get("access_token"):
            self._pending_device = None
            return self._finalize_token(resp)

        err = resp.get("error", "")
        if err in ("authorization_pending", "slow_down"):
            return {"status": "pending"}
        if err in ("expired_token", "access_denied"):
            self._pending_device = None
            return {"status": "error", "error": resp.get("error_description") or err}
        return {"status": "error", "error": resp.get("error_description") or err or "Erreur OAuth"}

    def exchange_auth_code(self, code_or_url: str, redirect_uri: str) -> dict[str, Any]:
        raw = (code_or_url or "").strip()
        cfg = self._get_cfg()
        gd = cfg.get("gdrive", {})
        resolved_redirect = gd.get("last_redirect_uri") or redirect_uri
        if "code=" in raw:
            parsed = urllib.parse.urlsplit(raw)
            qs = urllib.parse.parse_qs(parsed.query)
            raw = (qs.get("code") or [""])[0]
            if parsed.scheme and parsed.netloc:
                resolved_redirect = f"{parsed.scheme}://{parsed.netloc}{parsed.path}"
        if not raw:
            raise ValueError("Code d'autorisation Google manquant.")

        status, resp = self._form_post(
            "https://oauth2.googleapis.com/token",
            {
                "code": raw,
                "client_id": gd.get("client_id", ""),
                "client_secret": gd.get("client_secret", ""),
                "redirect_uri": resolved_redirect,
                "grant_type": "authorization_code",
            },
        )
        if status != 200 or not resp.get("access_token"):
            msg = resp.get("error_description") or resp.get("error") or "Échec d'échange du code Google."
            raise ValueError(msg)
        return self._finalize_token(resp)

    def _finalize_token(self, token_resp: dict[str, Any]) -> dict[str, Any]:
        cfg = self._get_cfg()
        gd = cfg.setdefault("gdrive", {})
        gd["access_token"] = token_resp["access_token"]
        if token_resp.get("refresh_token"):
            gd["refresh_token"] = token_resp["refresh_token"]
        gd["token_expiry"] = time.time() + int(token_resp.get("expires_in", 3600))
        scope_str = str(token_resp.get("scope") or "")
        if scope_str:
            gd["scope_mode"] = "full" if (DRIVE_SCOPE_FULL in scope_str.split()) else "app_only"
        else:
            gd["scope_mode"] = "full" if gd.get("full_access_requested", True) else "app_only"
        self._save_cfg(cfg)

        folder_id = self.ensure_folder()
        cfg = self._get_cfg()
        cfg["storage_mode"] = "gdrive"
        cfg.setdefault("gdrive", {})["folder_id"] = folder_id
        self._save_cfg(cfg)
        self.invalidate_cache()
        return {
            "status": "connected",
            "folder_name": cfg["gdrive"].get("folder_name", "AppleTV-Souvenirs"),
            "folder_id": folder_id,
            "scope_mode": cfg["gdrive"].get("scope_mode", "app_only"),
        }

    def get_direct_access_token(self) -> str | None:
        if not self.is_connected():
            return None
        try:
            return self._get_access_token()
        except Exception:
            return None

    def disconnect(self) -> None:
        cfg = self._get_cfg()
        gd = cfg.setdefault("gdrive", {})
        gd.pop("access_token", None)
        gd.pop("refresh_token", None)
        gd.pop("token_expiry", None)
        gd.pop("folder_id", None)
        cfg["storage_mode"] = "local"
        self._save_cfg(cfg)
        self.invalidate_cache()
        with self._cache_lock:
            self._thumb_cache.clear()
            self._thumb_links.clear()

    def _get_access_token(self) -> str:
        with self._token_lock:
            cfg = self._get_cfg()
            gd = cfg.get("gdrive", {})
            access_token = gd.get("access_token", "")
            expiry = float(gd.get("token_expiry", 0))
            if access_token and time.time() < expiry - 60:
                return access_token

            refresh_token = gd.get("refresh_token", "")
            client_id = gd.get("client_id", "")
            client_secret = gd.get("client_secret", "")
            if not (refresh_token and client_id and client_secret):
                raise RuntimeError("Google Drive n'est pas connecté.")

            status, resp = self._form_post(
                "https://oauth2.googleapis.com/token",
                {
                    "client_id": client_id,
                    "client_secret": client_secret,
                    "refresh_token": refresh_token,
                    "grant_type": "refresh_token",
                },
            )
            if status != 200 or not resp.get("access_token"):
                msg = resp.get("error_description") or resp.get("error") or "Impossible de rafraîchir le jeton Google."
                raise RuntimeError(msg)

            gd["access_token"] = resp["access_token"]
            gd["token_expiry"] = time.time() + int(resp.get("expires_in", 3600))
            self._save_cfg(cfg)
            return gd["access_token"]

    def ensure_folder(self) -> str:
        cfg = self._get_cfg()
        gd = cfg.setdefault("gdrive", {})
        folder_name = gd.get("folder_name") or "AppleTV-Souvenirs"
        token = self._get_access_token()
        headers = {"Authorization": f"Bearer {token}"}

        escaped = folder_name.replace("'", "\\'")
        query = (
            f"name = '{escaped}' and "
            "mimeType = 'application/vnd.google-apps.folder' and trashed = false"
        )
        qs = urllib.parse.urlencode({"q": query, "fields": "files(id,name)", "pageSize": "5"})
        status, data = self._http_json(
            "GET",
            f"https://www.googleapis.com/drive/v3/files?{qs}",
            headers=headers,
        )
        if status == 200 and data.get("files"):
            return data["files"][0]["id"]

        payload = json.dumps(
            {
                "name": folder_name,
                "mimeType": "application/vnd.google-apps.folder",
            }
        ).encode("utf-8")
        headers["Content-Type"] = "application/json; charset=UTF-8"
        status, created = self._http_json(
            "POST",
            "https://www.googleapis.com/drive/v3/files?fields=id,name",
            headers=headers,
            body=payload,
        )
        if status not in (200, 201) or not created.get("id"):
            raise RuntimeError(f"Impossible de créer le dossier Google Drive: {created}")
        return created["id"]

    def _parse_drive_time(self, iso_str: str | None) -> float:
        if not iso_str:
            return time.time()
        try:
            dt = datetime.fromisoformat(iso_str.replace("Z", "+00:00"))
            return dt.timestamp()
        except ValueError:
            return time.time()

    def list_items(self) -> list[dict[str, Any]]:
        with self._cache_lock:
            if time.time() - self._items_cache_ts < 15 and self._items_cache_ts > 0:
                return list(self._items_cache)

        cfg = self._get_cfg()
        folder_id = cfg.get("gdrive", {}).get("folder_id")
        if not folder_id:
            return []

        token = self._get_access_token()
        headers = {"Authorization": f"Bearer {token}"}
        raw_files: list[dict[str, Any]] = []
        page_token: str | None = None

        while True:
            params: dict[str, str] = {
                "q": f"'{folder_id}' in parents and trashed = false",
                "pageSize": "1000",
                "fields": (
                    "nextPageToken,files(id,name,mimeType,size,modifiedTime,thumbnailLink,"
                    "imageMediaMetadata(width,height,rotation),videoMediaMetadata(width,height))"
                ),
            }
            if page_token:
                params["pageToken"] = page_token
            qs = urllib.parse.urlencode(params)
            status, data = self._http_json(
                "GET",
                f"https://www.googleapis.com/drive/v3/files?{qs}",
                headers=headers,
            )
            if status != 200:
                raise RuntimeError(f"Erreur Google Drive ({status}): {data}")
            raw_files.extend(data.get("files", []))
            page_token = data.get("nextPageToken")
            if not page_token:
                break

        items: list[dict[str, Any]] = []
        seen_names: dict[str, int] = {}
        new_thumbs: dict[str, str] = {}

        for f in raw_files:
            orig_name = f.get("name", "")
            mime_raw = f.get("mimeType", "")
            info = guess_media_info(orig_name, mime_raw)
            if not info:
                continue
            kind, mime_type = info
            # Guarantee unique WebDAV display names if Drive contains duplicates
            display_name = orig_name
            lower_key = display_name.lower()
            if lower_key in seen_names:
                seen_names[lower_key] += 1
                stem = Path(orig_name).stem
                ext = Path(orig_name).suffix
                display_name = f"{stem} ({seen_names[lower_key]}){ext}"
            else:
                seen_names[lower_key] = 1

            file_id = f["id"]
            if f.get("thumbnailLink"):
                new_thumbs[file_id] = f["thumbnailLink"]
            width, height, orientation = _extract_media_dimensions(f, kind)
            items.append(
                {
                    "id": file_id,
                    "name": display_name,
                    "kind": kind,
                    "mime_type": mime_type,
                    "size": int(f.get("size") or 0),
                    "mtime": self._parse_drive_time(f.get("modifiedTime")),
                    "width": width,
                    "height": height,
                    "orientation": orientation,
                }
            )

        items.sort(key=lambda x: x["mtime"], reverse=True)
        with self._cache_lock:
            self._items_cache = items
            self._items_cache_ts = time.time()
            self._thumb_links = new_thumbs
        return list(items)

    def get_by_id(self, item_id: str) -> dict[str, Any] | None:
        for item in self.list_items():
            if item["id"] == item_id:
                return item
        return None

    def get_by_name(self, name: str) -> dict[str, Any] | None:
        for item in self.list_items():
            if item["name"] == name:
                return item
        return None

    def save_stream(
        self,
        filename: str,
        mime_type: str | None,
        rfile: Any,
        content_length: int,
    ) -> dict[str, Any]:
        clean = sanitize_filename(filename)
        info = guess_media_info(clean, mime_type)
        if not info:
            raise ValueError("Format de fichier non supporté (photos et vidéos uniquement).")
        kind, resolved_mime = info

        cfg = self._get_cfg()
        folder_id = cfg.get("gdrive", {}).get("folder_id")
        if not folder_id:
            folder_id = self.ensure_folder()
            cfg = self._get_cfg()
            cfg.setdefault("gdrive", {})["folder_id"] = folder_id
            self._save_cfg(cfg)

        token = self._get_access_token()
        meta_body = json.dumps({"name": clean, "parents": [folder_id]}).encode("utf-8")

        init_conn = http.client.HTTPSConnection("www.googleapis.com", timeout=30)
        try:
            init_conn.request(
                "POST",
                "/upload/drive/v3/files?uploadType=resumable&fields=id,name,mimeType,size,modifiedTime",
                body=meta_body,
                headers={
                    "Authorization": f"Bearer {token}",
                    "Content-Type": "application/json; charset=UTF-8",
                    "X-Upload-Content-Type": resolved_mime,
                    "X-Upload-Content-Length": str(content_length),
                },
            )
            init_resp = init_conn.getresponse()
            init_body = init_resp.read()
            if init_resp.status not in (200, 201):
                raise RuntimeError(
                    f"Initialisation upload Drive refusée ({init_resp.status}): "
                    f"{init_body.decode('utf-8', errors='replace')}"
                )
            upload_url = init_resp.getheader("Location")
            if not upload_url:
                raise RuntimeError("En-tête Location manquant pour l'upload Google Drive.")
        finally:
            init_conn.close()

        parts = urllib.parse.urlsplit(upload_url)
        path_with_query = parts.path + (f"?{parts.query}" if parts.query else "")
        up_conn = http.client.HTTPSConnection(parts.netloc, timeout=180)
        try:
            up_conn.putrequest("PUT", path_with_query)
            up_conn.putheader("Content-Length", str(content_length))
            up_conn.putheader("Content-Type", resolved_mime)
            up_conn.endheaders()

            remaining = content_length
            while remaining > 0:
                chunk = rfile.read(min(CHUNK_SIZE, remaining))
                if not chunk:
                    raise EOFError("Connexion interrompue pendant l'envoi vers Google Drive.")
                up_conn.send(chunk)
                remaining -= len(chunk)

            up_resp = up_conn.getresponse()
            raw = up_resp.read().decode("utf-8", errors="replace")
            if up_resp.status not in (200, 201):
                raise RuntimeError(f"Erreur transfert Google Drive ({up_resp.status}): {raw}")
            created = json.loads(raw) if raw else {}
        finally:
            up_conn.close()

        self.invalidate_cache()
        return {
            "id": created.get("id", ""),
            "name": created.get("name", clean),
            "kind": kind,
            "mime_type": resolved_mime,
            "size": int(created.get("size") or content_length),
            "mtime": self._parse_drive_time(created.get("modifiedTime")),
        }

    def open_stream(
        self,
        item_id: str,
        range_header: str | None = None,
    ) -> tuple[int, dict[str, str], Iterator[bytes]] | None:
        item = self.get_by_id(item_id)
        if not item:
            return None
        token = self._get_access_token()

        req_headers = {"Authorization": f"Bearer {token}"}
        if range_header:
            req_headers["Range"] = range_header

        host = "www.googleapis.com"
        path = f"/drive/v3/files/{urllib.parse.quote(item_id)}?alt=media"
        conn: http.client.HTTPSConnection | None = None
        resp: http.client.HTTPResponse | None = None
        final_host = host

        for _ in range(4):
            req_host = host
            conn = self._checkout_conn(req_host, timeout=60)
            try:
                conn.request("GET", path, headers=req_headers)
                resp = conn.getresponse()
            except (http.client.HTTPException, OSError):
                try:
                    conn.close()
                except Exception:
                    pass
                conn = http.client.HTTPSConnection(req_host, timeout=60)
                conn.request("GET", path, headers=req_headers)
                resp = conn.getresponse()

            final_host = req_host
            if resp.status in (301, 302, 303, 307, 308):
                loc = resp.getheader("Location")
                resp.read()
                if not resp.will_close:
                    self._checkin_conn(req_host, conn)
                else:
                    conn.close()
                if not loc:
                    return None
                parts = urllib.parse.urlsplit(loc)
                host = parts.netloc
                path = parts.path + (f"?{parts.query}" if parts.query else "")
                # Only keep Authorization header on googleapis.com
                if not host.endswith("googleapis.com"):
                    req_headers = {"Range": range_header} if range_header else {}
                continue
            break

        if resp is None or conn is None:
            return None

        if resp.status == 404:
            resp.read()
            if not resp.will_close:
                self._checkin_conn(final_host, conn)
            else:
                conn.close()
            return None

        if resp.status == 416:
            cr = resp.getheader("Content-Range") or f"bytes */{item['size']}"
            resp.read()
            if not resp.will_close:
                self._checkin_conn(final_host, conn)
            else:
                conn.close()
            return 416, {"Content-Range": cr, "Accept-Ranges": "bytes", "Content-Length": "0"}, iter(())

        out_headers: dict[str, str] = {
            "Content-Type": resp.getheader("Content-Type") or item["mime_type"],
            "Accept-Ranges": "bytes",
            "ETag": f'"{item_id}"',
            "Last-Modified": formatdate(item["mtime"], usegmt=True),
            "Cache-Control": "private, max-age=86400",
        }
        if resp.getheader("Content-Length"):
            out_headers["Content-Length"] = resp.getheader("Content-Length") or str(item["size"])
        if resp.getheader("Content-Range"):
            out_headers["Content-Range"] = resp.getheader("Content-Range") or ""

        active_conn = conn
        active_resp = resp
        status = resp.status
        pool_host = final_host

        def chunk_iter() -> Iterator[bytes]:
            eof_reached = False
            try:
                while True:
                    chunk = active_resp.read(CHUNK_SIZE)
                    if not chunk:
                        eof_reached = True
                        break
                    yield chunk
            finally:
                try:
                    active_resp.close()
                except Exception:
                    pass
                if eof_reached and not active_resp.will_close:
                    self._checkin_conn(pool_host, active_conn)
                else:
                    try:
                        active_conn.close()
                    except Exception:
                        pass

        return status, out_headers, chunk_iter()

    def get_thumbnail(self, item_id: str) -> tuple[bytes, str] | None:
        with self._cache_lock:
            cached = self._thumb_cache.get(item_id)
            if cached:
                self._thumb_cache.move_to_end(item_id)
                return cached
            link = self._thumb_links.get(item_id)

        if not link:
            self.list_items()
            with self._cache_lock:
                link = self._thumb_links.get(item_id)
        if not link:
            return None

        try:
            req = urllib.request.Request(link)
            if "googleapis.com" in link:
                req.add_header("Authorization", f"Bearer {self._get_access_token()}")
            with urllib.request.urlopen(req, timeout=15) as resp:
                data = resp.read()
                mime = resp.getheader("Content-Type") or "image/jpeg"
        except Exception:
            return None

        with self._cache_lock:
            self._thumb_cache[item_id] = (data, mime)
            self._thumb_cache.move_to_end(item_id)
            while len(self._thumb_cache) > 120:
                self._thumb_cache.popitem(last=False)
        return data, mime

    def delete(self, item_id: str) -> bool:
        token = self._get_access_token()
        payload = json.dumps({"trashed": True}).encode("utf-8")
        status, _ = self._http_json(
            "PATCH",
            f"https://www.googleapis.com/drive/v3/files/{urllib.parse.quote(item_id)}",
            headers={
                "Authorization": f"Bearer {token}",
                "Content-Type": "application/json; charset=UTF-8",
            },
            body=payload,
        )
        if status in (200, 204):
            self.invalidate_cache()
            with self._cache_lock:
                self._thumb_cache.pop(item_id, None)
            return True
        return False
