"""Amiibo catalog fetching, deterministic 540-byte NTAG215 generation, local library, and iOS sync.

Mirrors the Mac Swift launcher's Amiibo library feature in pure Python without depending on PySide6,
so headless CI suites can exercise every byte-level and path-safety invariant directly.
"""
from __future__ import annotations

from dataclasses import dataclass, field
import gzip
import hashlib
import http.client
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time
from typing import Any, Callable
import urllib.error
import urllib.request

AMIIBO_JSON_URL = 'https://raw.githubusercontent.com/N3evin/AmiiboAPI/master/database/amiibo.json'
GAMES_INFO_JSON_URL = 'https://raw.githubusercontent.com/N3evin/AmiiboAPI/master/database/games_info.json'

CACHE_TTL_SECONDS = 7 * 24 * 60 * 60
DEFAULT_FETCH_TIMEOUT = 20.0
USER_AGENT = 'NX2Apple-Amiibo/1.0'

NTAG215_SIZE = 540
IMPORT_MIN_SIZE = 520
IMPORT_MAX_SIZE = 4096
NTAG215_CC_MAGIC = b'\xF1\x10\xFF\xEE'
AMIIBO_TAIL_MARKER = 0x02

_HEX16_RE = re.compile(r'^[0-9a-fA-F]{16}$')
_UNSAFE_FILENAME_CHARS = ('/', '\\', ':', '\x00')
_SWITCH_PLATFORM_KEYS = ('gamesSwitch', 'gamesSwitch2')

SHELL_BUNDLE_PREFIX = 'org.nxnative.shell'

REQUIRED_L10N_KEYS: tuple[str, ...] = (
    'amiibo.title',
    'amiibo.menuButton',
    'amiibo.subtitle',
    'amiibo.compatibleCount',
    'amiibo.localCount',
    'amiibo.searchPlaceholder',
    'amiibo.filterCompatible',
    'amiibo.filterAll',
    'amiibo.filterLocal',
    'amiibo.refresh',
    'amiibo.loading',
    'amiibo.loadFailed',
    'amiibo.selectAllCompatible',
    'amiibo.generateSelected',
    'amiibo.importBin',
    'amiibo.openFolder',
    'amiibo.pushToPhone',
    'amiibo.pushing',
    'amiibo.pushedDone',
    'amiibo.pushNoDevice',
    'amiibo.pushFailed',
    'amiibo.generatedDone',
    'amiibo.importedDone',
    'amiibo.emptyCompatible',
    'amiibo.emptyLocal',
    'amiibo.remove',
    'amiibo.done',
    'amiibo.usage',
    'amiibo.readyBadge',
)


class AmiiboCatalogError(RuntimeError):
    """Raised when the Amiibo catalog cannot be fetched and no cached copy is available."""


@dataclass(frozen=True)
class AmiiboEntry:
    id_hex: str
    name: str
    character: str = ''
    amiibo_series: str = ''
    game_series: str = ''
    amiibo_type: str = ''
    usage: str = ''
    compatible_title_ids: frozenset[str] = field(default_factory=frozenset)

    @property
    def filename(self) -> str:
        return sanitize_amiibo_filename(self.name, self.id_hex)


@dataclass(frozen=True)
class AmiiboCatalog:
    entries: tuple[AmiiboEntry, ...]
    usage_by_title: dict[str, dict[str, str]]
    from_cache: bool = False
    stale_fallback: bool = False
    fetched_at: float = 0.0

    def compatible_for(self, title_id: str) -> list[AmiiboEntry]:
        """Return Amiibo compatible with `title_id`, populated with that game's usage text."""
        tid = normalize_title_id(title_id)
        if not tid:
            return []
        usage_map = self.usage_by_title.get(tid, {})
        out: list[AmiiboEntry] = []
        for entry in self.entries:
            if tid in entry.compatible_title_ids or entry.id_hex in usage_map:
                out.append(
                    AmiiboEntry(
                        id_hex=entry.id_hex,
                        name=entry.name,
                        character=entry.character,
                        amiibo_series=entry.amiibo_series,
                        game_series=entry.game_series,
                        amiibo_type=entry.amiibo_type,
                        usage=usage_map.get(entry.id_hex, ''),
                        compatible_title_ids=entry.compatible_title_ids,
                    )
                )
        out.sort(key=lambda e: (e.name.lower(), e.id_hex))
        return out

    def all_entries_for(self, title_id: str) -> list[AmiiboEntry]:
        """Return all valid catalog entries, attaching per-game usage when compatible with `title_id`."""
        tid = normalize_title_id(title_id)
        usage_map = self.usage_by_title.get(tid, {}) if tid else {}
        out: list[AmiiboEntry] = []
        for entry in self.entries:
            usage = usage_map.get(entry.id_hex, '')
            if usage != entry.usage:
                out.append(
                    AmiiboEntry(
                        id_hex=entry.id_hex,
                        name=entry.name,
                        character=entry.character,
                        amiibo_series=entry.amiibo_series,
                        game_series=entry.game_series,
                        amiibo_type=entry.amiibo_type,
                        usage=usage,
                        compatible_title_ids=entry.compatible_title_ids,
                    )
                )
            else:
                out.append(entry)
        out.sort(key=lambda e: (e.name.lower(), e.id_hex))
        return out


@dataclass(frozen=True)
class LocalAmiiboFile:
    filename: str
    path: str
    size: int
    id_hex: str
    mtime: float = 0.0


@dataclass(frozen=True)
class InstalledDeviceApp:
    bundle_id: str
    name: str = ''


@dataclass(frozen=True)
class AmiiboSyncTarget:
    device_id: str
    device_name: str
    bundle_id: str
    is_shared_shell: bool
    remote_dir: str


@dataclass(frozen=True)
class AmiiboSyncResult:
    ok: bool
    pushed_count: int = 0
    total_count: int = 0
    target: AmiiboSyncTarget | None = None
    error: str = ''
    no_device: bool = False


# ---------------------------------------------------------------------------
# Normalization & atomic file helpers
# ---------------------------------------------------------------------------

def normalize_title_id(raw: str | None) -> str:
    """Normalize a 16-hex Switch title ID to uppercase, or return '' if invalid."""
    s = (raw or '').strip()
    if s.startswith(('0x', '0X')):
        s = s[2:]
    if not _HEX16_RE.match(s):
        return ''
    return s.upper()


def normalize_amiibo_id(raw: str | None) -> str:
    """Validate and normalize an Amiibo 64-bit ID to 16 lowercase hex chars ending in `02`."""
    s = (raw or '').strip()
    if s.startswith(('0x', '0X')):
        s = s[2:]
    s = s.lower()
    if not _HEX16_RE.match(s):
        raise ValueError(f'Invalid Amiibo ID (expected 16 hex digits): {raw!r}')
    if int(s[14:16], 16) != AMIIBO_TAIL_MARKER:
        raise ValueError(f'Invalid Amiibo ID tail byte (expected 0x02): {raw!r}')
    return s


def try_normalize_amiibo_id(raw: str | None) -> str | None:
    try:
        return normalize_amiibo_id(raw)
    except ValueError:
        return None


def _atomic_write_bytes(path: Path, data: bytes) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=f'.{path.name}.', suffix='.tmp', dir=str(path.parent))
    try:
        with os.fdopen(fd, 'wb') as f:
            f.write(data)
            f.flush()
            try:
                os.fsync(f.fileno())
            except OSError:
                pass
        os.replace(tmp_name, path)
    except BaseException:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise


# ---------------------------------------------------------------------------
# Deterministic 540-byte NTAG215 generator & filename sanitizer
# ---------------------------------------------------------------------------

def generate_ntag215_bytes(id_hex: str) -> bytes:
    """Generate a deterministic 540-byte virtual NTAG215 `.bin` matching the Mac Swift generator."""
    norm = normalize_amiibo_id(id_hex)
    digest = hashlib.sha256(('NX2Apple-NTAG215:' + norm).encode('utf-8')).digest()
    uid = bytes([0x04]) + digest[:6]
    bcc0 = 0x88 ^ uid[0] ^ uid[1] ^ uid[2]
    bcc1 = uid[3] ^ uid[4] ^ uid[5] ^ uid[6]

    buf = bytearray(NTAG215_SIZE)
    buf[0x00:0x03] = uid[0:3]
    buf[0x03] = bcc0
    buf[0x04:0x08] = uid[3:7]
    buf[0x08] = bcc1
    buf[0x09] = 0x48
    buf[0x0A:0x0C] = b'\x0F\xE0'
    buf[0x0C:0x10] = NTAG215_CC_MAGIC
    buf[0x10:0x13] = b'\xA5\x01\x02'
    buf[0x54:0x5C] = bytes.fromhex(norm)
    return bytes(buf)


def sanitize_amiibo_filename(name: str, id_hex: str) -> str:
    """Build a safe ASCII filename `<Stem>_<id_hex[8:14]>.bin` matching the Mac Swift launcher."""
    norm = normalize_amiibo_id(id_hex)
    chars: list[str] = []
    prev_sep = False
    for ch in (name or ''):
        if ('A' <= ch <= 'Z') or ('a' <= ch <= 'z') or ('0' <= ch <= '9'):
            chars.append(ch)
            prev_sep = False
        elif ch in (' ', '-', '_', '\t'):
            if chars and not prev_sep:
                chars.append('_')
                prev_sep = True
    stem = ''.join(chars).strip('_')[:48].rstrip('_')
    if not stem:
        stem = 'amiibo'
    return f'{stem}_{norm[8:14]}.bin'


def validate_amiibo_bin(data: bytes) -> tuple[bool, str]:
    """Validate raw Amiibo `.bin` bytes. Returns `(True, id_hex_lower)` or `(False, reason)`."""
    if not isinstance(data, (bytes, bytearray)):
        return False, 'Invalid data buffer'
    size = len(data)
    if size < IMPORT_MIN_SIZE or size > IMPORT_MAX_SIZE:
        return False, f'Invalid Amiibo file size ({size} bytes, expected {IMPORT_MIN_SIZE}..{IMPORT_MAX_SIZE})'
    if bytes(data[0x0C:0x10]) != NTAG215_CC_MAGIC:
        return False, 'Missing NTAG215 capability container magic (F1 10 FF EE)'
    if data[0x5B] != AMIIBO_TAIL_MARKER:
        return False, f'Invalid Amiibo character ID marker at 0x5B (0x{data[0x5B]:02X})'
    return True, bytes(data[0x54:0x5C]).hex().lower()


def _validate_safe_bin_filename(filename: str) -> str:
    """Ensure `filename` is a single non-hidden `.bin` basename with no traversal characters."""
    raw = (filename or '').strip()
    if not raw or raw in ('.', '..') or raw.startswith('.'):
        raise ValueError(f'Unsafe Amiibo filename: {filename!r}')
    if any(ch in raw for ch in _UNSAFE_FILENAME_CHARS):
        raise ValueError(f'Path separator or drive marker in Amiibo filename: {filename!r}')
    if '..' in raw:
        raise ValueError(f'Traversal sequence in Amiibo filename: {filename!r}')
    if not raw.lower().endswith('.bin'):
        raise ValueError(f'Amiibo filename must end with .bin: {filename!r}')
    return raw


def _sanitize_import_filename(raw_name: str, id_hex: str) -> str:
    """Produce a safe `.bin` filename for an imported file while preventing traversal."""
    base = (raw_name or '').strip()
    if not base or any(ch in base for ch in _UNSAFE_FILENAME_CHARS) or base in ('.', '..') or base.startswith('.'):
        return sanitize_amiibo_filename('amiibo', id_hex)
    if '..' in base:
        return sanitize_amiibo_filename('amiibo', id_hex)
    stem = base[:-4] if base.lower().endswith('.bin') else base
    if not stem or not re.fullmatch(r'[A-Za-z0-9._ -]+', stem):
        return sanitize_amiibo_filename(stem, id_hex)
    clean_stem = stem.strip(' .')[:80]
    if not clean_stem or '..' in clean_stem:
        return sanitize_amiibo_filename('amiibo', id_hex)
    return f'{clean_stem}.bin'


# ---------------------------------------------------------------------------
# Directory layout & local `.bin` operations
# ---------------------------------------------------------------------------

def default_cache_dir(state_dir: Path | str | None = None) -> Path:
    if state_dir is None:
        from . import library as lib
        state_dir = lib.default_state_dir()
    return Path(state_dir) / 'cache' / 'amiibo'


def game_amiibo_dir(
    title_id: str,
    *,
    data_dir: Path | str | None = None,
    state_dir: Path | str | None = None,
) -> Path:
    """Return `<data_dir>/<TITLE_ID>/amiibo` (defaults to `<state_dir>/games/<TITLE_ID>/amiibo`)."""
    tid = normalize_title_id(title_id)
    if not tid:
        raise ValueError(f'Invalid Switch title ID: {title_id!r}')
    if data_dir is not None:
        root = Path(data_dir)
    else:
        if state_dir is None:
            from . import library as lib
            state_dir = lib.default_state_dir()
        root = Path(state_dir) / 'games'
    return root / tid / 'amiibo'


def list_local_amiibo(dest_dir: Path | str) -> list[LocalAmiiboFile]:
    """List valid `.bin` Amiibo files inside `dest_dir`, skipping symlinks and invalid dumps."""
    folder = Path(dest_dir)
    if not folder.is_dir() or folder.is_symlink():
        return []
    out: list[LocalAmiiboFile] = []
    try:
        resolved_root = folder.resolve()
        items = sorted(folder.iterdir(), key=lambda p: p.name.lower())
    except OSError:
        return []
    for p in items:
        if p.name.startswith('.') or not p.name.lower().endswith('.bin'):
            continue
        if p.is_symlink() or not p.is_file():
            continue
        try:
            if p.resolve().parent != resolved_root:
                continue
            st = p.stat()
            if st.st_size < IMPORT_MIN_SIZE or st.st_size > IMPORT_MAX_SIZE:
                continue
            raw = p.read_bytes()
        except OSError:
            continue
        ok, id_or_err = validate_amiibo_bin(raw)
        if not ok:
            continue
        out.append(
            LocalAmiiboFile(
                filename=p.name,
                path=str(p),
                size=len(raw),
                id_hex=id_or_err,
                mtime=st.st_mtime,
            )
        )
    return out


def generate_amiibo_to_dir(entries: list[AmiiboEntry], dest_dir: Path | str) -> list[Path]:
    """Generate 540-byte `.bin` files for each entry atomically into `dest_dir`."""
    folder = Path(dest_dir)
    folder.mkdir(parents=True, exist_ok=True)
    resolved_root = folder.resolve()
    written: list[Path] = []
    for entry in entries:
        data = generate_ntag215_bytes(entry.id_hex)
        fname = _validate_safe_bin_filename(sanitize_amiibo_filename(entry.name, entry.id_hex))
        target = folder / fname
        if target.is_symlink():
            raise ValueError(f'Refusing to overwrite symlink: {target}')
        if target.parent.resolve() != resolved_root:
            raise ValueError(f'Path escapes destination directory: {target}')
        _atomic_write_bytes(target, data)
        written.append(target)
    return written


def import_amiibo_bins(
    src_paths: list[str | os.PathLike[str]],
    dest_dir: Path | str,
) -> tuple[list[Path], list[tuple[str, str]]]:
    """Validate and copy user-supplied `.bin` files into `dest_dir`.

    Returns `(imported_paths, errors)` where each error is `(source_path, reason)`.
    """
    folder = Path(dest_dir)
    folder.mkdir(parents=True, exist_ok=True)
    resolved_root = folder.resolve()
    imported: list[Path] = []
    errors: list[tuple[str, str]] = []

    for raw_src in src_paths:
        src_str = str(raw_src)
        src = Path(raw_src)
        if src.is_symlink():
            errors.append((src_str, 'Refusing symlink source'))
            continue
        if not src.is_file():
            errors.append((src_str, 'File not found'))
            continue
        try:
            st = src.stat()
            if st.st_size < IMPORT_MIN_SIZE or st.st_size > IMPORT_MAX_SIZE:
                errors.append((src_str, f'Invalid Amiibo file size ({st.st_size} bytes)'))
                continue
            with src.open('rb') as f:
                data = f.read(IMPORT_MAX_SIZE + 1)
        except OSError as exc:
            errors.append((src_str, str(exc)))
            continue

        ok, id_or_err = validate_amiibo_bin(data)
        if not ok:
            errors.append((src_str, id_or_err))
            continue

        safe_name = _validate_safe_bin_filename(_sanitize_import_filename(src.name, id_or_err))
        target = folder / safe_name
        if target.is_symlink():
            errors.append((src_str, 'Refusing to overwrite symlink target'))
            continue
        if target.parent.resolve() != resolved_root:
            errors.append((src_str, 'Target path escapes Amiibo directory'))
            continue
        try:
            _atomic_write_bytes(target, data)
            imported.append(target)
        except OSError as exc:
            errors.append((src_str, str(exc)))

    return imported, errors


def remove_local_amiibo(dest_dir: Path | str, filename: str) -> bool:
    """Safely delete one local `.bin` file inside `dest_dir`, rejecting traversal and symlinks."""
    safe_name = _validate_safe_bin_filename(filename)
    folder = Path(dest_dir)
    if not folder.is_dir() or folder.is_symlink():
        return False
    target = folder / safe_name
    if target.is_symlink() or not target.is_file():
        return False
    if target.resolve().parent != folder.resolve():
        raise ValueError(f'Path escapes Amiibo directory: {filename!r}')
    try:
        target.unlink()
        return True
    except OSError:
        return False


# ---------------------------------------------------------------------------
# AmiiboAPI JSON parser & 7-day disk cache
# ---------------------------------------------------------------------------

def _lookup_hex_table(table: dict[str, Any], hex_key: str) -> str:
    if not isinstance(table, dict):
        return ''
    k_lower = hex_key.lower()
    for cand in (f'0x{k_lower}', k_lower, f'0X{k_lower}', f'0x{k_lower.upper()}', k_lower.upper()):
        val = table.get(cand)
        if isinstance(val, str) and val.strip():
            return val.strip()
    return ''


def _extract_usage_text(game_obj: dict[str, Any]) -> str:
    usages = game_obj.get('amiiboUsage')
    if not isinstance(usages, list):
        return ''
    seen: set[str] = set()
    parts: list[str] = []
    for item in usages:
        if not isinstance(item, dict):
            continue
        text = str(item.get('Usage') or item.get('usage') or '').strip()
        if not text:
            continue
        # Replace semicolons defensively so UI strings adhere to the no-semicolon rule
        text = text.replace(';', ',')
        if text not in seen:
            seen.add(text)
            parts.append(text)
    return ' / '.join(parts)


def parse_amiibo_catalog(
    amiibo_data: dict[str, Any],
    games_info_data: dict[str, Any] | None = None,
) -> AmiiboCatalog:
    """Parse `N3evin/AmiiboAPI` `amiibo.json` + `games_info.json` into an indexed `AmiiboCatalog`."""
    if not isinstance(amiibo_data, dict):
        raise ValueError('amiibo.json root must be a JSON object')

    raw_amiibos = amiibo_data.get('amiibos')
    if not isinstance(raw_amiibos, dict):
        raise ValueError('amiibo.json missing "amiibos" mapping')

    series_map = amiibo_data.get('amiibo_series') if isinstance(amiibo_data.get('amiibo_series'), dict) else {}
    game_series_map = amiibo_data.get('game_series') if isinstance(amiibo_data.get('game_series'), dict) else {}
    char_map = amiibo_data.get('characters') if isinstance(amiibo_data.get('characters'), dict) else {}
    types_map = amiibo_data.get('types') if isinstance(amiibo_data.get('types'), dict) else {}

    # Parse games_info.json -> per-title usage map & per-amiibo compatible title IDs
    usage_by_title: dict[str, dict[str, str]] = {}
    compat_by_amiibo: dict[str, set[str]] = {}
    raw_games_root: dict[str, Any] = {}
    if isinstance(games_info_data, dict):
        maybe_amiibos = games_info_data.get('amiibos')
        if isinstance(maybe_amiibos, dict):
            raw_games_root = maybe_amiibos
        else:
            raw_games_root = games_info_data

    for raw_aid, plat_map in raw_games_root.items():
        aid = try_normalize_amiibo_id(str(raw_aid))
        if not aid or not isinstance(plat_map, dict):
            continue
        for plat_key in _SWITCH_PLATFORM_KEYS:
            games_list = plat_map.get(plat_key)
            if not isinstance(games_list, list):
                continue
            for game_obj in games_list:
                if not isinstance(game_obj, dict):
                    continue
                raw_gids = game_obj.get('gameID')
                if isinstance(raw_gids, str):
                    gid_iter = [raw_gids]
                elif isinstance(raw_gids, list):
                    gid_iter = raw_gids
                else:
                    continue
                usage_text = _extract_usage_text(game_obj)
                for raw_gid in gid_iter:
                    tid = normalize_title_id(str(raw_gid))
                    if not tid:
                        continue
                    compat_by_amiibo.setdefault(aid, set()).add(tid)
                    title_map = usage_by_title.setdefault(tid, {})
                    if usage_text:
                        existing = title_map.get(aid, '')
                        if not existing:
                            title_map[aid] = usage_text
                        elif usage_text not in existing:
                            title_map[aid] = f'{existing} / {usage_text}'
                    else:
                        title_map.setdefault(aid, '')

    entries: list[AmiiboEntry] = []
    for raw_aid, info in raw_amiibos.items():
        aid = try_normalize_amiibo_id(str(raw_aid))
        if not aid or not isinstance(info, dict):
            continue
        name = str(info.get('name') or '').strip()
        if not name:
            continue
        character = str(info.get('character') or '').strip() or _lookup_hex_table(char_map, aid[0:4])
        game_series = (
            str(info.get('game_series') or info.get('gameSeries') or '').strip()
            or _lookup_hex_table(game_series_map, aid[0:3])
        )
        amiibo_type = (
            str(info.get('amiibo_type') or info.get('type') or '').strip()
            or _lookup_hex_table(types_map, aid[6:8])
        )
        amiibo_series = (
            str(info.get('amiibo_series') or info.get('amiiboSeries') or '').strip()
            or _lookup_hex_table(series_map, aid[12:14])
        )
        entries.append(
            AmiiboEntry(
                id_hex=aid,
                name=name,
                character=character,
                amiibo_series=amiibo_series,
                game_series=game_series,
                amiibo_type=amiibo_type,
                compatible_title_ids=frozenset(compat_by_amiibo.get(aid, ())),
            )
        )

    entries.sort(key=lambda e: (e.name.lower(), e.id_hex))
    return AmiiboCatalog(entries=tuple(entries), usage_by_title=usage_by_title)


def _http_fetch_bytes(url: str, *, timeout: float = DEFAULT_FETCH_TIMEOUT, retries: int = 2) -> bytes:
    """Download `url` with gzip handling and retry on transient IncompleteRead / network hiccups."""
    last_exc: Exception | None = None
    for attempt in range(max(1, retries + 1)):
        req = urllib.request.Request(
            url,
            headers={
                'User-Agent': USER_AGENT,
                'Accept': 'application/json',
                'Accept-Encoding': 'gzip',
            },
        )
        try:
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                status = getattr(resp, 'status', 200)
                if status and int(status) >= 400:
                    raise urllib.error.HTTPError(url, int(status), f'HTTP {status}', resp.headers, None)
                raw = resp.read()
                encoding = (resp.headers.get('Content-Encoding') or '').lower() if resp.headers else ''
                if 'gzip' in encoding:
                    raw = gzip.decompress(raw)
                return raw
        except (http.client.IncompleteRead, urllib.error.URLError, TimeoutError, OSError, gzip.BadGzipFile) as exc:
            last_exc = exc
            if attempt < retries:
                time.sleep(0.25 * (attempt + 1))
                continue
            raise
    if last_exc is not None:
        raise last_exc
    raise RuntimeError(f'Failed to fetch {url}')


def _read_cached_catalog(cache_root: Path) -> tuple[AmiiboCatalog, float] | None:
    amiibo_file = cache_root / 'amiibo.json'
    games_file = cache_root / 'games_info.json'
    meta_file = cache_root / 'cache_meta.json'
    if not (amiibo_file.is_file() and games_file.is_file()):
        return None
    if amiibo_file.is_symlink() or games_file.is_symlink():
        return None
    try:
        amiibo_obj = json.loads(amiibo_file.read_text(encoding='utf-8'))
        games_obj = json.loads(games_file.read_text(encoding='utf-8'))
        cat = parse_amiibo_catalog(amiibo_obj, games_obj)
    except (OSError, ValueError, TypeError):
        return None
    if not cat.entries:
        return None
    fetched_at = 0.0
    if meta_file.is_file() and not meta_file.is_symlink():
        try:
            meta = json.loads(meta_file.read_text(encoding='utf-8'))
            if isinstance(meta, dict):
                fetched_at = float(meta.get('fetched_at') or 0.0)
        except (OSError, ValueError, TypeError):
            fetched_at = 0.0
    if fetched_at <= 0.0:
        try:
            fetched_at = min(amiibo_file.stat().st_mtime, games_file.stat().st_mtime)
        except OSError:
            fetched_at = 0.0
    return (
        AmiiboCatalog(
            entries=cat.entries,
            usage_by_title=cat.usage_by_title,
            from_cache=True,
            stale_fallback=False,
            fetched_at=fetched_at,
        ),
        fetched_at,
    )


def load_catalog(
    *,
    cache_dir: Path | str | None = None,
    state_dir: Path | str | None = None,
    force_refresh: bool = False,
    ttl_seconds: float = CACHE_TTL_SECONDS,
    timeout: float = DEFAULT_FETCH_TIMEOUT,
    fetcher: Callable[[str], bytes] | None = None,
    now: float | None = None,
) -> AmiiboCatalog:
    """Load the Amiibo catalog with 7-day disk caching, forced refresh, and offline fallback.

    Never writes failed or empty responses into the cache.
    """
    cache_root = Path(cache_dir) if cache_dir is not None else default_cache_dir(state_dir)
    current_time = float(time.time() if now is None else now)

    cached = _read_cached_catalog(cache_root)
    if cached is not None and not force_refresh:
        cached_cat, fetched_at = cached
        age = current_time - fetched_at
        if 0.0 <= age < ttl_seconds:
            return cached_cat

    fetch_fn = fetcher if fetcher is not None else (lambda u: _http_fetch_bytes(u, timeout=timeout))
    try:
        amiibo_bytes = fetch_fn(AMIIBO_JSON_URL)
        games_bytes = fetch_fn(GAMES_INFO_JSON_URL)
        amiibo_obj = json.loads(amiibo_bytes.decode('utf-8'))
        games_obj = json.loads(games_bytes.decode('utf-8'))
        parsed = parse_amiibo_catalog(amiibo_obj, games_obj)
        if not parsed.entries:
            raise ValueError('Catalog contains zero valid Amiibo entries')
    except Exception as exc:
        if cached is not None:
            cached_cat, fetched_at = cached
            return AmiiboCatalog(
                entries=cached_cat.entries,
                usage_by_title=cached_cat.usage_by_title,
                from_cache=True,
                stale_fallback=True,
                fetched_at=fetched_at,
            )
        raise AmiiboCatalogError(str(exc)) from exc

    # Persist valid non-empty JSON payloads atomically
    try:
        cache_root.mkdir(parents=True, exist_ok=True)
        _atomic_write_bytes(cache_root / 'amiibo.json', amiibo_bytes)
        _atomic_write_bytes(cache_root / 'games_info.json', games_bytes)
        meta_bytes = json.dumps(
            {'fetched_at': current_time, 'entry_count': len(parsed.entries)},
            indent=2,
        ).encode('utf-8')
        _atomic_write_bytes(cache_root / 'cache_meta.json', meta_bytes)
    except OSError:
        pass

    return AmiiboCatalog(
        entries=parsed.entries,
        usage_by_title=parsed.usage_by_title,
        from_cache=False,
        stale_fallback=False,
        fetched_at=current_time,
    )


# ---------------------------------------------------------------------------
# iPhone device sync (standalone org.nxnative.<tid_lower>.* & shared org.nxnative.shell.*)
# ---------------------------------------------------------------------------

def _bundle_matches_prefix(bundle_id: str, prefix: str) -> bool:
    b = (bundle_id or '').strip().lower()
    p = (prefix or '').strip().lower()
    return b == p or b.startswith(p + '.')


def _matches_custom_shell(bundle_id: str, extra_shell_bundle_ids: list[str] | tuple[str, ...] | None) -> bool:
    if not extra_shell_bundle_ids:
        return False
    for cand in extra_shell_bundle_ids:
        c = (cand or '').strip()
        if c and _bundle_matches_prefix(bundle_id, c):
            return True
    return False


def remote_amiibo_dir(
    bundle_id: str,
    title_id: str,
    *,
    extra_shell_bundle_ids: list[str] | tuple[str, ...] | None = None,
) -> str:
    """Compute the container-relative Amiibo directory for `bundle_id` and `title_id`.

    - Standalone app `org.nxnative.<tid_lower>` / `org.nxnative.<tid_lower>.*`: `/Documents/amiibo`
    - Shared shell `org.nxnative.shell` / `org.nxnative.shell.*` (or `extra_shell_bundle_ids`): `/Documents/games/<TITLE_ID>/amiibo`
    """
    tid = normalize_title_id(title_id)
    if not tid:
        raise ValueError(f'Invalid Switch title ID: {title_id!r}')
    standalone_prefix = f'org.nxnative.{tid.lower()}'
    if _bundle_matches_prefix(bundle_id, standalone_prefix):
        return '/Documents/amiibo'
    if _bundle_matches_prefix(bundle_id, SHELL_BUNDLE_PREFIX) or _matches_custom_shell(bundle_id, extra_shell_bundle_ids):
        return f'/Documents/games/{tid}/amiibo'
    raise ValueError(f'Unsupported bundle ID for Amiibo sync: {bundle_id!r}')


def remote_amiibo_path(
    bundle_id: str,
    title_id: str,
    filename: str,
    *,
    extra_shell_bundle_ids: list[str] | tuple[str, ...] | None = None,
) -> str:
    """Compute full container path (`/Documents/amiibo/<file>` or `/Documents/games/<TID>/amiibo/<file>`)."""
    safe_name = _validate_safe_bin_filename(filename)
    return f'{remote_amiibo_dir(bundle_id, title_id, extra_shell_bundle_ids=extra_shell_bundle_ids)}/{safe_name}'


def select_amiibo_target(
    apps: list[InstalledDeviceApp],
    title_id: str,
    *,
    device_id: str,
    device_name: str,
    prefer_shared: bool = True,
    extra_shell_bundle_ids: list[str] | tuple[str, ...] | None = None,
) -> AmiiboSyncTarget | None:
    """Pick the matching installed app on a connected device (shared shell or standalone app)."""
    tid = normalize_title_id(title_id)
    if not tid:
        return None
    standalone_prefix = f'org.nxnative.{tid.lower()}'
    shared_matches = sorted(
        (
            a for a in apps
            if _bundle_matches_prefix(a.bundle_id, SHELL_BUNDLE_PREFIX)
            or _matches_custom_shell(a.bundle_id, extra_shell_bundle_ids)
        ),
        key=lambda a: a.bundle_id,
    )
    standalone_matches = sorted(
        (a for a in apps if _bundle_matches_prefix(a.bundle_id, standalone_prefix)),
        key=lambda a: a.bundle_id,
    )
    ordered = (shared_matches + standalone_matches) if prefer_shared else (standalone_matches + shared_matches)
    if not ordered:
        return None
    chosen = ordered[0]
    is_shell = (
        _bundle_matches_prefix(chosen.bundle_id, SHELL_BUNDLE_PREFIX)
        or _matches_custom_shell(chosen.bundle_id, extra_shell_bundle_ids)
    )
    return AmiiboSyncTarget(
        device_id=device_id,
        device_name=device_name,
        bundle_id=chosen.bundle_id,
        is_shared_shell=is_shell,
        remote_dir=remote_amiibo_dir(chosen.bundle_id, tid, extra_shell_bundle_ids=extra_shell_bundle_ids),
    )


def devicectl_list_apps_command(xcrun_path: str, device_id: str, json_path: str) -> list[str]:
    return [
        xcrun_path, 'devicectl', 'device', 'info', 'apps',
        '--device', device_id,
        '--include-default-apps', '--include-removable-apps',
        '--json-output', json_path,
    ]


def devicectl_copy_to_command(
    xcrun_path: str,
    device_id: str,
    bundle_id: str,
    local_source: str,
    remote_path: str,
) -> list[str]:
    # devicectl expects container-relative destination without a leading slash, and never --remove-existing-content
    dest = remote_path.lstrip('/')
    return [
        xcrun_path, 'devicectl', 'device', 'copy', 'to',
        '--device', device_id,
        '--source', local_source,
        '--destination', dest,
        '--domain-type', 'appDataContainer',
        '--domain-identifier', bundle_id,
    ]


def _list_device_apps_devicectl(device_id: str, *, xcrun_path: str = '/usr/bin/xcrun') -> list[InstalledDeviceApp]:
    if sys.platform != 'darwin' or not os.path.isfile(xcrun_path):
        return []
    fd, tmp_json = tempfile.mkstemp(prefix='nspb-apps-', suffix='.json')
    os.close(fd)
    try:
        res = subprocess.run(
            devicectl_list_apps_command(xcrun_path, device_id, tmp_json),
            capture_output=True,
            text=True,
            errors='replace',
            timeout=15,
        )
        if res.returncode != 0 or not os.path.isfile(tmp_json):
            return []
        payload = json.loads(Path(tmp_json).read_text(encoding='utf-8', errors='replace'))
        raw_apps = ((payload.get('result') or {}).get('apps') or []) if isinstance(payload, dict) else []
        out: list[InstalledDeviceApp] = []
        for app in raw_apps:
            if not isinstance(app, dict):
                continue
            bid = str(app.get('bundleIdentifier') or '').strip()
            if bid:
                out.append(InstalledDeviceApp(bundle_id=bid, name=str(app.get('name') or '')))
        return out
    except Exception:
        return []
    finally:
        try:
            os.unlink(tmp_json)
        except OSError:
            pass


def _push_file_devicectl(
    device_id: str,
    bundle_id: str,
    local_file: str,
    remote_path: str,
    *,
    xcrun_path: str = '/usr/bin/xcrun',
) -> tuple[bool, str]:
    try:
        res = subprocess.run(
            devicectl_copy_to_command(xcrun_path, device_id, bundle_id, local_file, remote_path),
            capture_output=True,
            text=True,
            errors='replace',
            timeout=30,
        )
        if res.returncode == 0:
            return True, ''
        msg = (res.stderr or res.stdout or f'exit {res.returncode}').strip().splitlines()[-1]
        return False, msg
    except Exception as exc:
        return False, str(exc)


def _sync_via_pymobiledevice3(
    title_id: str,
    local_files: list[LocalAmiiboFile],
    *,
    prefer_shared: bool = True,
    extra_shell_bundle_ids: list[str] | tuple[str, ...] | None = None,
) -> AmiiboSyncResult:
    """Best-effort AFC sync using optional `pymobiledevice3` on Windows / non-macOS hosts."""
    try:
        from pymobiledevice3.lockdown import create_using_usbmux  # type: ignore[import-not-found]
        from pymobiledevice3.services.house_arrest import HouseArrestService  # type: ignore[import-not-found]
        from pymobiledevice3.services.installation_proxy import InstallationProxyService  # type: ignore[import-not-found]
        from pymobiledevice3.usbmux import list_devices as usbmux_list_devices  # type: ignore[import-not-found]
    except Exception:
        return AmiiboSyncResult(ok=False, total_count=len(local_files), no_device=True, error='No connected iPhone found')

    try:
        devs = list(usbmux_list_devices())
    except Exception as exc:
        return AmiiboSyncResult(ok=False, total_count=len(local_files), no_device=True, error=str(exc))

    if not devs:
        return AmiiboSyncResult(ok=False, total_count=len(local_files), no_device=True, error='No connected iPhone found')

    last_err = ''
    for dev in devs:
        serial = str(getattr(dev, 'serial', '') or '')
        if not serial:
            continue
        try:
            lockdown = create_using_usbmux(serial=serial)
            dev_name = str(getattr(lockdown, 'display_name', '') or serial)
            raw_apps = InstallationProxyService(lockdown=lockdown).get_apps()
            apps = [
                InstalledDeviceApp(bundle_id=str(bid), name=str((meta or {}).get('CFBundleDisplayName') or ''))
                for bid, meta in (raw_apps or {}).items()
            ]
            target = select_amiibo_target(
                apps,
                title_id,
                device_id=serial,
                device_name=dev_name,
                prefer_shared=prefer_shared,
                extra_shell_bundle_ids=extra_shell_bundle_ids,
            )
            if target is None:
                continue
            afc = HouseArrestService(lockdown=lockdown, bundle_id=target.bundle_id, documents_only=True)
            afc.makedirs(target.remote_dir)
            pushed = 0
            for item in local_files:
                remote_file = remote_amiibo_path(
                    target.bundle_id,
                    title_id,
                    item.filename,
                    extra_shell_bundle_ids=extra_shell_bundle_ids,
                )
                afc.set_file_contents(remote_file, Path(item.path).read_bytes())
                pushed += 1
            return AmiiboSyncResult(
                ok=True,
                pushed_count=pushed,
                total_count=len(local_files),
                target=target,
            )
        except Exception as exc:
            last_err = str(exc)
            continue

    return AmiiboSyncResult(
        ok=False,
        total_count=len(local_files),
        error=last_err or 'NX2Apple app not found on connected iPhone',
    )


def sync_amiibo_to_device(
    title_id: str,
    amiibo_dir: Path | str,
    *,
    prefer_shared: bool = True,
    extra_shell_bundle_ids: list[str] | tuple[str, ...] | None = None,
    xcrun_path: str = '/usr/bin/xcrun',
    list_devices_fn: Callable[[], list[Any]] | None = None,
    list_apps_fn: Callable[[str], list[InstalledDeviceApp]] | None = None,
    push_file_fn: Callable[[str, str, str, str], tuple[bool, str]] | None = None,
) -> AmiiboSyncResult:
    """Push all valid local `.bin` Amiibo files for `title_id` to a connected iPhone.

    - Standalone app `org.nxnative.<tid_lower>.*` -> `/Documents/amiibo/<filename>.bin`
    - Shared shell `org.nxnative.shell.*` (or `extra_shell_bundle_ids`) -> `/Documents/games/<TITLE_ID>/amiibo/<filename>.bin`
    """
    tid = normalize_title_id(title_id)
    if not tid:
        return AmiiboSyncResult(ok=False, error='Invalid Switch title ID')

    local_files = list_local_amiibo(amiibo_dir)
    if not local_files:
        return AmiiboSyncResult(ok=True, pushed_count=0, total_count=0)

    using_injected = any(fn is not None for fn in (list_devices_fn, list_apps_fn, push_file_fn))
    if not using_injected and (sys.platform != 'darwin' or not os.path.isfile(xcrun_path)):
        return _sync_via_pymobiledevice3(
            tid,
            local_files,
            prefer_shared=prefer_shared,
            extra_shell_bundle_ids=extra_shell_bundle_ids,
        )

    if list_devices_fn is None:
        from . import refresh_flow as rf
        devices = rf.list_connected_ios_devices(xcrun_path=xcrun_path)
    else:
        devices = list_devices_fn()

    if not devices:
        return AmiiboSyncResult(
            ok=False,
            total_count=len(local_files),
            no_device=True,
            error='No connected iPhone found',
        )

    apps_lister = list_apps_fn or (lambda dev_id: _list_device_apps_devicectl(dev_id, xcrun_path=xcrun_path))
    file_pusher = push_file_fn or (
        lambda dev_id, bid, src, dst: _push_file_devicectl(dev_id, bid, src, dst, xcrun_path=xcrun_path)
    )

    chosen_target: AmiiboSyncTarget | None = None
    for dev in devices:
        dev_id = str(getattr(dev, 'identifier', '') or '')
        dev_name = str(getattr(dev, 'name', '') or dev_id)
        if not dev_id:
            continue
        apps = apps_lister(dev_id)
        target = select_amiibo_target(
            apps,
            tid,
            device_id=dev_id,
            device_name=dev_name,
            prefer_shared=prefer_shared,
            extra_shell_bundle_ids=extra_shell_bundle_ids,
        )
        if target is not None:
            chosen_target = target
            break

    if chosen_target is None:
        return AmiiboSyncResult(
            ok=False,
            total_count=len(local_files),
            error='NX2Apple app not found on connected iPhone',
        )

    pushed = 0
    for item in local_files:
        dest_path = remote_amiibo_path(
            chosen_target.bundle_id,
            tid,
            item.filename,
            extra_shell_bundle_ids=extra_shell_bundle_ids,
        )
        ok, err = file_pusher(chosen_target.device_id, chosen_target.bundle_id, item.path, dest_path)
        if not ok:
            return AmiiboSyncResult(
                ok=False,
                pushed_count=pushed,
                total_count=len(local_files),
                target=chosen_target,
                error=err or f'Failed to copy {item.filename}',
            )
        pushed += 1

    return AmiiboSyncResult(
        ok=True,
        pushed_count=pushed,
        total_count=len(local_files),
        target=chosen_target,
    )
