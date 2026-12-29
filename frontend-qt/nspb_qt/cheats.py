"""Atmosphere cheats management, static capability analysis, online fetching, and selective baking.

Mirrors the Mac Swift launcher's `CheatFiles.swift`, `CheatAnalyzer.swift`, and `CheatFetcher.swift`
plus `dm/tools/cheat_fetch.py` / `dm/tools/cheat_bake.py` without depending on PySide6 so headless
CI tests can exercise every rule directly.
"""
from __future__ import annotations

from dataclasses import dataclass, field
import datetime as _dt
import hashlib
import http.client
import json
import os
from pathlib import Path
import posixpath
import re
import shutil
import struct
import tempfile
from typing import Any, Callable
import urllib.error
import urllib.request
import zipfile
import zlib

from . import archive_guard as _ag
from .win import toolchain as _tc

FILE_MAX = 4 * 1024 * 1024  # 4 MiB hard cap matching hle_cheats.c and cheat_bake.py
ZIP_IMPORT_MAX_ENTRIES = 10_000
ZIP_IMPORT_MAX_BYTES = 64 * 1024 * 1024  # 64 MiB shared decompression quota for cheat .zip archives
DEFAULT_FETCH_TIMEOUT = 12.0
FETCH_SCHEMA_VERSION = 1
RECEIPT_FILENAME = '.cheats-fetch.json'
TRIPPED_FILENAME = '.cheats-tripped.json'
USER_AGENT = 'NX2Apple-CheatFetch/1.0'

BUILD_ID_RE = re.compile(r'^([0-9A-Fa-f]{16})\.txt$')
HEX16_RE = re.compile(r'^[0-9A-Fa-f]{16}$')
HEX32_RE = re.compile(r'^[0-9A-Fa-f]{16,32}$')
HEX16_OR_32_RE = re.compile(r'^(?:[0-9A-Fa-f]{16}|[0-9A-Fa-f]{32})$')

FETCH_SOURCES: tuple[tuple[str, str], ...] = (
    (
        'HamletDuFromage/switch-cheats-db',
        'https://raw.githubusercontent.com/HamletDuFromage/switch-cheats-db/master/cheats/{tid}.json',
    ),
    (
        'HamletDuFromage/switch-cheats-db (gbatemp)',
        'https://raw.githubusercontent.com/HamletDuFromage/switch-cheats-db/master/cheats_gbatemp/{tid}.json',
    ),
    (
        'HamletDuFromage/switch-cheats-db (gfx)',
        'https://raw.githubusercontent.com/HamletDuFromage/switch-cheats-db/master/cheats_gfx/{tid}.json',
    ),
    (
        'ibnux/switch-cheat',
        'https://raw.githubusercontent.com/ibnux/switch-cheat/master/atmosphere/titles/{tid}/cheats/{bid_lower}.txt',
    ),
)

CAP_DATA_READY = 'dataReady'
CAP_CODE_BAKED = 'codeBaked'
CAP_CODE_NEEDS_BAKE = 'codeNeedsBake'
CAP_FIXED_HEAP = 'fixedHeapWarning'
CAP_UNSAFE_CODE = 'unsafeCode'
CAP_UNBAKED_CODE = 'unbakedCode'
CAP_MALFORMED = 'malformed'

BAKE_MODE_ALL = 'all'
BAKE_MODE_SELECTED = 'selected'


def normalize_hex16(raw: str | None, *, allow32: bool = False) -> str | None:
    s = (raw or '').strip()
    if allow32:
        if not HEX32_RE.match(s):
            return None
        return s[:16].upper()
    if not HEX16_RE.match(s):
        return None
    return s.upper()


def _parse_hex_or_dec(raw: str) -> int | None:
    s = (raw or '').strip()
    if not s:
        return None
    try:
        if s.lower().startswith('0x'):
            return int(s[2:], 16)
        return int(s, 10)
    except ValueError:
        return None


def _atomic_write_bytes(path: Path, data: bytes) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=f'.{path.name}.', suffix='.tmp', dir=str(path.parent))
    try:
        with os.fdopen(fd, 'wb') as f:
            f.write(data)
        os.replace(tmp_name, path)
    except BaseException:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise


def _atomic_write_text(path: Path, text: str) -> None:
    _atomic_write_bytes(path, text.encode('utf-8'))


def _sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


# ---------------------------------------------------------------------------
# Core cheat data structures
# ---------------------------------------------------------------------------

@dataclass
class CheatItem:
    name: str
    lines: list[str] = field(default_factory=list)
    is_master: bool = False

    @property
    def cheat_key(self) -> str:
        return f'{{{self.name}}}' if self.is_master else f'[{self.name}]'

    @property
    def is_valid(self) -> bool:
        if not self.lines:
            return False
        for ln in self.lines:
            parts = ln.split()
            if not parts or any(len(p) != 8 or not all(c in '0123456789abcdefABCDEF' for c in p) for p in parts):
                return False
        return True

    @property
    def runs_once(self) -> bool:
        if not self.is_valid:
            return False
        for ln in self.lines:
            first = ln.split()[0].upper()
            if not (first.startswith('04') or first.startswith('08')):
                return False
        return True


@dataclass
class CheatBuildFile:
    build_id: str
    path: str
    cheats: list[CheatItem]
    enabled: set[str]


@dataclass
class CheatMainFixupsMetadata:
    build_id: str | None = None
    main_rx_end: int | None = None

    @classmethod
    def parse(cls, text: str) -> CheatMainFixupsMetadata:
        bid: str | None = None
        rx_end: int | None = None
        text_end: int | None = None
        for raw in text.splitlines():
            if not raw.startswith('#'):
                continue
            fields = raw[1:].split()
            if len(fields) < 2:
                continue
            k, v = fields[0], fields[1]
            if k == 'BUILD_ID' and bid is None:
                bid = normalize_hex16(v, allow32=True)
            elif k == 'MAIN_RX_END':
                val = _parse_hex_or_dec(v)
                if val is not None:
                    rx_end = val
            elif k == 'TEXT_END':
                val = _parse_hex_or_dec(v)
                if val is not None:
                    text_end = val
        if rx_end is None and text_end is not None and text_end > 0:
            rx_end = (text_end + 0x3FFF) & ~0x3FFF
        return cls(build_id=bid, main_rx_end=rx_end)


@dataclass
class CheatTrampolineEntry:
    kind: str
    key_mask: int = 0
    detail: str = ''

    @property
    def is_baked(self) -> bool:
        return self.kind in ('baked_static', 'baked_conditional')


def _truncate_utf8_name(name: str, max_bytes: int = 127) -> str:
    raw = name.encode('utf-8')
    if len(raw) <= max_bytes:
        return name
    keep = max_bytes
    while keep > 0 and (raw[keep] & 0xC0) == 0x80:
        keep -= 1
    return raw[:keep].decode('utf-8')


def _canonical_cheat_key(key: str) -> str:
    idx = key.rfind(' #')
    if idx != -1:
        suffix = key[idx + 2:]
        if suffix.isdigit():
            return _truncate_utf8_name(key[:idx]) + key[idx:]
    return _truncate_utf8_name(key)


@dataclass
class CheatTrampolineMetadata:
    build_id: str | None = None
    main_rx_end: int | None = None
    slots_used: int = 0
    entries: dict[str, CheatTrampolineEntry] = field(default_factory=dict)
    baked_site_keys: set[str] = field(default_factory=set)

    @classmethod
    def parse(cls, text: str) -> CheatTrampolineMetadata:
        bid: str | None = None
        rx_end: int | None = None
        slots_used = 0
        entries: dict[str, CheatTrampolineEntry] = {}
        baked_site_keys: set[str] = set()
        col_map: dict[str, int] | None = None

        for raw in text.splitlines():
            if not raw.strip():
                continue
            if raw.startswith('#'):
                fields = raw[1:].split()
                if len(fields) < 2:
                    continue
                k, v = fields[0], fields[1]
                if k == 'BUILD_ID':
                    bid = normalize_hex16(v, allow32=True) or bid
                elif k == 'MAIN_RX_END':
                    val = _parse_hex_or_dec(v)
                    if val is not None:
                        rx_end = val
                elif k == 'SLOTS_USED':
                    try:
                        slots_used = int(v)
                    except ValueError:
                        pass
                continue

            cols = raw.split('\t')
            if col_map is None:
                if cols and cols[0] == 'row_type':
                    col_map = {name: i for i, name in enumerate(cols)}
                    continue
                col_map = {
                    'row_type': 0, 'name': 1, 'cheat_key': 2, 'kind': 3,
                    'slot_id': 4, 'variant_mask': 5, 'target_off': 6,
                    'patched_word': 7, 'key_mask': 8, 'detail': 9,
                }

            def _field(name: str) -> str:
                idx = col_map.get(name, -1) if col_map else -1
                return cols[idx] if 0 <= idx < len(cols) else ''

            row_type = _field('row_type')
            ckey = _field('cheat_key')
            cname = _field('name')
            if not ckey:
                continue
            kind = _field('kind')
            km = _parse_hex_or_dec(_field('key_mask')) or 0
            detail = _field('detail')

            ckey_canon = _canonical_cheat_key(ckey)
            cname_canon = _truncate_utf8_name(cname) if cname else ''
            if row_type == 'entry':
                rec = CheatTrampolineEntry(kind=kind, key_mask=km, detail=detail)
                entries[ckey] = rec
                if ckey_canon != ckey:
                    entries[ckey_canon] = rec
                if cname and cname not in entries:
                    entries[cname] = rec
                if cname_canon and cname_canon not in entries:
                    entries[cname_canon] = rec
            elif row_type == 'site':
                if kind not in ('unsafe_code', 'unbaked_code'):
                    baked_site_keys.add(ckey)
                    if ckey_canon != ckey:
                        baked_site_keys.add(ckey_canon)
                    if cname:
                        baked_site_keys.add(cname)
                    if cname_canon:
                        baked_site_keys.add(cname_canon)

        return cls(
            build_id=bid,
            main_rx_end=rx_end,
            slots_used=slots_used,
            entries=entries,
            baked_site_keys=baked_site_keys,
        )

    def lookup(self, item: CheatItem) -> CheatTrampolineEntry | None:
        return (
            self.entries.get(item.cheat_key)
            or self.entries.get(_canonical_cheat_key(item.cheat_key))
            or self.entries.get(item.name)
            or self.entries.get(_truncate_utf8_name(item.name))
        )

    def is_baked(self, item: CheatItem) -> bool:
        rec = self.lookup(item)
        if rec is not None and rec.kind in ('unsafe_code', 'unbaked_code'):
            return False
        if rec is not None and rec.is_baked:
            return True
        keys = (
            item.cheat_key,
            _canonical_cheat_key(item.cheat_key),
            item.name,
            _truncate_utf8_name(item.name),
        )
        return any(k in self.baked_site_keys for k in keys)


@dataclass
class CheatEntryAnalysis:
    item: CheatItem
    capability: str
    key_mask: int = 0
    unsafe_detail: str = ''
    fixed_heap: bool = False


@dataclass
class CheatCapabilitySummary:
    total_active: int = 0
    data_ready: int = 0
    code_baked: int = 0
    code_needs_bake: int = 0
    fixed_heap: int = 0
    unsafe_code: int = 0
    unbaked_code: int = 0
    malformed: int = 0

    @classmethod
    def from_analyses(cls, items: list[CheatEntryAnalysis]) -> CheatCapabilitySummary:
        s = cls()
        for a in items:
            if a.capability == CAP_MALFORMED:
                s.malformed += 1
                continue
            s.total_active += 1
            if a.capability == CAP_DATA_READY:
                s.data_ready += 1
            elif a.capability == CAP_CODE_BAKED:
                s.code_baked += 1
            elif a.capability == CAP_CODE_NEEDS_BAKE:
                s.code_needs_bake += 1
            elif a.capability == CAP_FIXED_HEAP:
                s.fixed_heap += 1
                s.data_ready += 1
            elif a.capability == CAP_UNSAFE_CODE:
                s.unsafe_code += 1
            elif a.capability == CAP_UNBAKED_CODE:
                s.unbaked_code += 1
        return s


@dataclass
class CheatFetchReceipt:
    schema_version: int = FETCH_SCHEMA_VERSION
    title_id: str = ''
    build_id: str = ''
    status: str = 'idle'  # found | not_found | network_error | offline | preserved
    sources: list[str] = field(default_factory=list)
    checked_at: str = ''
    entry_count: int = 0
    sha256: str = ''
    other_available_build_count: int = 0
    cheatslips_status: str = ''
    cheatslips_count: int = 0
    cheatslips_url: str = ''


@dataclass
class CheatOnlineCandidate:
    title_id: str
    build_id: str
    sources: list[str]
    raw_text: str
    entries: list[CheatItem]
    added_names: list[str] = field(default_factory=list)
    same_names: list[str] = field(default_factory=list)
    local_only_names: list[str] = field(default_factory=list)


@dataclass
class CheatFetchOutcome:
    status: str  # found | not_found | network_error | offline | preserved | unchanged
    receipt: CheatFetchReceipt | None = None
    candidate: CheatOnlineCandidate | None = None
    entry_count: int = 0
    sources: list[str] = field(default_factory=list)
    other_available_build_count: int = 0
    cheatslips_status: str = ''
    cheatslips_count: int = 0
    cheatslips_url: str = ''


@dataclass
class CheatTrippedReceipt:
    items: list[str] = field(default_factory=list)
    master_disabled: bool = False


@dataclass
class CheatBakeSelection:
    mode: str = BAKE_MODE_ALL  # 'all' | 'selected'
    selected_names: list[str] = field(default_factory=list)


# ---------------------------------------------------------------------------
# Static Atmosphère analyzer (aligned with CheatAnalyzer.swift & cheat_bake.py)
# ---------------------------------------------------------------------------

def _decode_words(item: CheatItem) -> list[int] | None:
    if not item.is_valid:
        return None
    words: list[int] = []
    for ln in item.lines:
        for tok in ln.split():
            try:
                words.append(int(tok, 16))
            except ValueError:
                return None
    return words


def analyze_cheat_entry(
    item: CheatItem,
    *,
    main_rx_end: int | None = None,
    trampolines: CheatTrampolineMetadata | None = None,
) -> CheatEntryAnalysis:
    """Classify one Atmosphere cheat entry into the 5-tier iOS/Mac capability model."""
    words = _decode_words(item)
    if words is None:
        return CheatEntryAnalysis(item=item, capability=CAP_MALFORMED)

    tramp_rec = trampolines.lookup(item) if trampolines is not None else None
    if tramp_rec is not None:
        if tramp_rec.kind == 'unsafe_code':
            return CheatEntryAnalysis(
                item=item,
                capability=CAP_UNSAFE_CODE,
                key_mask=tramp_rec.key_mask,
                unsafe_detail=tramp_rec.detail,
            )
        if tramp_rec.kind == 'unbaked_code':
            return CheatEntryAnalysis(
                item=item,
                capability=CAP_UNBAKED_CODE,
                key_mask=tramp_rec.key_mask,
                unsafe_detail=tramp_rec.detail,
            )
        if tramp_rec.is_baked:
            return CheatEntryAnalysis(
                item=item,
                capability=CAP_CODE_BAKED,
                key_mask=tramp_rec.key_mask,
            )

    writes_code = False
    dynamic_code_write = False
    uses_fixed_non_main = False
    has_pointer_load = False
    key_mask = tramp_rec.key_mask if tramp_rec is not None else 0

    i = 0
    n = len(words)
    while i < n:
        w = words[i]
        op = (w >> 28) & 0xF
        if op >= 0xC:
            op = (op << 4) | ((w >> 24) & 0xF)
        if op >= 0xF0:
            op = (op << 4) | ((w >> 20) & 0xF)

        if op == 0:
            t = (w >> 24) & 0xF
            m = (w >> 20) & 0xF
            step = 4 if t == 8 else 3
            if i + step > n:
                break
            rel = ((w & 0xFF) << 32) | words[i + 1]
            if m == 0:
                if main_rx_end is None or rel < main_rx_end:
                    writes_code = True
            else:
                if not has_pointer_load:
                    uses_fixed_non_main = True
            i += step
        elif op == 1:
            t = (w >> 24) & 0xF
            m = (w >> 20) & 0xF
            step = 4 if t == 8 else 3
            if m != 0 and not has_pointer_load:
                uses_fixed_non_main = True
            i += step
        elif op == 2:
            i += 1
        elif op == 3:
            end_flag = (w >> 24) & 0xF
            i += 1 if end_flag == 1 else 2
        elif op == 4:
            i += 3
        elif op == 5:
            has_pointer_load = True
            i += 2
        elif op == 6:
            t = (w >> 24) & 0xF
            i += 3 if t == 8 else 2
        elif op == 7:
            i += 2
        elif op == 8:
            key_mask |= (w & 0x0FFFFFFF)
            i += 1
        elif op == 9:
            i += 2 if ((w >> 16) & 0xF) == 1 else 1
        elif op == 0xA:
            m = (w >> 8) & 0xF
            has_offset = ((w >> 12) & 0xF) in (1, 2, 4, 5)
            step = 2 if has_offset else 1
            if m == 0 and main_rx_end is not None:
                dynamic_code_write = True
            i += step
        elif op == 0xC0:
            t = (w >> 20) & 0xF
            step = 3 if t == 8 else 2
            i += step
        elif op == 0xC4:
            if i + 2 <= n:
                key_mask |= words[i + 1]
            i += 2
        elif op in (0xC1, 0xC2, 0xC3):
            i += 1
        else:
            i += 1

    if trampolines is not None and trampolines.is_baked(item):
        return CheatEntryAnalysis(item=item, capability=CAP_CODE_BAKED, key_mask=key_mask)
    if dynamic_code_write and not writes_code:
        return CheatEntryAnalysis(
            item=item,
            capability=CAP_UNSAFE_CODE,
            key_mask=key_mask,
            unsafe_detail='Dynamic register write into main executable region',
        )
    if writes_code:
        return CheatEntryAnalysis(item=item, capability=CAP_CODE_NEEDS_BAKE, key_mask=key_mask)
    if uses_fixed_non_main:
        return CheatEntryAnalysis(
            item=item,
            capability=CAP_FIXED_HEAP,
            key_mask=key_mask,
            fixed_heap=True,
        )
    return CheatEntryAnalysis(item=item, capability=CAP_DATA_READY, key_mask=key_mask)


# ---------------------------------------------------------------------------
# CheatFiles storage, Build ID resolution (including build-seeds NSO header),
# online fetching, merge/replace, and selective bake filtering
# ---------------------------------------------------------------------------

class CheatFiles:
    BUILD_ID_RE = BUILD_ID_RE

    @staticmethod
    def authoritative_dir(title_id: str, state_dir: Path | None = None) -> str:
        """Canonical persistent cheats folder: `<state_dir>/cheats/<TID>`."""
        tid = title_id.strip().upper()
        if state_dir is None:
            from . import library as lib
            state_dir = lib.default_state_dir()
        return str(Path(state_dir) / 'cheats' / tid)

    @staticmethod
    def cheats_dir(
        title_id: str,
        work_dir: str | None = None,
        archive_dir: str | None = None,
        state_dir: Path | None = None,
    ) -> str:
        """Resolve the cheats folder for a game, preferring canonical state_dir unless archive_dir is explicit."""
        tid = title_id.strip().upper()
        if archive_dir and os.path.isdir(archive_dir):
            cand = os.path.join(archive_dir, 'cheats')
            if os.path.isdir(cand) or state_dir is None and not work_dir:
                return cand
        auth = CheatFiles.authoritative_dir(tid, state_dir=state_dir)
        legacy_dirs: list[str] = []
        if work_dir and os.path.isdir(work_dir):
            legacy_dirs.append(os.path.join(work_dir, 'cheats', tid))
            legacy_dirs.append(os.path.join(work_dir, 'cheats'))
        if archive_dir and os.path.isdir(archive_dir):
            legacy_dirs.append(os.path.join(archive_dir, 'cheats'))
        CheatFiles.migrate_legacy_cheats(auth, legacy_dirs)
        return auth

    @staticmethod
    def migrate_legacy_cheats(dest_dir: str, legacy_dirs: list[str]) -> int:
        """Copy non-conflicting legacy `<BID>.txt` / `.enabled` / receipts into the canonical folder."""
        copied = 0
        dest = Path(dest_dir)
        for raw_dir in legacy_dirs:
            if not raw_dir:
                continue
            src = Path(raw_dir)
            if not src.is_dir() or src.is_symlink():
                continue
            try:
                if src.resolve() == dest.resolve():
                    continue
            except OSError:
                continue
            try:
                entries = list(src.iterdir())
            except OSError:
                continue
            for item in entries:
                if not item.is_file() or item.is_symlink():
                    continue
                nm = item.name
                is_cheat = bool(BUILD_ID_RE.match(nm))
                is_meta = (
                    nm.endswith('.enabled')
                    or nm.startswith('.cheats-off-')
                    or nm in (RECEIPT_FILENAME, TRIPPED_FILENAME)
                    or nm.startswith('.bake-selection-')
                )
                if not (is_cheat or is_meta):
                    continue
                target = dest / nm
                if target.exists():
                    continue
                try:
                    dest.mkdir(parents=True, exist_ok=True)
                    shutil.copy2(item, target)
                    copied += 1
                except OSError:
                    pass
        return copied

    @staticmethod
    def read_nso_build_id(nso_path: str | os.PathLike[str]) -> str | None:
        """Read 16-hex Build ID from an uncompressed/compressed NSO0 header (bytes 0x40..0x50)."""
        p = Path(nso_path)
        if not p.is_file() or p.is_symlink():
            return None
        try:
            with p.open('rb') as f:
                hdr = f.read(0x60)
        except OSError:
            return None
        if len(hdr) < 0x50 or hdr[:4] != b'NSO0':
            return None
        bid_bytes = hdr[0x40:0x50]
        if not any(bid_bytes):
            return None
        return bid_bytes[:8].hex().upper()

    @staticmethod
    def read_fixups_metadata(
        work_dir: str | None = None,
        ipa_path: str | None = None,
        title_id: str = '',
        framework_path: str | None = None,
        seed_root: Path | None = None,
    ) -> CheatMainFixupsMetadata:
        """Read `BUILD_ID` and `MAIN_RX_END` across work_dir, framework, .ipa, and build-seeds."""
        tid = (title_id or '').strip().upper()
        candidates: list[Path] = []
        if framework_path:
            fp = Path(framework_path)
            candidates.append(fp / 'dm' / 'main.fixups.tsv')
            candidates.append(fp / 'main.fixups.tsv')
        if work_dir and os.path.isdir(work_dir):
            wd = Path(work_dir)
            candidates.append(wd / 'main.fixups.tsv')
            if tid:
                candidates.append(wd / tid / 'main.fixups.tsv')
                candidates.append(wd / 'shell-framework' / f'DmGame{tid}.framework' / 'dm' / 'main.fixups.tsv')
            try:
                for sub in sorted(wd.iterdir(), key=lambda x: x.name, reverse=True):
                    if sub.is_dir() and not sub.is_symlink():
                        candidates.append(sub / 'main.fixups.tsv')
                        candidates.append(sub / 'dm' / 'main.fixups.tsv')
            except OSError:
                pass

        for p in candidates:
            if p.is_file() and not p.is_symlink():
                try:
                    head = p.read_text(encoding='utf-8', errors='replace')[:4096]
                except OSError:
                    continue
                meta = CheatMainFixupsMetadata.parse(head)
                if meta.build_id or meta.main_rx_end is not None:
                    return meta

        if ipa_path and os.path.isfile(ipa_path):
            try:
                with zipfile.ZipFile(ipa_path, 'r') as zf:
                    for name in zf.namelist():
                        if name.endswith('main.fixups.tsv'):
                            head = zf.read(name)[:4096].decode('utf-8', errors='replace')
                            meta = CheatMainFixupsMetadata.parse(head)
                            if meta.build_id or meta.main_rx_end is not None:
                                return meta
            except Exception:
                pass

        if tid:
            if seed_root is None:
                try:
                    from . import build_seed_cache
                    seed_root = build_seed_cache.default_seed_root()
                except Exception:
                    seed_root = None
            if seed_root is not None:
                seed_dir = Path(seed_root) / tid
                for sub in (seed_dir / 'main.fixups.tsv', seed_dir / 'exefs' / 'main', seed_dir / 'ExeFS' / 'main', seed_dir / 'main'):
                    if sub.name == 'main.fixups.tsv' and sub.is_file():
                        try:
                            meta = CheatMainFixupsMetadata.parse(sub.read_text(encoding='utf-8', errors='replace')[:4096])
                            if meta.build_id:
                                return meta
                        except OSError:
                            pass
                    elif sub.name == 'main' and sub.is_file():
                        bid = CheatFiles.read_nso_build_id(sub)
                        if bid:
                            return CheatMainFixupsMetadata(build_id=bid)
                meta_json = seed_dir / 'meta.json'
                if meta_json.is_file():
                    try:
                        obj = json.loads(meta_json.read_text(encoding='utf-8', errors='replace'))
                        if isinstance(obj, dict):
                            for key in ('build_id', 'buildID', 'main_build_id'):
                                cand = normalize_hex16(str(obj.get(key) or ''), allow32=True)
                                if cand:
                                    return CheatMainFixupsMetadata(build_id=cand)
                    except (OSError, ValueError):
                        pass

        return CheatMainFixupsMetadata()

    @staticmethod
    def read_trampolines_metadata(
        work_dir: str | None = None,
        ipa_path: str | None = None,
        title_id: str = '',
        framework_path: str | None = None,
    ) -> CheatTrampolineMetadata | None:
        """Read `cheat_trampolines.tsv` from framework, work_dir, or .ipa."""
        tid = (title_id or '').strip().upper()
        candidates: list[Path] = []
        if framework_path:
            fp = Path(framework_path)
            candidates.append(fp / 'dm' / 'cheat_trampolines.tsv')
            candidates.append(fp / 'cheat_trampolines.tsv')
        if work_dir and os.path.isdir(work_dir):
            wd = Path(work_dir)
            if tid:
                candidates.append(wd / 'shell-framework' / f'DmGame{tid}.framework' / 'dm' / 'cheat_trampolines.tsv')
            candidates.append(wd / 'cheat_trampolines.tsv')
            try:
                for sub in sorted(wd.iterdir(), key=lambda x: x.name, reverse=True):
                    if sub.is_dir() and not sub.is_symlink():
                        candidates.append(sub / 'cheat_trampolines.tsv')
                        candidates.append(sub / 'dm' / 'cheat_trampolines.tsv')
            except OSError:
                pass
        for p in candidates:
            if p.is_file() and not p.is_symlink():
                try:
                    return CheatTrampolineMetadata.parse(p.read_text(encoding='utf-8', errors='replace'))
                except OSError:
                    continue
        if ipa_path and os.path.isfile(ipa_path):
            try:
                with zipfile.ZipFile(ipa_path, 'r') as zf:
                    for name in zf.namelist():
                        if name.endswith('cheat_trampolines.tsv'):
                            raw = zf.read(name).decode('utf-8', errors='replace')
                            return CheatTrampolineMetadata.parse(raw)
            except Exception:
                pass
        return None

    @staticmethod
    def read_build_id(
        work_dir: str | None = None,
        ipa_path: str | None = None,
        title_id: str = '',
        framework_path: str | None = None,
        seed_root: Path | None = None,
    ) -> str | None:
        meta = CheatFiles.read_fixups_metadata(
            work_dir=work_dir,
            ipa_path=ipa_path,
            title_id=title_id,
            framework_path=framework_path,
            seed_root=seed_root,
        )
        if meta.build_id:
            return meta.build_id
        tramp = CheatFiles.read_trampolines_metadata(
            work_dir=work_dir,
            ipa_path=ipa_path,
            title_id=title_id,
            framework_path=framework_path,
        )
        return tramp.build_id if tramp is not None else None

    @staticmethod
    def parse_txt(text: str) -> list[CheatItem]:
        items: list[CheatItem] = []
        curr: CheatItem | None = None
        for raw in text.splitlines():
            line = raw.strip()
            if not line or line.startswith('#') or line.startswith('//'):
                continue
            if line.startswith('[') and line.endswith(']') and len(line) > 2:
                curr = CheatItem(name=line[1:-1].strip(), is_master=False)
                items.append(curr)
            elif line.startswith('{') and line.endswith('}') and len(line) > 2:
                curr = CheatItem(name=line[1:-1].strip(), is_master=True)
                items.append(curr)
            elif curr is not None:
                curr.lines.append(line)
        return items

    @staticmethod
    def render_txt(items: list[CheatItem]) -> str:
        blocks: list[str] = []
        masters = [it for it in items if it.is_master]
        regulars = [it for it in items if not it.is_master]
        for it in masters + regulars:
            hdr = f'{{{it.name}}}' if it.is_master else f'[{it.name}]'
            body = '\n'.join(it.lines)
            blocks.append(f'{hdr}\n{body}' if body else hdr)
        return '\n\n'.join(blocks) + ('\n' if blocks else '')

    @staticmethod
    def load_folder(folder: str, title_id: str) -> tuple[bool, list[CheatBuildFile]]:
        tid = title_id.strip().upper()
        off_marker = os.path.join(folder, f'.cheats-off-{tid}')
        master_on = not os.path.exists(off_marker)
        if not os.path.isdir(folder):
            return master_on, []
        files: list[CheatBuildFile] = []
        try:
            entries = sorted(os.listdir(folder))
        except OSError:
            return master_on, []
        for name in entries:
            m = BUILD_ID_RE.match(name)
            if not m:
                continue
            bid = m.group(1).upper()
            txt_path = os.path.join(folder, name)
            en_path = os.path.join(folder, f'{bid}.enabled')
            try:
                if os.path.getsize(txt_path) > FILE_MAX:
                    continue
                text = Path(txt_path).read_text(encoding='utf-8', errors='replace')
            except OSError:
                continue
            cheats = CheatFiles.parse_txt(text)
            enabled: set[str] = set()
            if os.path.isfile(en_path):
                try:
                    for ln in Path(en_path).read_text(encoding='utf-8', errors='replace').splitlines():
                        s = ln.strip()
                        if s:
                            enabled.add(s)
                except OSError:
                    pass
            files.append(CheatBuildFile(build_id=bid, path=txt_path, cheats=cheats, enabled=enabled))
        return master_on, files

    @staticmethod
    def set_master(folder: str, title_id: str, enabled: bool) -> None:
        os.makedirs(folder, exist_ok=True)
        off_marker = os.path.join(folder, f'.cheats-off-{title_id.strip().upper()}')
        if enabled:
            if os.path.exists(off_marker):
                try:
                    os.remove(off_marker)
                except OSError:
                    pass
        else:
            try:
                _atomic_write_text(Path(off_marker), '')
            except OSError:
                pass

    @staticmethod
    def set_cheat_enabled(folder: str, build_id: str, cheat_name: str, enabled: bool) -> None:
        os.makedirs(folder, exist_ok=True)
        bid = build_id.strip().upper()
        en_path = Path(folder) / f'{bid}.enabled'
        current: list[str] = []
        if en_path.is_file():
            try:
                current = [ln.strip() for ln in en_path.read_text(encoding='utf-8', errors='replace').splitlines() if ln.strip()]
            except OSError:
                current = []
        if enabled and cheat_name not in current:
            current.append(cheat_name)
        elif not enabled and cheat_name in current:
            current = [x for x in current if x != cheat_name]
        try:
            _atomic_write_text(en_path, '\n'.join(current) + ('\n' if current else ''))
        except OSError:
            pass

    @staticmethod
    def _import_zip_cheats(zip_path: str, dest_folder: str, title_id: str = '') -> tuple[int, list[str]]:
        """Safely validate and import `<16-hex-BUILDID>.txt` files from a `.zip` archive."""
        bn = os.path.basename(zip_path)
        dest_root = Path(dest_folder)
        quota = _ag.ArchiveQuota(max_entries=ZIP_IMPORT_MAX_ENTRIES, max_bytes=ZIP_IMPORT_MAX_BYTES)
        tid_upper = title_id.strip().upper() if title_id and len(title_id.strip()) == 16 else ''
        staged: dict[str, bytes] = {}
        rejected: list[str] = []

        try:
            with zipfile.ZipFile(zip_path, 'r') as zf:
                infos = zf.infolist()
                quota.charge(len(infos), 0, label=bn, error_cls=_ag.ArchiveSafetyError)

                # Phase 1: validate every member path and reject symlinks before extracting anything.
                validated: list[tuple[zipfile.ZipInfo, str]] = []
                for info in infos:
                    is_sym = ((info.external_attr >> 16) & 0o170000) == 0o120000
                    if is_sym:
                        raise _ag.ArchiveSafetyError(f'symlink entry not allowed inside {bn}: {info.filename!r}')
                    raw_trimmed = info.filename.rstrip('/\\') if info.is_dir() else info.filename
                    if not raw_trimmed and info.is_dir():
                        continue
                    clean = _ag.clean_archive_relpath(raw_trimmed)
                    if clean is None or not _ag.is_within(dest_root / clean, dest_root):
                        raise _ag.ArchiveSafetyError(f'unsafe path inside {bn}: {info.filename!r}')
                    if not info.is_dir():
                        validated.append((info, clean))

                # Phase 2: stream matching <BID>.txt members within shared quota and 4 MiB per-file cap.
                for info, clean in validated:
                    entry_name = posixpath.basename(clean)
                    m = BUILD_ID_RE.match(entry_name)
                    if not m:
                        continue
                    dir_part = posixpath.dirname(clean)
                    if tid_upper:
                        other_tids = re.findall(r'[0-9A-Fa-f]{16}', dir_part)
                        if other_tids and all(t.upper() != tid_upper for t in other_tids):
                            continue
                    if info.file_size > FILE_MAX:
                        rejected.append(entry_name)
                        continue
                    chunks: list[bytes] = []
                    total_bytes = 0
                    oversize = False
                    with zf.open(info, 'r') as zsrc:
                        while True:
                            chunk = zsrc.read(65536)
                            if not chunk:
                                break
                            quota.charge(0, len(chunk), label=bn, error_cls=_ag.ArchiveSafetyError)
                            total_bytes += len(chunk)
                            if total_bytes > FILE_MAX:
                                oversize = True
                                break
                            chunks.append(chunk)
                    if oversize:
                        rejected.append(entry_name)
                        continue
                    bid = m.group(1).upper()
                    staged[bid] = b''.join(chunks)
        except (zipfile.BadZipFile, _ag.ArchiveSafetyError, OSError, ValueError, RuntimeError, NotImplementedError, EOFError, zlib.error):
            return 0, [bn]

        imported = 0
        for bid, payload in staged.items():
            try:
                _atomic_write_bytes(dest_root / f'{bid}.txt', payload)
                imported += 1
            except OSError:
                rejected.append(f'{bid}.txt')
        return imported, rejected

    @staticmethod
    def import_paths(paths: list[str], dest_folder: str, title_id: str = '') -> tuple[int, list[str]]:
        os.makedirs(dest_folder, exist_ok=True)
        imported = 0
        rejected: list[str] = []
        for p in paths:
            if os.path.isfile(p) and not os.path.islink(p):
                bn = os.path.basename(p)
                if bn.lower().endswith('.zip'):
                    z_imp, z_rej = CheatFiles._import_zip_cheats(p, dest_folder, title_id=title_id)
                    imported += z_imp
                    rejected.extend(z_rej)
                    continue
                m = BUILD_ID_RE.match(bn)
                if m:
                    try:
                        if os.path.getsize(p) > FILE_MAX:
                            rejected.append(bn)
                            continue
                        dst = os.path.join(dest_folder, f'{m.group(1).upper()}.txt')
                        if os.path.abspath(p) != os.path.abspath(dst):
                            shutil.copy2(p, dst)
                        imported += 1
                    except OSError:
                        rejected.append(bn)
                else:
                    rejected.append(bn)
            elif os.path.isdir(p) and not os.path.islink(p):
                for root, _, files in os.walk(p):
                    if title_id and len(title_id) == 16:
                        other_tids = re.findall(r'[0-9A-Fa-f]{16}', root)
                        if other_tids and all(t.upper() != title_id.upper() for t in other_tids):
                            continue
                    for fn in files:
                        m = BUILD_ID_RE.match(fn)
                        if m:
                            src = os.path.join(root, fn)
                            if os.path.islink(src):
                                continue
                            try:
                                if os.path.getsize(src) > FILE_MAX:
                                    rejected.append(fn)
                                    continue
                                dst = os.path.join(dest_folder, f'{m.group(1).upper()}.txt')
                                if os.path.abspath(src) != os.path.abspath(dst):
                                    shutil.copy2(src, dst)
                                imported += 1
                            except OSError:
                                pass
        return imported, rejected

    # ---- Receipts & 30s anti-crash fuse

    @staticmethod
    def load_fetch_receipt(folder: str, build_id: str | None = None) -> CheatFetchReceipt | None:
        p = Path(folder) / RECEIPT_FILENAME
        if not p.is_file():
            return None
        try:
            obj = json.loads(p.read_text(encoding='utf-8', errors='replace'))
        except (OSError, ValueError):
            return None
        if not isinstance(obj, dict):
            return None
        rec_bid = normalize_hex16(str(obj.get('buildID') or obj.get('build_id') or ''), allow32=True) or ''
        if build_id:
            want_bid = normalize_hex16(build_id, allow32=True) or ''
            if rec_bid and want_bid and rec_bid != want_bid:
                return None
        sources = [str(s) for s in (obj.get('sources') or []) if str(s).strip()]
        try:
            entry_count = int(obj.get('entryCount') or obj.get('entry_count') or 0)
        except (TypeError, ValueError):
            entry_count = 0
        try:
            other_builds = int(obj.get('otherAvailableBuildCount') or obj.get('other_available_build_count') or 0)
        except (TypeError, ValueError):
            other_builds = 0
        try:
            cs_count = int(obj.get('cheatSlipsCount') or obj.get('cheatslips_count') or 0)
        except (TypeError, ValueError):
            cs_count = 0
        cs_status = str(obj.get('cheatSlipsStatus') or obj.get('cheatslips_status') or '')
        if cs_status == 'found':
            cs_status = 'fetched'
        cs_url = str(obj.get('cheatSlipsURL') or obj.get('cheatslips_url') or '')
        return CheatFetchReceipt(
            schema_version=int(obj.get('schemaVersion') or FETCH_SCHEMA_VERSION),
            title_id=str(obj.get('titleID') or obj.get('title_id') or '').upper(),
            build_id=rec_bid,
            status=str(obj.get('status') or 'idle'),
            sources=sources,
            checked_at=str(obj.get('checkedAt') or obj.get('checked_at') or ''),
            entry_count=entry_count,
            sha256=str(obj.get('sha256') or ''),
            other_available_build_count=max(0, other_builds),
            cheatslips_status=cs_status,
            cheatslips_count=max(0, cs_count),
            cheatslips_url=cs_url,
        )

    @staticmethod
    def save_fetch_receipt(folder: str, receipt: CheatFetchReceipt) -> None:
        payload: dict[str, Any] = {
            'schemaVersion': receipt.schema_version,
            'titleID': receipt.title_id.upper(),
            'buildID': receipt.build_id.upper(),
            'status': receipt.status,
            'sources': list(receipt.sources),
            'checkedAt': receipt.checked_at or _dt.datetime.now(_dt.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'),
            'entryCount': int(receipt.entry_count),
            'sha256': receipt.sha256,
            'otherAvailableBuildCount': int(receipt.other_available_build_count),
        }
        if receipt.cheatslips_status:
            payload['cheatSlipsStatus'] = 'fetched' if receipt.cheatslips_status == 'found' else receipt.cheatslips_status
        if receipt.cheatslips_count > 0:
            payload['cheatSlipsCount'] = int(receipt.cheatslips_count)
        if receipt.cheatslips_url:
            payload['cheatSlipsURL'] = receipt.cheatslips_url
        _atomic_write_text(Path(folder) / RECEIPT_FILENAME, json.dumps(payload, indent=2) + '\n')

    @staticmethod
    def load_tripped_receipt(folder: str) -> CheatTrippedReceipt | None:
        p = Path(folder) / TRIPPED_FILENAME
        if not p.is_file():
            return None
        try:
            obj = json.loads(p.read_text(encoding='utf-8', errors='replace'))
        except (OSError, ValueError):
            return None
        if not isinstance(obj, dict):
            return None
        items = [str(x) for x in (obj.get('disabledItems') or obj.get('items') or []) if str(x).strip()]
        master_disabled = bool(obj.get('masterDisabled') or obj.get('master_disabled'))
        if not items and not master_disabled:
            return None
        return CheatTrippedReceipt(items=items, master_disabled=master_disabled)

    @staticmethod
    def clear_tripped_receipt(folder: str) -> None:
        try:
            (Path(folder) / TRIPPED_FILENAME).unlink(missing_ok=True)
        except OSError:
            pass

    # ---- Selective bake preference & filtered cheat file generator

    @staticmethod
    def _selection_path(folder: str, build_id: str) -> Path:
        return Path(folder) / f'.bake-selection-{build_id.strip().upper()}.json'

    @staticmethod
    def load_bake_selection(folder: str, build_id: str) -> CheatBakeSelection:
        bid = normalize_hex16(build_id, allow32=True)
        if not bid:
            return CheatBakeSelection()
        p = CheatFiles._selection_path(folder, bid)
        if not p.is_file():
            return CheatBakeSelection()
        try:
            obj = json.loads(p.read_text(encoding='utf-8', errors='replace'))
        except (OSError, ValueError):
            return CheatBakeSelection()
        if not isinstance(obj, dict):
            return CheatBakeSelection()
        mode = str(obj.get('mode') or BAKE_MODE_ALL)
        if mode not in (BAKE_MODE_ALL, BAKE_MODE_SELECTED):
            mode = BAKE_MODE_ALL
        names = [str(x) for x in (obj.get('selectedNames') or []) if str(x).strip()]
        return CheatBakeSelection(mode=mode, selected_names=names)

    @staticmethod
    def save_bake_selection(folder: str, build_id: str, mode: str, selected_names: list[str]) -> None:
        bid = normalize_hex16(build_id, allow32=True)
        if not bid:
            return
        eff_mode = mode if mode in (BAKE_MODE_ALL, BAKE_MODE_SELECTED) else BAKE_MODE_ALL
        dedup: list[str] = []
        seen: set[str] = set()
        for nm in selected_names:
            s = nm.strip()
            if s and s not in seen:
                seen.add(s)
                dedup.append(s)
        payload = {'mode': eff_mode, 'selectedNames': dedup}
        _atomic_write_text(CheatFiles._selection_path(folder, bid), json.dumps(payload, indent=2) + '\n')

    @staticmethod
    def write_filtered_cheat_file(
        src_txt: str | os.PathLike[str],
        dest_file: str | os.PathLike[str],
        selected_names: list[str] | set[str],
    ) -> int:
        """Write a filtered Atmosphere `<BID>.txt` keeping `{Master}` blocks and chosen entries."""
        src = Path(src_txt)
        if not src.is_file():
            return 0
        wanted = {s.strip() for s in selected_names if s and s.strip()}
        items = CheatFiles.parse_txt(src.read_text(encoding='utf-8', errors='replace'))
        kept = [it for it in items if it.is_valid and (it.is_master or it.name in wanted)]
        if not kept:
            return 0
        _atomic_write_text(Path(dest_file), CheatFiles.render_txt(kept))
        return len(kept)

    @staticmethod
    def prepare_build_cheat_args(
        *,
        title_id: str,
        work_dir: str,
        state_dir: Path | None = None,
        archive_dir: str | None = None,
        build_id: str | None = None,
        auto_fetch: bool = False,
        supports_cheat_dir: bool = True,
        supports_fetch_cheats: bool = True,
        explicit_cheat_dir: str | None = None,
        explicit_cheat_file: str | None = None,
        is_ios: bool = True,
    ) -> tuple[list[str], str]:
        """Build `--fetch-cheats` / `--cheat-dir` / `--cheat-file` args for build_ipa_from_nsp.py.

        Returns `(cli_args, resolved_cheats_dir)`.
        """
        args: list[str] = []
        tid = normalize_hex16(title_id) or title_id.strip().upper()
        cdir = (explicit_cheat_dir or '').strip()
        if not cdir and tid:
            cdir = CheatFiles.cheats_dir(tid, work_dir=work_dir, archive_dir=archive_dir, state_dir=state_dir)

        eff_fetch = bool(auto_fetch and supports_fetch_cheats and not explicit_cheat_file)
        if eff_fetch:
            args.append('--fetch-cheats')

        if not supports_cheat_dir:
            return args, cdir

        chosen_file = (explicit_cheat_file or '').strip()
        if not chosen_file and cdir and os.path.isdir(cdir):
            bid = normalize_hex16(build_id, allow32=True) if build_id else None
            if bid:
                sel = CheatFiles.load_bake_selection(cdir, bid)
                src_txt = Path(cdir) / f'{bid}.txt'
                if sel.mode == BAKE_MODE_SELECTED and src_txt.is_file():
                    stage_dir = Path(work_dir) / '_selected_cheats' if work_dir else Path(cdir) / '.selected'
                    stage_file = stage_dir / f'{bid}.txt'
                    if CheatFiles.write_filtered_cheat_file(src_txt, stage_file, sel.selected_names) > 0:
                        chosen_file = str(stage_file)
                    else:
                        # User explicitly chose selected mode with zero selected entries: skip baking.
                        return args, cdir

        has_local_cheats = bool(
            cdir and os.path.isdir(cdir) and any(BUILD_ID_RE.match(n) for n in os.listdir(cdir))
        )
        if chosen_file:
            args += ['--cheat-file', chosen_file]
            if cdir:
                args += ['--cheat-dir', cdir]
        elif (eff_fetch or (is_ios and has_local_cheats)) and cdir:
            os.makedirs(cdir, exist_ok=True)
            args += ['--cheat-dir', cdir]

        return args, cdir


# ---------------------------------------------------------------------------
# Online cheat fetcher & preview diff / merge (aligned with cheat_fetch.py)
# ---------------------------------------------------------------------------

def _parse_db_entries(payload: Any, build_id: str) -> list[CheatItem]:
    if not isinstance(payload, dict):
        return []
    bid_up = build_id.upper()
    bid_lo = build_id.lower()
    raw_map = None
    for k, v in payload.items():
        if isinstance(k, str) and normalize_hex16(k, allow32=True) == bid_up and isinstance(v, dict):
            raw_map = v
            break
    if raw_map is None:
        raw_map = payload.get(bid_up) or payload.get(bid_lo)
    if not isinstance(raw_map, dict):
        return []
    items: list[CheatItem] = []
    for raw_name, raw_body in raw_map.items():
        if not isinstance(raw_name, str):
            continue
        if isinstance(raw_body, list) and all(isinstance(x, str) for x in raw_body):
            body_text = '\n'.join(raw_body)
        elif isinstance(raw_body, str):
            body_text = raw_body
        else:
            continue
        hdr = raw_name.strip()
        is_master = hdr.startswith('{') and hdr.endswith('}') and len(hdr) > 2
        if is_master or (hdr.startswith('[') and hdr.endswith(']') and len(hdr) > 2):
            clean_name = hdr[1:-1].strip()
        else:
            clean_name = hdr
        if not clean_name:
            continue
        canonical_hdr = f'{{{clean_name}}}' if is_master else f'[{clean_name}]'
        lines = [ln.strip() for ln in body_text.splitlines() if ln.strip() and not ln.strip().startswith(('#', '//'))]
        if lines and lines[0].lower() == canonical_hdr.lower():
            lines = lines[1:]
        if not lines:
            continue
        item = CheatItem(name=clean_name, lines=lines, is_master=is_master)
        if item.is_valid:
            items.append(item)
    return items


def _collect_other_build_ids(payload: Any, current_build_id: str) -> set[str]:
    """Return normalized 16-hex Build IDs present in a switch-cheats-db JSON other than current_build_id."""
    if not isinstance(payload, dict):
        return set()
    bid_up = current_build_id.upper()
    others: set[str] = set()
    for k, v in payload.items():
        if not isinstance(k, str) or not isinstance(v, dict) or not v:
            continue
        ks = k.strip()
        if ks.lower() == 'attribution':
            continue
        if not HEX16_OR_32_RE.match(ks):
            continue
        norm = normalize_hex16(ks, allow32=True)
        if norm and norm != bid_up:
            others.add(norm)
    return others


def _default_urlopen(req: urllib.request.Request, timeout: float):
    # urllib.request.urlopen honors Windows system proxy settings and HTTP(S)_PROXY automatically.
    return urllib.request.urlopen(req, timeout=timeout)


def _source_candidate_urls(base_url: str, preferred_mirror: str | None) -> list[tuple[str | None, str]]:
    """Return `(mirror_prefix_or_none, full_url)` candidates, keeping a proven mirror first."""
    all_urls = _tc.mirror_urls(base_url)
    candidates: list[tuple[str | None, str]] = []
    for u in all_urls:
        prefix = u[:-len(base_url)] if u.endswith(base_url) and len(u) > len(base_url) else None
        candidates.append((prefix, u))
    if preferred_mirror is not None:
        candidates.sort(key=lambda item: 0 if item[0] == preferred_mirror else 1)
    return candidates


def fetch_online_cheats(
    title_id: str,
    build_id: str,
    folder: str,
    *,
    timeout: float = DEFAULT_FETCH_TIMEOUT,
    urlopen: Callable[..., Any] | None = None,
    cheatslips_token: str | None = None,
    state_dir: Path | None = None,
    enable_cheatslips: bool = True,
) -> CheatFetchOutcome:
    """Fetch public Atmosphere cheats for (title_id, build_id) with GitHub mirror and CheatSlips fallback."""
    tid = normalize_hex16(title_id)
    bid = normalize_hex16(build_id, allow32=True)
    if not tid or not bid:
        return CheatFetchOutcome(status='not_found')

    opener = urlopen or _default_urlopen
    merged_by_key: dict[str, CheatItem] = {}
    ordered_keys: list[str] = []
    matched_sources: list[str] = []
    other_builds: set[str] = set()
    sources_ok_count = 0
    had_network_error = False
    preferred_mirror: str | None = None

    for src_label, url_tpl in FETCH_SOURCES:
        is_txt = url_tpl.endswith('.txt')
        base_url = url_tpl.format(tid=tid, bid=bid, bid_lower=bid.lower())
        candidates = _source_candidate_urls(base_url, preferred_mirror)
        entries: list[CheatItem] = []
        source_ok = False
        for mirror_prefix, url in candidates:
            req = urllib.request.Request(url, headers={'User-Agent': USER_AGENT})
            try:
                with opener(req, timeout=timeout) as resp:
                    status_code = getattr(resp, 'status', 200)
                    if status_code == 404:
                        source_ok = True
                        if mirror_prefix is not None and preferred_mirror is None:
                            preferred_mirror = mirror_prefix
                        break
                    if status_code != 200:
                        had_network_error = True
                        continue
                    raw_bytes = resp.read(FILE_MAX + 1)
                    if len(raw_bytes) > FILE_MAX:
                        had_network_error = True
                        continue
                    if is_txt:
                        text = raw_bytes.decode('utf-8', errors='replace')
                        entries = [it for it in CheatFiles.parse_txt(text) if it.is_valid]
                    else:
                        parsed = json.loads(raw_bytes.decode('utf-8', errors='replace'))
                        if not isinstance(parsed, dict):
                            had_network_error = True
                            continue
                        other_builds.update(_collect_other_build_ids(parsed, bid))
                        entries = _parse_db_entries(parsed, bid)
                    source_ok = True
                    if mirror_prefix is not None and preferred_mirror is None:
                        preferred_mirror = mirror_prefix
                    break
            except urllib.error.HTTPError as e:
                if e.code == 404:
                    source_ok = True
                    if mirror_prefix is not None and preferred_mirror is None:
                        preferred_mirror = mirror_prefix
                    break
                had_network_error = True
                continue
            except (urllib.error.URLError, http.client.HTTPException, TimeoutError, OSError, ValueError):
                had_network_error = True
                continue

        if source_ok:
            sources_ok_count += 1
        if entries:
            matched_sources.append(src_label)
            for it in entries:
                k = it.cheat_key.lower()
                if k not in merged_by_key:
                    merged_by_key[k] = it
                    ordered_keys.append(k)

    other_build_count = len(other_builds)
    cheatslips_status = ''
    cheatslips_count = 0
    cheatslips_url = ''

    if not ordered_keys and enable_cheatslips:
        from . import cheatslips as cs_mod

        if cheatslips_token is not None:
            eff_token: str | None = cheatslips_token
        elif state_dir is not None:
            eff_token = cs_mod.load_token(state_dir=state_dir)
        elif urlopen is None:
            eff_token = cs_mod.load_token()
        else:
            eff_token = None

        cs_res = cs_mod.fetch_cheatslips(
            tid,
            bid,
            token=eff_token,
            timeout=timeout,
            urlopen=opener,
        )
        cheatslips_status = 'fetched' if cs_res.status == 'found' else cs_res.status
        cheatslips_count = cs_res.available_count
        cheatslips_url = cs_res.page_url
        if cs_res.status in ('fetched', 'found') and cs_res.entries:
            cheatslips_status = 'fetched'
            matched_sources.append('CheatSlips')
            for it in cs_res.entries:
                k = it.cheat_key.lower()
                if k not in merged_by_key:
                    merged_by_key[k] = it
                    ordered_keys.append(k)

    now_iso = _dt.datetime.now(_dt.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
    dest_dir = Path(folder)
    dest_dir.mkdir(parents=True, exist_ok=True)
    local_txt = dest_dir / f'{bid}.txt'
    local_exists = local_txt.is_file()
    old_receipt = CheatFiles.load_fetch_receipt(folder, bid)

    if not ordered_keys:
        if sources_ok_count == len(FETCH_SOURCES) or not had_network_error:
            status = 'not_found'
        else:
            status = 'network_error'
        receipt = CheatFetchReceipt(
            title_id=tid,
            build_id=bid,
            status=status,
            sources=[],
            checked_at=now_iso,
            entry_count=0,
            sha256=old_receipt.sha256 if old_receipt else '',
            other_available_build_count=other_build_count,
            cheatslips_status=cheatslips_status,
            cheatslips_count=cheatslips_count,
            cheatslips_url=cheatslips_url,
        )
        if not local_exists:
            CheatFiles.save_fetch_receipt(folder, receipt)
        elif cheatslips_status in ('available_needs_token', 'token_invalid', 'rate_limited') or other_build_count > 0:
            # Preserve local file protection sha256 while surfacing CheatSlips / other-build metadata.
            CheatFiles.save_fetch_receipt(folder, receipt)
        return CheatFetchOutcome(
            status=status,
            receipt=receipt,
            other_available_build_count=other_build_count,
            cheatslips_status=cheatslips_status,
            cheatslips_count=cheatslips_count,
            cheatslips_url=cheatslips_url,
        )

    online_items = [merged_by_key[k] for k in ordered_keys]
    online_text = CheatFiles.render_txt(online_items)
    if len(online_text.encode('utf-8')) > FILE_MAX:
        # Enforce 4 MiB hard cap across merged multi-source output.
        masters = [it for it in online_items if it.is_master]
        regulars = [it for it in online_items if not it.is_master]
        capped_items: list[CheatItem] = []
        for it in masters + regulars:
            trial = capped_items + [it]
            if len(CheatFiles.render_txt(trial).encode('utf-8')) <= FILE_MAX:
                capped_items.append(it)
        if not capped_items:
            receipt = CheatFetchReceipt(
                title_id=tid,
                build_id=bid,
                status='network_error',
                sources=[],
                checked_at=now_iso,
                entry_count=0,
                sha256=old_receipt.sha256 if old_receipt else '',
                other_available_build_count=other_build_count,
                cheatslips_status=cheatslips_status,
                cheatslips_count=cheatslips_count,
                cheatslips_url=cheatslips_url,
            )
            if not local_exists:
                CheatFiles.save_fetch_receipt(folder, receipt)
            return CheatFetchOutcome(
                status='network_error',
                receipt=receipt,
                other_available_build_count=other_build_count,
                cheatslips_status=cheatslips_status,
                cheatslips_count=cheatslips_count,
                cheatslips_url=cheatslips_url,
            )
        online_items = capped_items
        online_text = CheatFiles.render_txt(online_items)
    online_sha = _sha256_bytes(online_text.encode('utf-8'))

    if local_exists:
        local_bytes = local_txt.read_bytes()
        local_sha = _sha256_bytes(local_bytes)
        if local_sha == online_sha:
            receipt = CheatFetchReceipt(
                title_id=tid,
                build_id=bid,
                status='found',
                sources=matched_sources,
                checked_at=now_iso,
                entry_count=len(online_items),
                sha256=online_sha,
                other_available_build_count=other_build_count,
                cheatslips_status=cheatslips_status,
                cheatslips_count=cheatslips_count,
                cheatslips_url=cheatslips_url,
            )
            CheatFiles.save_fetch_receipt(folder, receipt)
            return CheatFetchOutcome(
                status='found',
                receipt=receipt,
                entry_count=len(online_items),
                sources=matched_sources,
                other_available_build_count=other_build_count,
                cheatslips_status=cheatslips_status,
                cheatslips_count=cheatslips_count,
                cheatslips_url=cheatslips_url,
            )

        # If local file was previously auto-fetched and never edited by the user, update seamlessly.
        if old_receipt and old_receipt.sha256 and old_receipt.sha256 == local_sha:
            _atomic_write_text(local_txt, online_text)
            receipt = CheatFetchReceipt(
                title_id=tid,
                build_id=bid,
                status='found',
                sources=matched_sources,
                checked_at=now_iso,
                entry_count=len(online_items),
                sha256=online_sha,
                other_available_build_count=other_build_count,
                cheatslips_status=cheatslips_status,
                cheatslips_count=cheatslips_count,
                cheatslips_url=cheatslips_url,
            )
            CheatFiles.save_fetch_receipt(folder, receipt)
            return CheatFetchOutcome(
                status='found',
                receipt=receipt,
                entry_count=len(online_items),
                sources=matched_sources,
                other_available_build_count=other_build_count,
                cheatslips_status=cheatslips_status,
                cheatslips_count=cheatslips_count,
                cheatslips_url=cheatslips_url,
            )

        # Preserve user-supplied or user-edited file and return a diff candidate for preview.
        local_items = CheatFiles.parse_txt(local_bytes.decode('utf-8', errors='replace'))
        local_keys = {it.cheat_key.lower() for it in local_items}
        online_keys = {it.cheat_key.lower() for it in online_items}
        added = [it.name for it in online_items if it.cheat_key.lower() not in local_keys]
        same = [it.name for it in online_items if it.cheat_key.lower() in local_keys]
        local_only = [it.name for it in local_items if it.cheat_key.lower() not in online_keys]
        candidate = CheatOnlineCandidate(
            title_id=tid,
            build_id=bid,
            sources=matched_sources,
            raw_text=online_text,
            entries=online_items,
            added_names=added,
            same_names=same,
            local_only_names=local_only,
        )
        receipt = CheatFetchReceipt(
            title_id=tid,
            build_id=bid,
            status='preserved',
            sources=matched_sources,
            checked_at=now_iso,
            entry_count=len(online_items),
            sha256=old_receipt.sha256 if old_receipt else '',
            other_available_build_count=other_build_count,
            cheatslips_status=cheatslips_status,
            cheatslips_count=cheatslips_count,
            cheatslips_url=cheatslips_url,
        )
        CheatFiles.save_fetch_receipt(folder, receipt)
        return CheatFetchOutcome(
            status='preserved',
            receipt=receipt,
            candidate=candidate,
            entry_count=len(online_items),
            sources=matched_sources,
            other_available_build_count=other_build_count,
            cheatslips_status=cheatslips_status,
            cheatslips_count=cheatslips_count,
            cheatslips_url=cheatslips_url,
        )

    _atomic_write_text(local_txt, online_text)
    receipt = CheatFetchReceipt(
        title_id=tid,
        build_id=bid,
        status='found',
        sources=matched_sources,
        checked_at=now_iso,
        entry_count=len(online_items),
        sha256=online_sha,
        other_available_build_count=other_build_count,
        cheatslips_status=cheatslips_status,
        cheatslips_count=cheatslips_count,
        cheatslips_url=cheatslips_url,
    )
    CheatFiles.save_fetch_receipt(folder, receipt)
    return CheatFetchOutcome(
        status='found',
        receipt=receipt,
        entry_count=len(online_items),
        sources=matched_sources,
        other_available_build_count=other_build_count,
        cheatslips_status=cheatslips_status,
        cheatslips_count=cheatslips_count,
        cheatslips_url=cheatslips_url,
    )


def apply_online_candidate(
    folder: str,
    candidate: CheatOnlineCandidate,
    *,
    mode: str,  # 'merge' | 'replace'
) -> tuple[int, str]:
    """Apply an online candidate over a local cheat file with `.bak` backup.

    Returns `(affected_count, backup_filename)`.
    """
    bid = candidate.build_id.upper()
    dest = Path(folder) / f'{bid}.txt'
    bak_name = f'{bid}.txt.bak'
    bak_path = Path(folder) / bak_name
    local_items: list[CheatItem] = []
    if dest.is_file():
        raw_local = dest.read_bytes()
        _atomic_write_text(bak_path, raw_local.decode('utf-8', errors='replace'))
        local_items = CheatFiles.parse_txt(raw_local.decode('utf-8', errors='replace'))

    now_iso = _dt.datetime.now(_dt.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
    if mode == 'replace':
        new_text = candidate.raw_text
        _atomic_write_text(dest, new_text)
        sha = _sha256_bytes(new_text.encode('utf-8'))
        CheatFiles.save_fetch_receipt(
            folder,
            CheatFetchReceipt(
                title_id=candidate.title_id,
                build_id=bid,
                status='found',
                sources=candidate.sources,
                checked_at=now_iso,
                entry_count=len(candidate.entries),
                sha256=sha,
            ),
        )
        return len(candidate.entries), bak_name

    # mode == 'merge': keep all local entries and append non-duplicate online entries
    local_keys = {it.cheat_key.lower() for it in local_items}
    additions = [it for it in candidate.entries if it.cheat_key.lower() not in local_keys]
    merged_items = list(local_items) + additions
    new_text = CheatFiles.render_txt(merged_items)
    _atomic_write_text(dest, new_text)
    CheatFiles.save_fetch_receipt(
        folder,
        CheatFetchReceipt(
            title_id=candidate.title_id,
            build_id=bid,
            status='found',
            sources=candidate.sources,
            checked_at=now_iso,
            entry_count=len(merged_items),
            sha256='',  # user-merged file stays protected from silent overwrite
        ),
    )
    return len(additions), bak_name


def sort_cheat_build_files(
    files: list[CheatBuildFile],
    current_build_id: str | None,
) -> list[CheatBuildFile]:
    """Place the file matching ``current_build_id`` first, then other builds sorted by build ID."""
    target = (current_build_id or '').strip().upper()
    if not target:
        return sorted(files, key=lambda bf: bf.build_id.upper())
    return sorted(
        files,
        key=lambda bf: (0 if bf.build_id.upper() == target else 1, bf.build_id.upper()),
    )


def decide_cheatslips_guidance(
    outcome: CheatFetchOutcome,
    *,
    has_token: bool,
) -> str | None:
    """Decide whether a finished online fetch should show a CheatSlips configuration guidance alert.

    Returns ``'available_needs_token'``, ``'token_invalid'``, ``'suggest_token'``, or ``None``.
    """
    if outcome.status == 'found':
        return None
    if outcome.status == 'preserved' and outcome.candidate is not None:
        return None
    if outcome.cheatslips_status == 'available_needs_token' and outcome.cheatslips_count > 0:
        return 'available_needs_token'
    if outcome.cheatslips_status == 'token_invalid':
        return 'token_invalid'
    if not has_token and outcome.status in ('not_found', 'network_error', 'offline'):
        return 'suggest_token'
    return None
