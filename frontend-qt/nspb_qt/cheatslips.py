"""CheatSlips v1 API client and secure local API token storage (no PySide6 dependency).

Stores the optional CheatSlips API token in a dedicated file (`cheatslips_token.dat`) under the
launcher state directory — never inside `state.json`, `.cheats-fetch.json`, logs, or diagnostics.
On Windows the file payload is encrypted with DPAPI (`CryptProtectData`); on POSIX systems it is
written atomically with `0o600` permissions.
"""
from __future__ import annotations

import ctypes
from dataclasses import dataclass, field
import http.client
import json
import os
from pathlib import Path
import re
import sys
import tempfile
from typing import Any, Callable
import urllib.error
import urllib.parse
import urllib.request

DEFAULT_TIMEOUT = 12.0
TOKEN_FILENAME = 'cheatslips_token.dat'
TOKEN_HEADER_PLAIN = b'nx2apple-token-v1:'
TOKEN_HEADER_DPAPI = b'nx2apple-dpapi-v1:'
TOKEN_MAX_BYTES = 16 * 1024
RESPONSE_MAX_BYTES = 4 * 1024 * 1024  # 4 MiB matching FILE_MAX

CHEATSLIPS_ORIGIN = 'https://www.cheatslips.com'
CHEATSLIPS_REGISTER_URL = 'https://www.cheatslips.com/register'
CHEATSLIPS_API_BASE = 'https://www.cheatslips.com/api/v1'
USER_AGENT = 'NX2Apple-CheatFetch/1.0'

SLUG_RE = re.compile(r'^[A-Za-z0-9._-]+$')
CRYPTPROTECT_UI_FORBIDDEN = 0x1


class _DATA_BLOB(ctypes.Structure):
    """Windows DPAPI CRYPTOAPI_BLOB layout (32-bit cbData + pointer pbData)."""

    _fields_ = [
        ('cbData', ctypes.c_uint32),
        ('pbData', ctypes.POINTER(ctypes.c_char)),
    ]


class CheatSlipsError(RuntimeError):
    """Raised when CheatSlips login or token operations fail."""


@dataclass
class CheatSlipsResult:
    """Outcome of querying CheatSlips for a (title_id, build_id) pair."""

    status: str  # fetched | available_needs_token | token_invalid | rate_limited | not_found | network_error
    entries: list[Any] = field(default_factory=list)
    available_count: int = 0
    page_url: str = ''
    slug: str = ''


def safe_game_url(slug: str | None) -> str:
    """Build a validated CheatSlips game URL, falling back to the site root if slug is invalid."""
    s = (slug or '').strip()
    if s and s not in ('.', '..') and SLUG_RE.match(s):
        return f'{CHEATSLIPS_ORIGIN}/game/{s}'
    return f'{CHEATSLIPS_ORIGIN}/'


def is_safe_cheatslips_url(url: str | None) -> bool:
    """Return True only when url is a clean https://www.cheatslips.com URL with no traversal or userinfo."""
    s = (url or '').strip()
    if not s or '\\' in s:
        return False
    if any(ch.isspace() or ord(ch) < 0x20 or ord(ch) == 0x7F for ch in s):
        return False
    try:
        parsed = urllib.parse.urlsplit(s)
        port = parsed.port
    except ValueError:
        return False
    if parsed.scheme != 'https':
        return False
    if parsed.hostname != 'www.cheatslips.com':
        return False
    if parsed.username is not None or parsed.password is not None:
        return False
    if port not in (None, 443):
        return False
    raw_path = parsed.path or '/'
    unquoted_path = urllib.parse.unquote(raw_path)
    if '\\' in unquoted_path or any(ord(ch) < 0x20 or ord(ch) == 0x7F for ch in unquoted_path):
        return False
    for path_variant in (raw_path, unquoted_path):
        if any(seg == '..' for seg in path_variant.split('/')):
            return False
    return True


# ---------------------------------------------------------------------------
# DPAPI helpers (Windows 64-bit safe) & atomic 0o600 token persistence
# ---------------------------------------------------------------------------

def _configure_dpapi_dlls(crypt32: Any, kernel32: Any) -> tuple[Any, Any, Any]:
    """Configure explicit ctypes argtypes/restype for 64-bit safe DPAPI calls."""
    blob_ptr = ctypes.POINTER(_DATA_BLOB)

    protect = crypt32.CryptProtectData
    protect.argtypes = [
        blob_ptr,
        ctypes.c_wchar_p,
        blob_ptr,
        ctypes.c_void_p,
        ctypes.c_void_p,
        ctypes.c_uint32,
        blob_ptr,
    ]
    protect.restype = ctypes.c_int

    unprotect = crypt32.CryptUnprotectData
    unprotect.argtypes = [
        blob_ptr,
        ctypes.POINTER(ctypes.c_wchar_p),
        blob_ptr,
        ctypes.c_void_p,
        ctypes.c_void_p,
        ctypes.c_uint32,
        blob_ptr,
    ]
    unprotect.restype = ctypes.c_int

    local_free = kernel32.LocalFree
    local_free.argtypes = [ctypes.c_void_p]
    local_free.restype = ctypes.c_void_p

    return protect, unprotect, local_free


def _get_dpapi_funcs() -> tuple[Any, Any, Any]:
    crypt32 = ctypes.WinDLL('crypt32', use_last_error=True)  # type: ignore[attr-defined]
    kernel32 = ctypes.WinDLL('kernel32', use_last_error=True)  # type: ignore[attr-defined]
    return _configure_dpapi_dlls(crypt32, kernel32)


def _dpapi_protect(data: bytes) -> bytes:
    """Encrypt bytes with Windows DPAPI (CurrentUser scope, no UI)."""
    protect, _, local_free = _get_dpapi_funcs()

    buf = ctypes.create_string_buffer(data, len(data))
    in_blob = _DATA_BLOB(len(data), ctypes.cast(buf, ctypes.POINTER(ctypes.c_char)))
    out_blob = _DATA_BLOB()

    ok = protect(
        ctypes.byref(in_blob),
        'NX2Apple CheatSlips Token',
        None,
        None,
        None,
        CRYPTPROTECT_UI_FORBIDDEN,
        ctypes.byref(out_blob),
    )
    if not ok:
        raise OSError(f'CryptProtectData failed (error {ctypes.get_last_error()})')
    try:
        return ctypes.string_at(out_blob.pbData, out_blob.cbData)
    finally:
        if out_blob.pbData:
            local_free(ctypes.cast(out_blob.pbData, ctypes.c_void_p))


def _dpapi_unprotect(data: bytes) -> bytes | None:
    """Decrypt Windows DPAPI bytes (CurrentUser scope, no UI). Returns None for empty input."""
    if not data:
        return None
    _, unprotect, local_free = _get_dpapi_funcs()

    buf = ctypes.create_string_buffer(data, len(data))
    in_blob = _DATA_BLOB(len(data), ctypes.cast(buf, ctypes.POINTER(ctypes.c_char)))
    out_blob = _DATA_BLOB()

    ok = unprotect(
        ctypes.byref(in_blob),
        None,
        None,
        None,
        None,
        CRYPTPROTECT_UI_FORBIDDEN,
        ctypes.byref(out_blob),
    )
    if not ok:
        raise OSError(f'CryptUnprotectData failed (error {ctypes.get_last_error()})')
    try:
        return ctypes.string_at(out_blob.pbData, out_blob.cbData)
    finally:
        if out_blob.pbData:
            local_free(ctypes.cast(out_blob.pbData, ctypes.c_void_p))


def _atomic_write_secret(path: Path, data: bytes) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=f'.{path.name}.', suffix='.tmp', dir=str(path.parent))
    fd_owned = True
    try:
        if sys.platform != 'win32':
            try:
                os.fchmod(fd, 0o600)
            except (AttributeError, OSError):
                os.chmod(tmp_name, 0o600)
        f = os.fdopen(fd, 'wb')
        fd_owned = False
        with f:
            f.write(data)
        if sys.platform != 'win32':
            try:
                os.chmod(tmp_name, 0o600)
            except OSError:
                pass
        os.replace(tmp_name, path)
    except BaseException:
        if fd_owned:
            try:
                os.close(fd)
            except OSError:
                pass
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise


def token_path(state_dir: Path | None = None) -> Path:
    """Return the isolated CheatSlips token file path (`<state_dir>/cheatslips_token.dat`)."""
    if state_dir is None:
        from . import library as lib
        state_dir = lib.default_state_dir()
    return Path(state_dir) / TOKEN_FILENAME


def save_token(token: str, state_dir: Path | None = None) -> None:
    """Persist the CheatSlips API token securely in `cheatslips_token.dat`."""
    clean = (token or '').strip()
    if not clean:
        raise ValueError('CheatSlips token must not be empty')
    raw = clean.encode('utf-8')
    if len(raw) > TOKEN_MAX_BYTES:
        raise ValueError('CheatSlips token exceeds maximum allowed size')
    if sys.platform == 'win32':
        payload = TOKEN_HEADER_DPAPI + _dpapi_protect(raw)
    else:
        payload = TOKEN_HEADER_PLAIN + raw
    _atomic_write_secret(token_path(state_dir), payload)


def load_token(state_dir: Path | None = None) -> str | None:
    """Load the saved CheatSlips API token, or return None if absent/unreadable."""
    p = token_path(state_dir)
    if not p.is_file() or p.is_symlink():
        return None
    try:
        if p.stat().st_size > TOKEN_MAX_BYTES + 4096:
            return None
        raw = p.read_bytes()
    except OSError:
        return None
    if raw.startswith(TOKEN_HEADER_DPAPI):
        if sys.platform != 'win32':
            return None
        try:
            dec = _dpapi_unprotect(raw[len(TOKEN_HEADER_DPAPI):])
            if not dec:
                return None
            plain = dec.decode('utf-8', errors='strict').strip()
            return plain or None
        except (OSError, UnicodeDecodeError):
            return None
    if raw.startswith(TOKEN_HEADER_PLAIN):
        try:
            plain = raw[len(TOKEN_HEADER_PLAIN):].decode('utf-8', errors='strict').strip()
            return plain or None
        except UnicodeDecodeError:
            return None
    return None


def clear_token(state_dir: Path | None = None) -> None:
    """Remove the saved CheatSlips API token file if present."""
    try:
        token_path(state_dir).unlink(missing_ok=True)
    except OSError:
        pass


def has_token(state_dir: Path | None = None) -> bool:
    """Return True if a non-empty CheatSlips API token is stored."""
    return bool(load_token(state_dir))


# ---------------------------------------------------------------------------
# CheatSlips v1 HTTP API client
# ---------------------------------------------------------------------------

def _default_urlopen(req: urllib.request.Request, timeout: float):
    return urllib.request.urlopen(req, timeout=timeout)


def _extract_error_message(body_bytes: bytes) -> str:
    try:
        obj = json.loads(body_bytes.decode('utf-8', errors='replace'))
        if isinstance(obj, dict):
            for key in ('message', 'error', 'detail'):
                val = obj.get(key)
                if isinstance(val, str) and val.strip():
                    return val.strip()[:240]
    except ValueError:
        pass
    return ''


def _extract_slug_from_bytes(body_bytes: bytes) -> str:
    try:
        obj = json.loads(body_bytes.decode('utf-8', errors='replace'))
        if isinstance(obj, dict) and isinstance(obj.get('slug'), str):
            return obj['slug'].strip()
    except ValueError:
        pass
    return ''


def login_for_token(
    email: str,
    password: str,
    *,
    timeout: float = DEFAULT_TIMEOUT,
    urlopen: Callable[..., Any] | None = None,
) -> str:
    """Authenticate once with CheatSlips email/password and return the API token.

    Never logs or includes the password in raised exceptions.
    """
    clean_email = (email or '').strip()
    if not clean_email or not password:
        raise CheatSlipsError('Email and password are required')

    opener = urlopen or _default_urlopen
    payload = json.dumps({'email': clean_email, 'password': password}).encode('utf-8')
    req = urllib.request.Request(
        f'{CHEATSLIPS_API_BASE}/token',
        data=payload,
        method='POST',
        headers={
            'User-Agent': USER_AGENT,
            'Content-Type': 'application/json',
            'Accept': 'application/json',
        },
    )
    try:
        with opener(req, timeout=timeout) as resp:
            status_code = getattr(resp, 'status', 200)
            body = resp.read(65536)
            if status_code != 200:
                msg = _extract_error_message(body) or f'HTTP {status_code}'
                raise CheatSlipsError(msg)
    except urllib.error.HTTPError as exc:
        body = b''
        try:
            body = exc.read(65536)
        except Exception:
            pass
        msg = _extract_error_message(body) or f'HTTP {exc.code}'
        raise CheatSlipsError(msg) from None
    except (urllib.error.URLError, http.client.HTTPException, TimeoutError, OSError) as exc:
        reason = getattr(exc, 'reason', None) or str(exc) or 'Network error'
        raise CheatSlipsError(str(reason)[:240]) from None

    try:
        obj = json.loads(body.decode('utf-8', errors='replace'))
    except ValueError:
        raise CheatSlipsError('Invalid response from CheatSlips') from None

    if not isinstance(obj, dict):
        raise CheatSlipsError('Invalid response from CheatSlips')
    tok = obj.get('token')
    if isinstance(tok, str) and tok.strip():
        return tok.strip()
    msg = _extract_error_message(body) or 'No token returned by CheatSlips'
    raise CheatSlipsError(msg)


def fetch_cheatslips(
    title_id: str,
    build_id: str,
    *,
    token: str | None = None,
    timeout: float = DEFAULT_TIMEOUT,
    urlopen: Callable[..., Any] | None = None,
) -> CheatSlipsResult:
    """Query CheatSlips v1 API for (title_id, build_id), anonymously or with X-API-TOKEN."""
    from .cheats import CheatFiles, normalize_hex16

    tid = normalize_hex16(title_id)
    bid = normalize_hex16(build_id, allow32=True)
    if not tid or not bid:
        return CheatSlipsResult(status='not_found')

    opener = urlopen or _default_urlopen
    clean_tok = (token or '').strip()
    headers = {
        'User-Agent': USER_AGENT,
        'Accept': 'application/json',
    }
    if clean_tok:
        headers['X-API-TOKEN'] = clean_tok

    url = f'{CHEATSLIPS_API_BASE}/cheats/{tid}/{bid}'
    req = urllib.request.Request(url, headers=headers)

    try:
        with opener(req, timeout=timeout) as resp:
            status_code = getattr(resp, 'status', 200)
            if status_code == 404:
                return CheatSlipsResult(status='not_found')
            if status_code in (401, 403):
                return CheatSlipsResult(status='token_invalid' if clean_tok else 'not_found')
            if status_code == 429:
                body_429 = resp.read(65536)
                slug_429 = _extract_slug_from_bytes(body_429)
                return CheatSlipsResult(
                    status='rate_limited',
                    page_url=safe_game_url(slug_429) if slug_429 else '',
                    slug=slug_429,
                )
            if status_code != 200:
                return CheatSlipsResult(status='network_error')
            raw_bytes = resp.read(RESPONSE_MAX_BYTES + 1)
            if len(raw_bytes) > RESPONSE_MAX_BYTES:
                return CheatSlipsResult(status='network_error')
    except urllib.error.HTTPError as exc:
        if exc.code == 404:
            return CheatSlipsResult(status='not_found')
        if exc.code in (401, 403):
            return CheatSlipsResult(status='token_invalid' if clean_tok else 'not_found')
        if exc.code == 429:
            body_429 = b''
            try:
                body_429 = exc.read(65536)
            except Exception:
                pass
            slug_429 = _extract_slug_from_bytes(body_429)
            return CheatSlipsResult(
                status='rate_limited',
                page_url=safe_game_url(slug_429) if slug_429 else '',
                slug=slug_429,
            )
        return CheatSlipsResult(status='network_error')
    except (urllib.error.URLError, http.client.HTTPException, TimeoutError, OSError, ValueError):
        return CheatSlipsResult(status='network_error')

    try:
        obj = json.loads(raw_bytes.decode('utf-8', errors='replace'))
    except ValueError:
        return CheatSlipsResult(status='network_error')

    if not isinstance(obj, dict):
        return CheatSlipsResult(status='network_error')

    raw_slug = obj.get('slug') if isinstance(obj.get('slug'), str) else ''
    s_strip = raw_slug.strip()
    slug = s_strip if (s_strip and s_strip not in ('.', '..') and SLUG_RE.match(s_strip)) else ''
    page_url = safe_game_url(raw_slug)

    cheats_list = obj.get('cheats')
    if not isinstance(cheats_list, list) or not cheats_list:
        return CheatSlipsResult(status='not_found', page_url=page_url, slug=slug)

    parsed_entries = []
    seen_keys: set[str] = set()
    saw_placeholder = False
    for entry in cheats_list:
        if not isinstance(entry, dict):
            continue
        content = entry.get('content')
        if not isinstance(content, str):
            continue
        trimmed = content.strip()
        if trimmed.lower().startswith('please register'):
            saw_placeholder = True
            continue
        if clean_tok and trimmed:
            for item in CheatFiles.parse_txt(content):
                if not item.is_valid:
                    continue
                k = item.cheat_key.lower()
                if k not in seen_keys:
                    seen_keys.add(k)
                    parsed_entries.append(item)

    if parsed_entries:
        return CheatSlipsResult(
            status='fetched',
            entries=parsed_entries,
            available_count=len(parsed_entries),
            page_url=page_url,
            slug=slug,
        )

    # With a configured token, empty/malformed entries that are NOT a registration placeholder mean not_found.
    if clean_tok and not saw_placeholder:
        return CheatSlipsResult(status='not_found', page_url=page_url, slug=slug)

    title_count = 0
    for entry in cheats_list:
        if not isinstance(entry, dict):
            continue
        titles = entry.get('titles')
        if isinstance(titles, list):
            title_count += sum(1 for t in titles if isinstance(t, str) and t.strip())
    avail_count = title_count if title_count > 0 else len(cheats_list)

    return CheatSlipsResult(
        status='available_needs_token',
        entries=[],
        available_count=avail_count,
        page_url=page_url,
        slug=slug,
    )
