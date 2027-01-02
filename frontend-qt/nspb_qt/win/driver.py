"""Run the upstream NSP→IPA pipeline on Windows without editing it.

`scripts/build_ipa_from_nsp.py` is an upstream file that the daily sync overwrites, so patching
it in place is not an option, and a PATH-only shim cannot work: the script imports `pwd` (a
POSIX-only module) at load time, and its app-build step shells out to a 187-line bash script
that calls `xcodegen`, `xcodebuild`, `sips`, `plutil`, `codesign` and `xattr`.

So this module loads the upstream file **as a module** and replaces the handful of functions
that assume a Mac, then calls its own `cli()`. Everything else — argument parsing, the NSP
handling, `nx_extract`, `patch_nso`, the shader split, the tables, the progress display, the
error reporting — runs exactly as on a Mac, which is what keeps the two platforms from drifting.

What gets replaced, and why:

========================  ==========================================================
`check_prereqs`           Xcode/xcodegen/make are absent; the Windows toolchain is checked
                          instead, with the same "what is missing and how to get it" shape.
`find_nx_extract` /       use the packaged extractor, or build the Windows executable from source
`build_nx_extract`        with NativeAOT disabled (`-p:PublishAot=false`)
`can_clone`               no APFS: plain copies (`nx_extract` spends the disk, not the build)
`apple_silicon`           no `sysctl`
`heap_check`              boots the game in the Mac host; replaced by an estimate
`build_mac_host`          points decoder tool-mode steps (`DM_OODLE_SERVE` / `DM_OODLE_JOB`) at
                          `oodle_emu.py` (native x64 Oodle DLL passthrough or emulated ARM64)
`toolchain`               the shader cache key needs the Windows Metal compiler's version
`capture_shaders`         reuses existing `gl_capture` / `vk_capture` folders, reconstructs
                          LÖVE (`love_shaders.py`) and GameMaker (`gm_shaders.py`) OpenGL
                          shaders offline, and refuses other uncaptured run-time shaders
`capture_glslc`           reuses existing `glslc_capture` folders or compiles embedded GLSL
                          sources offline through the game's own `GLSLC` NSO (`glslc_emu.py`)
`capture_jit` /           reuses `jit/jit.img` or packs existing `jit_capture/` dumps via
`capture_nro`             `jit_capture.py`, and refuses missing runtime JIT or NRO captures
`mac_app` / `mac_run`     Mac platforms: refused
`proc_group.Group`        upstream's `selectors.DefaultSelector` on a pipe fd raises WinError 10038
                          and `os.killpg` / `SIGSTOP` are POSIX-only, replaced by `_WinProcGroup`
`build_ipa.sh`            replaced by `build_app.py` (through the shim, which also has to cover
                          the child processes the pipeline starts)
========================  ==========================================================
"""
from __future__ import annotations

import codecs
import ctypes
import importlib.util
import io
import os
import queue
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path
from types import ModuleType

if __package__:
    from . import archive_guard as ag
    from . import big_result
    from . import toolchain as tc
else:                                       # pragma: no cover - script mode
    sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
    from nspb_qt.win import archive_guard as ag
    from nspb_qt.win import big_result
    from nspb_qt.win import toolchain as tc

#: The upstream `run()`, captured by `patch()` before the name is replaced.
_UPSTREAM_RUN = None

#: Options that exist upstream but cannot work on Windows, with the reason shown to the user.
#: Fast-refresh seed options (--from-seed, --seed-cache-dir, --prefill-msl) are supported on Windows and never refused.
REFUSED_OPTIONS = {
    '--prepare-xcode': 'generates an Xcode project, which needs Xcode and xcodegen (macOS only)',
    '--platform': 'only "--platform ios" builds on Windows: the mac platforms run the game in '
                  'the Mac host, which boots the game\'s arm64 code',
}


_OODLE_VM_RESERVE_BYTES = 1536 << 20   # ~1.5 GiB commit headroom per concurrent Unicorn VM


def _available_memory_bytes() -> int | None:
    """Return conservative available RAM/commit bytes on Windows, or `None` elsewhere."""
    if os.name != 'nt':
        return None
    try:
        class _MemoryStatusEx(ctypes.Structure):
            _fields_ = [
                ('dwLength', ctypes.c_uint32),
                ('dwMemoryLoad', ctypes.c_uint32),
                ('ullTotalPhys', ctypes.c_uint64),
                ('ullAvailPhys', ctypes.c_uint64),
                ('ullTotalPageFile', ctypes.c_uint64),
                ('ullAvailPageFile', ctypes.c_uint64),
                ('ullTotalVirtual', ctypes.c_uint64),
                ('ullAvailVirtual', ctypes.c_uint64),
                ('ullAvailExtendedVirtual', ctypes.c_uint64),
            ]

        st = _MemoryStatusEx()
        st.dwLength = ctypes.sizeof(_MemoryStatusEx)
        if not ctypes.windll.kernel32.GlobalMemoryStatusEx(ctypes.byref(st)):
            return None
        vals = [v for v in (int(st.ullAvailPhys), int(st.ullAvailPageFile)) if v > 0]
        return min(vals) if vals else None
    except Exception:
        return None


def _oodle_worker_cap(
    env: dict | None = None,
    *,
    cpu_count: int | None = None,
    avail_mem_bytes: int | None = None,
) -> int:
    """Compute a safe upper bound on simultaneous emulated Oodle worker processes."""
    env_map = env if env is not None else os.environ
    explicit = str(env_map.get('NSPB_OODLE_WORKERS') or os.environ.get('NSPB_OODLE_WORKERS') or '').strip()
    if explicit.isdigit() and int(explicit) > 0:
        return max(1, min(8, int(explicit)))
    mem = avail_mem_bytes if avail_mem_bytes is not None else _available_memory_bytes()
    if mem is None:
        return 8
    cpus = max(1, int(cpu_count if cpu_count is not None else (os.cpu_count() or 4)))
    mem_cap = max(1, int(mem) // _OODLE_VM_RESERVE_BYTES)
    return max(1, min(8, cpus, mem_cap))


def _extract_oodle_failure_detail(text: str, *, max_lines: int = 12) -> str:
    """Extract the first `[RED]` Oodle failure block including multiline `[dm]` host diagnostics."""
    lines = text.splitlines()
    start: int | None = None
    for idx, ln in enumerate(lines):
        if ln.startswith('[RED] ') and (
            'Oodle- or LZ5-compressed game files: set DM_OODLE_HOST' in ln
            or "the game's decoder in the Mac host" in ln
        ):
            start = idx
            break
    if start is None:
        for idx, ln in enumerate(lines):
            if ln.startswith('[RED] '):
                start = idx
                break
    if start is None:
        return ''
    out = [lines[start].removeprefix('[RED] ')]
    for ln in lines[start + 1:]:
        if len(out) >= max_lines:
            break
        stripped = ln.strip()
        if stripped == '(its shaders are left out)':
            break
        if ln.startswith('[RED] ') and not ln.startswith('[RED] DM_OODLE_'):
            break
        if not stripped:
            continue
        out.append(ln)
    return '\n'.join(out)


def _format_oodle_split_error(text: str, log) -> str:
    """Build an accurate Windows error message for Oodle/LZ5 shader-split failures."""
    detail = _extract_oodle_failure_detail(text)
    prefix = f'{detail}\n' if detail else ''
    if 'Oodle- or LZ5-compressed game files: set DM_OODLE_HOST' in text and 'win/oodle_emu.py' not in text:
        return (
            f'{prefix}this game\'s shader archives use Oodle or LZ5 compression, which '
            'must be decoded by booting the game\'s own arm64 code in a Mac host '
            f'(each file in {log})'
        )
    return (
        f'{prefix}Windows Oodle/LZ5 decoder emulation failed during shader split '
        f'(full log: {log}). Check the [dm] lines above for timeout, memory, or native crash details, '
        'or configure a native Windows oo2core_*_win64.dll in Dependencies.'
    )


def diagnose_empty_shader_log(log_text: str) -> str:
    """Return a concise root-cause string from a `dmsh_build.log` that yielded zero metallibs."""
    if not log_text:
        return ''
    if re.search(r'(?:0x[Cc]0000135|3221225781|-1073741515|STATUS_DLL_NOT_FOUND|(?:vcruntime140(?:_1)?|msvcp140)\.dll)', log_text):
        missing = tc.missing_vc_runtime_dlls()
        if missing:
            return (
                f'missing {", ".join(missing)} (0xC0000135) — '
                f'install Microsoft Visual C++ 2015-2022 Redistributable (x64) ({tc.VCREDIST_URL})'
            )
        return (
            'a shader tool failed with 0xC0000135 (DLL not found) — '
            f'install Microsoft Visual C++ 2015-2022 Redistributable (x64) ({tc.VCREDIST_URL})'
        )
    if re.search(r'(?:0x[Cc]000007[Bb]|3221225595|-1073741701)', log_text):
        return (
            '32-bit/64-bit DLL mismatch (0xC000007B) — '
            f'repair Microsoft Visual C++ 2015-2022 Redistributable (x64) ({tc.VCREDIST_URL})'
        )
    if re.search(r'no Windows tool for `xcrun -sdk iphoneos (?:metal|metallib)`', log_text):
        return 'Metal Developer Tools for Windows (metal.exe / metallib.exe) is missing or incomplete'
    if re.search(r'(?i)(?:metal(?:\.exe)?[^\n]*(?:unknown argument|unsupported option)|unknown argument:\s*[\'"]?-fmetal-math-mode)', log_text):
        return (
            'installed Metal Developer Tools for Windows is too old (missing -fmetal-math-mode=relaxed support) — '
            f'install Metal Developer Tools {tc.METAL_TOOLS_VERSION} ({tc.METAL_TOOLS_URL})'
        )
    if re.search(r'(?i)spirv-cross(?:\.exe)?[^\n]*(?:not found|cannot find|No such file|actual missing|0xc0000135)', log_text):
        return 'spirv-cross.exe is missing or cannot start (re-extract the Windows release archive or install Vulkan SDK)'
    if re.search(r'(?i)(?:dmsh_xlate[^\n]*(?:does not start|does not run)|dotnet[^\n]*(?:not found|You must install or update \.NET))', log_text):
        return '.NET 10 runtime / shader translator (dmsh_xlate) could not run'
    first_err = ''
    if m := re.search(r'(?m)^(?:\s*\[fail\]\s*|(?:fatal )?error:\s*|LLVM ERROR:\s*|xcrun_shim:\s*)(.+)$', log_text):
        first_err = m.group(1).strip()[:200]
    counts = re.search(r'shaders (\d+): ok 0, fail (\d+)', log_text)
    if counts and first_err:
        return f'all {counts.group(1)} shader compiles failed: {first_err}'
    if counts:
        return f'all {counts.group(1)} shader compiles failed (see dmsh_build.log)'
    if first_err:
        return first_err
    return ''


def repo_dir() -> Path:
    """The engine's folder: NSPB_REPO when set, else the checkout's or bundled engine/."""
    if env_repo := os.environ.get('NSPB_REPO'):
        p = Path(env_repo)
        if p.is_dir():
            return p
    from .. import engine
    here = Path(__file__).resolve()
    for depth in (3, 4):
        if len(here.parents) > depth:
            cand = Path(engine.engine_root(str(here.parents[depth])))
            if (cand / 'scripts' / 'build_ipa_from_nsp.py').is_file():
                return cand
    return Path(engine.engine_root(str(here.parents[3])))


def load_upstream(repo: Path) -> ModuleType:
    """Load `scripts/build_ipa_from_nsp.py` as a module.

    Before executing it, `pwd` is given a Windows stand-in: the file imports it at module level
    and the only use is recovering HOME when the environment lacks one. The stand-in is
    installed by the shim's `sitecustomize`, so importing this module after `shim.install` has
    run is enough; when that did not happen, a minimal stub is registered here so the loader
    never fails on an import the rest of the file does not need. `fcntl` and `signal.SIGHUP`
    are the same case: named at module level (tree_tar's locking, and STOPS), so without a
    stand-in the import of the whole script fails rather than one unused feature.
    """
    if 'pwd' not in sys.modules:
        _install_pwd_stub()
    if 'fcntl' not in sys.modules:
        _install_fcntl_stub()
    if not hasattr(signal, 'SIGHUP'):
        _install_sighup_stub()
    if not hasattr(os, 'getuid'):
        os.getuid = lambda: 0  # type: ignore[attr-defined]
    if os.name == 'nt':
        _install_cdll_none_stub()
    path = repo / 'scripts' / 'build_ipa_from_nsp.py'
    if not path.is_file():
        raise SystemExit(f'no engine: {path} is missing. Run `python3 tools/engine.py sync` in the checkout first.')
    spec = importlib.util.spec_from_file_location('nspb_upstream_build_ipa_from_nsp', path)
    if spec is None or spec.loader is None:
        raise SystemExit(f'cannot load {path}')
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    started = time.time()
    spec.loader.exec_module(mod)
    del started
    if hasattr(mod, 'tree_tar'):
        mod.tree_tar._lock = lambda folder, say=None: True
        mod.tree_tar._unlock = lambda folder: None
    if hasattr(mod, 'gamemod'):
        gm = mod.gamemod
        _Path = getattr(gm, 'Path', Path)

        def _split_games_dir(raw: str) -> list[str]:
            import json as _json
            s = str(raw or '')
            if not s:
                return []
            if s.startswith('['):
                try:
                    items = _json.loads(s)
                except ValueError:
                    items = None
                if isinstance(items, list) and all(isinstance(p, str) for p in items):
                    return [p for p in items if p]
            if (';' in s or ':' in s) and os.path.isdir(s):
                return [s]
            out: list[str] = []
            for semi in s.split(';'):
                parts = semi.split(':')
                i = 0
                while i < len(parts):
                    cur = parts[i]
                    if len(cur) == 1 and cur.isalpha() and i + 1 < len(parts) and parts[i + 1][:1] in ('\\', '/'):
                        out.append(cur + ':' + parts[i + 1])
                        i += 2
                    else:
                        if cur:
                            out.append(cur)
                        i += 1
            return out

        gm.extra_dirs = lambda env=None: [
            _Path(p) for p in _split_games_dir((os.environ if env is None else env).get('DM_GAMES_DIR', ''))
        ]
        if hasattr(gm, 'parse_games_dir'):
            gm.parse_games_dir = lambda value: [_Path(p) for p in _split_games_dir(value)]
    return mod


def _install_pwd_stub() -> None:
    import types

    pwd = types.ModuleType('pwd')

    class struct_passwd(tuple):
        __slots__ = ()

        @property
        def pw_dir(self):
            return self[5]

    def getpwuid(uid):
        home = os.environ.get('USERPROFILE') or os.environ.get('HOME') or ''
        name = os.environ.get('USERNAME') or 'user'
        return struct_passwd((name, 'x', uid if uid is not None else 0, 0, '', home, ''))

    pwd.struct_passwd = struct_passwd
    pwd.getpwuid = getpwuid
    pwd.getpwnam = lambda name: getpwuid(0)
    sys.modules['pwd'] = pwd


def _install_fcntl_stub() -> None:
    import types

    fcntl = types.ModuleType('fcntl')
    fcntl.LOCK_SH = 1
    fcntl.LOCK_EX = 2
    fcntl.LOCK_NB = 4
    fcntl.LOCK_UN = 8
    fcntl.F_GETFD = 1
    fcntl.F_SETFD = 2
    fcntl.F_GETFL = 3
    fcntl.F_SETFL = 4
    fcntl.FD_CLOEXEC = 1
    fcntl.flock = lambda fd, op: None
    fcntl.lockf = lambda fd, cmd, len=0, start=0, whence=0: None
    fcntl.fcntl = lambda fd, cmd, arg=0: 0
    fcntl.ioctl = lambda fd, req, arg=0, mutate_flag=True: 0
    sys.modules['fcntl'] = fcntl


def _install_cdll_none_stub() -> None:
    """Prevent Windows `ctypes.CDLL(None)` TypeError in upstream macOS APFS helpers.

    Upstream scripts probe macOS libc symbols via `ctypes.CDLL(None, use_errno=True)`
    (e.g. `dmsh_mtlcache.py` at module import time and `pack_ipa.py:clone()`). On Windows
    Python raises `TypeError: argument of type 'NoneType' is not iterable`. Returning an
    empty stand-in object for `name is None` makes `getattr(..., 'clonefile', None)` return
    `None` and direct attribute access raise `AttributeError`, falling back cleanly to
    plain copies while leaving all real DLL loads untouched.

    Use a callable wrapper rather than subclassing `ctypes.CDLL`, because `shim.py`'s
    `sitecustomize.py` already replaces `ctypes.CDLL` with a function wrapper (`_cdll`).
    """
    if getattr(ctypes.CDLL, '_nspb_none_safe', False):
        return
    _orig_cdll = ctypes.CDLL

    class _NullCDLL:
        pass

    def _cdll_none_safe(name, *args, **kwargs):
        if name is None:
            return _NullCDLL()
        return _orig_cdll(name, *args, **kwargs)

    _cdll_none_safe._nspb_none_safe = True  # type: ignore[attr-defined]
    ctypes.CDLL = _cdll_none_safe  # type: ignore[misc]


def _install_sighup_stub() -> None:
    """The SIGHUP half of the shim's POSIX signal adapter, for a load without the shim.

    `scripts/build_ipa_from_nsp.py` names signal.SIGHUP at module level (STOPS), so Windows
    fails the whole import, not just the signal handling. See the shim's sitecustomize for
    why registering it is a no-op that returns None.
    """
    if hasattr(signal, 'SIGHUP'):
        return
    signal.SIGHUP = 1
    real = signal.signal

    def _no_hup(sig, handler):
        if sig == signal.SIGHUP:
            return None
        return real(sig, handler)

    signal.signal = _no_hup


_k32 = ctypes.windll.kernel32 if sys.platform == 'win32' and hasattr(ctypes, 'windll') else None
if _k32 is not None:
    _k32.CreateJobObjectW.argtypes = [ctypes.c_void_p, ctypes.c_wchar_p]
    _k32.CreateJobObjectW.restype = ctypes.c_void_p
    _k32.AssignProcessToJobObject.argtypes = [ctypes.c_void_p, ctypes.c_void_p]
    _k32.AssignProcessToJobObject.restype = ctypes.c_int
    _k32.QueryInformationJobObject.argtypes = [
        ctypes.c_void_p, ctypes.c_int, ctypes.c_void_p, ctypes.c_uint32, ctypes.POINTER(ctypes.c_uint32),
    ]
    _k32.QueryInformationJobObject.restype = ctypes.c_int
    _k32.TerminateJobObject.argtypes = [ctypes.c_void_p, ctypes.c_uint32]
    _k32.TerminateJobObject.restype = ctypes.c_int
    _k32.CloseHandle.argtypes = [ctypes.c_void_p]
    _k32.CloseHandle.restype = ctypes.c_int


class _JobAccountingInfo(ctypes.Structure):
    _fields_ = [
        ('TotalUserTime', ctypes.c_int64),
        ('TotalKernelTime', ctypes.c_int64),
        ('ThisPeriodTotalUserTime', ctypes.c_int64),
        ('ThisPeriodTotalKernelTime', ctypes.c_int64),
        ('TotalPageFaultCount', ctypes.c_uint32),
        ('TotalProcesses', ctypes.c_uint32),
        ('ActiveProcesses', ctypes.c_uint32),
        ('TotalTerminatedProcesses', ctypes.c_uint32),
    ]


class _WinProcGroup:
    """Windows stand-in for `dm/tools/proc_group.Group` (`0b124486`).

    Upstream's `proc_group.Group` registers a pipe fd with `selectors.DefaultSelector` (which raises
    `WinError 10038` on Windows because Winsock `select` only accepts sockets) and stops process
    groups with `os.killpg` / `SIGSTOP` / `SIGCONT`. Here a daemon reader thread streams the pipe
    through a queue so `drain` timeouts still catch descendants holding stdout open, and a Win32 Job
    Object tracks and terminates the whole child tree cleanly (falling back to process groups on
    POSIX so unit tests exercise the exact class on macOS and Linux).
    """

    GRACE = 5.0
    DRAIN = 5.0
    REAP = 0.5
    TICK = 0.02

    def __init__(self, cmd, grace=None, drain=None, **popen):
        self.grace = self.GRACE if grace is None else grace
        self.drain = self.DRAIN if drain is None else drain
        self.paused = False
        self.stragglers: list[tuple[int | None, str]] = []
        self.done = False
        self._job: int | None = None
        args = [str(c) for c in cmd]
        if sys.platform == 'win32':
            flags = (
                popen.pop('creationflags', 0)
                | getattr(subprocess, 'CREATE_NEW_PROCESS_GROUP', 0)
                | getattr(subprocess, 'CREATE_NO_WINDOW', 0)
            )
            self.p = subprocess.Popen(args, creationflags=flags, **popen)
            if _k32 is not None:
                job = _k32.CreateJobObjectW(None, None)
                if job:
                    proc_handle = int(getattr(self.p, '_handle', 0) or 0)
                    if proc_handle and _k32.AssignProcessToJobObject(job, proc_handle):
                        self._job = job
                    else:
                        _k32.CloseHandle(job)
        else:
            self.p = subprocess.Popen(args, start_new_session=True, **popen)
        self.pgid = self.p.pid

    def __enter__(self):
        return self

    def __exit__(self, kind, exc, tb):
        try:
            if kind is not None:
                self.stop()
            elif not self.done:
                self.finish()
        finally:
            if self.p.stdout:
                try:
                    self.p.stdout.close()
                except OSError:
                    pass
            self._close_job()
        return False

    def _close_job(self) -> None:
        if self._job is not None and _k32 is not None:
            _k32.CloseHandle(self._job)
            self._job = None

    def pause(self) -> None:
        self.paused = True

    def resume(self) -> None:
        self.paused = False

    def _has_live_members(self) -> bool:
        self.p.poll()
        if self._job is not None and _k32 is not None:
            info = _JobAccountingInfo()
            if _k32.QueryInformationJobObject(self._job, 1, ctypes.byref(info), ctypes.sizeof(info), None):
                return info.ActiveProcesses > 0
        if sys.platform != 'win32':
            try:
                os.killpg(self.pgid, 0)
                return True
            except ProcessLookupError:
                return False
            except PermissionError:
                return self.p.returncode is None
        return self.p.returncode is None

    def _gone(self, secs: float) -> bool:
        end = time.monotonic() + secs
        while True:
            if not self._has_live_members():
                return True
            if time.monotonic() >= end:
                return False
            time.sleep(self.TICK)

    def stop(self, sig=None) -> None:
        self.done = True
        self.resume()
        if self._job is not None and _k32 is not None:
            _k32.TerminateJobObject(self._job, 1)
        elif sys.platform == 'win32':
            try:
                subprocess.run(
                    ['taskkill', '/T', '/F', '/PID', str(self.pgid)],
                    capture_output=True, timeout=10, **tc.no_window(),
                )
            except (OSError, subprocess.SubprocessError):
                pass
        else:
            try:
                os.killpg(self.pgid, signal.SIGKILL)
            except (ProcessLookupError, PermissionError, OSError):
                pass
        if self.p.poll() is None:
            try:
                self.p.kill()
            except OSError:
                pass
        self.p.wait()
        self._gone(self.REAP)

    def finish(self) -> int:
        self.p.wait()
        self.done = True
        if not self._gone(self.drain):
            if not self.stragglers:
                self.stragglers.append((None, 'a background process'))
            self.stop()
        return self.p.returncode

    def lines(self):
        out = self.p.stdout
        assert out is not None, 'lines() reads a group started with stdout=PIPE'
        q: queue.Queue[bytes | None] = queue.Queue()
        read_chunk = getattr(out, 'read1', None)

        def _reader() -> None:
            try:
                while True:
                    data = read_chunk(65536) if read_chunk is not None else os.read(out.fileno(), 65536)
                    if not data:
                        break
                    q.put(data)
            except (OSError, ValueError):
                pass
            finally:
                q.put(None)

        threading.Thread(target=_reader, daemon=True).start()
        dec = io.IncrementalNewlineDecoder(
            codecs.getincrementaldecoder('utf-8')(errors='replace'),
            translate=True,
        )
        buf = ''
        end: float | None = None
        eof = False
        while not eof:
            wait = 0.05 if end is None else max(0.0, min(0.05, end - time.monotonic()))
            try:
                item = q.get(timeout=wait)
                if item is None:
                    eof = True
                    break
                buf += dec.decode(item)
                *done_lines, buf = buf.split('\n')
                for line in done_lines:
                    yield line + '\n'
                continue
            except queue.Empty:
                pass
            if end is None and self.p.poll() is not None:
                end = time.monotonic() + self.drain
            if end is not None and time.monotonic() >= end:
                while True:
                    try:
                        item = q.get_nowait()
                    except queue.Empty:
                        break
                    if item is None:
                        eof = True
                        break
                    buf += dec.decode(item)
                    *done_lines, buf = buf.split('\n')
                    for line in done_lines:
                        yield line + '\n'
                if not eof:
                    self.stragglers.append((None, 'a background process holding its output'))
                    self.stop()
                break
        buf += dec.decode(b'', final=True)
        if buf:
            yield buf


def _option_value(argv: list[str], name: str) -> str | None:
    for i, a in enumerate(argv):
        if a == name and i + 1 < len(argv):
            return argv[i + 1]
        if a.startswith(name + '='):
            return a.split('=', 1)[1]
    return None


def check_cli(argv: list[str]) -> None:
    """Refuse Mac-only options before any work starts, and say what to do instead."""
    for opt in REFUSED_OPTIONS:
        if opt in argv or any(a.startswith(opt + '=') for a in argv):
            if opt == '--platform':
                val = _option_value(argv, '--platform')
                if val in (None, 'ios'):
                    continue
                raise SystemExit(f'nspb: --platform {val} needs macOS with Xcode: {REFUSED_OPTIONS[opt]}')
            raise SystemExit(f'nspb: {opt} {REFUSED_OPTIONS[opt]}')


def patch(mod: ModuleType, repo: Path, *, j: int | None = None) -> None:
    """Replace the upstream functions that assume a Mac."""
    BuildError = mod.BuildError
    say = mod.say

    # The upstream `run()` is captured once, so `run_ipa` below can call it after replacing the
    # name. Capturing only the first time matters: a second `patch()` call (a re-patch, or a
    # test) would otherwise wrap `run_ipa` in itself and recurse until the stack dies.
    global _UPSTREAM_RUN
    if _UPSTREAM_RUN is None:
        _UPSTREAM_RUN = mod.run

    os.environ.setdefault('DMSH_PROCS', '0')
    if hasattr(mod, 'proc_group'):
        mod.proc_group.Group = _WinProcGroup
    if hasattr(mod, 'rfs') and hasattr(mod.rfs, '_PathOps'):
        _orig_abspath = os.path.abspath
        _orig_dirname = os.path.dirname

        def _posix_abspath(path):
            res = _orig_abspath(path)
            return res.replace('\\', '/') if isinstance(res, str) else res.replace(b'\\', b'/')

        def _posix_dirname(path):
            res = _orig_dirname(path)
            return res.replace('\\', '/') if isinstance(res, str) else res.replace(b'\\', b'/')

        mod.rfs._PathOps.abspath = staticmethod(_posix_abspath)
        mod.rfs._PathOps.dirname = staticmethod(_posix_dirname)

    # ---------------------------------------------------------------- prereqs
    def check_prereqs(env, xlate, mac=False, *a, **kw):
        if mac:
            raise BuildError('the Mac platforms need a Mac: only iOS builds run on Windows')
        bad = [p for p in tc.check_all(deep=True) if p.required and not p.ok]
        if bad:
            lines = [f'{p.name}: {p.state}'
                     + (f' ({p.detail})' if p.detail else '')
                     + (f' — get it: {p.hint}' if p.hint else '')
                     for p in bad]
            raise BuildError('missing on this PC:\n  ' + '\n  '.join(lines)
                             + '\n(the Dependencies panel in the app lists and fixes these)')
        if not Path(xlate).parent.is_dir():
            raise BuildError(f'the shader translator is missing from the repository: {xlate}')
    mod.check_prereqs = check_prereqs

    # ---------------------------------------------------------------- nx_extract
    def _nx_extract_source_sha(repo_p: Path) -> str:
        proj = repo_p / 'dm/tools/nx_extract'
        if hasattr(mod, 'nx_extract_source_sha') and (proj / 'Program.cs').is_file() and (proj / 'nx_extract.csproj').is_file():
            return mod.nx_extract_source_sha(repo_p)
        import hashlib
        h = hashlib.sha256()
        if proj.is_dir():
            for f in sorted([*proj.glob('*.cs'), *proj.glob('*.csproj')], key=lambda p: p.name):
                h.update(f.name.encode('utf-8') + b'\0' + f.read_bytes() + b'\0')
        return h.hexdigest()[:16]

    def _verify_nx_extract(exe: Path, want: str, env) -> None:
        if not want:
            return
        try:
            r = subprocess.run([str(exe), '--source-sha'], capture_output=True, text=True,
                               env=env if env is not None else os.environ, timeout=60,
                               encoding='utf-8', errors='replace', **tc.no_window())
        except OSError as e:
            raise BuildError(f'nx_extract failed to start ({exe}): {e}') from e
        got = (r.stdout or '').strip()
        if r.returncode or not got:
            raise BuildError(f'nx_extract does not run ({exe}, exit {r.returncode}): '
                             f'{(r.stderr or r.stdout or "").strip()}')
        if got != want:
            raise BuildError(f'nx_extract was not built from the in-repo source '
                             f'(embedded {got} / in repo {want})')

    def _dotnet_build_env(env):
        base = dict(env if env is not None else os.environ)
        # Prevent MSBuild/VBCSCompiler background server nodes from outliving `dotnet.exe`
        # and tripping the 5 s process-group straggler watchdog, and keep build output UTF-8 safe
        # on non-English Windows code pages (issue #2017).
        base['MSBUILDDISABLENODEREUSE'] = '1'
        base['DOTNET_CLI_UI_LANGUAGE'] = 'en'
        base.setdefault('DOTNET_CLI_TELEMETRY_OPTOUT', '1')
        return base

    def build_nx_extract(repo_: Path, work: Path, logs: Path, env, *a, **kw):
        """Use the executable shipped with this engine, or build it for a source checkout."""
        repo_p = Path(repo_)
        proj = repo_p / 'dm/tools/nx_extract'
        has_src = (proj / 'Program.cs').is_file() and (proj / 'nx_extract.csproj').is_file()
        want = _nx_extract_source_sha(repo_p) if has_src else ''
        bundled = repo_p / 'dm/tools/nx_extract_bin/nx_extract.exe'
        if bundled.is_file():
            _verify_nx_extract(bundled, want, env)
            return bundled

        import tempfile
        nx = Path(work) / 'tools/nx_extract/nx_extract'
        nx_exe = nx.parent / 'nx_extract.exe'
        if nx_exe.is_file():
            try:
                _verify_nx_extract(nx_exe, want, env)
                return nx
            except BuildError:
                mod.rmtree(nx.parent)

        # An absolute path: `dotnet` by name relies on PATH, and a toolchain this app downloaded
        # lives in its own folder (the shim's PATH has it, but not every caller goes through it).
        dn = tc.dotnet_dir()
        dotnet = str(dn / 'dotnet.exe') if dn else 'dotnet'
        with tempfile.TemporaryDirectory(prefix='nx_extract_') as td, \
                tempfile.TemporaryDirectory(prefix='nx_extract_art_') as art:
            mod.run([dotnet, 'build', proj, '-c', 'Release',
                     '-p:PublishAot=false', '-nodeReuse:false', '-p:UseSharedCompilation=false',
                     *tc.csc_tool_args(), '--artifacts-path', art,
                     '-o', td, '-v', 'quiet', '-nologo'],
                    Path(logs) / 'nx_extract_build.log', env=_dotnet_build_env(env))
            exe = Path(td) / 'nx_extract.exe'
            if not exe.exists():
                raise BuildError(f'nx_extract built without nx_extract.exe (see '
                                 f'{Path(logs) / "nx_extract_build.log"})')
            mod.rmtree(nx.parent)
            try:
                shutil.copytree(td, nx.parent)
            except BaseException:
                mod.rmtree(nx.parent)
                raise
        _verify_nx_extract(nx_exe, want, env)
        return nx

    def find_nx_extract(repo_: Path, env=None, *a, **kw):
        """Return the Windows extractor executable: bundled in dm/tools/nx_extract_bin/, or built into tools_dir()."""
        repo_p = Path(repo_)
        proj = repo_p / 'dm/tools/nx_extract'
        has_src = (proj / 'Program.cs').is_file() and (proj / 'nx_extract.csproj').is_file()
        want = _nx_extract_source_sha(repo_p) if has_src else ''
        bundled = repo_p / 'dm/tools/nx_extract_bin/nx_extract.exe'
        if bundled.is_file():
            _verify_nx_extract(bundled, want, env)
            return bundled
        sha = want or _nx_extract_source_sha(repo_p)
        cache_dir = tc.tools_dir() / f'nx_extract-{sha}'
        cached = cache_dir / 'nx_extract.exe'
        if cached.is_file():
            _verify_nx_extract(cached, want, env)
            return cached
        import tempfile
        dn = tc.dotnet_dir()
        dotnet = str(dn / 'dotnet.exe') if dn else 'dotnet'
        log = tc.tools_dir() / 'nx_extract_build.log'
        log.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(prefix='nx_extract_') as td, \
                tempfile.TemporaryDirectory(prefix='nx_extract_art_') as art:
            mod.run([dotnet, 'build', proj, '-c', 'Release', '-p:PublishAot=false',
                     '-nodeReuse:false', '-p:UseSharedCompilation=false',
                     *tc.csc_tool_args(), '--artifacts-path', art, '-o', td, '-v', 'quiet',
                     '-nologo'],
                    log, env=_dotnet_build_env(env))
            exe = Path(td) / 'nx_extract.exe'
            if not exe.exists():
                raise BuildError(f'nx_extract built without nx_extract.exe (see {log})')
            mod.rmtree(cache_dir)
            try:
                shutil.copytree(td, cache_dir)
            except BaseException:
                mod.rmtree(cache_dir)
                raise
        _verify_nx_extract(cached, want, env)
        return cached

    mod.build_nx_extract = build_nx_extract
    mod.find_nx_extract = find_nx_extract

    # ---------------------------------------------------------------- arm32_xlate
    def ensure_arm32_xlate(repo_: Path, dst_dir: Path, logs: Path, *a, **kw):
        """Return bundled `arm32_xlate.exe`, or compile it into `dst_dir/arm32_xlate.exe` on Windows."""
        repo_p = Path(repo_)
        bundled = repo_p / 'dm' / 'tools' / 'arm32_xlate_bin' / 'arm32_xlate.exe'
        if bundled.is_file():
            return bundled
        dst_p = Path(dst_dir)
        src = repo_p / 'dm' / 'tools' / 'arm32_xlate.c'
        hdr = repo_p / 'dm' / 'host' / 'arm32.h'
        exe = dst_p / 'arm32_xlate.exe'
        kf = dst_p / 'arm32_xlate.key'
        key = mod.fingerprint(('files', [src, hdr]))
        if exe.is_file() and mod.reused(kf, key) is not None:
            return exe
        clang = tc.llvm_tool('clang')
        if not clang:
            raise BuildError(
                'arm32_xlate.exe is missing from the engine and clang.exe was not found '
                '(install LLVM-MinGW in Dependencies)'
            )
        dst_p.mkdir(parents=True, exist_ok=True)
        log_path = Path(logs) / 'build_arm32_xlate.log'
        tmp = dst_p / f'arm32_xlate.partial.{os.getpid()}.exe'
        try:
            try:
                mod.run(
                    [str(clang), '-O2', '-Wall', '-Wextra', '-Wno-unused-function',
                     f'-I{repo_p / "dm" / "host"}', str(src), '-o', str(tmp)],
                    log_path,
                )
            except BuildError as e:
                raise BuildError(
                    f'failed to compile arm32_xlate.exe from source (see {log_path}): {e}\n'
                    'Install LLVM-MinGW in Dependencies, or use a release archive that bundles arm32_xlate.exe.'
                ) from e
            tmp.replace(exe)
        except BaseException:
            tmp.unlink(missing_ok=True)
            raise
        kf.write_text(f'{key}\n', encoding='utf-8')
        return exe

    if hasattr(mod, 'ensure_arm32_xlate'):
        mod.ensure_arm32_xlate = ensure_arm32_xlate

    # ---------------------------------------------------------------- APFS clones
    mod.can_clone = lambda *a, **kw: False
    if hasattr(mod, 'pack_dump'):
        mod.pack_dump.clone = shutil.copy2
    mod.apple_silicon = lambda *a, **kw: True     # only the heap estimate below asks
    mod.ALLOW_OTHER_METAL = True                  # Windows Metal Tools version differs from Xcode's

    # ---------------------------------------------------------------- the Mac host
    _in_oodle_host_lookup = False

    def build_mac_host(repo_, out, env, logs, g, *a, **kw):
        if _in_oodle_host_lookup:
            return Path(__file__).resolve().parent / 'oodle_emu.py'
        raise BuildError(
            'this step boots the game\'s own arm64 code in a Mac host, which no Windows PC can '
            'run. It is needed only for a game whose shaders appear at run time (GLSLC / Vulkan / '
            'GL capture), an Unreal or Oodle-packed game, or a heap check. Games whose shaders '
            'are in the RomFS (Mario Wonder, Odyssey, Mario Kart 8 Deluxe, the Zelda games, …) '
            'do not need it.')
    mod.build_mac_host = build_mac_host
    if hasattr(mod, 'UE_DECODE_SECS') and isinstance(mod.UE_DECODE_SECS, (int, float)):
        mod.UE_DECODE_SECS = max(int(mod.UE_DECODE_SECS) * 3, 900)

    if not hasattr(mod, '_nspb_orig_decode_ue_shaders') and hasattr(mod, 'decode_ue_shaders'):
        mod._nspb_orig_decode_ue_shaders = mod.decode_ue_shaders

    if hasattr(mod, '_nspb_orig_decode_ue_shaders'):
        _orig_decode_ue_shaders = mod._nspb_orig_decode_ue_shaders

        def decode_ue_shaders(repo_, dirs, pkg_ver, patched, work, env, logs, g, *a, **kw):
            nonlocal _in_oodle_host_lookup
            prev = _in_oodle_host_lookup
            _in_oodle_host_lookup = True
            try:
                return _orig_decode_ue_shaders(
                    repo_, dirs, pkg_ver, patched, work, env, logs, g, *a, **kw
                )
            finally:
                _in_oodle_host_lookup = prev

        mod.decode_ue_shaders = decode_ue_shaders

    def heap_check(repo_, d, patched, work, env, logs, g, *a, **kw):
        """The heap check without the Mac host.

        Upstream boots the game for a few seconds to read its heap request. Without that, a game
        with virtual address memory (an NPDM system resource) whose `nninitStartup` hands
        `pool - used` to StandardAllocator gets a 2 GB pool: the size that was measured to work
        with Unity titles, and small enough to leave the alias region room for the game's own
        allocations. The profile is stamped the same way upstream stamps it, so later builds
        keep the result instead of estimating again.
        """
        mod.PROG.stage('heap estimate (no Mac host)')
        sig = {}
        try:
            pool = int(g.get('app_pool', '0') or '0', 0)
            sysres = int(g.get('sys_resource', '0') or '0', 0)
        except ValueError:
            pool = sysres = 0
        if sysres and pool > 0x80000000:
            sig['app_pool'] = ('0x80000000',
                               'virtual address memory and no heap check on Windows: a 2 GB '
                               'pool, so StandardAllocator\'s region leaves the alias region '
                               'room for the game\'s own allocations')
        for k, (v, why) in sig.items():
            say(f'heap estimate: {k} {v}: {why}')
        if sig:
            g = mod.set_keys(g, sig, 'Heap estimate on Windows (no Mac host)')
        p = Path(g.dir) / 'game.tsv'
        p.write_text(p.read_text(encoding='utf-8')
                     + f'\n# heap check: {time.strftime("%Y-%m-%d")}, estimated on Windows '
                       'without booting the game'
                     + (f'; set {", ".join(sig)}' if sig else '') + '\n', encoding='utf-8')
        mod.PROG.end('set ' + ', '.join(sig) if sig else 'guessed keys kept')
        return type(g)(g.dir)
    mod.heap_check = heap_check

    def region_skip(repo_, d, patched, work, env, logs, g, *a, **kw):
        """The address-region check without the Mac host.

        Upstream boots the game in the Mac host to report where its address regions reach against
        the profile's alias region. Skipped on Windows and stamped with the rewrite ID so later
        builds do not ask again.
        """
        mod.PROG.stage('address regions (no Mac host)')
        say('no address region check: it boots the game in the Mac host, which needs a Mac; '
            'the profile keeps its address-region keys')
        p = Path(g.dir) / 'game.tsv'
        old = [ln for ln in p.read_text(encoding='utf-8').rstrip('\n').split('\n')
               if not ln.startswith('# address regions: ')]
        rid = mod.rewrite_id(patched) if hasattr(mod, 'rewrite_id') else 'windows'
        p.write_text('\n'.join(old).rstrip('\n')
                     + f'\n\n# address regions: {time.strftime("%Y-%m-%d")}, '
                       f'not checked (no Mac host on this PC) (rewrite {rid})\n',
                     encoding='utf-8')
        mod.PROG.end('skipped: needs the Mac host')
        return type(g)(g.dir)
    mod.region_check = region_skip

    # ---------------------------------------------------------------- derived romfs_marker & auto SDK cuts
    if not hasattr(mod, '_nspb_orig_derive_profile') and hasattr(mod, 'derive_profile'):
        mod._nspb_orig_derive_profile = mod.derive_profile

    if hasattr(mod, '_nspb_orig_derive_profile'):
        _orig_derive = mod._nspb_orig_derive_profile

        def derive_profile(g, pdir, ver, d, mods, *rest, **kw):
            disp = _orig_derive(g, pdir, ver, d, mods, *rest, **kw)
            tsv = Path(pdir) / 'game.tsv'
            lines = tsv.read_text(encoding='utf-8').splitlines()
            old = next((ln.split('\t', 1)[1] for ln in lines if ln.startswith('romfs_marker\t')), None)
            romfs = mod.rfs.source(d)
            if old and not (romfs / old).exists():
                files = [p for p in romfs.rglob('*') if p.is_file()]
                new = ('main.lua' if (romfs / 'main.lua').exists()
                       else os.path.relpath(max(files, key=lambda p: p.stat().st_size),
                                            romfs).replace('\\', '/') if files else None)
                if new:
                    tsv.write_text(
                        '\n'.join(f'romfs_marker\t{new}' if ln.startswith('romfs_marker\t') else ln
                                  for ln in lines) + '\n',
                        encoding='utf-8')
                    say(f'romfs_marker: {old} is not in {ver}\'s RomFS; the derived profile uses {new}')
            return disp
        mod.derive_profile = derive_profile

    if not hasattr(mod, '_nspb_orig_rewrite') and hasattr(mod, 'rewrite'):
        mod._nspb_orig_rewrite = mod.rewrite
        mod._nspb_orig_patch_files = mod.patch_files

    if hasattr(mod, '_nspb_orig_rewrite'):
        _orig_rewrite = mod._nspb_orig_rewrite
        _orig_patch_files = mod._nspb_orig_patch_files

        def rewrite(py_, repo_, exe_dir, out, env, logs, g, provisional=False, *a, **kw):
            import json
            from . import sdk_auto_cuts
            sdk_nso = Path(exe_dir) / 'sdk'
            jf = Path(out).with_name(Path(out).name + '.auto_sdk_cuts.json')
            if jf.exists():
                jf.unlink()
            try:
                sysres = int(g.get('sys_resource', '0') or '0', 0)
            except ValueError:
                sysres = 0
            if sdk_nso.is_file() and sysres:
                tools_dir = str(Path(repo_) / 'dm' / 'tools')
                if tools_dir not in sys.path:
                    sys.path.insert(0, tools_dir)
                try:
                    import importlib
                    registered = importlib.import_module('sdk_patches').CUTS
                    bid = mod.build_id(sdk_nso)
                    if bid not in registered:
                        _, cuts = sdk_auto_cuts.for_nso(sdk_nso, log=say, repo=repo_)
                        if cuts:
                            jf.parent.mkdir(parents=True, exist_ok=True)
                            jf.write_text(json.dumps({bid: [list(c) for c in cuts]}, indent=1),
                                          encoding='utf-8')
                            say(f'sdk {bid[:12]} is not in dm/tools/sdk_patches.py: '
                                f'{len(cuts)} address-region cut(s) found in its code')
                except Exception:
                    pass
            if jf.exists():
                os.environ['NSPB_AUTO_SDK_CUTS'] = env['NSPB_AUTO_SDK_CUTS'] = str(jf)
            else:
                os.environ.pop('NSPB_AUTO_SDK_CUTS', None)
                env.pop('NSPB_AUTO_SDK_CUTS', None)
            return _orig_rewrite(py_, repo_, exe_dir, out, env, logs, g, provisional, *a, **kw)

        def patch_files(repo_, exe_dir, mods, game_id=None, *a, **kw):
            f = _orig_patch_files(repo_, exe_dir, mods, game_id, *a, **kw)
            j = os.environ.get('NSPB_AUTO_SDK_CUTS')
            return f + ([Path(j)] if j and Path(j).exists() else [])

        mod.rewrite = rewrite
        mod.patch_files = patch_files

    # ---------------------------------------------------------------- the shader cache key
    def toolchain_probe(repo_=None, env=None, *a, **kw):
        """What the shader-stage cache keys record as "the compilers".

        Upstream records `xcodebuild -version` and fingerprints the SPIRV-Cross
        executable returned by `spirv_cross(repo, env)`. Here the Metal compiler's
        own version is what actually changes the output, so it is recorded instead;
        a Metal Tools upgrade then invalidates the cache, which is the behaviour
        we want. The SPIRV-Cross entry uses the upstream resolver as well, so the
        cache follows `SPIRV_CROSS` (an explicit path or an executable on PATH),
        not whichever `spirv-cross` happens to be found by a separate lookup.
        """
        xc = [sys.executable, str(Path(__file__).resolve().parent / 'xcrun_shim.py')]
        probes = [('cmd', [*xc, '-sdk', 'iphoneos', 'metal', '--version'])]
        if os.environ.get('NSPB_MAC_METAL'):
            probes.append(('cmd', [*xc, '-sdk', 'macosx', 'metal', '--version']))
        if repo_ is None:
            repo_ = Path(__file__).resolve().parents[3]
        probes.append(('files', [mod.spirv_cross(repo_, env)]))
        return tuple(probes)
    mod.toolchain = toolchain_probe

    # ---------------------------------------------------------------- run-time capture
    def _refuse_capture(what: str):
        def fn(*a, **k):
            raise BuildError(
                f'{what} compiles its shaders at run time, and upstream captures them by '
                'booting the game in the Mac host — which needs a Mac, or a Mac virtual '
                'machine on this PC. The game\'s files are extracted, so a Mac can finish the '
                'build from the same work folder (its shader/ and extract/ are reused).')
        return fn
    def capture_glslc(repo_=None, dirs=None, pkg_ver=None, patched=None, work=None,
                      env=None, logs=None, g=None, *a, **kw):
        """Reuse existing `glslc_capture` folders or compile embedded GLSL shaders offline."""
        if isinstance(dirs, dict) and dirs and hasattr(mod, 'glslc_done'):
            want = (
                mod.glslc_wanted(g)
                if (g is not None and hasattr(mod, 'glslc_wanted'))
                else None
            )
            todo = [
                v for v, d in dirs.items()
                if not (
                    mod.glslc_done(Path(d) / 'glslc_capture') >= want
                    if want
                    else mod.glslc_done(Path(d) / 'glslc_capture')
                )
            ]
            if not todo:
                mod.PROG.stage('GLSLC capture')
                say(
                    'reusing the captured run-time shaders: '
                    + ', '.join(str(Path(d) / 'glslc_capture') for d in dirs.values())
                )
                mod.PROG.end('reused')
                return None

            from . import glslc_emu
            mod.PROG.stage('GLSLC capture')
            t0 = time.time()
            all_ok = True
            total_got = 0
            for ver in todo:
                d_path = Path(dirs[ver])
                cap = d_path / 'glslc_capture.partial'
                mod.rmtree(cap)
                nro_cands: list[Path] = []
                if patched is not None:
                    p_path = Path(patched)
                    nro_cands.append(
                        p_path.with_name('nro_' + p_path.name.removeprefix('patched_'))
                    )
                if work is not None:
                    nro_cands.append(Path(work) / f'nro_{ver}')
                mod.PROG.set(
                    step='compiling run-time shaders offline',
                    done=0,
                    total=len(want) if want else None,
                    unit='shaders',
                )
                say(f'compiling run-time GLSLC shaders offline → {d_path / "glslc_capture"}')
                try:
                    glslc_emu.compile_for_version(
                        d_path,
                        cap,
                        nro_dirs=nro_cands,
                        wanted=want,
                        say=say,
                        progress=lambda n: mod.PROG.set(done=n),
                    )
                except Exception as exc:
                    say(f'offline GLSLC compilation failed ({exc})')
                    mod.rmtree(cap)
                    all_ok = False
                    break
                got = mod.glslc_done(cap)
                if want and got >= want or (not want and got):
                    mod.swap_in(cap, d_path / 'glslc_capture')
                    total_got += len(got)
                else:
                    if want:
                        say(f'offline GLSLC compilation incomplete: got {len(got & want)}/{len(want)} shader(s)')
                    mod.rmtree(cap)
                    all_ok = False
                    break
            if all_ok:
                dt = time.time() - t0
                end_msg = (
                    f'{total_got} shaders in {mod.hms(dt)}'
                    if hasattr(mod, 'hms')
                    else f'{total_got} shaders'
                )
                mod.PROG.end(end_msg)
                return None
            mod.PROG.end(ok=False)

        return _refuse_capture('this game')(
            repo_, dirs, pkg_ver, patched, work, env, logs, g, *a, **kw
        )

    mod.capture_glslc = capture_glslc

    def capture_shaders(repo_=None, d=None, patched=None, work=None, env=None,
                        logs=None, g=None, api='gl', *a, **kw):
        """Reuse existing `gl_capture`/`vk_capture` or reconstruct LÖVE / GameMaker GL shaders offline."""
        if d is not None:
            d_path = Path(d)
            out = d_path / f'{api}_capture'
            want = (
                mod.capture_wanted(g, api)
                if (g is not None and hasattr(mod, 'capture_wanted'))
                else None
            )
            if want and hasattr(mod, 'capture_done') and mod.capture_done(out, api) >= want:
                c_name = (
                    mod.CAPTURES[api]['name']
                    if (hasattr(mod, 'CAPTURES') and api in mod.CAPTURES)
                    else ('Vulkan' if api == 'vk' else api.upper())
                )
                mod.PROG.stage(f'{c_name} shader capture')
                say(f'reusing the captured run-time shaders: {out}')
                mod.PROG.end('reused')
                return out
            if api == 'gl':
                main_nso = d_path / 'ExeFS' / 'main'
                if main_nso.is_file():
                    from . import gm_shaders, love_shaders
                    part = d_path / 'gl_capture.partial'
                    table = None
                    if g is not None and hasattr(mod, 'CAPTURES'):
                        try:
                            table = g.table(mod.CAPTURES['gl']['table'])
                        except Exception:
                            table = None
                    rom_src = (
                        mod.rfs.source(d_path)
                        if hasattr(mod, 'rfs')
                        else (d_path / 'RomFS')
                    )
                    for eng_label, sh_mod, err_cls in (
                        ('LÖVE', love_shaders, love_shaders.LoveShaderError),
                        ('GameMaker', gm_shaders, gm_shaders.GMShaderError),
                    ):
                        mod.rmtree(part)
                        try:
                            res = sh_mod.generate(
                                main_nso,
                                rom_src,
                                part,
                                table,
                                log=say,
                                repo=repo_,
                                require_table=True,
                            )
                        except (err_cls, ValueError) as e:
                            mod.rmtree(part)
                            raise BuildError(str(e)) from e
                        if res is not None:
                            mod.PROG.stage(f'GL shader reconstruction ({eng_label})')
                            if hasattr(mod, 'swap_in'):
                                mod.swap_in(part, out)
                            else:
                                mod.rmtree(out)
                                part.rename(out)
                            mod.PROG.end(f'{len(res[0])} shaders')
                            return out
                        mod.rmtree(part)
        return _refuse_capture('this game')(
            repo_, d, patched, work, env, logs, g, api, *a, **kw
        )

    mod.capture_shaders = capture_shaders

    def capture_jit(py_=None, repo_=None, d=None, patched=None, work=None,
                    env=None, logs=None, g=None, *a, **kw):
        """Reuse `jit/jit.img` or pack existing `jit_capture/` dumps via `jit_capture.py`."""
        if d is not None:
            d_path = Path(d)
            out = d_path / 'jit'
            if (out / 'jit.img').is_file():
                say(f'reusing the captured JIT image: {out / "jit.img"}')
                return out
            caps = d_path / 'jit_capture'
            if caps.is_dir():
                stamp_ok = True
                if patched is not None and g is not None and hasattr(mod, 'jit_stamp'):
                    sf = caps / 'stamp.json'
                    stamp_ok = (
                        sf.is_file()
                        and sf.read_text(encoding='utf-8', errors='replace') == mod.jit_stamp(patched, g)
                    )
                route = (
                    g.get('jit_route', '')
                    if (g is not None and hasattr(g, 'get'))
                    else ''
                )
                req = ('boot1', 'boot2') + (('route',) if route else ())
                if stamp_ok and all(any((caps / n).glob('*.jit')) for n in req):
                    mod.PROG.stage('JIT capture', step='image')
                    tmp = d_path / 'jit.partial'
                    mod.rmtree(tmp)
                    log_path = (Path(logs) / 'jit_capture.log') if logs is not None else None
                    dirs_arg = sorted(
                        str(x) for x in caps.iterdir()
                        if x.is_dir() and not x.name.endswith('.partial')
                    )
                    gid = getattr(g, 'id', '') if g is not None else ''
                    mod.run(
                        [py_ or sys.executable, Path(repo_) / 'dm/tools/jit_capture.py', '--profile', gid]
                        + dirs_arg
                        + [tmp],
                        log_path,
                        env=env,
                    )
                    if hasattr(mod, 'swap_in'):
                        mod.swap_in(tmp, out)
                    else:
                        mod.rmtree(out)
                        tmp.rename(out)
                    summary = 'reused captures'
                    if log_path is not None and log_path.is_file():
                        lines = log_path.read_text(encoding='utf-8', errors='replace').strip().splitlines()
                        if lines:
                            summary = lines[-1][:120]
                    mod.PROG.end(summary)
                    return out
        _refuse_capture('this game (nn::jit)')()

    mod.capture_jit = capture_jit

    def capture_nro(py_=None, repo_=None, exe_dir=None, out=None, nro_dir=None,
                    env=None, logs=None, g=None, provisional=False, *a, **kw):
        """Return `g` when no runtime NRO is missing, decode `nxboot` NROs offline, or refuse."""
        if nro_dir is not None:
            missing = Path(nro_dir) / 'missing.tsv'
            if not missing.is_file():
                return g
            want = dict(
                line.split('\t', 1)
                for line in missing.read_text(encoding='utf-8', errors='replace').splitlines()
                if line and '\t' in line
            )
            if not want:
                return g
            if exe_dir is not None and (Path(exe_dir) / 'main').is_file():
                from . import nro_emu
                if hasattr(mod.PROG, 'add'):
                    mod.PROG.add(2)
                mod.PROG.stage('NRO capture')
                mod.PROG.set(step='decoding runtime NRO offline')
                try:
                    captured = nro_emu.capture_missing_nros(exe_dir, nro_dir, say=say)
                except Exception as exc:
                    say(f'offline NRO decode failed ({exc})')
                    captured = []
                rem = (
                    [
                        ln
                        for ln in missing.read_text(encoding='utf-8', errors='replace').splitlines()
                        if ln and '\t' in ln
                    ]
                    if missing.is_file()
                    else []
                )
                if captured and not rem:
                    name, _sha, sz = captured[-1]
                    mod.PROG.end(f'{name}, {sz / 2**20:.1f} MB')
                    if hasattr(mod, 'rewrite') and out is not None:
                        return mod.rewrite(py_, repo_, exe_dir, out, env, logs, g, provisional)
                    return g
                mod.PROG.end(ok=False)
        _refuse_capture('this game (runtime NRO)')()

    mod.capture_nro = capture_nro

    # ---------------------------------------------------------------- Unreal inline & Oodle/LZ5 shaders
    pg = getattr(mod, 'pg', None)
    if pg is None:
        for sub in ('tools', 'games'):
            d = str(Path(repo) / 'dm' / sub)
            if d not in sys.path:
                sys.path.insert(0, d)
        try:
            import importlib
            pg = importlib.import_module('profile_guess')
            mod.pg = pg
        except Exception:
            pg = None

    def _norm_rom_key(path) -> str:
        return os.path.normcase(os.path.normpath(str(path)))

    if pg is not None:
        if not hasattr(pg, '_nspb_orig_build_sources') and hasattr(pg, 'build_sources'):
            pg._nspb_orig_build_sources = pg.build_sources
        if hasattr(pg, '_nspb_orig_build_sources'):
            _orig_build_sources = pg._nspb_orig_build_sources

            def build_sources(exefs, romfs, modules=('main',), *a, **kw):
                res = _orig_build_sources(exefs, romfs, modules, *a, **kw)
                if isinstance(res, dict) and 'oodle_packs' in res:
                    cache = getattr(mod, '_nspb_build_sources_oodle', None)
                    if not isinstance(cache, dict):
                        cache = {}
                        mod._nspb_build_sources_oodle = cache
                    val = bool(res['oodle_packs'][0])
                    cache[str(romfs)] = val
                    cache[_norm_rom_key(romfs)] = val
                return res

            pg.build_sources = build_sources

        if not hasattr(pg, '_nspb_orig_decoder_sources') and hasattr(pg, 'decoder_sources'):
            pg._nspb_orig_decoder_sources = pg.decoder_sources
        if hasattr(pg, '_nspb_orig_decoder_sources'):
            _orig_decoder_sources = pg._nspb_orig_decoder_sources

            def decoder_sources(roots, mains=(), *a, **kw):
                res = _orig_decoder_sources(roots, mains, *a, **kw)
                if isinstance(res, dict) and 'oodle_packs' in res:
                    cache = getattr(mod, '_nspb_build_sources_oodle', None)
                    if not isinstance(cache, dict):
                        cache = {}
                        mod._nspb_build_sources_oodle = cache
                    val = bool(res['oodle_packs'][0])
                    for r in (roots or ()):
                        cache[str(r)] = val
                        cache[_norm_rom_key(r)] = val
                return res

            pg.decoder_sources = decoder_sources

    def _rom_has_oodle_packs(pg_mod, romfs, main_path) -> bool:
        if pg_mod is None:
            return False
        # Prefer upstream `decoder_sources([romfs], mains=...)` when available: it handles both
        # RomFS folders and packed `RomFS.img` images (including Visual Concepts stores, idcl,
        # dcx, drp, sdf, and method-15 Oodle ZIPs) without re-parsing ExeFS imports.
        dec_fn = getattr(pg_mod, 'decoder_sources', None)
        if callable(dec_fn):
            try:
                mains_arg = [str(main_path)] if main_path is not None and Path(main_path).is_file() else []
                res = dec_fn([str(romfs)], mains=mains_arg)
                if isinstance(res, dict) and 'oodle_packs' in res:
                    return bool(res['oodle_packs'][0])
            except Exception:
                # Never silently drop an upstream-requested Oodle decoder on probe error.
                return True
        if main_path is None or not callable(getattr(pg_mod, 'build_sources', None)):
            return False
        mp = Path(main_path)
        if not mp.is_file():
            return False
        try:
            with open(mp, 'rb') as f:
                if f.read(4) != b'NSO0':
                    return False
            nso_fn = getattr(pg_mod, 'nso_files', None)
            mods = [p.name for p in nso_fn(mp.parent)] if callable(nso_fn) else [mp.name]
            res = pg_mod.build_sources(mp.parent, romfs, mods or [mp.name])
            if isinstance(res, dict) and 'oodle_packs' in res:
                return bool(res['oodle_packs'][0])
        except Exception:
            return True
        return False

    if not hasattr(mod, '_nspb_orig_split_shaders') and hasattr(mod, 'split_shaders'):
        mod._nspb_orig_split_shaders = mod.split_shaders

    if hasattr(mod, '_nspb_orig_split_shaders'):
        _orig_split_shaders = mod._nspb_orig_split_shaders

        def split_shaders(py_, repo_, roms, mains, pkg, env, logs, g,
                          provisional=False, oodle=None, *a, **kw):
            """Wire `oodle_emu.py` for Oodle/LZ5 games while keeping pure Zlib/LZ4 paks zero-overhead.

            When `oodle_packs` is empty across RomFS and DLC roots and the game's modules embed no
            Oodle or LZ5 decoder (e.g., OCTOPATH TRAVELER I or Yoshi's Crafted World), `oodle` is
            cleared to `None` so `shader_split.py` runs purely in Python with zero child-process
            overhead. When the game does have Oodle packs (including Visual Concepts ZIP / legacy
            LZNA) or an embedded Oodle/LZ5 decoder, `oodle` resolves `DM_OODLE_HOST` to `oodle_emu.py`.
            """
            if oodle is not None:
                cur_pg = getattr(mod, 'pg', None) or pg
                cache = getattr(mod, '_nspb_build_sources_oodle', None)
                recorded = cache if isinstance(cache, dict) else {}
                dlc_roms = kw.get('dlc_roms') if 'dlc_roms' in kw else (a[0] if a else ())
                pairs = [
                    (r, mains[i] if mains and i < len(mains) else None)
                    for i, r in enumerate(roms)
                ]
                for dr in (dlc_roms or ()):
                    pairs.append((dr, mains[0] if mains else None))
                has_oodle_packs = False
                for r, m in pairs:
                    key = str(r)
                    nkey = _norm_rom_key(r)
                    if key in recorded:
                        val = bool(recorded[key])
                    elif nkey in recorded:
                        val = bool(recorded[nkey])
                    else:
                        val = _rom_has_oodle_packs(cur_pg, r, m)
                    if val:
                        has_oodle_packs = True
                from . import oodle_emu
                if not has_oodle_packs and not oodle_emu.has_decoder(mains):
                    oodle = None
                    if env.get('DM_EXPERIMENTAL_BUILDER') == '1':
                        env = dict(env)
                        env.pop('DM_EXPERIMENTAL_BUILDER', None)
                else:
                    if oodle_emu.find_native_oodle_dll() is None:
                        cap = _oodle_worker_cap(env)
                        try:
                            cur_j = int(env.get('J') or cap)
                        except ValueError:
                            cur_j = cap
                        if cur_j > cap:
                            env = dict(env, J=str(cap))
                    _orig_oodle = oodle

                    def _win_oodle():
                        nonlocal _in_oodle_host_lookup
                        prev = _in_oodle_host_lookup
                        _in_oodle_host_lookup = True
                        try:
                            return _orig_oodle()
                        finally:
                            _in_oodle_host_lookup = prev

                    oodle = _win_oodle
            return _orig_split_shaders(py_, repo_, roms, mains, pkg, env, logs, g,
                                       provisional, oodle, *a, **kw)

        mod.split_shaders = split_shaders

    # Allow the Windows Oodle emulator during Trinity ROMFS overlay generation.
    if not hasattr(mod, '_nspb_orig_packed_romfs') and hasattr(mod, 'packed_romfs'):
        mod._nspb_orig_packed_romfs = mod.packed_romfs

    if hasattr(mod, '_nspb_orig_packed_romfs'):
        _orig_packed_romfs = mod._nspb_orig_packed_romfs

        def packed_romfs(*a, **kw):
            callback = kw.get('trinity_overlay')

            if callback is not None:
                def windows_trinity_overlay(*cb_a, **cb_kw):
                    nonlocal _in_oodle_host_lookup
                    previous = _in_oodle_host_lookup
                    _in_oodle_host_lookup = True

                    try:
                        return callback(*cb_a, **cb_kw)
                    finally:
                        _in_oodle_host_lookup = previous

                kw['trinity_overlay'] = windows_trinity_overlay

            return _orig_packed_romfs(*a, **kw)

        mod.packed_romfs = packed_romfs
  
    # ---------------------------------------------------------------- Windows shader diagnostics
    if not hasattr(mod, '_nspb_orig_build_shaders') and hasattr(mod, 'build_shaders'):
        mod._nspb_orig_build_shaders = mod.build_shaders

    if hasattr(mod, '_nspb_orig_build_shaders'):
        _orig_build_shaders = mod._nspb_orig_build_shaders

        def _has_spirv_cross(repo_p, env_d: dict | None) -> bool:
            env_d = env_d or {}
            for key in ('SPIRV_CROSS', 'NSPB_SPIRV_CROSS'):
                val = str(env_d.get(key) or '').strip()
                if val:
                    p = Path(val)
                    if p.is_file() or p.with_suffix('.exe').is_file():
                        return True
                    return bool(shutil.which(val, path=env_d.get('PATH')))
            if tc.find_exe('spirv-cross'):
                return True
            sc_dir = Path(repo_p) / 'dm' / 'gfx' / 'tools' / 'spirv_cross_bin'
            if (sc_dir / 'spirv-cross.exe').is_file() or (sc_dir / 'spirv-cross').is_file():
                return True
            return bool(shutil.which('spirv-cross', path=env_d.get('PATH')))

        def build_shaders(py, repo_, sh, xlate, env, logs, g, *a, **kw):
            mac = bool(kw.get('mac', a[1] if len(a) > 1 else False))
            chain = mod.chain_of(repo_) if hasattr(mod, 'chain_of') else ''
            has_key = bool(chain and (Path(sh) / 'ios' / f'b-{chain}.key').is_file())
            if not mac and not has_key and not _has_spirv_cross(repo_, env):
                raise BuildError(
                    'missing on this PC:\n'
                    '  spirv-cross: spirv-cross.exe is missing '
                    '(re-extract the Windows release archive or install Vulkan SDK)'
                )
            try:
                return _orig_build_shaders(py, repo_, sh, xlate, env, logs, g, *a, **kw)
            except BuildError as exc:
                msg = str(exc)
                if 'shader libraries in ' not in msg and 'did not finish a full build' not in msg:
                    raise
                why = ''
                log_file = (Path(logs) / 'dmsh_build.log') if logs is not None else None
                if log_file is not None and log_file.is_file():
                    why = diagnose_empty_shader_log(log_file.read_text(encoding='utf-8', errors='replace'))
                if not why and not mac and not _has_spirv_cross(repo_, env):
                    why = 'spirv-cross.exe is missing (re-extract the Windows release archive or install Vulkan SDK)'
                if not why:
                    if missing := tc.missing_vc_runtime_dlls():
                        why = (
                            f'missing {", ".join(missing)} — '
                            f'install Microsoft Visual C++ 2015-2022 Redistributable (x64) ({tc.VCREDIST_URL})'
                        )
                if why:
                    raise BuildError(f'{msg} — {why}') from exc
                raise

        mod.build_shaders = build_shaders

    # ---------------------------------------------------------------- Mac outputs
    def mac_app(*a, **k):
        raise BuildError('--platform mac-app packs a macOS app: it needs a Mac')
    mod.mac_app = mac_app

    def mac_run(*a, **k):
        raise BuildError('--platform mac is a development build for this Mac: it needs a Mac')
    mod.mac_run = mac_run

    # ---------------------------------------------------------------- the tool paths
    # TOOL_PATHS is a macOS list; on Windows it is replaced outright with the folders the shim
    # needs, so the upstream value must not survive (a macOS path on Windows is harmless but
    # confusing in logs, and `/opt/homebrew/bin` as a PATH entry is dead weight).
    extra = []
    if llvm := tc.llvm_dir():
        extra.append(str(llvm / 'bin'))
    for name in ('spirv-cross', 'zstd', 'glslangValidator'):
        if p := tc.find_exe(name):
            extra.append(str(p.parent))
    # The .NET root, wherever it actually is: `Program Files` is only one of the places
    # `dotnet_dir()` accepts, and the copy the app installs for itself is the one that matters on
    # a machine with no system SDK. Without this, `dotnet build` (called by name in
    # build_nx_extract) would not find it.
    if dn := tc.dotnet_dir():
        extra.append(str(dn))
    mod.TOOL_PATHS = extra

    # ---------------------------------------------------------------- the app build
    def run_ipa(cmd, log, *a, **kw):
        """Intercept the `bash dm/ios/tools/build_ipa.sh` call and run `build_app.py` instead.

        The signature forwards all positional and keyword arguments (`env`, `cwd`, `on_line`,
        `ok`, `fatal`, etc.) to upstream's `run()`, so the caller's logging, progress and error
        reporting are reused unchanged; only the command is swapped.
        """
        cmd = [str(c) for c in cmd]
        if (len(cmd) >= 2 and Path(cmd[0]).name in ('bash', 'sh')
                and cmd[1].replace('\\', '/').endswith('dm/ios/tools/build_ipa.sh')):
            if '--prepare-xcode' in cmd:
                raise BuildError('--prepare-xcode needs Xcode and xcodegen: drop it on Windows')
            cmd = [sys.executable, str(Path(__file__).resolve().parent / 'build_app.py'),
                   *cmd[2:]]
        res = _UPSTREAM_RUN(cmd, log, *a, **kw)
        if (len(cmd) >= 2 and cmd[1].replace('\\', '/').endswith('dm/gfx/tools/shader_split.py')
                and log is not None and Path(log).is_file()):
            text = Path(log).read_text(encoding='utf-8', errors='replace')
            if ('Oodle- or LZ5-compressed game files: set DM_OODLE_HOST' in text
                    or 'the game\'s decoder in the Mac host' in text):
                if len(cmd) >= 5 and Path(cmd[4]).parent.name.endswith('.partial'):
                    mod.rmtree(Path(cmd[4]).parent)
                raise BuildError(_format_oodle_split_error(text, log))
        return res

    mod.run = run_ipa


def _ensure_utf8_stdio() -> None:
    """Reconfigure stdout and stderr to UTF-8 with replacement on non-UTF-8 consoles."""
    for stream in (sys.stdout, sys.stderr):
        reconf = getattr(stream, 'reconfigure', None)
        if callable(reconf):
            try:
                reconf(encoding='utf-8', errors='replace')
            except Exception:
                pass


def main(argv: list[str] | None = None) -> int:
    """Entry point: check the CLI, build the environment, patch, and run upstream."""
    _ensure_utf8_stdio()
    argv = list(sys.argv[1:] if argv is None else argv)
    check_cli(argv)
    repo = repo_dir()
    if __package__:
        from .. import engine
    else:                                       # pragma: no cover - script mode
        from nspb_qt import engine
    engine.prune_stale_bundled_engine_files(repo)
    if os.name != 'nt' and not os.environ.get('NSPB_ALLOW_NON_WINDOWS'):
        raise SystemExit('nspb_qt.win.driver runs the Windows build; on macOS use '
                         'scripts/build_ipa_from_nsp.py')

    from . import shim
    env = shim.build_env(python_exe=sys.executable)
    owned_spool: str | None = None
    if not env.get('NSPB_SPOOL_DIR', '').strip():
        owned_spool = big_result.create_spool_dir(env=env)
        env['NSPB_SPOOL_DIR'] = owned_spool
    try:
        os.environ.clear()
        os.environ.update(env)
        sdir = str(shim.shim_dir())
        if sdir not in sys.path:
            sys.path.insert(0, sdir)
        if 'sitecustomize' not in sys.modules:
            try:
                import sitecustomize  # noqa: F401
            except Exception:
                pass

        mod = load_upstream(repo)
        patch(mod, repo)
        sys.argv[0] = str(repo / 'scripts' / 'build_ipa_from_nsp.py')
        return mod.cli(argv)
    finally:
        if owned_spool:
            ag.safe_rmtree(owned_spool, ignore_errors=True)


if __name__ == '__main__':
    raise SystemExit(main())
