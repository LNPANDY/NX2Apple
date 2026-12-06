"""Shared-app (`NX2Apple.ipa`) library management and IPA export for the Qt front end.

Mirrors the Mac Swift launcher's `ShellInstall.swift`, `ShellExport.swift`, and
`ShellFrameworks.swift`. Each game is built as `DmGame<TitleID>.framework` with
`--shell-framework <work_dir>/shell-framework`, mirrored into `<shell_root>/frameworks/`,
recorded in `<shell_root>/shell.json`, and packed into `<shell_root>/export/NX2Apple.ipa`
inside a pre-built `DmShell.app` template (`frontend-ios` SwiftUI shell).
"""
from __future__ import annotations

import json
import os
import plistlib
import re
import shutil
import struct
import subprocess
import sys
import uuid
import zipfile
import zlib
from dataclasses import dataclass, field
from pathlib import Path
from typing import Callable

from .. import known_banners as _kb
from .. import platform_util as pu
from . import archive_guard as ag
from . import fix_ipa_modes, macho_sign, toolchain as tc

IPA_NAME = 'NX2Apple.ipa'
APP_NAME = 'DmShell.app'
SCHEME = 'DmShell'
DEFAULT_BUNDLE_ID = 'io.github.lumysia.nx2apple-online.shell'
DISCARD_PREFIX = '.discarded-'
SHELL_ENTITLEMENTS = {'com.apple.developer.kernel.increased-memory-limit': True}
PACK_STORE_SUFFIXES = '.metallib:.img:.png:.jpg:.jpeg:.ttf:.zst'
ZIP32_ENTRY_LIMIT = 0xFFFF - 2  # 65,533: reserves _CodeSignature/ and CodeResources for sideloaders
_IGNORED_META_FILES = frozenset({'.titleid', '.packstamp'})
_BUNDLE_ID_RE = re.compile(
    r'^[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?(?:\.[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?)+$'
)


def normalize_custom_bundle_id(raw: str | None) -> str:
    """Trim surrounding whitespace from an optional custom export bundle ID."""
    return str(raw or '').strip()


def is_valid_bundle_id(raw: str | None) -> bool:
    """Validate a reverse-domain iOS bundle ID (mirrors Mac `ShellInstall.isValidBundleID`)."""
    trimmed = normalize_custom_bundle_id(raw)
    if not trimmed or len(trimmed.encode('utf-8')) > 255:
        return False
    return bool(_BUNDLE_ID_RE.fullmatch(trimmed))


_PACKAGE_EXTS = frozenset({'.nsp', '.xci', '.nsz', '.xcz', '.nup'})
_DUMP_BRACKET_RE = re.compile(r'\[[^\]]*\]')
_DUMP_PAREN_RE = re.compile(r'\(\s*(?:\d+(?:[.,]\d+)?\s*(?:B|KB|MB|GB|TB|KiB|MiB|GiB|TiB)|v\d+(?:\.\d+)*)\s*\)', re.I)
_DUMP_BARE_TID_RE = re.compile(r'(?:^|[\s_\-]+)0[14][0-9A-Fa-f]{14}(?![0-9A-Fa-f])(?:[_ ]v\d+)?(?:_[0-9A-Fa-f]{8,64})?(?:\s*[\-_]\s*)?')


def clean_shell_game_name(raw: str, framework: str = '', title_id: str = '') -> str:
    """Normalize a game title written to `shell.json`, stripping dump tags and `.nsp`/`.xci` extensions."""
    trimmed = (raw or '').strip()
    tid = (title_id or '').strip()
    base_name = os.path.basename(trimmed) if ('/' in trimmed or '\\' in trimmed) else trimmed
    stem, ext = os.path.splitext(base_name)
    candidate = stem.strip() if ext.lower() in _PACKAGE_EXTS and stem.strip() else base_name
    cleaned = _DUMP_BRACKET_RE.sub('', candidate)
    cleaned = _DUMP_PAREN_RE.sub('', cleaned)
    cleaned = _DUMP_BARE_TID_RE.sub(' ', cleaned)
    cleaned = re.sub(r'\s+', ' ', cleaned).strip(' -._\t\n\r')

    looks_raw_or_empty = (
        not trimmed
        or cleaned != trimmed
        or (tid and trimmed.lower() == tid.lower())
    )
    if looks_raw_or_empty and framework:
        manifest_p = Path(framework) / 'game.manifest.json'
        if manifest_p.is_file():
            try:
                data = json.loads(manifest_p.read_text(encoding='utf-8'))
                if isinstance(data, dict):
                    mname = str(data.get('name') or '').strip()
                    if mname and (not tid or mname.lower() != tid.lower()):
                        return mname
            except Exception:
                pass
    if cleaned:
        return cleaned
    return tid or candidate or trimmed


@dataclass
class ShellGame:
    title_id: str
    name: str
    framework: str

    def to_dict(self) -> dict[str, str]:
        return {
            'framework': self.framework,
            'name': self.name,
            'titleID': self.title_id,
        }

    @classmethod
    def from_dict(cls, d: dict) -> ShellGame | None:
        tid = str(d.get('titleID') or d.get('title_id') or '').strip().upper()
        fw = str(d.get('framework') or '').strip()
        if not tid or not fw:
            return None
        return cls(title_id=tid, name=str(d.get('name') or ''), framework=fw)


@dataclass
class ShellLibrary:
    bundle_id: str = DEFAULT_BUNDLE_ID
    team: str = ''
    games: list[ShellGame] = field(default_factory=list)
    export_bundle_id: str = ''

    @staticmethod
    def state_file(root: str | os.PathLike) -> Path:
        return Path(root) / 'shell.json'

    @classmethod
    def load(cls, root: str | os.PathLike) -> ShellLibrary:
        p = cls.state_file(root)
        if not p.is_file():
            return cls()
        try:
            data = json.loads(p.read_text(encoding='utf-8'))
            if not isinstance(data, dict):
                return cls()
            bundle_id = str(data.get('bundleID') or DEFAULT_BUNDLE_ID).strip() or DEFAULT_BUNDLE_ID
            team = str(data.get('team') or '').strip()
            export_bundle_id = normalize_custom_bundle_id(data.get('exportBundleID'))
            games: list[ShellGame] = []
            for item in data.get('games') or []:
                if isinstance(item, dict):
                    g = ShellGame.from_dict(item)
                    if g is not None:
                        games.append(g)
            return cls(bundle_id=bundle_id, team=team, games=games, export_bundle_id=export_bundle_id)
        except Exception:
            return cls()

    def save(self, root: str | os.PathLike) -> None:
        root_p = Path(root)
        root_p.mkdir(parents=True, exist_ok=True)
        payload: dict[str, object] = {
            'bundleID': self.bundle_id,
            'games': [g.to_dict() for g in self.games],
            'team': self.team,
        }
        trimmed_export = normalize_custom_bundle_id(self.export_bundle_id)
        if trimmed_export:
            payload['exportBundleID'] = trimmed_export
        tmp = root_p / f'.shell.json.{uuid.uuid4().hex[:8]}'
        tmp.write_text(json.dumps(payload, indent=2, sort_keys=True, ensure_ascii=False) + '\n',
                       encoding='utf-8')
        os.replace(tmp, self.state_file(root_p))

    def add(self, game: ShellGame) -> None:
        cleaned_name = clean_shell_game_name(game.name, framework=game.framework, title_id=game.title_id)
        normalized = ShellGame(title_id=game.title_id, name=cleaned_name, framework=game.framework)
        for i, existing in enumerate(self.games):
            if existing.title_id == normalized.title_id:
                self.games[i] = normalized
                return
        self.games.append(normalized)

    def drop_missing(self, exists: Callable[[str], bool] = os.path.isdir) -> None:
        self.games = [g for g in self.games if exists(g.framework)]


def export_folder(root: str | os.PathLike) -> Path:
    return Path(root) / 'export'


def ipa_path(root: str | os.PathLike) -> Path:
    return export_folder(root) / IPA_NAME


def export_stage(root: str | os.PathLike) -> Path:
    return export_folder(root) / 'stage'


def externalized_titles(_root: str | os.PathLike) -> set[str]:
    """Compatibility stub: shell frameworks no longer embed or externalize `msl/` ledgers."""
    return set()


def _is_candidate_romfs_img_name(name: str) -> bool:
    if not name or name.startswith('.') or name in _IGNORED_META_FILES:
        return False
    low = name.lower()
    if not low.endswith('.img'):
        return False
    if '.nxpart' in low:
        return False
    return True


def primary_romfs_image(archive_dir: str | os.PathLike) -> Path | None:
    """Locate the primary RomFS `.img` inside `archive_dir`.

    Prefers `<FolderName>.img`, then `romfs.img` (case-insensitive), then a sole
    top-level non-hidden `*.img`, ignoring `.titleid`, `.packstamp`, `*.id`, and `*.nxpart*`.
    """
    d = Path(archive_dir)
    if not d.is_dir():
        return None
    try:
        top_imgs = sorted(
            (
                p for p in d.iterdir()
                if p.is_file() and _is_candidate_romfs_img_name(p.name)
            ),
            key=lambda p: p.name,
        )
    except OSError:
        return None
    if not top_imgs:
        return None

    folder_img = f'{d.name}.img'
    for p in top_imgs:
        if p.name == folder_img:
            return p
    folder_img_low = folder_img.lower()
    for p in top_imgs:
        if p.name.lower() == folder_img_low:
            return p

    for p in top_imgs:
        if p.name == 'romfs.img':
            return p
    for p in top_imgs:
        if p.name.lower() == 'romfs.img':
            return p

    if len(top_imgs) == 1:
        return top_imgs[0]
    return None


def collect_archive_transfer_files(archive_dir: str | os.PathLike) -> dict[str, Path]:
    """Return `{rel_posix: abs_path}` for transferable game data in `archive_dir` (primary `.img` + `aoc/**`)."""
    d = Path(archive_dir)
    if not d.is_dir():
        return {}
    out: dict[str, Path] = {}
    img = primary_romfs_image(d)
    if img is not None:
        out[img.name] = img
    aoc_dir = d / 'aoc'
    if aoc_dir.is_dir():
        for dirpath, dirnames, filenames in os.walk(aoc_dir):
            dirnames[:] = sorted(
                dn for dn in dirnames
                if not dn.startswith('.') and dn not in _IGNORED_META_FILES
            )
            for fname in sorted(filenames):
                if fname.startswith('.') or fname in _IGNORED_META_FILES:
                    continue
                low = fname.lower()
                if low.endswith(('.part', '.partial')) or '.nxpart' in low:
                    continue
                fp = Path(dirpath) / fname
                if fp.is_file():
                    rel = fp.relative_to(d).as_posix()
                    out[rel] = fp
    return out


def find_stale_frameworks(root: str | os.PathLike, repo: str | os.PathLike) -> list[ShellGame]:
    """Return built games in `root` whose `game.manifest.json` chain differs from `repo`'s `DMSH_CHAIN`."""
    expected_chain = _dm_chain(Path(repo))
    if not expected_chain:
        return []
    library = ShellLibrary.load(root)
    library.drop_missing()
    stale: list[ShellGame] = []
    for g in library.games:
        mp = Path(g.framework) / 'game.manifest.json'
        if not mp.is_file():
            continue
        try:
            data = json.loads(mp.read_text(encoding='utf-8'))
        except Exception:
            continue
        if isinstance(data, dict):
            chain = str(data.get('chain') or '').strip()
            if chain and chain != expected_chain:
                stale.append(g)
    return stale


def frameworks_mirror(root: str | os.PathLike) -> Path:
    return Path(root) / 'frameworks'


def mirrored_framework(root: str | os.PathLike, title_id: str) -> Path:
    return frameworks_mirror(root) / f'DmGame{title_id}.framework'


def title_id_of_framework(framework: str | os.PathLike) -> str:
    name = Path(framework).name
    if name.startswith('DmGame') and name.endswith('.framework') and len(name) > len('DmGame.framework'):
        raw = name[len('DmGame'):-len('.framework')]
        return raw.upper() if re.fullmatch(r'[0-9A-Fa-f]{16}', raw) else raw
    return ''


def built_framework(work_dir: str | os.PathLike) -> Path | None:
    """Return the newest `DmGame*.framework` inside `<work_dir>/shell-framework`."""
    folder = Path(work_dir) / 'shell-framework'
    if not folder.is_dir():
        return None
    cands = [
        p for p in folder.iterdir()
        if p.is_dir() and p.name.startswith('DmGame') and p.name.endswith('.framework')
        and len(p.name) > len('DmGame.framework')
    ]
    if not cands:
        return None

    def key(p: Path) -> tuple[float, str]:
        try:
            return (p.stat().st_mtime, p.name)
        except OSError:
            return (0.0, p.name)

    return max(cands, key=key)


def discard(path: str | os.PathLike) -> bool:
    """Rename `path` to a hidden `.discarded-<uuid>` sibling and remove it."""
    p = Path(path)
    if not p.exists():
        return True
    aside = p.parent / f'{DISCARD_PREFIX}{uuid.uuid4().hex}'
    try:
        p.rename(aside)
    except OSError:
        shutil.rmtree(p, ignore_errors=True)
        return not p.exists()
    shutil.rmtree(aside, ignore_errors=True)
    return True


def sweep_discarded(folder: str | os.PathLike) -> None:
    f = Path(folder)
    if not f.is_dir():
        return
    try:
        for child in f.iterdir():
            if child.name.startswith(DISCARD_PREFIX):
                shutil.rmtree(child, ignore_errors=True)
    except OSError:
        pass


def mirror_framework(framework: str | os.PathLike, root: str | os.PathLike,
                     title_id: str | None = None) -> Path:
    """Copy `framework` into `<root>/frameworks/DmGame<titleID>.framework` atomically."""
    src = Path(framework)
    tid = title_id or title_id_of_framework(src)
    mirror = mirrored_framework(root, tid)
    if src.resolve() == mirror.resolve():
        return mirror
    mirror.parent.mkdir(parents=True, exist_ok=True)
    tmp = mirror.parent / f'{DISCARD_PREFIX}{uuid.uuid4().hex}'
    try:
        shutil.copytree(src, tmp, symlinks=True)
        if not discard(mirror):
            raise OSError(f'could not replace existing framework mirror at {mirror}')
        tmp.rename(mirror)
    except BaseException:
        shutil.rmtree(tmp, ignore_errors=True)
        raise
    return mirror


def mirror_frameworks(library: ShellLibrary, root: str | os.PathLike,
                      log: Callable[[str], None] = lambda _: None) -> None:
    for g in library.games:
        mirror = mirrored_framework(root, g.title_id)
        if Path(g.framework) == mirror:
            continue
        if Path(g.framework).is_dir():
            try:
                mirror_framework(g.framework, root, g.title_id)
                g.framework = str(mirror)
            except OSError as e:
                log(f"library: {g.title_id}'s framework could not be mirrored at {mirror}, "
                    f"it stays at {g.framework}: {e}\n")
        elif mirror.is_dir():
            log(f"library: {g.title_id}'s build folder is gone, its framework is the mirror at {mirror}\n")
            g.framework = str(mirror)


def missing_file_in_framework(framework: str | os.PathLike, title_id: str) -> str | None:
    """Return the first required file missing from `framework`, or None when whole."""
    fw = Path(framework)
    manifest_p = fw / 'game.manifest.json'
    if not manifest_p.is_file():
        return 'game.manifest.json'
    try:
        data = json.loads(manifest_p.read_text(encoding='utf-8'))
        if not isinstance(data, dict):
            return 'game.manifest.json'
    except Exception:
        return 'game.manifest.json'
    if data.get('loader') != 'FH':
        return 'game.manifest.json (loader != FH)'
    exe = str(data.get('framework_executable') or '').strip() or f'DmGame{title_id}'
    if not (fw / exe).is_file():
        return exe
    return None


def leave_out_incomplete(
    library: ShellLibrary,
    root: str | os.PathLike,
    title_id: str,
    name: str,
    t_func: Callable[..., str],
    log: Callable[[str], None] = lambda _: None,
) -> tuple[list[str], str | None]:
    """Filter out incomplete earlier frameworks; fail if the current game's framework is incomplete."""
    notes: list[str] = []
    gone: set[str] = set()
    for g in library.games:
        missing = missing_file_in_framework(g.framework, g.title_id)
        if missing is None:
            continue
        if g.title_id == title_id:
            return [], t_func('shell.frameworkIncomplete', name, missing)
        label = g.name or g.title_id
        note = t_func('shell.gameLeftOut', label, missing)
        log(f'library: {note} ({g.framework})\n')
        notes.append(note)
        gone.add(g.title_id)
        if Path(g.framework) == mirrored_framework(root, g.title_id):
            discard(g.framework)
    if gone:
        library.games = [g for g in library.games if g.title_id not in gone]
    return notes, None


def _png_chunk(tag: bytes, payload: bytes) -> bytes:
    crc = zlib.crc32(tag + payload) & 0xFFFFFFFF
    return struct.pack('>I', len(payload)) + tag + payload + struct.pack('>I', crc)


def _square_png_fallback_pure_python(src_path: Path, size: int = 512) -> bytes | None:
    """Pure-Python center-crop + nearest resize for 8-bit non-interlaced RGB/RGBA PNGs when Pillow is unavailable."""
    try:
        raw = src_path.read_bytes()
    except OSError:
        return None
    if len(raw) < 33 or raw[:8] != b'\x89PNG\r\n\x1a\n':
        return None
    pos = 8
    width = height = bit_depth = color_type = interlace = 0
    idat_parts: list[bytes] = []
    while pos + 8 <= len(raw):
        length = struct.unpack_from('>I', raw, pos)[0]
        tag = raw[pos + 4:pos + 8]
        data_start = pos + 8
        data_end = data_start + length
        if data_end + 4 > len(raw):
            return None
        chunk = raw[data_start:data_end]
        pos = data_end + 4
        if tag == b'IHDR' and length == 13:
            width, height, bit_depth, color_type, comp, filt, interlace = struct.unpack('>IIBBBBB', chunk)
            if comp != 0 or filt != 0 or interlace != 0 or bit_depth != 8 or color_type not in (2, 6):
                return None
        elif tag == b'IDAT':
            idat_parts.append(chunk)
        elif tag == b'IEND':
            break
    if width <= 0 or height <= 0 or not idat_parts:
        return None
    bpp = 3 if color_type == 2 else 4
    stride = width * bpp
    try:
        decompressed = zlib.decompress(b''.join(idat_parts))
    except zlib.error:
        return None
    if len(decompressed) < height * (stride + 1):
        return None

    rows: list[bytearray] = []
    prev = bytearray(stride)
    offset = 0
    for _y in range(height):
        ftype = decompressed[offset]
        offset += 1
        cur = bytearray(decompressed[offset:offset + stride])
        offset += stride
        if ftype == 0:
            pass
        elif ftype == 1:
            for i in range(bpp, stride):
                cur[i] = (cur[i] + cur[i - bpp]) & 0xFF
        elif ftype == 2:
            for i in range(stride):
                cur[i] = (cur[i] + prev[i]) & 0xFF
        elif ftype == 3:
            for i in range(stride):
                left = cur[i - bpp] if i >= bpp else 0
                cur[i] = (cur[i] + ((left + prev[i]) >> 1)) & 0xFF
        elif ftype == 4:
            for i in range(stride):
                a = cur[i - bpp] if i >= bpp else 0
                b = prev[i]
                c = prev[i - bpp] if i >= bpp else 0
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                pr = a if (pa <= pb and pa <= pc) else (b if pb <= pc else c)
                cur[i] = (cur[i] + pr) & 0xFF
        else:
            return None
        rows.append(cur)
        prev = cur

    side = min(width, height)
    x0 = (width - side) // 2
    y0 = (height - side) // 2
    out_rows = bytearray()
    for dy in range(size):
        sy = y0 + (dy * side) // size
        src_row = rows[sy]
        out_rows.append(0)  # filter type None
        for dx in range(size):
            sx = x0 + (dx * side) // size
            p = sx * bpp
            out_rows.extend(src_row[p:p + bpp])

    ihdr = struct.pack('>IIBBBBB', size, size, 8, color_type, 0, 0, 0)
    compressed = zlib.compress(bytes(out_rows), level=6)
    return b'\x89PNG\r\n\x1a\n' + _png_chunk(b'IHDR', ihdr) + _png_chunk(b'IDAT', compressed) + _png_chunk(b'IEND', b'')


def _ensure_fallback_icon(framework: Path, banner_path: Path, *, size: int = 512) -> bool:
    """Create `<framework>/icon.png` (512×512 PNG center-cropped from `banner_path`) when missing.

    Never overwrites an existing game `icon.png`. Uses Pillow when installed and falls back to a
    pure-Python PNG cropper (or safely skips) so headless / Pillow-free environments never crash.
    """
    icon_dest = framework / 'icon.png'
    if icon_dest.is_file() or not banner_path.is_file():
        return False
    tmp_icon = framework / f'.icon.{uuid.uuid4().hex[:8]}.png.tmp'
    try:
        try:
            from PIL import Image
        except Exception:
            Image = None  # type: ignore[assignment]
        if Image is not None:
            with Image.open(banner_path) as img:
                w, h = img.size
                side = min(w, h)
                if side <= 0:
                    return False
                left = (w - side) // 2
                top = (h - side) // 2
                cropped = img.crop((left, top, left + side, top + side))
                resampling = getattr(getattr(Image, 'Resampling', Image), 'LANCZOS', 1)
                resized = cropped.convert('RGBA').resize((size, size), resampling)
                resized.save(tmp_icon, format='PNG')
            os.replace(tmp_icon, icon_dest)
            return True

        png_bytes = _square_png_fallback_pure_python(banner_path, size=size)
        if png_bytes:
            tmp_icon.write_bytes(png_bytes)
            os.replace(tmp_icon, icon_dest)
            return True
        return False
    except Exception:
        return False
    finally:
        if tmp_icon.exists():
            try:
                tmp_icon.unlink()
            except OSError:
                pass


def place_banner(
    title_id: str,
    framework: str | os.PathLike,
    banners_dir: str | os.PathLike | None = None,
    picked: str | None = None,
    *,
    fetch_missing: bool = True,
    opener: Callable | None = None,
) -> str | None:
    """Copy the game's 16:9 banner into `<framework>/banner.<ext>`, or remove stale banners.

    When neither `picked` nor a local cached banner exists and `fetch_missing` is True, attempts an
    on-demand single-banner fetch into `banners_dir`. Also creates a 512×512 square `icon.png`
    fallback from the placed banner whenever `<framework>/icon.png` is missing.
    """
    fw = Path(framework)
    exts = ('png', 'jpg', 'jpeg', 'heic', 'webp')
    for ext in exts:
        try:
            (fw / f'banner.{ext}').unlink(missing_ok=True)
        except OSError:
            pass
    cands: list[Path] = []
    if picked:
        cands.append(Path(picked))
    if banners_dir:
        bdir = Path(banners_dir)
        tid_up = title_id.upper()
        for ext in exts:
            cands.append(bdir / f'{tid_up}.{ext}')
    source = next((p for p in cands if p.is_file()), None)
    if source is None and fetch_missing and banners_dir:
        fetched = _kb.ensure_cached_banner(title_id, banners_dir, opener=opener)
        if fetched and Path(fetched).is_file():
            source = Path(fetched)
    if source is None:
        return None
    ext = source.suffix.lstrip('.').lower()
    if ext not in exts:
        ext = 'jpg'
    dest = fw / f'banner.{ext}'
    try:
        shutil.copy2(source, dest)
        _ensure_fallback_icon(fw, dest, size=512)
        return str(source)
    except OSError:
        return None


def find_shell_template(repo: str | os.PathLike, root: str | os.PathLike | None = None,
                        log: Callable[[str], None] = lambda _: None) -> Path | None:
    """Locate the pre-built `DmShell.app` template bundle."""
    cands: list[Path] = []
    env_tpl = os.environ.get('NSPB_SHELL_TEMPLATE')
    if env_tpl:
        cands.append(Path(env_tpl))
    meipass = getattr(sys, '_MEIPASS', None)
    if meipass:
        cands.append(Path(meipass) / 'shell_template' / APP_NAME)
        cands.append(Path(meipass).parent / 'shell_template' / APP_NAME)
    cands.append(Path(sys.executable).parent / 'shell_template' / APP_NAME)
    cands.append(Path(__file__).resolve().parent / 'shell_template' / APP_NAME)
    if root:
        cands.append(Path(root) / 'template' / APP_NAME)

    for c in cands:
        if (c / SCHEME).is_file() and (c / 'Info.plist').is_file():
            return c

    # On a macOS source checkout without a pre-built template, build one once into <root>/template/DmShell.app
    if not pu.IS_WIN and root:
        repo_p = Path(repo)
        builder = repo_p.parent / 'tools' / 'build_shell_template.py'
        if not builder.is_file():
            builder = repo_p / 'tools' / 'build_shell_template.py'
        if builder.is_file():
            out_tpl = Path(root) / 'template' / APP_NAME
            log(f'Building {APP_NAME} template at {out_tpl}...\n')
            r = subprocess.run(
                [sys.executable, str(builder), '--engine', str(repo_p), '--out', str(out_tpl)],
                capture_output=True, text=True, encoding='utf-8', errors='replace',
            )
            if r.returncode == 0 and (out_tpl / SCHEME).is_file():
                return out_tpl
            log(f'build_shell_template.py failed: {r.stdout}\n{r.stderr}\n')
    return None


def _dm_chain(repo: Path) -> str:
    hdr = repo / 'dm' / 'gfx' / 'nvn' / 'dmsh_chain.h'
    if hdr.is_file():
        m = re.search(r'^#define\s+DMSH_CHAIN\s+"([^"]+)"', hdr.read_text(encoding='utf-8', errors='replace'), re.M)
        if m:
            return m.group(1)
    return ''


def _dm_commit(repo: Path) -> str:
    try:
        r = subprocess.run(['git', '-C', str(repo), 'rev-parse', '--short=12', 'HEAD'],
                           capture_output=True, text=True, timeout=5, **pu.no_window_kwargs())
        if r.returncode == 0 and r.stdout.strip():
            commit = r.stdout.strip()
            s = subprocess.run(['git', '-C', str(repo), 'status', '--porcelain', '--untracked-files=no'],
                               capture_output=True, text=True, timeout=5, **pu.no_window_kwargs())
            if s.returncode == 0 and s.stdout.strip():
                commit += '+dirty'
            return commit
    except Exception:
        pass
    return ''


def _dm_fork_patches(repo: Path) -> str:
    fp = repo / 'dm' / 'fork_patches.txt'
    if fp.is_file():
        lines = [ln.strip() for ln in fp.read_text(encoding='utf-8', errors='replace').splitlines() if ln.strip()]
        return ','.join(lines)
    return ''


_SHARED_FONT_FILES = (
    'standard.ttf',
    'chinese_simplified.ttf',
    'chinese_simplified_ext.ttf',
    'chinese_traditional.ttf',
    'korean.ttf',
    'nintendo_ext.ttf',
)


def _prepare_fonts(staged_app: Path, repo: Path, python_exe: str) -> None:
    font_dir = staged_app / 'dm' / 'font'
    font_dir.mkdir(parents=True, exist_ok=True)
    if all((font_dir / name).is_file() for name in _SHARED_FONT_FILES):
        return

    std_src = tc.std_font()
    if std_src is None and os.environ.get('STD_FONT'):
        std_src = Path(os.environ['STD_FONT'])
    if std_src is None and not pu.IS_WIN:
        mac_font = Path('/System/Library/Fonts/Supplemental/Arial Unicode.ttf')
        if mac_font.is_file():
            std_src = mac_font
    if std_src is None or not std_src.is_file():
        raise RuntimeError('no standard.ttf font available (set STD_FONT or check Windows Fonts)')

    letter = tc.letter_font()
    if letter is None and os.environ.get('LETTER_FONT'):
        letter = Path(os.environ['LETTER_FONT'])
    if letter is None and not pu.IS_WIN:
        mac_letter = Path('/System/Library/Fonts/Supplemental/Arial Rounded Bold.ttf')
        if mac_letter.is_file():
            letter = mac_letter
    if letter is None or not letter.is_file():
        raise RuntimeError('no bold TTF for the button icons (set LETTER_FONT or check Windows Fonts)')

    r = subprocess.run(
        [
            python_exe, '-c',
            'import sys; sys.path.insert(0, sys.argv[1]); '
            'import make_shared_fonts; '
            'make_shared_fonts.build(sys.argv[2], sys.argv[3], sys.argv[4])',
            str(repo / 'dm' / 'tools'),
            str(font_dir),
            str(std_src),
            str(letter),
        ],
        capture_output=True, text=True, encoding='utf-8', errors='replace',
        env=pu.child_env(), **pu.no_window_kwargs(),
    )
    missing = [name for name in _SHARED_FONT_FILES if not (font_dir / name).is_file()]
    if r.returncode != 0 or missing:
        raise RuntimeError(f'make_shared_fonts.py failed: {r.stderr or r.stdout or missing}')


def _update_shell_plist(staged_app: Path, bundle_id: str, repo: Path) -> None:
    plist_p = staged_app / 'Info.plist'
    with open(plist_p, 'rb') as f:
        info = plistlib.load(f)
    info['CFBundleIdentifier'] = bundle_id
    info.setdefault('CFBundleDisplayName', 'NX2Apple Online')
    chain = _dm_chain(repo)
    if chain:
        info['DMChain'] = chain
    commit = _dm_commit(repo)
    if commit:
        info['DMCommit'] = commit
    info['DMForkPatches'] = _dm_fork_patches(repo)
    with open(plist_p, 'wb') as f:
        plistlib.dump(info, f, fmt=plistlib.FMT_XML, sort_keys=True)


def _resolve_python_exe(python_exe: str = '') -> str:
    """Return a real Python interpreter even when called from a frozen PyInstaller GUI."""
    if python_exe:
        exe_name = Path(python_exe).stem.lower()
        if not (getattr(sys, 'frozen', False) and exe_name.startswith('nx2apple')):
            return python_exe
    if not getattr(sys, 'frozen', False):
        return sys.executable
    py, _, _ = pu.find_python()
    return py or ('python' if pu.IS_WIN else '/usr/bin/python3')


def _cleanup_tmp_sidecars(tmp_ipa: Path) -> None:
    """Remove temporary IPA and any sidecar files written by `pack_ipa.py` (`.idx`, `.partial`, `.clone`)."""
    base = str(tmp_ipa)
    for p in (
        tmp_ipa,
        Path(base + '.idx'),
        Path(base + '.partial'),
        Path(base + '.clone'),
        Path(base + '.idx.partial'),
    ):
        try:
            p.unlink(missing_ok=True)
        except OSError:
            pass


def _count_tree_entries(root: Path, cap: int) -> int:
    """Count `root` plus its descendants, stopping once `cap` is exceeded."""
    if not root.exists():
        return 0
    total = 1
    if not root.is_dir():
        return total
    for _dirpath, dirnames, filenames in os.walk(root):
        total += len(dirnames) + len(filenames)
        if total > cap:
            return total
    return total


def _estimate_ipa_entries(staged_app: Path, fw_paths: list[Path], limit: int) -> int:
    """Estimate total ZIP entries for `Payload/`, `DmShell.app`, and mapped frameworks."""
    cap = limit + 1
    # 1 for Payload/, plus DmShell.app tree, plus Frameworks/ container when frameworks exist.
    total = 1 + _count_tree_entries(staged_app, cap)
    if fw_paths and not (staged_app / 'Frameworks').exists():
        total += 1
    for fw in fw_paths:
        if total > cap:
            return total
        total += _count_tree_entries(fw, cap - total + 1)
    return total


def _pack_loose_shader_dirs(
    fw_paths: list[Path],
    *,
    stage_dir: Path,
    repo_p: Path,
    py_exe: str,
    log: Callable[[str], None],
) -> list[Path]:
    """Pack legacy loose `msl/**/b-*` shader folders into single `.img` files when entry count exceeds `entry_limit`."""
    shader_lib_py = repo_p / 'dm' / 'tools' / 'shader_lib.py'
    if not shader_lib_py.is_file():
        return fw_paths
    staged_fw_root = stage_dir / 'packed_frameworks'
    out_fws: list[Path] = []

    for fw_path in fw_paths:
        msl_dir = fw_path / 'msl'
        if not msl_dir.is_dir():
            out_fws.append(fw_path)
            continue

        b_dirs: list[Path] = []
        for cand in sorted(msl_dir.iterdir()):
            if cand.is_dir() and cand.name.startswith('b-'):
                b_dirs.append(cand)
            elif cand.is_dir() and re.fullmatch(r'p\d+', cand.name):
                for sub in sorted(cand.iterdir()):
                    if sub.is_dir() and sub.name.startswith('b-'):
                        b_dirs.append(sub)

        if not b_dirs:
            out_fws.append(fw_path)
            continue

        staged_fw = staged_fw_root / fw_path.name
        shutil.rmtree(staged_fw, ignore_errors=True)
        staged_fw.parent.mkdir(parents=True, exist_ok=True)
        shutil.copytree(fw_path, staged_fw, symlinks=True)

        for rel_b in [d.relative_to(fw_path) for d in b_dirs]:
            target_b = staged_fw / rel_b
            if not target_b.is_dir():
                continue
            pack_env = pu.child_env()
            if pu.IS_WIN:
                try:
                    from . import shim as wshim
                    pack_env = wshim.build_env(pack_env, python_exe=py_exe)
                except Exception as e:
                    log(f'[shim] could not prepare the Windows shim: {e}\n')
                pack_env['NSPB_REPO'] = str(repo_p)
            r = subprocess.run(
                [py_exe, str(shader_lib_py), 'pack', str(target_b)],
                capture_output=True,
                text=True,
                encoding='utf-8',
                errors='replace',
                env=pack_env,
                **pu.no_window_kwargs(),
            )
            if r.returncode != 0 or not Path(f'{target_b}.img').is_file():
                why = (r.stderr or r.stdout or f'exit {r.returncode}').strip()
                raise RuntimeError(f'shader_lib pack failed for {fw_path.name}: {why}')
            log(f'packed loose shader folder into {rel_b}.img for {fw_path.name}\n')

        out_fws.append(staged_fw)

    return out_fws


def _stage_and_pack_shell_ipa(
    *,
    library: ShellLibrary,
    root_p: Path,
    repo_p: Path,
    py_exe: str,
    notes: list[str],
    _t: Callable[..., str],
    log: Callable[[str], None],
    stage_cb: Callable[[str, str], None] | None,
    entry_limit: int,
) -> tuple[bool, str, str, list[str]]:
    pack_stage_name = _t('shell.exportPackStage')
    if stage_cb:
        stage_cb(pack_stage_name, 'running')

    tpl = find_shell_template(repo_p, root=root_p, log=log)
    if tpl is None or not (tpl / SCHEME).is_file():
        if stage_cb:
            stage_cb(pack_stage_name, 'failed')
        return False, '', _t('shell.exportFailed', f'missing {APP_NAME} template'), notes

    stage_dir = export_stage(root_p)
    out_ipa = ipa_path(root_p)
    out_ipa.parent.mkdir(parents=True, exist_ok=True)
    tmp_ipa = out_ipa.parent / f'.{IPA_NAME}.{uuid.uuid4().hex[:8]}.tmp'
    staged_app = stage_dir / 'Payload' / APP_NAME
    try:
        shutil.rmtree(stage_dir, ignore_errors=True)
        _cleanup_tmp_sidecars(tmp_ipa)
        staged_app.parent.mkdir(parents=True, exist_ok=True)
        shutil.copytree(tpl, staged_app, symlinks=True)
        for fw in (staged_app / 'Frameworks').glob('*'):   # NX2Apple Online: the p2p library stays, the games come below
            if fw.name != 'BurrowFFI.framework':
                shutil.rmtree(fw, ignore_errors=True)

        _prepare_fonts(staged_app, repo_p, py_exe)
        effective_bundle_id = normalize_custom_bundle_id(library.export_bundle_id) or library.bundle_id or DEFAULT_BUNDLE_ID
        _update_shell_plist(staged_app, effective_bundle_id, repo_p)
        macho_sign.sign(staged_app / SCHEME, effective_bundle_id, SHELL_ENTITLEMENTS)

        raw_fw_paths = [Path(g.framework) for g in library.games]
        if _estimate_ipa_entries(staged_app, raw_fw_paths, entry_limit) > entry_limit:
            effective_fw_paths = _pack_loose_shader_dirs(
                raw_fw_paths,
                stage_dir=stage_dir,
                repo_p=repo_p,
                py_exe=py_exe,
                log=log,
            )
        else:
            effective_fw_paths = raw_fw_paths

        est_entries = _estimate_ipa_entries(staged_app, effective_fw_paths, entry_limit)
        if est_entries > entry_limit:
            raise RuntimeError(
                f'IPA entry count exceeds the {entry_limit:,}-entry ZIP32 sideloader limit '
                '(remove unused games from the shared app or rebuild them)'
            )

        pack_py = repo_p / 'dm' / 'ios' / 'tools' / 'pack_ipa.py'
        maps: list[str] = []
        executables = [f'Payload/{APP_NAME}/{SCHEME}']
        if (staged_app / 'Frameworks' / 'BurrowFFI.framework' / 'BurrowFFI').is_file():
            executables.append(f'Payload/{APP_NAME}/Frameworks/BurrowFFI.framework/BurrowFFI')
        for fw_path in effective_fw_paths:
            fw_name = fw_path.name
            fw_exe = fw_path.stem
            maps.append(f'Payload/{APP_NAME}/Frameworks/{fw_name}={fw_path}')
            executables.append(f'Payload/{APP_NAME}/Frameworks/{fw_name}/{fw_exe}')
        maps.append(f'Payload/{APP_NAME}={staged_app}')

        cmd = [py_exe, str(pack_py), str(tmp_ipa), '--no-reuse', '--store', PACK_STORE_SUFFIXES] + maps
        log(f'[{pack_stage_name}] {" ".join(cmd)}\n')
        r = subprocess.run(
            cmd, capture_output=True, text=True, encoding='utf-8', errors='replace',
            env=pu.child_env(), **pu.no_window_kwargs(),
        )
        if r.stdout:
            log(r.stdout)
        if r.stderr:
            log(r.stderr)
        if r.returncode != 0 or not tmp_ipa.is_file():
            why = (r.stderr or r.stdout or f'exit {r.returncode}').strip().splitlines()[-1]
            raise RuntimeError(why)

        with zipfile.ZipFile(tmp_ipa, 'r') as zf_check:
            actual_entries = len(zf_check.infolist())
        if actual_entries > entry_limit:
            raise RuntimeError(
                f'packed IPA holds {actual_entries:,} entries, exceeding the {entry_limit:,}-entry ZIP32 limit'
            )

        mode_summary = fix_ipa_modes.fix(tmp_ipa, executables)
        log(f'{mode_summary}\n')
        ag.safe_replace(tmp_ipa, out_ipa)
        try:
            (export_folder(root_p) / 'external-msl.json').unlink(missing_ok=True)
        except OSError:
            pass
    except Exception as e:
        if stage_cb:
            stage_cb(pack_stage_name, 'failed')
        return False, '', _t('shell.exportFailed', str(e)), notes
    finally:
        ag.safe_rmtree(stage_dir, ignore_errors=True)
        _cleanup_tmp_sidecars(tmp_ipa)

    if stage_cb:
        stage_cb(pack_stage_name, 'done')
    msg = '\n'.join([_t('shell.exportDone', str(out_ipa))] + notes)
    return True, str(out_ipa), msg, notes


def export_shell(
    *,
    root: str | os.PathLike,
    repo: str | os.PathLike,
    framework: str | os.PathLike,
    title_id: str,
    name: str,
    python_exe: str = '',
    banners_dir: str | os.PathLike | None = None,
    picked_artwork: str | None = None,
    custom_bundle_id: str = '',
    t_func: Callable[..., str] | None = None,
    log: Callable[[str], None] = lambda _: None,
    stage_cb: Callable[[str, str], None] | None = None,
    entry_limit: int = ZIP32_ENTRY_LIMIT,
) -> tuple[bool, str, str, list[str]]:
    """Mirror `framework` into `root`, update `shell.json`, and pack `<root>/export/NX2Apple.ipa`.

    Returns `(ok, ipa_path, message, notes)`.
    """
    def _t(key: str, *args: object) -> str:
        if t_func is not None:
            return t_func(key, *args)
        return f'{key}: ' + ', '.join(str(a) for a in args) if args else key

    trimmed_custom = normalize_custom_bundle_id(custom_bundle_id)
    if trimmed_custom and not is_valid_bundle_id(trimmed_custom):
        return False, '', _t('shell.invalidBundleID'), []

    root_p = Path(root)
    repo_p = Path(repo)
    fw_p = Path(framework)
    tid_norm = title_id.strip().upper() if re.fullmatch(r'[0-9A-Fa-f]{16}', title_id.strip()) else title_id.strip()
    py_exe = _resolve_python_exe(python_exe)

    if not fw_p.is_dir():
        folder = fw_p.parent.name or 'shell-framework'
        return False, '', _t('shell.noFramework', name, folder), []

    sweep_discarded(frameworks_mirror(root_p))
    library = ShellLibrary.load(root_p)
    library.export_bundle_id = trimmed_custom
    library.add(ShellGame(title_id=tid_norm, name=name, framework=str(fw_p)))
    mirror_frameworks(library, root_p, log=log)
    library.drop_missing()
    notes, err = leave_out_incomplete(library, root_p, tid_norm, name, _t, log=log)
    if err is not None:
        return False, '', _t('shell.projectFailed', err), []

    for g in library.games:
        picked = picked_artwork if g.title_id == tid_norm else None
        banner = place_banner(g.title_id, g.framework, banners_dir=banners_dir, picked=picked)
        if banner:
            log(f'banner: {g.title_id} {banner}\n')

    try:
        library.save(root_p)
    except OSError as e:
        return False, '', _t('shell.projectFailed', str(e)), []

    return _stage_and_pack_shell_ipa(
        library=library,
        root_p=root_p,
        repo_p=repo_p,
        py_exe=py_exe,
        notes=notes,
        _t=_t,
        log=log,
        stage_cb=stage_cb,
        entry_limit=entry_limit,
    )


def repack_built_shell(
    *,
    root: str | os.PathLike,
    repo: str | os.PathLike,
    python_exe: str = '',
    banners_dir: str | os.PathLike | None = None,
    custom_artworks: dict[str, str] | None = None,
    custom_bundle_id: str | None = None,
    t_func: Callable[..., str] | None = None,
    log: Callable[[str], None] = lambda _: None,
    stage_cb: Callable[[str, str], None] | None = None,
    entry_limit: int = ZIP32_ENTRY_LIMIT,
) -> tuple[bool, str, str, list[str]]:
    """Repack `<root>/export/NX2Apple.ipa` from already-built frameworks in `shell.json` without rebuilding."""
    def _t(key: str, *args: object) -> str:
        if t_func is not None:
            return t_func(key, *args)
        return f'{key}: ' + ', '.join(str(a) for a in args) if args else key

    if custom_bundle_id is not None:
        trimmed_custom = normalize_custom_bundle_id(custom_bundle_id)
        if trimmed_custom and not is_valid_bundle_id(trimmed_custom):
            return False, '', _t('shell.invalidBundleID'), []
    else:
        trimmed_custom = None

    root_p = Path(root)
    repo_p = Path(repo)
    py_exe = _resolve_python_exe(python_exe)

    sweep_discarded(frameworks_mirror(root_p))
    library = ShellLibrary.load(root_p)
    if trimmed_custom is not None:
        library.export_bundle_id = trimmed_custom
    mirror_frameworks(library, root_p, log=log)
    library.drop_missing()
    if not library.games:
        return False, '', _t('shell.exportFailed', 'no built games in shell cache'), []

    last = library.games[-1]
    notes, err = leave_out_incomplete(library, root_p, '', last.name or last.title_id, _t, log=log)
    if err is not None:
        return False, '', _t('shell.projectFailed', err), []
    if not library.games:
        why = notes[-1] if notes else 'no complete frameworks in shell cache'
        return False, '', _t('shell.projectFailed', why), notes

    art_map = custom_artworks or {}
    for g in library.games:
        picked = art_map.get(g.title_id.upper())
        banner = place_banner(g.title_id, g.framework, banners_dir=banners_dir, picked=picked)
        if banner:
            log(f'banner: {g.title_id} {banner}\n')

    try:
        library.save(root_p)
    except OSError as e:
        return False, '', _t('shell.projectFailed', str(e)), notes

    return _stage_and_pack_shell_ipa(
        library=library,
        root_p=root_p,
        repo_p=repo_p,
        py_exe=py_exe,
        notes=notes,
        _t=_t,
        log=log,
        stage_cb=stage_cb,
        entry_limit=entry_limit,
    )
