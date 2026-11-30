"""Google Drive Cloud storage backend for Apple TV Souvenirs (0 MB stored locally)."""

from __future__ import annotations

from collections import OrderedDict
from datetime import datetime
from email.utils import formatdate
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
    ".hif",
    ".avif",
}

VIDEO_EXTENSIONS = {
    ".mp4",
    ".mov",
    ".m4v",
    ".webm",
    ".mkv",
    ".avi",
    ".3gp",
    ".mts",
    ".m2ts",
    ".mpg",
    ".mpeg",
    ".ogv",
}

SUPPORTED_EXTENSIONS = IMAGE_EXTENSIONS | VIDEO_EXTENSIONS

DRIVE_SCOPE_FULL = "https://www.googleapis.com/auth/drive"
DRIVE_SCOPE = DRIVE_SCOPE_FULL

_FALLBACK_MIME_EXT = {
    "video/quicktime": ".mov",
    "video/mp4": ".mp4",
    "video/x-m4v": ".m4v",
    "video/webm": ".webm",
    "video/x-matroska": ".mkv",
    "video/x-msvideo": ".avi",
    "video/3gpp": ".3gp",
    "video/mp2t": ".mts",
    "video/mpeg": ".mpg",
    "video/ogg": ".ogv",
    "image/jpeg": ".jpg",
    "image/png": ".png",
    "image/webp": ".webp",
    "image/heic": ".heic",
    "image/heif": ".heif",
    "image/avif": ".avif",
    "image/gif": ".gif",
    "image/bmp": ".bmp",
}


def register_mime_types() -> None:
    """Register modern photo/video MIME types missing on some OSes."""
    extra = {
        ".heic": "image/heic",
        ".heif": "image/heif",
        ".hif": "image/heif",
        ".webp": "image/webp",
        ".avif": "image/avif",
        ".mov": "video/quicktime",
        ".m4v": "video/x-m4v",
        ".mkv": "video/x-matroska",
        ".mp4": "video/mp4",
        ".webm": "video/webm",
        ".avi": "video/x-msvideo",
        ".3gp": "video/3gpp",
        ".mts": "video/mp2t",
        ".m2ts": "video/mp2t",
        ".mpg": "video/mpeg",
        ".mpeg": "video/mpeg",
        ".ogv": "video/ogg",
    }
    for ext, mime in extra.items():
        mimetypes.add_type(mime, ext)


register_mime_types()


def extract_drive_folder_id(spec: str) -> str | None:
    """Extract a Google Drive folder ID from a Drive URL or raw folder ID string."""
    raw = (spec or "").strip()
    if not raw:
        return None
    match = re.search(r"/folders/([A-Za-z0-9_-]{15,})", raw)
    if match:
        return match.group(1)
    match = re.search(r"[?&]id=([A-Za-z0-9_-]{15,})", raw)
    if match:
        return match.group(1)
    if " " not in raw and "/" not in raw and re.fullmatch(r"[A-Za-z0-9_-]{25,}", raw):
        return raw
    return None


def _resize_drive_thumb_url(link: str, size: int = 480) -> str:
    """Resize a Google Drive thumbnailLink (e.g. =s220 -> =s480 or =s2048)."""
    clamped = max(220, min(2160, int(size or 480)))
    raw = (link or "").strip()
    if not raw:
        return raw
    parsed = urllib.parse.urlsplit(raw)
    host = (parsed.netloc or "").lower()
    if "drive.google.com" in host and "/thumbnail" in parsed.path:
        q = urllib.parse.parse_qs(parsed.query, keep_blank_values=True)
        q["sz"] = [f"w{clamped}"]
        new_query = urllib.parse.urlencode(q, doseq=True)
        return urllib.parse.urlunsplit((parsed.scheme, parsed.netloc, parsed.path, new_query, parsed.fragment))
    updated = re.sub(r"=[swh]\d+[^/&?]*$", f"=s{clamped}", raw)
    if updated != raw:
        return updated
    if "googleusercontent.com" in host and not parsed.query:
        return f"{raw}=s{clamped}"
    return raw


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
    lower_name = (filename or "").lower()
    ext = Path(lower_name).suffix
    if ext in IMAGE_EXTENSIONS:
        mime = mimetypes.guess_type(lower_name)[0] or fallback_mime or "image/jpeg"
        return "image", mime
    if ext in VIDEO_EXTENSIONS:
        mime = mimetypes.guess_type(lower_name)[0] or fallback_mime or "video/mp4"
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


class GoogleDriveStorageBackend:
    """Streams photos and videos directly to/from a dedicated Google Drive folder (0 MB local)."""

    mode = "gdrive"

    def __init__(
        self,
        config_getter: Any,
        config_saver: Any,
        config_readonly_getter: Any = None,
    ) -> None:
        self._get_cfg = config_getter
        self._get_cfg_ro = config_readonly_getter or config_getter
        self._save_cfg = config_saver
        self._token_lock = threading.Lock()
        self._cache_lock = threading.Lock()
        self._pool_lock = threading.Lock()
        self._conn_pool: dict[str, list[http.client.HTTPSConnection]] = {}
        self._items_cache: list[dict[str, Any]] = []
        self._items_cache_ts: float = 0.0
        self._thumb_links: dict[str, str] = {}
        self._thumb_cache: OrderedDict[str, tuple[bytes, str]] = OrderedDict()
        self._thumb_cache_bytes: int = 0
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
        cfg = self._get_cfg_ro().get("gdrive", {})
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
        parts = urllib.parse.urlsplit(url)
        host = parts.netloc
        path = parts.path + (f"?{parts.query}" if parts.query else "")
        req_headers = dict(headers) if headers else {}

        for attempt in range(2):
            conn = self._checkout_conn(host, timeout=timeout)
            try:
                conn.request(method, path, body=body, headers=req_headers)
                resp = conn.getresponse()
                raw_bytes = resp.read()
                status = resp.status
                will_close = resp.will_close
                if not will_close:
                    self._checkin_conn(host, conn)
                else:
                    conn.close()
                raw = raw_bytes.decode("utf-8", errors="replace")
                if not raw:
                    return status, {}
                try:
                    return status, json.loads(raw)
                except json.JSONDecodeError:
                    return status, {"error": raw}
            except (http.client.HTTPException, OSError):
                try:
                    conn.close()
                except Exception:
                    pass
                if attempt == 0:
                    continue
                raise
        return 500, {"error": "HTTP request failed"}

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
        folder_spec = (folder_name or "AppleTV-Souvenirs").strip() or "AppleTV-Souvenirs"
        if not client_id or not client_secret:
            raise ValueError("Client ID et Client Secret Google requis.")

        cfg = self._get_cfg()
        gd = cfg.setdefault("gdrive", {})
        gd["client_id"] = client_id
        gd["client_secret"] = client_secret
        gd["folder_name"] = folder_spec
        gd["full_access_requested"] = True
        gd["last_redirect_uri"] = redirect_uri
        self._save_cfg(cfg)

        auth_params = urllib.parse.urlencode(
            {
                "client_id": client_id,
                "redirect_uri": redirect_uri,
                "response_type": "code",
                "scope": DRIVE_SCOPE_FULL,
                "access_type": "offline",
                "prompt": "consent",
            }
        )
        return {
            "mode": "auth_code",
            "auth_url": f"https://accounts.google.com/o/oauth2/v2/auth?{auth_params}",
            "redirect_uri": redirect_uri,
            "detail": "",
        }

    def poll_device_auth(self) -> dict[str, Any]:
        return {
            "status": "error",
            "error": "Utilisez le bouton « Ouvrir la page Google » puis collez le code d'autorisation.",
        }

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
            gd["scope_mode"] = "full"
        self._save_cfg(cfg)

        folder_id, resolved_name = self.ensure_folder()
        cfg = self._get_cfg()
        cfg["storage_mode"] = "gdrive"
        gd = cfg.setdefault("gdrive", {})
        gd["folder_id"] = folder_id
        gd["folder_name"] = resolved_name
        self._save_cfg(cfg)
        self.invalidate_cache()
        return {
            "status": "connected",
            "folder_name": resolved_name,
            "folder_id": folder_id,
            "folder_url": f"https://drive.google.com/drive/folders/{folder_id}",
            "scope_mode": gd.get("scope_mode", "full"),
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
        gd.pop("scope_mode", None)
        cfg["storage_mode"] = "gdrive"
        self._save_cfg(cfg)
        self.invalidate_cache()
        with self._cache_lock:
            self._thumb_cache.clear()
            self._thumb_cache_bytes = 0
            self._thumb_links.clear()

    def _get_access_token(self) -> str:
        ro_gd = self._get_cfg_ro().get("gdrive", {})
        ro_token = ro_gd.get("access_token", "")
        ro_expiry = float(ro_gd.get("token_expiry", 0))
        if ro_token and time.time() < ro_expiry - 60:
            return ro_token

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

    def _folder_has_items(self, folder_id: str, headers: dict[str, str]) -> bool:
        qs = urllib.parse.urlencode(
            {
                "q": f"'{folder_id}' in parents and trashed = false",
                "pageSize": "1",
                "fields": "files(id)",
                "supportsAllDrives": "true",
                "includeItemsFromAllDrives": "true",
            }
        )
        status, data = self._http_json(
            "GET",
            f"https://www.googleapis.com/drive/v3/files?{qs}",
            headers=headers,
        )
        return status == 200 and bool(data.get("files"))

    def ensure_folder(self, folder_spec: str | None = None) -> tuple[str, str]:
        cfg = self._get_cfg()
        gd = cfg.setdefault("gdrive", {})
        spec = (folder_spec if folder_spec is not None else gd.get("folder_name") or "AppleTV-Souvenirs").strip()
        if not spec:
            spec = "AppleTV-Souvenirs"
        token = self._get_access_token()
        headers = {"Authorization": f"Bearer {token}"}

        direct_id = extract_drive_folder_id(spec)
        if direct_id:
            qs = urllib.parse.urlencode(
                {
                    "fields": "id,name,mimeType,trashed",
                    "supportsAllDrives": "true",
                }
            )
            status, meta = self._http_json(
                "GET",
                f"https://www.googleapis.com/drive/v3/files/{urllib.parse.quote(direct_id)}?{qs}",
                headers=headers,
            )
            if status != 200 or meta.get("trashed") or meta.get("mimeType") != "application/vnd.google-apps.folder":
                raise ValueError(
                    "Dossier Google Drive introuvable ou inaccessible. Vérifiez le lien/ID et que le compte connecté y a bien accès."
                )
            return meta["id"], meta.get("name") or spec

        escaped = spec.replace("'", "\\'")
        query = (
            f"name = '{escaped}' and "
            "mimeType = 'application/vnd.google-apps.folder' and trashed = false"
        )
        qs = urllib.parse.urlencode(
            {
                "q": query,
                "fields": "files(id,name)",
                "pageSize": "10",
                "orderBy": "modifiedTime desc",
                "supportsAllDrives": "true",
                "includeItemsFromAllDrives": "true",
            }
        )
        status, data = self._http_json(
            "GET",
            f"https://www.googleapis.com/drive/v3/files?{qs}",
            headers=headers,
        )
        files = [f for f in (data.get("files") or []) if f.get("id")] if status == 200 else []
        if files:
            existing_id = gd.get("folder_id")
            if existing_id:
                for candidate in files:
                    if candidate["id"] == existing_id and self._folder_has_items(existing_id, headers):
                        return candidate["id"], candidate.get("name") or spec
            for candidate in files[:5]:
                if self._folder_has_items(candidate["id"], headers):
                    return candidate["id"], candidate.get("name") or spec
            if existing_id:
                for candidate in files:
                    if candidate["id"] == existing_id:
                        return candidate["id"], candidate.get("name") or spec
            return files[0]["id"], files[0].get("name") or spec

        payload = json.dumps(
            {
                "name": spec,
                "mimeType": "application/vnd.google-apps.folder",
            }
        ).encode("utf-8")
        post_headers = dict(headers)
        post_headers["Content-Type"] = "application/json; charset=UTF-8"
        status, created = self._http_json(
            "POST",
            "https://www.googleapis.com/drive/v3/files?fields=id,name&supportsAllDrives=true",
            headers=post_headers,
            body=payload,
        )
        if status not in (200, 201) or not created.get("id"):
            raise RuntimeError(f"Impossible de créer le dossier Google Drive: {created}")
        return created["id"], created.get("name") or spec

    def set_folder(self, folder_spec: str) -> dict[str, Any]:
        folder_id, resolved_name = self.ensure_folder(folder_spec)
        cfg = self._get_cfg()
        gd = cfg.setdefault("gdrive", {})
        gd["folder_id"] = folder_id
        gd["folder_name"] = resolved_name
        cfg["storage_mode"] = "gdrive"
        self._save_cfg(cfg)
        self.invalidate_cache()
        with self._cache_lock:
            self._thumb_cache.clear()
            self._thumb_cache_bytes = 0
            self._thumb_links.clear()
        return {
            "folder_id": folder_id,
            "folder_name": resolved_name,
            "folder_url": f"https://drive.google.com/drive/folders/{folder_id}",
        }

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
            if time.time() - self._items_cache_ts < 45.0 and self._items_cache_ts > 0:
                return list(self._items_cache)

        cfg = self._get_cfg_ro()
        folder_id = cfg.get("gdrive", {}).get("folder_id")
        if not folder_id:
            return []

        token = self._get_access_token()
        headers = {"Authorization": f"Bearer {token}"}
        raw_files: list[dict[str, Any]] = []
        page_token: str | None = None
        retried_folder = False

        while True:
            params: dict[str, str] = {
                "q": f"'{folder_id}' in parents and trashed = false",
                "pageSize": "1000",
                "supportsAllDrives": "true",
                "includeItemsFromAllDrives": "true",
                "fields": (
                    "nextPageToken,files(id,name,mimeType,size,modifiedTime,thumbnailLink,"
                    "shortcutDetails(targetId,targetMimeType),"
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
            if status == 404 and not retried_folder:
                retried_folder = True
                folder_id, resolved_name = self.ensure_folder()
                cfg = self._get_cfg()
                cfg.setdefault("gdrive", {})["folder_id"] = folder_id
                cfg.setdefault("gdrive", {})["folder_name"] = resolved_name
                self._save_cfg(cfg)
                raw_files = []
                page_token = None
                continue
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
            file_id = f["id"]
            if mime_raw == "application/vnd.google-apps.shortcut":
                sc = f.get("shortcutDetails") or {}
                if sc.get("targetId"):
                    file_id = sc["targetId"]
                    mime_raw = sc.get("targetMimeType") or mime_raw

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
        if Path(clean).suffix.lower() not in SUPPORTED_EXTENSIONS and mime_type:
            base_mime = mime_type.lower().split(";")[0].strip()
            ext = _FALLBACK_MIME_EXT.get(base_mime) or mimetypes.guess_extension(base_mime)
            if not ext or ext not in SUPPORTED_EXTENSIONS:
                if base_mime.startswith("video/"):
                    ext = ".mp4"
                elif base_mime.startswith("image/"):
                    ext = ".jpg"
            if ext and ext in SUPPORTED_EXTENSIONS:
                clean = f"{Path(clean).stem}{ext}"

        info = guess_media_info(clean, mime_type)
        if not info:
            raise ValueError("Format de fichier non supporté (photos et vidéos uniquement).")
        kind, resolved_mime = info

        cfg = self._get_cfg()
        folder_id = cfg.get("gdrive", {}).get("folder_id")
        if not folder_id:
            folder_id, resolved_name = self.ensure_folder()
            cfg = self._get_cfg()
            cfg.setdefault("gdrive", {})["folder_id"] = folder_id
            cfg.setdefault("gdrive", {})["folder_name"] = resolved_name
            self._save_cfg(cfg)

        token = self._get_access_token()
        upload_url = None
        for attempt in range(2):
            meta_body = json.dumps({"name": clean, "parents": [folder_id]}).encode("utf-8")
            init_conn = http.client.HTTPSConnection("www.googleapis.com", timeout=30)
            try:
                init_conn.request(
                    "POST",
                    "/upload/drive/v3/files?uploadType=resumable&supportsAllDrives=true&fields=id,name,mimeType,size,modifiedTime",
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
                if init_resp.status == 404 and attempt == 0:
                    folder_id, resolved_name = self.ensure_folder()
                    cfg = self._get_cfg()
                    cfg.setdefault("gdrive", {})["folder_id"] = folder_id
                    cfg.setdefault("gdrive", {})["folder_name"] = resolved_name
                    self._save_cfg(cfg)
                    continue
                if init_resp.status not in (200, 201):
                    raise RuntimeError(
                        f"Initialisation upload Drive refusée ({init_resp.status}): "
                        f"{init_body.decode('utf-8', errors='replace')}"
                    )
                upload_url = init_resp.getheader("Location")
                if not upload_url:
                    raise RuntimeError("En-tête Location manquant pour l'upload Google Drive.")
                break
            finally:
                init_conn.close()

        assert upload_url is not None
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
        path = f"/drive/v3/files/{urllib.parse.quote(item_id)}?alt=media&supportsAllDrives=true"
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

        raw_ct = (resp.getheader("Content-Type") or "").split(";")[0].strip().lower()
        if not raw_ct or raw_ct in ("application/octet-stream", "binary/octet-stream") or not (
            raw_ct.startswith("video/") or raw_ct.startswith("image/")
        ):
            resolved_ct = item["mime_type"]
        else:
            resolved_ct = resp.getheader("Content-Type") or item["mime_type"]

        out_headers: dict[str, str] = {
            "Content-Type": resolved_ct,
            "Accept-Ranges": "bytes",
            "ETag": f'"{item_id}"',
            "Last-Modified": formatdate(item["mtime"], usegmt=True),
            "Cache-Control": "private, max-age=86400",
        }
        if resp.getheader("Content-Length"):
            out_headers["Content-Length"] = resp.getheader("Content-Length") or str(item["size"])
        elif resp.status == 200 and item.get("size"):
            out_headers["Content-Length"] = str(item["size"])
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

    def _fetch_fresh_thumb_link(self, item_id: str, wait_if_missing: bool = False) -> str | None:
        token = self._get_access_token()
        headers = {"Authorization": f"Bearer {token}"}
        qs = urllib.parse.urlencode({"fields": "thumbnailLink", "supportsAllDrives": "true"})
        url = f"https://www.googleapis.com/drive/v3/files/{urllib.parse.quote(item_id)}?{qs}"

        for attempt in range(2 if wait_if_missing else 1):
            status, data = self._http_json("GET", url, headers=headers, timeout=15)
            if status == 200 and data.get("thumbnailLink"):
                fresh = str(data["thumbnailLink"])
                with self._cache_lock:
                    self._thumb_links[item_id] = fresh
                return fresh
            if wait_if_missing and attempt == 0:
                time.sleep(1.2)
        return None

    def _download_thumb_bytes(self, url: str) -> tuple[bytes, str] | None:
        if not url:
            return None
        host = (urllib.parse.urlsplit(url).netloc or "").lower()
        needs_auth = any(
            host == d or host.endswith(f".{d}")
            for d in ("googleusercontent.com", "googleapis.com", "google.com")
        )
        token = self._get_access_token() if needs_auth else None

        def _fetch(with_auth: bool) -> tuple[bytes, str] | None:
            curr_url = url
            for _ in range(4):
                parts = urllib.parse.urlsplit(curr_url)
                if parts.scheme != "https" or not parts.netloc:
                    return None
                curr_host = parts.netloc
                curr_path = parts.path + (f"?{parts.query}" if parts.query else "")
                headers: dict[str, str] = {}
                if with_auth and token and (
                    curr_host.endswith(".googleusercontent.com")
                    or curr_host.endswith(".googleapis.com")
                    or curr_host.endswith(".google.com")
                    or curr_host in ("googleusercontent.com", "googleapis.com", "google.com")
                ):
                    headers["Authorization"] = f"Bearer {token}"

                conn = None
                resp = None
                for attempt in range(2):
                    conn = self._checkout_conn(curr_host, timeout=15)
                    try:
                        conn.request("GET", curr_path, headers=headers)
                        resp = conn.getresponse()
                        break
                    except (http.client.HTTPException, OSError):
                        try:
                            conn.close()
                        except Exception:
                            pass
                        conn = None
                        if attempt == 1:
                            return None
                if resp is None or conn is None:
                    return None

                if resp.status in (301, 302, 303, 307, 308):
                    loc = resp.getheader("Location")
                    resp.read()
                    if not resp.will_close:
                        self._checkin_conn(curr_host, conn)
                    else:
                        conn.close()
                    if not loc:
                        return None
                    curr_url = urllib.parse.urljoin(curr_url, loc)
                    continue

                data = resp.read()
                status = resp.status
                mime = resp.getheader("Content-Type") or "image/jpeg"
                if not resp.will_close:
                    self._checkin_conn(curr_host, conn)
                else:
                    conn.close()
                if status in (400, 401, 403):
                    raise urllib.error.HTTPError(curr_url, status, "HTTP error", None, None)  # type: ignore[arg-type]
                if status != 200 or not data:
                    return None
                return data, mime
            return None

        try:
            return _fetch(with_auth=needs_auth)
        except urllib.error.HTTPError as err:
            if needs_auth and err.code in (400, 401, 403):
                try:
                    return _fetch(with_auth=False)
                except Exception:
                    return None
            return None
        except Exception:
            return None

    def get_thumbnail(self, item_id: str, size: int = 480) -> tuple[bytes, str] | None:
        req_size = max(220, min(2160, int(size or 480)))
        cache_key = f"{item_id}:{req_size}"

        with self._cache_lock:
            cached = self._thumb_cache.get(cache_key)
            if cached:
                self._thumb_cache.move_to_end(cache_key)
                return cached
            link = self._thumb_links.get(item_id)

        if not link:
            try:
                link = self._fetch_fresh_thumb_link(item_id, wait_if_missing=True)
            except Exception:
                link = None
        if not link:
            return None

        result = self._download_thumb_bytes(_resize_drive_thumb_url(link, req_size))
        if result is None:
            try:
                fresh = self._fetch_fresh_thumb_link(item_id, wait_if_missing=False)
            except Exception:
                fresh = None
            if fresh:
                result = self._download_thumb_bytes(_resize_drive_thumb_url(fresh, req_size))
        if not result:
            return None

        data, mime = result
        max_thumb_cache_bytes = 16 * 1024 * 1024
        if len(data) <= 4 * 1024 * 1024:
            with self._cache_lock:
                old = self._thumb_cache.pop(cache_key, None)
                if old is not None:
                    self._thumb_cache_bytes -= len(old[0])
                self._thumb_cache[cache_key] = (data, mime)
                self._thumb_cache_bytes += len(data)
                self._thumb_cache.move_to_end(cache_key)
                while len(self._thumb_cache) > 120 or self._thumb_cache_bytes > max_thumb_cache_bytes:
                    _, (evicted_data, _) = self._thumb_cache.popitem(last=False)
                    self._thumb_cache_bytes -= len(evicted_data)
        return data, mime

    def delete(self, item_id: str) -> bool:
        if not self.get_by_id(item_id):
            return False
        token = self._get_access_token()
        payload = json.dumps({"trashed": True}).encode("utf-8")
        status, _ = self._http_json(
            "PATCH",
            f"https://www.googleapis.com/drive/v3/files/{urllib.parse.quote(item_id)}?supportsAllDrives=true",
            headers={
                "Authorization": f"Bearer {token}",
                "Content-Type": "application/json; charset=UTF-8",
            },
            body=payload,
        )
        if status in (200, 204):
            self.invalidate_cache()
            with self._cache_lock:
                self._thumb_links.pop(item_id, None)
                stale_keys = [k for k in self._thumb_cache if k == item_id or k.startswith(f"{item_id}:")]
                for k in stale_keys:
                    evicted = self._thumb_cache.pop(k, None)
                    if evicted is not None:
                        self._thumb_cache_bytes -= len(evicted[0])
            return True
        return False
