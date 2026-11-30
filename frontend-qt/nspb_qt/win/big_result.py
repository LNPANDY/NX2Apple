"""Results of pool workers that are too large for a Windows pipe.

A `ProcessPoolExecutor` worker sends its result to the parent as one pipe message. On Windows a
message of 4 GiB or more is refused: `WriteFile` fails with `OSError: [WinError 87] The parameter
is incorrect`, the future raises it and the tool stops. On macOS the same message is sent in
pieces, so the upstream tools never meet the limit. `dm/gfx/tools/shader_split.py` returns the
shaders of one archive range in one result, and for Pokémon Pokopia that result is past the limit
(#858).

The shim routes every `ProcessPoolExecutor.submit` of a build through `submit` below. The worker
pickles its result once: payloads below `LIMIT` cross the pipe as pre-pickled `Inline` bytes (so
the object graph is never pickled a second time), while payloads of `LIMIT` bytes or more go to a
temporary file with only `Spooled(path)` in the pipe.

Cleanup covers every exit path:
* reading `future.result()` unlinks a spooled file in `finally` (even on corrupt pickle bytes);
* an unconsumed future unlinks its file as soon as the `Spooled` wrapper is collected (no
  reference cycle on `future.result`), with a single process `atexit` sweep as fallback;
* `NSPB_SPOOL_DIR` scopes all spool files of a build to one temporary directory that `model.py`
  and `driver.py` remove unconditionally in `finally` (even after `kill_process_tree`).

This is a plain module beside `mp_worker.py`, not text inside the generated `sitecustomize.py`,
so that a worker process can import the function it is asked to run, and so that the tests run
on every platform.
"""
from __future__ import annotations

import atexit
import ctypes
import os
from pathlib import Path
import pickle
import tempfile
import threading
import weakref

ENV_SPOOL_DIR = 'NSPB_SPOOL_DIR'
LIMIT = 1 << 30   # far below the 4 GiB a pipe message may have; a result this large is rare

_active_lock = threading.Lock()
_active_spools: set[str] = set()
_atexit_registered = False


def _unlink_quietly(path: str) -> None:
    try:
        os.unlink(path)
    except OSError:
        pass


def _cleanup_active_spools() -> None:
    with _active_lock:
        paths = list(_active_spools)
        _active_spools.clear()
    for path in paths:
        _unlink_quietly(path)


def _track_spool(path: str) -> None:
    global _atexit_registered
    with _active_lock:
        _active_spools.add(path)
        if not _atexit_registered:
            atexit.register(_cleanup_active_spools)
            _atexit_registered = True


def _untrack_and_unlink(path: str) -> None:
    with _active_lock:
        _active_spools.discard(path)
    _unlink_quietly(path)


def _spool_dir() -> str | None:
    raw = os.environ.get(ENV_SPOOL_DIR, '').strip()
    if not raw:
        return None
    try:
        os.makedirs(raw, exist_ok=True)
        return raw
    except OSError:
        return None


class Inline:
    """Pre-pickled bytes for a result below `LIMIT`, avoiding a second object-graph pickle."""

    __slots__ = ('blob',)

    def __init__(self, blob: bytes) -> None:
        self.blob = blob


class Spooled:
    """What the worker returns in place of a result it wrote to `path`."""

    def __init__(self, path: str) -> None:
        self.path = path
        self._finalizer: weakref.finalize | None = None

    def __getstate__(self) -> str:
        return self.path

    def __setstate__(self, path: str) -> None:
        self.path = path
        _track_spool(path)
        self._finalizer = weakref.finalize(self, _untrack_and_unlink, path)

    def cleanup(self) -> None:
        if self._finalizer is not None:
            self._finalizer()
        else:
            _untrack_and_unlink(self.path)


def call(limit, fn, args, kwargs):
    """In the worker: run the job, and return `Inline` bytes or a `Spooled` file handle."""
    result = fn(*args, **kwargs)
    blob = pickle.dumps(result, pickle.HIGHEST_PROTOCOL)
    del result
    if len(blob) < limit:
        return Inline(blob)
    fd, path = tempfile.mkstemp(prefix='nspb-result-', suffix='.pickle', dir=_spool_dir())
    try:
        with os.fdopen(fd, 'wb') as f:
            f.write(blob)
    except BaseException:
        _unlink_quietly(path)
        raise
    return Spooled(path)


def submit(pool_submit, fn, args, kwargs):
    """In the parent: submit the job through `pool_submit` (the executor's own `submit`).

    The future is the executor's. Its `result()` unpacks `Inline` bytes or reads a `Spooled`
    file once, removes any backing file in `finally`, and returns the same object on every
    later call without introducing a reference cycle on the future.
    """
    future = pool_submit(call, LIMIT, fn, args, kwargs)
    raw_result = type(future).result
    fut_ref = weakref.ref(future)
    lock = threading.Lock()
    state: list[tuple[bool, object]] = []

    def result(timeout=None):
        fut = fut_ref()
        if fut is None:  # pragma: no cover
            raise RuntimeError('future was collected')
        got = raw_result(fut, timeout)
        if isinstance(got, Inline):
            with lock:
                if not state:
                    try:
                        state.append((True, pickle.loads(got.blob)))
                    except Exception as exc:
                        state.append((False, exc))
                    finally:
                        got.blob = b''
            ok, item = state[0]
            if not ok:
                raise item  # type: ignore[misc]
            return item
        if not isinstance(got, Spooled):
            return got
        with lock:
            if not state:
                try:
                    with open(got.path, 'rb') as f:
                        state.append((True, pickle.load(f)))
                except Exception as exc:
                    state.append((False, exc))
                finally:
                    got.cleanup()
        ok, item = state[0]
        if not ok:
            raise item  # type: ignore[misc]
        return item

    future.result = result
    return future


def _win_short_path(path: Path) -> Path:
    """Return the 8.3 short path on Windows when available, otherwise `path` unchanged."""
    if os.name != 'nt':
        return path
    raw = os.fspath(path)
    try:
        kernel32 = ctypes.windll.kernel32  # type: ignore[attr-defined]
        buf_len = kernel32.GetShortPathNameW(raw, None, 0)
        if buf_len <= 0:
            return path
        buf = ctypes.create_unicode_buffer(buf_len)
        got = kernel32.GetShortPathNameW(raw, buf, buf_len)
        if 0 < got < buf_len and buf.value:
            cand = Path(buf.value)
            if cand.is_dir():
                return cand
    except (AttributeError, OSError):
        pass
    return path


def _is_ascii_no_space(path: str | Path) -> bool:
    s = os.fspath(path)
    return bool(s) and s.isascii() and ' ' not in s


def _usable_dir(path: Path) -> bool:
    try:
        path.mkdir(parents=True, exist_ok=True)
        return path.is_dir()
    except OSError:
        return False


def win_build_tmp_root(
    *,
    require_ascii_no_space: bool = False,
    env: dict[str, str] | None = None,
) -> Path | None:
    """Return a Defender-excluded Windows build temp root, safely falling back for ASCII tools.

    Prefers `%LOCALAPPDATA%\\NS Port Builder\\tmp` (already inside `defender.app_data_root()`).
    When `require_ascii_no_space=True` (for `TMP`/`TEMP` consumed by `metal.exe` and
    `shim._resolve()`), converts to an 8.3 short path first so `NS Port Builder` and non-ASCII
    usernames stay space-free and ASCII. If short names are disabled or the path still contains
    spaces or non-ASCII characters, falls back to space-free ASCII system/public temp folders
    instead of breaking `shim._resolve()`.
    """
    src_env = env if env is not None else os.environ
    local_app = (src_env.get('LOCALAPPDATA') or '').strip()
    base_app = Path(local_app) if local_app else (Path.home() / 'AppData' / 'Local')
    defender_tmp = base_app / 'NS Port Builder' / 'tmp'
    if _usable_dir(defender_tmp):
        short_tmp = _win_short_path(defender_tmp)
        if not require_ascii_no_space:
            return short_tmp if _is_ascii_no_space(short_tmp) else defender_tmp
        if _is_ascii_no_space(short_tmp):
            return short_tmp

    if not require_ascii_no_space:
        return None

    candidates: list[Path] = []
    for key in ('TMPDIR', 'TEMP', 'TMP'):
        val = (src_env.get(key) or '').strip()
        if val:
            candidates.append(Path(val))
    cur_tmp = tempfile.gettempdir()
    if cur_tmp:
        candidates.append(Path(cur_tmp))
    pub = (src_env.get('PUBLIC') or (r'C:\Users\Public' if os.sep == '\\' else '')).strip()
    if pub and (os.sep == '\\' or pub.startswith('/')):
        candidates.append(Path(pub) / 'Temp' / 'nspb-tmp')
    if os.sep == '\\':
        candidates.extend([Path(r'C:\Windows\Temp\nspb-tmp'), Path(r'C:\Temp\nspb-tmp')])

    for cand in candidates:
        short_cand = _win_short_path(cand)
        if _is_ascii_no_space(short_cand) and _usable_dir(short_cand):
            return short_cand
    return None


def create_spool_dir(*, env: dict[str, str] | None = None) -> str:
    """Create a per-build `nspb-spool-*` folder, preferring Defender-excluded temp storage."""
    root = win_build_tmp_root(require_ascii_no_space=False, env=env)
    if root is not None:
        try:
            return tempfile.mkdtemp(prefix='nspb-spool-', dir=os.fspath(root))
        except OSError:
            pass
    return tempfile.mkdtemp(prefix='nspb-spool-')
