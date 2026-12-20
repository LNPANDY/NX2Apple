"""Build seed cache discovery, validation, and trailer reuse logic.

Pure Python module (NO PySide6 dependency). Mirrors the Swift BuildSeedCache implementation.
"""
from __future__ import annotations

import gzip
import hashlib
import json
import os
import re
import stat
import struct
import sys
from pathlib import Path
from typing import Any

TRAILER_MAGIC = b'DMMSLTR1'
FOOTER_SIZE = 64
_REPARSE_ATTR = getattr(stat, 'FILE_ATTRIBUTE_REPARSE_POINT', 0x0400)
_ROMFS_HEADER_MAGIC = b'DMROMFS1'
_ROMFS_HEADER_SIZE = 32
_ROMFS_ENTRY_SIZE = 24
_ROMFS_MAX_INDEX_BYTES = 64 * 1024 * 1024
_SHADER_PKG_MAGIC = b'BTCDBTCD'
_SHADER_PKG_ZERO_KEY = b'\x00' * 8
_SHADER_PKG_SCAN_CHUNK = 65_536
_EMPTY_PLACEHOLDER_BYTES = b'# empty table placeholder\n'
_HEX16_LOWER_RE = re.compile(r'^[0-9a-f]{16}$')
_INPUT_TABLES = (
    'shader_facts.tsv',
    'shader_map.tsv',
    'shader_map.tsv.conflicts.tsv',
    'shader_pairs.tsv',
    'pso_pairs.tsv',
    'bf_want.tsv',
    'geo_mesh.tsv',
    'geo_pairs.tsv',
)
_GENERATED_INPUT_TABLES = frozenset({
    'shader_facts.tsv',
    'shader_map.tsv',
    'shader_map.tsv.conflicts.tsv',
    'shader_pairs.tsv',
    'pso_pairs.tsv',
    'bf_want.tsv',
    'geo_pairs.tsv',
})
_TSV_HEADER_PREFIXES = ('package\tindex\tstage\t', 'dm_ctl_sha16\tchosen_pc\t')


def _is_symlink_or_reparse(path: Path) -> bool:
    """Return True for symlinks or Windows directory reparse points (junctions)."""
    try:
        if path.is_symlink():
            return True
        st = os.lstat(path)
        if stat.S_ISLNK(st.st_mode):
            return True
        if stat.S_ISDIR(st.st_mode) and bool(int(getattr(st, 'st_file_attributes', 0) or 0) & _REPARSE_ATTR):
            return True
    except OSError:
        return False
    return False


def metal_sources_archives(seed_dir: str | Path) -> list[Path]:
    """Discover metal-sources shader archives safely, preferring .img.zst over .img per base name."""
    metal_dir = Path(seed_dir) / 'metal-sources'
    if not metal_dir.exists() or _is_symlink_or_reparse(metal_dir) or not metal_dir.is_dir():
        return []
    try:
        metal_real = os.path.realpath(metal_dir)
    except OSError:
        return []

    by_key: dict[str, tuple[int, Path]] = {}
    stack: list[tuple[Path, str]] = [(metal_dir, '')]
    visited: set[tuple[Any, ...]] = set()
    try:
        mst = os.lstat(metal_dir)
        visited.add(('ino', getattr(mst, 'st_dev', 0), mst.st_ino) if mst.st_ino else ('path', os.path.normcase(metal_real)))
    except OSError:
        return []

    while stack:
        cur, rel = stack.pop()
        try:
            with os.scandir(cur) as it:
                entries = sorted(it, key=lambda e: e.name)
        except OSError:
            continue
        for entry in entries:
            name = entry.name
            if name.startswith('.') or '.tmp' in name or name.endswith('.part'):
                continue
            ep = Path(entry.path)
            if _is_symlink_or_reparse(ep):
                continue
            ent_rel = f'{rel}/{name}' if rel else name
            if entry.is_dir(follow_symlinks=False):
                try:
                    lst = os.lstat(ep)
                    key = ('ino', getattr(lst, 'st_dev', 0), lst.st_ino) if lst.st_ino else ('path', os.path.normcase(os.path.realpath(ep)))
                except OSError:
                    continue
                if key in visited:
                    continue
                visited.add(key)
                stack.append((ep, ent_rel))
            elif entry.is_file(follow_symlinks=False) and name.startswith('b-'):
                try:
                    if os.path.commonpath([metal_real, os.path.realpath(ep)]) != metal_real:
                        continue
                except ValueError:
                    continue
                if name.endswith('.img.zst'):
                    stem = ent_rel[:-8]
                    prio = 2
                elif name.endswith('.img'):
                    stem = ent_rel[:-4]
                    prio = 1
                else:
                    continue
                prev = by_key.get(stem)
                if prev is None or prio > prev[0]:
                    by_key[stem] = (prio, ep)

    return [by_key[k][1] for k in sorted(by_key)]


def resolve_metal_sources_archive(metal_dir: str | Path, chain: str) -> Path | None:
    """Return b-<chain>.img.zst if present and non-symlink, else b-<chain>.img, else None."""
    c = normalize_chain(chain)
    if not c:
        return None
    base = Path(metal_dir)
    if not base.is_dir() or _is_symlink_or_reparse(base):
        return None
    for suffix in ('.img.zst', '.img'):
        cand = base / f'b-{c}{suffix}'
        if cand.exists() and not _is_symlink_or_reparse(cand) and cand.is_file():
            return cand
    return None


def has_metal_sources(seed_dir: str | Path) -> bool:
    """Return True if seed_dir/metal-sources contains .img.zst or .img archives."""
    return bool(metal_sources_archives(seed_dir))


def default_seed_root() -> Path:
    """Return the folder holding persistent build seeds.

    Respects DM_SEED_CACHE_DIR if set, otherwise defaulting to the platform-specific
    application support directory under 'nxnative/build-seeds'.
    """
    if env_dir := os.environ.get('DM_SEED_CACHE_DIR'):
        return Path(env_dir)

    if sys.platform == 'win32' or os.name == 'nt':
        base = Path(os.environ.get('LOCALAPPDATA') or os.environ.get('APPDATA') or Path.home() / 'AppData' / 'Local')
    elif sys.platform == 'darwin':
        base = Path.home() / 'Library' / 'Application Support'
    else:
        base = Path(os.environ.get('XDG_DATA_HOME') or Path.home() / '.local' / 'share')

    return base / 'nxnative' / 'build-seeds'


def supports_build_seed(repo_path: str | Path | None) -> bool:
    """Check whether the engine checkout supports building from a seed cache (--from-seed)."""
    if not repo_path:
        return False
    script = Path(repo_path) / 'scripts' / 'build_ipa_from_nsp.py'
    if not script.is_file():
        return False
    try:
        text = script.read_text(encoding='utf-8', errors='replace')
        return '--from-seed' in text
    except OSError:
        return False


def supports_extract_msl(repo_path: str | Path | None) -> bool:
    """Check whether romfs_image.py supports the --extract-msl operation."""
    if not repo_path:
        return False
    script = Path(repo_path) / 'dm' / 'tools' / 'romfs_image.py'
    if not script.is_file():
        return False
    try:
        text = script.read_text(encoding='utf-8', errors='replace')
        return '--extract-msl' in text
    except OSError:
        return False


def normalize_chain(chain: str | None) -> str:
    """Normalize a shader chain identifier to bare lowercase hex without 'b-' prefix."""
    s = (chain or '').strip().lower()
    if s.startswith('b-'):
        return s[2:]
    return s


def current_engine_chain(engine_path: str | Path | None) -> str | None:
    """Read the current shader chain identifier from dmsh_chain.h if available."""
    if not engine_path:
        return None
    hdr = Path(engine_path) / 'dm' / 'gfx' / 'nvn' / 'dmsh_chain.h'
    if not hdr.is_file():
        return None
    try:
        text = hdr.read_text(encoding='utf-8', errors='replace')
        m = re.search(r'#define\s+DMSH_CHAIN\s+"([^"]+)"', text)
        return normalize_chain(m.group(1)) if m else None
    except OSError:
        return None


def is_empty_table_placeholder(path: str | Path) -> bool:
    """Return True when path matches a synthetic `# empty table placeholder` file."""
    p = Path(path)
    try:
        if _is_symlink_or_reparse(p) or not p.is_file():
            return False
        st = os.lstat(p)
        if st.st_size > 128:
            return False
        with open(p, 'rb') as f:
            return f.read(128) == _EMPTY_PLACEHOLDER_BYTES
    except OSError:
        return False


def is_table_present(path: str | Path | None) -> bool:
    """Return True when path is an existing regular non-empty non-placeholder file."""
    if path is None:
        return False
    p = Path(path)
    try:
        if _is_symlink_or_reparse(p) or not p.is_file():
            return False
        st = os.lstat(p)
        if st.st_size <= 0:
            return False
        return not is_empty_table_placeholder(p)
    except OSError:
        return False


def is_chain_table_populated(path: str | Path | None) -> bool:
    """Return True when `c1_full.tsv` or `cb_extent.tsv` has a `# chain ` stamp or real data rows."""
    if path is None:
        return False
    p = Path(path)
    try:
        if _is_symlink_or_reparse(p) or not p.is_file():
            return False
        if is_empty_table_placeholder(p):
            return False
        with open(p, 'r', encoding='utf-8', errors='replace') as f:
            first_line = f.readline()
            if not first_line:
                return False
            if first_line.startswith('# chain '):
                return True
            for ln in (first_line, *f):
                s = ln.strip()
                if not s or s.startswith('#'):
                    continue
                if ln.startswith(_TSV_HEADER_PREFIXES):
                    continue
                return True
    except OSError:
        return False
    return False


def chain_tables_match_stamp(
    chain: str,
    stamp_inputs: str,
    tables_dir: str | Path | None,
    profile_dir: str | Path | None = None,
) -> bool:
    """Return True when both `c1_full.tsv` and `cb_extent.tsv` carry the `# chain b-<chain> inputs <stamp_inputs>` header."""
    norm_chain = normalize_chain(chain)
    if not norm_chain or not stamp_inputs:
        return False
    want = f'# chain b-{norm_chain} inputs {stamp_inputs}'

    def _first_line_matches(cand: Path) -> bool:
        try:
            if _is_symlink_or_reparse(cand) or not cand.is_file():
                return False
            with open(cand, 'r', encoding='utf-8', errors='replace') as f:
                head = f.readline().rstrip('\r\n')
            return head == want or head.startswith(want + ' ')
        except OSError:
            return False

    p_dir = Path(profile_dir) if profile_dir else None
    t_dir = Path(tables_dir) if tables_dir else None
    for name in ('c1_full.tsv', 'cb_extent.tsv'):
        if p_dir is not None and _first_line_matches(p_dir / name):
            continue
        if t_dir is not None and _first_line_matches(t_dir / name):
            continue
        return False
    return True


def _parse_shader_map_info(path: Path) -> tuple[set[str], list[str], str] | None:
    """Return `(keys_16hex, referenced_bins_sorted, sha256_digest)` for a populated `shader_map.tsv`, else None."""
    try:
        if _is_symlink_or_reparse(path) or not path.is_file():
            return None
        if is_empty_table_placeholder(path):
            return None
        keys: set[str] = set()
        bins: set[str] = set()
        h = hashlib.sha256()
        has_row = False
        with open(path, 'r', encoding='utf-8', errors='replace') as f:
            for ln in f:
                s = ln.strip()
                if not s or s.startswith('#'):
                    continue
                cols = ln.rstrip('\r\n').split('\t')
                if len(cols) > 4 and cols[0].endswith('.bin'):
                    has_row = True
                    bins.add(cols[0])
                    if _HEX16_LOWER_RE.fullmatch(cols[3]):
                        keys.add(cols[3])
                    h.update(('\t'.join(cols) + '\n').encode('utf-8'))
        if not has_row:
            return None
        return keys, sorted(bins), h.hexdigest()
    except OSError:
        return None


def _scan_shader_pkg_dir(pkg_dir: Path) -> tuple[set[str], set[str], bool]:
    """Safely scan regular `.bin` files under `pkg_dir`, returning `(rel_bins, keys_16hex, has_unkeyed)`."""
    if not pkg_dir or _is_symlink_or_reparse(pkg_dir) or not pkg_dir.is_dir():
        return set(), set(), False
    base_abs = os.path.abspath(pkg_dir)
    bins: set[str] = set()
    keys: set[str] = set()
    has_unkeyed = False
    visited: set[tuple[Any, ...]] = set()
    stack: list[Path] = [pkg_dir]

    while stack:
        cur = stack.pop()
        try:
            st = os.lstat(cur)
        except OSError:
            continue
        if _is_symlink_or_reparse(cur):
            continue
        loop_key: tuple[Any, ...] = (
            ('ino', getattr(st, 'st_dev', 0), st.st_ino)
            if getattr(st, 'st_ino', 0)
            else ('path', os.path.normcase(os.path.realpath(cur)))
        )
        if loop_key in visited:
            continue
        visited.add(loop_key)
        try:
            with os.scandir(cur) as it:
                entries = sorted(it, key=lambda e: e.name)
        except OSError:
            continue
        subdirs: list[Path] = []
        for entry in entries:
            name = entry.name
            if name.startswith('.') or '.tmp' in name or entry.is_symlink():
                continue
            ep = Path(entry.path)
            if entry.is_dir(follow_symlinks=False):
                subdirs.append(ep)
            elif entry.is_file(follow_symlinks=False) and name.endswith('.bin'):
                rel = os.path.relpath(os.path.abspath(ep), base_abs).replace('\\', '/')
                bins.add(rel)
                kset, unkeyed = _scan_shader_bin_keys(ep)
                if unkeyed:
                    has_unkeyed = True
                keys.update(kset)
        for sd in reversed(subdirs):
            stack.append(sd)
    return bins, keys, has_unkeyed


def _scan_shader_bin_keys(bin_path: Path) -> tuple[set[str], bool]:
    """Scan `BTCDBTCD` headers inside one `.bin` file, returning `(nonzero_keys_16hex, has_unkeyed)`."""
    keys: set[str] = set()
    has_unkeyed = False
    try:
        st = os.lstat(bin_path)
    except OSError:
        return keys, False
    if not stat.S_ISREG(st.st_mode) or st.st_size < 16:
        return keys, False
    try:
        tail = b''
        with open(bin_path, 'rb') as f:
            while True:
                chunk = f.read(_SHADER_PKG_SCAN_CHUNK)
                if not chunk:
                    break
                buf = tail + chunk
                start = 0
                tail = b''
                while True:
                    pos = buf.find(_SHADER_PKG_MAGIC, start)
                    if pos == -1:
                        tail = buf[-15:] if len(buf) > 15 else buf
                        break
                    if pos + 16 > len(buf):
                        tail = buf[pos:]
                        break
                    raw_key = buf[pos + 8:pos + 16]
                    if raw_key == _SHADER_PKG_ZERO_KEY:
                        has_unkeyed = True
                    else:
                        keys.add(raw_key.hex())
                    start = pos + 16
    except OSError:
        return keys, has_unkeyed
    return keys, has_unkeyed


def inspect_nvn_split_tables_and_pkg(
    pkg_dir: str | Path,
    tables_dirs: list[str | Path],
    profile_dir: str | Path | None = None,
) -> str:
    """Validate NVN `shader/pkg` `.bin` records and `shader_map.tsv`/`shader_facts.tsv`/`shader_pairs.tsv`.

    Returns `'ok'` or a reason code matching `build_seed_hooks._seed_pkg_resplit_reason`.
    """
    pkg_p = Path(pkg_dir)
    pkg_bins, pkg_keys, has_unkeyed = _scan_shader_pkg_dir(pkg_p)
    if has_unkeyed:
        return 'unkeyed'

    p_dir = Path(profile_dir) if profile_dir else None
    t_dirs = [Path(d) for d in tables_dirs if d]
    prof_map = _parse_shader_map_info(p_dir / 'shader_map.tsv') if p_dir is not None else None
    seed_map = None
    for td in t_dirs:
        parsed = _parse_shader_map_info(td / 'shader_map.tsv')
        if parsed is not None:
            seed_map = parsed
            break

    if prof_map is not None and seed_map is not None and prof_map[2] != seed_map[2]:
        return 'map_mismatch'

    if not pkg_bins:
        return 'empty_pkg'

    active_map = prof_map if prof_map is not None else seed_map
    if active_map is None:
        return 'missing_shader_map'

    map_keys, ref_bins, _digest = active_map
    for raw_ref in ref_bins:
        norm = raw_ref.replace('\\', '/')
        if not norm or norm.startswith('/') or ':' in norm or '..' in norm.split('/'):
            return 'missing_bins'
        if norm not in pkg_bins:
            return 'missing_bins'

    if pkg_keys and (pkg_keys - map_keys):
        return 'stale_shader_map'

    all_dirs = ([p_dir] if p_dir is not None else []) + t_dirs
    if not any(is_table_present(d / 'shader_facts.tsv') for d in all_dirs):
        return 'missing_shader_facts'
    if not any(is_table_present(d / 'shader_pairs.tsv') for d in all_dirs):
        return 'missing_shader_pairs'
    return 'ok'


def _read_build_versions(game_tsv: Path) -> set[str] | None:
    try:
        text = game_tsv.read_text(encoding='utf-8', errors='replace')
    except OSError:
        return None
    versions: set[str] = set()
    for raw in text.splitlines():
        s = raw.strip()
        if not s or s.startswith('#'):
            continue
        cols = raw.split('\t')
        if len(cols) >= 2 and cols[0].strip() == 'build':
            versions.add(cols[1].strip())
    return versions


def resolve_profile_dir(
    title_id: str,
    *,
    base_title_id: str = '',
    profile_id: str = '',
    profile_kind: str = 'registered',
    pkg_ver: str = '',
    seed_dir: str | Path | None = None,
    engine_path: str | Path | None = None,
) -> Path | None:
    """Resolve the authoritative profile directory (`dm/games/<id>` preferred for registered/upgraded games)."""
    games_root = Path(engine_path) / 'dm' / 'games' if engine_path else None
    repo_prof: Path | None = None
    if games_root is not None and games_root.is_dir():
        if profile_id and (games_root / profile_id / 'game.tsv').is_file():
            repo_prof = games_root / profile_id
        else:
            cands = [x.strip().upper() for x in (base_title_id, title_id) if x and x.strip()]
            for cand in cands:
                low_dir = games_root / cand.lower()
                if (low_dir / 'game.tsv').is_file():
                    repo_prof = low_dir
                    break
            if repo_prof is None:
                try:
                    for entry in sorted(games_root.iterdir(), key=lambda p: p.name):
                        if entry.name.startswith('.') or not entry.is_dir():
                            continue
                        tsv = entry / 'game.tsv'
                        if not tsv.is_file():
                            continue
                        for ln in tsv.read_text(encoding='utf-8', errors='replace').splitlines():
                            cols = ln.split('\t')
                            if len(cols) >= 2 and cols[0].strip() == 'title_id':
                                if cols[1].strip().upper() in cands:
                                    repo_prof = entry
                                break
                        if repo_prof is not None:
                            break
                except OSError:
                    pass

    seed_prof: Path | None = None
    if seed_dir is not None:
        sprof_root = Path(seed_dir) / 'profile'
        if sprof_root.is_dir():
            cand_dir: Path | None = None
            if profile_id and (sprof_root / profile_id / 'game.tsv').is_file():
                cand_dir = sprof_root / profile_id
            else:
                try:
                    for entry in sorted(sprof_root.iterdir(), key=lambda p: p.name):
                        if not entry.name.startswith('.') and entry.is_dir() and (entry / 'game.tsv').is_file():
                            cand_dir = entry
                            break
                except OSError:
                    pass
            if cand_dir is not None:
                builds = _read_build_versions(cand_dir / 'game.tsv') if pkg_ver else None
                if not pkg_ver or not builds or pkg_ver in builds:
                    seed_prof = cand_dir

    kind = (profile_kind or 'registered').strip().lower()
    if kind == 'derived':
        return seed_prof or repo_prof
    return repo_prof or seed_prof


def compute_profile_inputs_digest(
    profile_dir: str | Path,
    fallback_tables_dir: str | Path | None = None,
) -> str | None:
    """Compute the 12-hex inputs digest matching `dm/gfx/tools/dmsh_chain.py:inputs(g)`."""
    prof_p = Path(profile_dir)
    game_tsv = prof_p / 'game.tsv'
    if not game_tsv.is_file():
        return None
    try:
        game_text = game_tsv.read_text(encoding='utf-8', errors='replace')
    except OSError:
        return None

    fb_p = Path(fallback_tables_dir) if fallback_tables_dir else None
    h = hashlib.sha256()
    for table in _INPUT_TABLES:
        h.update(f'game/{table}'.encode('utf-8') + b'\0')
        tp = prof_p / table
        payload: bytes | None = None
        if not _is_symlink_or_reparse(tp) and tp.is_file():
            try:
                payload = tp.read_bytes()
            except OSError:
                payload = None
        if payload is None and fb_p is not None and table in _GENERATED_INPUT_TABLES:
            fp = fb_p / table
            if not _is_symlink_or_reparse(fp) and fp.is_file() and not is_empty_table_placeholder(fp):
                try:
                    payload = fp.read_bytes()
                except OSError:
                    payload = None
        h.update(payload if payload is not None else b'missing')
        h.update(b'\0')

    manifest_text: str | None = None
    gz_p = prof_p / 'pso_manifest.tsv.gz'
    raw_p = prof_p / 'pso_manifest.tsv'
    if gz_p.is_file() and not _is_symlink_or_reparse(gz_p):
        try:
            raw_b = gz_p.read_bytes()
            manifest_text = (gzip.decompress(raw_b) if raw_b.startswith(b'\x1f\x8b') else raw_b).decode('utf-8')
        except (OSError, ValueError, EOFError):
            manifest_text = None
    elif raw_p.is_file() and not _is_symlink_or_reparse(raw_p):
        try:
            manifest_text = raw_p.read_text(encoding='utf-8', errors='replace')
        except OSError:
            manifest_text = None

    if manifest_text:
        pairs: set[tuple[str, str]] = set()
        for raw_ln in manifest_text.splitlines():
            cols = raw_ln.split('\t')
            if cols and cols[0] == 'G' and len(cols) >= 3 and cols[1] and cols[2]:
                pairs.add((cols[1][:16], cols[2][:16]))
        if pairs:
            h.update(b'game/pso_manifest.tsv G\0')
            h.update(''.join(f'{v}\t{g}\n' for v, g in sorted(pairs)).encode('utf-8'))
            h.update(b'\0')

    prof_rows = []
    for raw_ln in game_text.splitlines():
        if not raw_ln.strip() or raw_ln.lstrip().startswith('#'):
            continue
        cols = raw_ln.split('\t')
        key = cols[0].strip()
        if key.startswith(('nvn_', 'shader_')):
            vals = '\t'.join(v.strip() for v in cols[1:])
            prof_rows.append(f'{key}\t{vals}\n')
    h.update(''.join(prof_rows).encode('utf-8'))
    return h.hexdigest()[:12]


def _parse_inputs_tsv_text(text: str) -> tuple[str | None, str | None]:
    game_id: str | None = None
    digest: str | None = None
    for ln in text.splitlines():
        s = ln.strip()
        if not s or s.startswith('#') or '\t' not in s:
            continue
        k, v = s.split('\t', 1)
        val = v.strip()
        if k == 'game' and val:
            game_id = val
        elif k == 'inputs' and val:
            digest = val
    return game_id, digest


def _read_single_shader_lib_stamp(base_path: Path) -> dict[str, Any]:
    folder = base_path.with_suffix('') if base_path.name.endswith('.img') else base_path
    image = folder.with_name(folder.name + '.img')
    stamp_out: dict[str, Any] = {
        'exists': False,
        'has_library': False,
        'has_left_out_pulling': False,
        'game_id': None,
        'inputs_digest': None,
    }
    if image.is_file() and not (folder / 'inputs.tsv').is_file():
        return _read_shader_lib_image_stamp(image)
    if folder.is_dir() and not _is_symlink_or_reparse(folder):
        try:
            entries = [e.name for e in folder.iterdir() if not e.name.startswith('.') and '.tmp' not in e.name]
        except OSError:
            return stamp_out
        has_lib = any(n.endswith('_b.metallib') for n in entries)
        has_left_out = '_bp_left_out' in entries
        game_id = None
        inputs_digest = None
        if (folder / 'inputs.tsv').is_file():
            try:
                game_id, inputs_digest = _parse_inputs_tsv_text((folder / 'inputs.tsv').read_text(encoding='utf-8', errors='replace'))
            except OSError:
                pass
        return {
            'exists': True,
            'has_library': has_lib,
            'has_left_out_pulling': has_left_out,
            'game_id': game_id,
            'inputs_digest': inputs_digest,
        }
    if image.is_file():
        return _read_shader_lib_image_stamp(image)
    return stamp_out


def _read_shader_lib_image_stamp(image: Path) -> dict[str, Any]:
    empty: dict[str, Any] = {
        'exists': False,
        'has_library': False,
        'has_left_out_pulling': False,
        'game_id': None,
        'inputs_digest': None,
    }
    if _is_symlink_or_reparse(image):
        return empty
    try:
        st = os.lstat(image)
        if not stat.S_ISREG(st.st_mode) or st.st_size < _ROMFS_HEADER_SIZE:
            return empty
        file_size = st.st_size
        with open(image, 'rb') as f:
            head = f.read(_ROMFS_HEADER_SIZE)
            if len(head) != _ROMFS_HEADER_SIZE or head[:8] != _ROMFS_HEADER_MAGIC:
                return empty
            ioff, isz, count = struct.unpack('<QQQ', head[8:32])
            if (
                count <= 0
                or count > 0xFFFFFFFF
                or ioff < _ROMFS_HEADER_SIZE
                or ioff > file_size
                or isz > file_size - ioff
                or isz > _ROMFS_MAX_INDEX_BYTES
                or count > isz // _ROMFS_ENTRY_SIZE
            ):
                return empty
            f.seek(ioff)
            index = f.read(isz)
            if len(index) != isz:
                return empty
            pool_off = count * _ROMFS_ENTRY_SIZE
            has_lib = False
            has_left_out = False
            game_id = None
            inputs_digest = None
            for k in range(1, count):
                base = k * _ROMFS_ENTRY_SIZE
                data_off, data_size, name_off, name_len, entry_type = struct.unpack_from('<QQIHB', index, base)
                if (
                    entry_type != 1
                    or name_off > len(index) - pool_off
                    or name_len > len(index) - pool_off - name_off
                    or data_off < _ROMFS_HEADER_SIZE
                    or data_off > ioff
                    or data_size > ioff - data_off
                ):
                    continue
                name = index[pool_off + name_off:pool_off + name_off + name_len].decode('utf-8', errors='replace')
                if name.endswith('_b.metallib'):
                    has_lib = True
                if name == '_bp_left_out':
                    has_left_out = True
                if name == 'inputs.tsv' and data_size <= 65536:
                    f.seek(data_off)
                    txt = f.read(data_size).decode('utf-8', errors='replace')
                    game_id, inputs_digest = _parse_inputs_tsv_text(txt)
            return {
                'exists': True,
                'has_library': has_lib,
                'has_left_out_pulling': has_left_out,
                'game_id': game_id,
                'inputs_digest': inputs_digest,
            }
    except (OSError, struct.error):
        return empty


def read_shader_library_stamp(
    parent_dir: str | Path,
    chain: str,
    *,
    is_multi_program: bool = False,
) -> dict[str, Any]:
    """Read `inputs.tsv`, `_bp_left_out`, and `*_b.metallib` presence from `b-<chain>` folder or `.img`."""
    norm = normalize_chain(chain) or chain
    tag = f'b-{norm}'
    parent = Path(parent_dir)
    primary = _read_single_shader_lib_stamp(parent / tag)
    if primary['exists']:
        return primary
    if is_multi_program:
        p0 = _read_single_shader_lib_stamp(parent / 'p0' / tag)
        if p0['exists']:
            return p0
    return primary


def has_other_chain_libraries(
    parent_dir: str | Path,
    excluding_chain: str,
    *,
    is_multi_program: bool = False,
) -> bool:
    """Return True if `parent_dir` holds compiled `*_b.metallib` libraries for another chain."""
    target = f'b-{normalize_chain(excluding_chain)}'

    def _scan_dir(folder: Path) -> bool:
        if not folder.is_dir():
            return False
        try:
            entries = list(folder.iterdir())
        except OSError:
            return False
        for entry in entries:
            if not entry.name.startswith('b-'):
                continue
            stem = entry.name[:-4] if entry.name.endswith('.img') else entry.name
            if stem == target or len(stem) != 14:
                continue
            if _read_single_shader_lib_stamp(folder / stem)['has_library']:
                return True
        return False

    parent = Path(parent_dir)
    if _scan_dir(parent):
        return True
    if is_multi_program and _scan_dir(parent / 'p0'):
        return True
    return False


def inspect_seed(
    seed_root: str | Path,
    title_id: str,
    engine_path: str | Path | None = None,
) -> dict[str, Any]:
    """Inspect and validate a persistent build seed for a title ID.

    Exposes `has_split_tables`, `needs_chain_tables`, and `has_aoc` without invalidating
    NVN seeds solely because regenerable chain tables (`c1_full.tsv`/`cb_extent.tsv`) are absent.
    """
    tid_clean = title_id.strip()
    tid_up = tid_clean.upper()
    root = Path(seed_root)
    seed_dir = root / tid_up
    if not seed_dir.is_dir() and (root / tid_clean).is_dir():
        seed_dir = root / tid_clean

    engine_chain = current_engine_chain(engine_path)

    result: dict[str, Any] = {
        'valid': False,
        'seed_dir': seed_dir,
        'path_type': 'B',
        'chain_match': False,
        'chain': '',
        'engine_chain': engine_chain,
        'gfx_api': '',
        'seed_data': {},
        'romfs_identity': None,
        'has_metal_sources': False,
        'has_split_tables': True,
        'needs_chain_tables': False,
        'has_aoc': False,
        'reason': None,
    }

    if not seed_dir.is_dir():
        result['reason'] = f'seed directory not found: {seed_dir}'
        return result

    seed_json_path = seed_dir / 'seed.json'
    if not seed_json_path.is_file():
        result['reason'] = f'seed.json missing in {seed_dir}'
        return result

    try:
        data = json.loads(seed_json_path.read_text(encoding='utf-8'))
        if not isinstance(data, dict):
            result['reason'] = 'seed.json root is not an object'
            return result
    except (json.JSONDecodeError, OSError) as e:
        result['reason'] = f'corrupt seed.json: {e}'
        return result

    result['seed_data'] = data
    seed_chain = normalize_chain(data.get('chain'))
    gfx_api = str(data.get('gfx_api') or '').strip().lower()
    result['chain'] = seed_chain
    result['gfx_api'] = gfx_api
    result['romfs_identity'] = data.get('romfs_identity')
    result['has_aoc'] = bool(data.get('has_aoc'))

    # Structural verification: ExeFS, shader/pkg, shader/ios
    exefs_dir = seed_dir / 'ExeFS'
    if not exefs_dir.is_dir() or not any(not p.name.startswith('.') for p in exefs_dir.iterdir()):
        result['reason'] = f'ExeFS missing or empty in {seed_dir}'
        return result

    shader_pkg = seed_dir / 'shader' / 'pkg'
    if not shader_pkg.is_dir():
        result['reason'] = f'shader/pkg directory missing in {seed_dir}'
        return result

    shader_ios = seed_dir / 'shader' / 'ios'
    if not shader_ios.is_dir():
        result['reason'] = f'shader/ios directory missing in {seed_dir}'
        return result

    if gfx_api in ('', 'nvn'):
        if (shader_ios / 'vk' / 'vk_shaders.metallib').is_file() or (seed_dir / 'captures' / 'vk_capture').is_dir():
            gfx_api = 'vulkan'
            seed_chain = ''
        elif (shader_ios / 'gl' / 'gl_shaders.metallib').is_file() or (seed_dir / 'captures' / 'gl_capture').is_dir():
            gfx_api = 'gl'
            seed_chain = ''
        elif not gfx_api:
            gfx_api = 'nvn'

    result['chain'] = seed_chain
    result['gfx_api'] = gfx_api

    if gfx_api in ('', 'nvn'):
        tables_dir = seed_dir / 'shader' / 'tables'
        prof_dir = resolve_profile_dir(
            tid_up,
            base_title_id=str(data.get('base_title_id') or ''),
            profile_id=str(data.get('profile_id') or ''),
            profile_kind=str(data.get('profile_kind') or 'registered'),
            pkg_ver=str(data.get('pkg_ver') or ''),
            seed_dir=seed_dir,
            engine_path=engine_path,
        )
        c1_ok = is_chain_table_populated(tables_dir / 'c1_full.tsv') or (
            prof_dir is not None and is_chain_table_populated(prof_dir / 'c1_full.tsv')
        )
        cb_ok = is_chain_table_populated(tables_dir / 'cb_extent.tsv') or (
            prof_dir is not None and is_chain_table_populated(prof_dir / 'cb_extent.tsv')
        )
        result['needs_chain_tables'] = not (c1_ok and cb_ok)
        result['has_split_tables'] = inspect_nvn_split_tables_and_pkg(
            shader_pkg, [tables_dir], prof_dir
        ) == 'ok'

    # Path A vs Path B determination: OpenGL and Vulkan do not depend on the NVN shader chain
    if gfx_api in ('gl', 'vulkan'):
        chain_match = True
    elif engine_chain:
        chain_match = (seed_chain == engine_chain)
    else:
        chain_match = bool(seed_chain)

    result['has_metal_sources'] = has_metal_sources(seed_dir)
    result['valid'] = True
    result['chain_match'] = chain_match
    result['path_type'] = 'A' if chain_match else 'B'
    return result


def file_identity_key(path: str | Path) -> tuple[Any, ...]:
    """Return a stable file or directory identity key using (st_dev, st_ino) when non-zero, else normcase(realpath)."""
    p = Path(path)
    try:
        st = p.stat()
        if getattr(st, 'st_ino', 0):
            return ('ino', getattr(st, 'st_dev', 0), st.st_ino)
    except OSError:
        pass
    rp = os.path.realpath(p) if p.exists() else str(p)
    return ('path', os.path.normcase(rp))


def _image_has_trailer(path: Path) -> bool:
    """Quickly check if a file ends with the 8-byte trailer magic without full parsing."""
    try:
        size = path.stat().st_size
        if size < FOOTER_SIZE:
            return False
        with open(path, 'rb') as f:
            f.seek(size - 8)
            return f.read(8) == TRAILER_MAGIC
    except OSError:
        return False


def prefill_candidates(
    title_id: str,
    out_dir: str | Path | None,
    game_name: str = '',
    work_dir: str | Path | None = '',
) -> list[Path]:
    """Discover existing `.img` files with `DMMSLTR1` trailers, `.app` bundles, or shader caches for `--prefill-msl`."""
    tid = title_id.strip()
    tid_up = tid.upper()
    tid_low = tid.lower()

    candidates: list[Path] = []
    seen: set[tuple[Any, ...]] = set()

    def add(p: Path | None, verify_img: bool = True) -> None:
        if p is None or not p.exists():
            return
        s = file_identity_key(p)
        if s in seen:
            return
        if p.is_file():
            if not verify_img or _image_has_trailer(p):
                candidates.append(p)
                seen.add(s)
        elif p.is_dir():
            if p.suffix == '.app':
                res_imgs = (
                    p / 'Contents' / 'PlugIns' / 'GameData.bundle' / 'Contents' / 'Resources' / 'romfs.img',
                    p / 'Contents' / 'Resources' / 'romfs.img',
                )
                msl_dirs = (
                    p / 'Contents' / 'PlugIns' / 'ShaderLibraries.bundle' / 'Contents' / 'Resources' / 'msl',
                    p / 'Contents' / 'Resources' / 'msl',
                )
                has_msl_dir = any(d.is_dir() for d in msl_dirs)
                has_trailer_img = any(img.is_file() and _image_has_trailer(img) for img in res_imgs)
                if has_msl_dir or has_trailer_img:
                    candidates.append(p)
                    seen.add(s)
            else:
                has_sub = (
                    any(p.glob('*.metallib'))
                    or any(p.glob('*.metal'))
                    or any(p.glob('b-*.img.zst'))
                    or any(p.glob('*/b-*.img.zst'))
                    or any(p.glob('b-*.img'))
                    or any(p.glob('*/b-*.img'))
                    or (p / 'inputs.tsv').is_file()
                )
                if not has_sub:
                    for sub in ('vk', 'gl'):
                        sp = p / sub
                        if sp.is_dir() and (any(sp.glob('*.metallib')) or any(sp.glob('*.metal'))):
                            has_sub = True
                            break
                if not has_sub:
                    for sub in p.glob('p*'):
                        if sub.is_dir() and (any(sub.glob('*.metallib')) or any(sub.glob('*.metal'))):
                            has_sub = True
                            break
                if has_sub:
                    candidates.append(p)
                    seen.add(s)

    out_p = Path(out_dir) if out_dir else None
    if out_p:
        games_dir = out_p / 'games'
        if game_name:
            add(games_dir / game_name / f'{game_name}.img')
            add(games_dir / game_name / 'romfs.img')
            add(games_dir / game_name / f'{game_name}.app', verify_img=False)
            add(out_p / f'{game_name}.app', verify_img=False)

        add(games_dir / tid_up / f'{tid_up}.img')
        add(games_dir / tid_up / 'romfs.img')
        add(games_dir / tid_low / f'{tid_low}.img')
        add(games_dir / tid_low / 'romfs.img')
        add(out_p / tid_up / 'romfs.img')
        add(out_p / f'{tid_up}.app', verify_img=False)
        add(out_p / 'romfs' / 'romfs.img')

    work_p = Path(work_dir) if work_dir else None
    if work_p:
        add(work_p / 'build' / 'ios' / 'dmsh_b', verify_img=False)
        add(work_p / 'shader' / 'cache', verify_img=False)
        add(work_p / 'shader' / 'ios', verify_img=False)
        add(work_p / 'msl', verify_img=False)
        if (work_p / 'extract').is_dir():
            for vdir in (work_p / 'extract').glob('v*'):
                if vdir.is_dir():
                    add(vdir / 'RomFS.defaults.img')
                    add(vdir / 'RomFS.img')
        if (work_p / 'data').is_dir():
            for pdir in (work_p / 'data').iterdir():
                if pdir.is_dir():
                    add(pdir / 'RomFS.img')
        add(work_p / 'data' / 'romfs.img')
        add(work_p / 'romfs.img')

    return candidates


def find_romfs_candidates(
    title_id: str,
    out_dir: str | Path | None,
    game_name: str = '',
    work_dir: str | Path | None = '',
) -> list[Path]:
    """Find any existing RomFS .img files (with or without trailer) or .app bundles for adopt and mac-app."""
    tid = title_id.strip()
    tid_up = tid.upper()
    tid_low = tid.lower()

    candidates: list[Path] = []
    seen: set[tuple[Any, ...]] = set()

    def add(p: Path | None) -> None:
        if p is None or not p.exists():
            return
        s = file_identity_key(p)
        if s in seen:
            return
        if p.is_file() and p.suffix.lower() == '.img':
            candidates.append(p)
            seen.add(s)
        elif p.is_dir() and p.suffix.lower() == '.app':
            candidates.append(p)
            seen.add(s)

    out_p = Path(out_dir) if out_dir else None
    if out_p:
        games_dir = out_p / 'games'
        if game_name:
            add(games_dir / game_name / f'{game_name}.img')
            add(games_dir / game_name / 'romfs.img')
            add(games_dir / game_name / f'{game_name}.app')
            add(out_p / f'{game_name}.app')

        add(games_dir / tid_up / f'{tid_up}.img')
        add(games_dir / tid_up / 'romfs.img')
        add(games_dir / tid_low / f'{tid_low}.img')
        add(games_dir / tid_low / 'romfs.img')
        add(out_p / tid_up / 'romfs.img')
        add(out_p / f'{tid_up}.app')
        add(out_p / 'romfs' / 'romfs.img')

    work_p = Path(work_dir) if work_dir else None
    if work_p:
        if (work_p / 'extract').is_dir():
            for vdir in (work_p / 'extract').glob('v*'):
                if vdir.is_dir():
                    add(vdir / 'RomFS.defaults.img')
                    add(vdir / 'RomFS.img')
        if (work_p / 'data').is_dir():
            for pdir in (work_p / 'data').iterdir():
                if pdir.is_dir():
                    add(pdir / 'RomFS.img')
        add(work_p / 'data' / 'romfs.img')
        add(work_p / 'romfs.img')

    return candidates


def trailer_action(
    inspect_info: dict[str, Any] | None,
    gfx_api: str,
    chain: str,
    multi_program: bool = False,
) -> str:
    """Determine the trailer modification action for a RomFS image.

    Returns:
    - 'skip': trailer exists and all metadata (gfx_api, chain, multi_program) matches exactly (0 disk I/O).
    - 'append': image has no trailer yet.
    - 'replace': trailer exists but chain or graphics settings differ.
    """
    if not inspect_info or not inspect_info.get('has_trailer'):
        return 'append'

    existing_api = str(inspect_info.get('gfx_api') or '').strip().lower() or 'nvn'
    target_api = str(gfx_api or '').strip().lower() or 'nvn'

    existing_chain = normalize_chain(inspect_info.get('chain'))
    target_chain = normalize_chain(chain)

    existing_mp = bool(inspect_info.get('multi_program'))
    target_mp = bool(multi_program)

    if existing_api != target_api or existing_mp != target_mp:
        return 'replace'

    if target_api == 'nvn':
        if not target_chain or not existing_chain or existing_chain != target_chain:
            return 'replace'
        return 'skip'

    # Non-NVN (vk / gl)
    if existing_chain == target_chain:
        return 'skip'
    return 'replace'
