"""Windows toolchain discovery for the iOS cross build.

Every Apple tool the upstream pipeline calls has a Windows stand-in; this module finds them,
checks that they are the version we pinned, and proves they actually work by compiling
something and reading the Mach-O magic back. Nothing here trusts a path simply because it
exists: `probe_*` functions run the tool and inspect its output.

Search order for every component is the same three levels, so a user can always fix a bad
auto-detection without editing code:

1. an environment variable (`NSPB_LLVM_DIR`, `NSPB_IOS_SDK`, `NSPB_METAL_DIR`, ...)
2. `toolchain.json` inside the app's data folder (`%LOCALAPPDATA%\\NS Port Builder\\`)
3. well-known install locations

The pinned versions below are the ones the Windows port was validated against. A different
version is accepted (toolchains move fast) but reported as `warn`, never silently: `check_all`
turns a mismatch into a message that names the pinned number.
"""
from __future__ import annotations

import glob
import hashlib
import json
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile
from dataclasses import dataclass, field
from pathlib import Path

# The package constants are duplicated rather than imported: `shim.py` loads this module from a
# generated `sitecustomize.py`, where there is no package context, and a relative import would
# fail there. `tests/test_win.py` asserts the two copies stay equal.
IOS_DEPLOYMENT = '26.0'
ENV_TOOLCHAIN = 'NSPB_TOOLCHAIN_JSON'
ENV_LLVM = 'NSPB_LLVM_DIR'
ENV_SDK = 'NSPB_IOS_SDK'
ENV_METAL = 'NSPB_METAL_DIR'
ENV_SYSTEM32 = 'NSPB_SYSTEM32_DIR'

VCREDIST_DLLS = ('vcruntime140.dll', 'vcruntime140_1.dll', 'msvcp140.dll')
VCREDIST_URL = 'https://aka.ms/vs/17/release/vc_redist.x64.exe'

# ---------------------------------------------------------------- pinned versions

#: LLVM-MinGW release the port was validated with (LLVM 23.1.4). x86-64 only: Windows-on-ARM
#: devices are rare enough that a second 186 MB download (and the packaging that goes with it)
#: is not worth carrying. The target is iOS arm64 either way — this is the host architecture.
LLVM_MINGW_VERSION = '20261020'
LLVM_MINGW_LLVM = '23.1.4'
LLVM_MINGW_ASSETS = {
    'AMD64': {
        'name': f'llvm-mingw-{LLVM_MINGW_VERSION}-ucrt-x86_64.zip',
        'sha256': 'fd5462b7f5d93b2ff981fcd3f9c7e427e47f3203c64ea91c27bcc444eebd74cd',
        'size': 190612575,
    },
}
LLVM_MINGW_RELEASE_URL = ('https://github.com/mstorsjo/llvm-mingw/releases/download/'
                          + LLVM_MINGW_VERSION)

#: PortableGit, for a machine with no git at all. This is not a build requirement — the build
#: only needs it to fetch the repository — but a Windows user who has never installed git should
#: not have to leave the app. The .7z.exe is a self-extracting archive: running it with
#: -o<dir> -y unpacks without an installer and without administrator rights. Sizes and hashes are
#: pinned; a mismatch stops rather than unpacking a partial tree.
GIT_VERSION = '2.56.0.4'
GIT_ASSETS = {
    'AMD64': {
        'name': f'PortableGit-{GIT_VERSION}-64-bit.7z.exe',
        'sha256': 'b1f3e52216e2ed6882d1bebfd4d3fdf319bec40d2edbbf9fd26ec4fd3fce7ed1',
        'size': 60087472,   # measured from the published asset; a guess here fails the length check
    },
}
# The tag is v<version>.windows.<n>, and GIT_VERSION already carries the patch number after the
# last dot, so the tag is v2.56.0.windows.4 for GIT_VERSION 2.56.0.4 — spelled out here because
# deriving it from GIT_VERSION would need to know which part is the Windows build number.
GIT_RELEASE_TAG = 'v2.56.0.windows.4'
GIT_RELEASE_URL = f'https://github.com/git-for-windows/git/releases/download/{GIT_RELEASE_TAG}'


def tools_dir() -> Path:
    """Where the app installs the tools it downloads (LLVM, .NET, …).

    `%LOCALAPPDATA%\\NS Port Builder\\tools`, deliberately not inside the app folder: the app ships
    as a zip a user re-extracts for every update, so a toolchain unpacked next to the exe is lost
    the moment they upgrade — 182 MB of LLVM, downloaded again on a slow connection. This folder
    is also writable without administrator rights, which `_internal` under Program Files is not.
    """
    return Path(os.environ.get('LOCALAPPDATA', Path.home() / 'AppData' / 'Local')) / \
        'NS Port Builder' / 'tools'


def bundled_tools_dir() -> Path:
    """The old in-app tools folder, still read so an existing install keeps working.

    Earlier builds unpacked LLVM into `_internal/.tools`; anyone who already downloaded it there
    should not have to fetch it again, so this stays as a fallback candidate and is never
    written to.
    """
    base = getattr(sys, '_MEIPASS', None)
    if base:
        return Path(base) / '.tools'
    return Path(__file__).resolve().parents[2] / '.tools'


def git_dir() -> Path:
    """Where the app keeps its own PortableGit, if it downloaded one."""
    return Path(os.environ.get('LOCALAPPDATA', Path.home() / 'AppData' / 'Local')) / \
        'NS Port Builder' / 'git'


def git_exe() -> Path | None:
    """The git to use: the app's own PortableGit first, then a system install."""
    local = git_dir() / 'cmd' / 'git.exe'
    if local.is_file():
        return local
    for c in (Path(r'C:\Program Files\Git\cmd\git.exe'),
              Path(r'C:\Program Files\Git\bin\git.exe'),
              Path(r'C:\Program Files (x86)\Git\cmd\git.exe')):
        if c.is_file():
            return c
    found = shutil.which('git')
    return Path(found) if found else None

#: The iPhoneOS SDK we pin. `xybp888/iOS-SDKs` is a plain git repository of SDK trees, so a
#: shallow clone is enough and the commit SHA pins the content. 27.2 matches the upstream
#: Xcode 27.2 engine headers while targeting the 26.0 deployment floor; 26.x SDKs remain
#: accepted with the `win/ios/sdk_compat` fallback headers.
SDK_REPO = 'https://github.com/xybp888/iOS-SDKs'
SDK_PINNED = 'iPhoneOS27.2.sdk'
SDK_ACCEPTED = ('iPhoneOS27.2.sdk', 'iPhoneOS27.1.sdk', 'iPhoneOS27.0.sdk',
                'iPhoneOS26.5.sdk', 'iPhoneOS26.4.1.sdk', 'iPhoneOS26.4.sdk',
                'iPhoneOS26.3.sdk', 'iPhoneOS26.2.sdk', 'iPhoneOS26.1.sdk',
                'iPhoneOS26.0.sdk')
#: Commit of `xybp888/iOS-SDKs` the pinned SDK was read from. Informational: the SDK tree is
#: verified by its own layout and a caller-supplied hash, not by trusting this number.
SDK_PINNED_COMMIT = '4a48e5409f8ea6ac422c44d91b86fa0f8ae010ff'
#: Single-file release archive from `xybp888/iOS-SDKs/releases`, used before the git route so
#: mainland networks can fetch the SDK through `GITHUB_MIRRORS` + `rank_by_speed` without
#: needing PortableGit or a multi-step `git sparse-checkout` over 67k objects.
SDK_RELEASE_TAG = 'iOS27.2-SDKs'
SDK_ASSET = {
    'name': f'{SDK_PINNED}.zip',
    'url': f'{SDK_REPO}/releases/download/{SDK_RELEASE_TAG}/{SDK_PINNED}.zip',
    'sha256': '5423a4ea3bf33a215380cd9bab1819df2ddd6a0c522b3afeb0b86647934f4349',
    'size': 55417972,
}

#: .NET SDK. `dm/tools/nx_extract` targets net10.0 and the shader translator's runtimeconfig is
#: net10.0, so 10 is the floor; a newer major (11) can still build a net10.0 project as long as
#: the 10 runtime is installed alongside, which the probe checks by asking for the SDK list.
DOTNET_MAJOR = 10
DOTNET_VERSION = '10.0.403'
DOTNET_ASSET = {
    'name': f'dotnet-sdk-{DOTNET_VERSION}-win-x64.zip',
    'url': f'https://builds.dotnet.microsoft.com/dotnet/Sdk/{DOTNET_VERSION}/'
           f'dotnet-sdk-{DOTNET_VERSION}-win-x64.zip',
    # SHA-512, because that is what Microsoft's own release metadata publishes — taken from
    # builds.dotnet.microsoft.com/dotnet/release-metadata/10.0/releases.json for 10.0.403. Using
    # their number rather than one we computed is the whole point: a self-computed hash only
    # proves the file matches what we already downloaded.
    'algo': 'sha512',
    'sha256': '7a114c318fa7f1d9822991b534b2814d0e78386ceda816b371f5141acefe741d'
              '87ccb606ede06cadac8f9ac5070e32b708a67bbd1619ff5e5a7858a27874ef48',
    'size': 300745255,
}

#: Python for Windows, for machines with no usable interpreter at all (the report's handheld:
#: `python3 --version` fails, so the dependency row could only say "too old" and pip-install into
#: a python that is not there). The per-user installer: `/quiet InstallAllUsers=0 TargetDir=…`
#: needs no administrator rights and lands in the app's own tools folder. SHA-256 taken from the
#: downloaded artifact (python.org publishes it on the release page as well).
PYTHON_VERSION = '3.12.10'
PYTHON_ASSET = {
    'name': f'python-{PYTHON_VERSION}-amd64.exe',
    'url': f'https://www.python.org/ftp/python/{PYTHON_VERSION}/python-{PYTHON_VERSION}-amd64.exe',
    'sha256': '67b5635e80ea51072b87941312d00ec8927c4db9ba18938f7ad2d27b328b95fb',
    'size': 26964224,
}
#: Official standalone NuGet package (`python.3.12.10.nupkg`, published by the Python Software
#: Foundation on nuget.org). Unlike the embeddable zip, this archive ships the full standard
#: library including `Lib/venv` and `Lib/ensurepip` under `tools/` without touching the Windows
#: Installer (MSI) registry — used as a conflict-free fallback when an existing system Python 3.12
#: installation causes the WiX Burn installer to exit without writing `TargetDir`.
PYTHON_NUPKG_ASSET = {
    'name': f'python.{PYTHON_VERSION}.nupkg',
    'url': f'https://www.nuget.org/api/v2/package/python/{PYTHON_VERSION}',
    'sha256': '0eb85c2dfccccf1b17352de4c397f69194035b7d37149eacc16f1147d93de3b8',
    'size': 14515433,
}

#: zstd for Windows, from facebook/zstd's own release (the build's decompression step calls the
#: CLI). Flat zip: the exe sits one folder down.
ZSTD_VERSION = '1.5.7'
ZSTD_ASSET = {
    'name': f'zstd-v{ZSTD_VERSION}-win64.zip',
    'url': f'https://github.com/facebook/zstd/releases/download/v{ZSTD_VERSION}/zstd-v{ZSTD_VERSION}-win64.zip',
    'sha256': 'acb4e8111511749dc7a3ebedca9b04190e37a17afeb73f55d4425dbf0b90fad9',
    'size': 1747181,
}

#: Mirrors tried after the canonical URL, in order, when the direct download fails or crawls.
#: GitHub release assets are the slow ones on mainland networks (a report measured 974 s for the
#: 182 MiB LLVM archive); Microsoft's CDN is not, so it is absent here. A mirror only changes
#: where the bytes come from — the pinned SHA-256 is what accepts them, so a mirror serving
#: anything else is rejected exactly like a corrupted download.
GITHUB_MIRRORS = ('https://ghfast.top/', 'https://gh-proxy.com/')


def mirror_urls(url: str) -> list[str]:
    """`url` plus the GitHub mirrors that can serve it (empty for non-GitHub URLs)."""
    out = [url]
    if any(host in url for host in ('github.com/', 'raw.githubusercontent.com/')):
        out += [m + url for m in GITHUB_MIRRORS]
    return out


#: Metal Developer Tools for Windows, which Apple ships as a separate download (free Apple ID).
METAL_TOOLS_URL = 'https://developer.apple.com/download/all/?q=metal%20developer%20tools'
#: Version the port was validated with. The tool prints its own version, so this is a hint only.
METAL_TOOLS_VERSION = '6.2'

#: Environment variable carrying an expected SDK digest, for users who verify downloads.
ENV_SDK_SHA = 'NSPB_IOS_SDK_SHA256'

MACHO_MAGIC_64 = 0xFEEDFACF
MH_EXECUTE = 2
MH_DYLIB = 6
CPU_TYPE_ARM64 = 0x0100000C
PLATFORM_IOS = 2


# ---------------------------------------------------------------- results

@dataclass
class Probe:
    """One component's verdict, in the shape the dependency panel wants.

    `state` is `ok` / `missing` / `wrong`: `wrong` means found but unusable (a stripped LLD with
    no Mach-O driver, an SDK without stubs), which needs a different message than "not found".
    """
    id: str
    name: str
    state: str
    detail: str = ''
    hint: str = ''
    path: str = ''
    version: str = ''
    pinned: str = ''
    required: bool = True
    extra: dict = field(default_factory=dict)

    @property
    def ok(self) -> bool:
        return self.state == 'ok'


# ---------------------------------------------------------------- configuration

def no_window() -> dict:
    """Subprocess kwargs that stop Windows flashing a console window.

    Every child this app starts (git, clang, metal, the self-extractor) would otherwise pop a
    black window: a GUI process has no console to inherit, so Windows creates one. Reported from
    a handheld as "a command-line window appears and then nothing happens" — it was git's
    console, and the app was still working behind it.
    """
    if sys.platform.startswith('win'):
        return {'creationflags': subprocess.CREATE_NO_WINDOW}
    return {}


def config_path() -> Path:
    """`toolchain.json` in the app's data folder (shared with the venv location)."""
    base = Path(os.environ.get('LOCALAPPDATA') or (Path.home() / 'AppData' / 'Local'))
    return base / 'NS Port Builder' / 'toolchain.json'


def save_config(key: str, value: str) -> Path:
    """Set one `toolchain.json` key, keeping the rest (an unreadable file is replaced, not merged:
    its content could not be parsed anyway). Returns the path written, for the log line.

    The dependency panel's Choose button uses this: a folder the user pointed at once must
    survive restarts, and the discovery helpers already read it back through `setting(key)`.
    """
    p = Path(os.environ.get(ENV_TOOLCHAIN) or config_path())
    p.parent.mkdir(parents=True, exist_ok=True)
    data = load_config()
    data.pop('_error', None)
    data[key] = value
    p.write_text(json.dumps(data, indent=2, ensure_ascii=False) + '\n', encoding='utf-8')
    return p


def load_config() -> dict:
    """The user's `toolchain.json`; an unreadable one is reported, never fatal.

    A broken config file must not stop the doctor from telling the user what is wrong, so a
    parse error comes back as `_error` and every lookup falls through to auto-detection.
    """
    p = Path(os.environ.get(ENV_TOOLCHAIN) or config_path())
    try:
        text = p.read_text(encoding='utf-8')
    except FileNotFoundError:
        return {}
    except OSError as e:
        return {'_error': f'{p}: {e}'}
    try:
        data = json.loads(text)
    except ValueError as e:
        return {'_error': f'{p}: {e}'}
    return data if isinstance(data, dict) else {'_error': f'{p}: not a JSON object'}


def setting(key: str, default: str | None = None) -> str | None:
    """A configured value: `NSPB_<KEY>` in the environment, else `toolchain.json`, else default."""
    v = os.environ.get('NSPB_' + key.upper())
    if v:
        return v
    v = load_config().get(key)
    return v if isinstance(v, str) and v else default


def _first_existing(cands: list[os.PathLike | str | None]) -> Path | None:
    for c in cands:
        if not c:
            continue
        p = Path(c)
        if p.exists():
            return p
    return None


# ---------------------------------------------------------------- LLVM

def llvm_dir() -> Path | None:
    """The LLVM-MinGW root (the folder holding `bin/clang.exe`).

    A plain `LLVM-*-win64.exe` install works too: LLVM's own packaging keeps `bin/` in the same
    place. Both are accepted because the CMake-provided installer is what most people already
    have, and the only thing we need from it is clang plus a Mach-O-capable lld.
    """
    cands: list[Path | str | None] = [setting('llvm_dir'), os.environ.get(ENV_LLVM)]
    for base in (os.environ.get('ProgramFiles'), os.environ.get('ProgramFiles(x86)')):
        if not base:
            continue
        cands += sorted(glob.glob(os.path.join(base, 'LLVM')), reverse=True)
        cands += sorted(glob.glob(os.path.join(base, 'llvm-mingw*')), reverse=True)
    for base in (os.environ.get('LOCALAPPDATA'),):
        if base:
            cands += sorted(glob.glob(os.path.join(base, 'Programs', 'LLVM')), reverse=True)
            cands += sorted(glob.glob(os.path.join(base, 'llvm-mingw*')), reverse=True)
    # the app's own download locations first: without these the freshly installed toolchain was
    # invisible to the next dependency check (the report: "installed, then Check again changed
    # nothing"). tools_dir() is where installs go now; bundled_tools_dir() is where older builds
    # put them.
    cands.insert(0, bundled_tools_dir() / f'llvm-mingw-{LLVM_MINGW_VERSION}')
    cands.insert(0, tools_dir() / f'llvm-mingw-{LLVM_MINGW_VERSION}')
    # a clang already on PATH, if it came from a toolchain with lld beside it
    if w := shutil.which('clang'):
        cands.append(Path(w).parent.parent)
    root = _first_existing(cands)
    if root and (root / 'bin' / 'clang.exe').is_file():
        return root
    if root and (root / 'bin').is_dir():
        return root          # let the probe decide: a root without clang reports `wrong`
    return None


def llvm_tool(name: str) -> Path | None:
    """One tool from the LLVM bin folder, with the `.exe` the Windows builds use."""
    root = llvm_dir()
    if root:
        for n in (f'{name}.exe', name):
            p = root / 'bin' / n
            if p.is_file():
                return p
    if w := shutil.which(name):
        return Path(w)
    if w := shutil.which(f'{name}.exe'):
        return Path(w)
    return None


def ld64_lld() -> Path | None:
    """The Mach-O linker, `ld64.lld`.

    **This is the one real gap in llvm-mingw.** Its release zip runs `strip-llvm.sh`, which
    deletes `ld64.lld*` (see the upstream script, line 57: the `for i in ... ld64.lld* ...`
    removal list). What remains is `ld.lld.exe`, and that single binary contains every LLD
    driver, selecting one from `argv[0]` — so a copy named `ld64.lld.exe` *is* the Mach-O
    linker. `ensure_ld64_lld` makes that copy; if the environment already has a real
    `ld64.lld.exe` (LLVM's own installer ships one) it is used as is.
    """
    root = llvm_dir()
    for base in ([root / 'bin'] if root else []) + [Path(p) for p in os.environ.get('PATH', '').split(os.pathsep) if p]:
        for n in ('ld64.lld.exe', 'ld64.lld'):
            p = base / n
            # not Path.is_file: before Python 3.14 it raises what stat raises, and Windows refuses
            # stat in some PATH folders (WinError 448 in one an app keeps for itself)
            if os.path.isfile(p):
                return p
    return None


def ensure_ld64_lld() -> tuple[Path | None, str]:
    """Find or create `ld64.lld.exe`; returns (path, note).

    On Windows a hard link or copy is enough because LLD picks its driver from the file name.
    The copy is only made when `ld.lld.exe` reports Mach-O support, so a stripped build fails
    here with a message instead of at link time with undefined symbols.
    """
    if p := ld64_lld():
        return p, ''
    src = llvm_tool('ld.lld')
    if not src:
        return None, ('neither ld64.lld.exe nor ld.lld.exe is in the LLVM folder: '
                      'install LLVM-MinGW (it ships ld.lld.exe, which becomes the Mach-O linker)')
    if not _lld_has_macho(src):
        return None, (f'{src} has no Mach-O driver (it was stripped down to ELF): install '
                      'LLVM-MinGW 20261020 or the official LLVM Windows build')
    dst = src.with_name('ld64.lld.exe')
    try:
        if not dst.exists():
            try:
                os.link(src, dst)       # same volume, no extra space
            except OSError:
                shutil.copy2(src, dst)  # different volume or a filesystem without hard links
    except OSError as e:
        return None, f'cannot create {dst} from {src}: {e}'
    return dst, f'created {dst.name} from {src.name} (LLD selects the Mach-O driver by file name)'


def _lld_has_macho(exe: Path) -> bool:
    """Whether this LLD binary carries the Mach-O driver.

    A stripped `ld.lld.exe` is still a working ELF linker, so running it proves nothing. The
    driver table's strings are the only cheap signal, and the reference implementation relied
    on the same property (every LLD build always contains all drivers unless stripped).
    """
    try:
        data = exe.read_bytes()
    except OSError:
        return False
    return b'MachO' in data and b'ld64.lld' in data


def _is_wow64_process() -> bool:
    """Return True only when running as a 32-bit process under Windows WOW64."""
    if struct.calcsize('P') != 4:
        return False
    if os.environ.get('PROCESSOR_ARCHITEW6432'):
        return True
    if os.name != 'nt':
        return False
    try:
        import ctypes
        from ctypes import wintypes

        windll = getattr(ctypes, 'windll', None)
        if windll is None:
            return False
        kernel32 = windll.kernel32
        get_current_process = kernel32.GetCurrentProcess
        get_current_process.argtypes = []
        get_current_process.restype = wintypes.HANDLE
        is_wow64_process = kernel32.IsWow64Process
        is_wow64_process.argtypes = [wintypes.HANDLE, ctypes.POINTER(wintypes.BOOL)]
        is_wow64_process.restype = wintypes.BOOL
        is_wow64 = wintypes.BOOL(False)
        if is_wow64_process(get_current_process(), ctypes.byref(is_wow64)):
            return bool(is_wow64.value)
    except (AttributeError, OSError):
        return False
    return False


def win_system32_dir() -> Path | None:
    """Return the Windows 64-bit System32 directory when running on Windows or overridden."""
    if override := os.environ.get(ENV_SYSTEM32):
        return Path(override)
    if os.name != 'nt':
        return None
    windir = Path(os.environ.get('SystemRoot') or os.environ.get('WINDIR') or r'C:\Windows')
    if _is_wow64_process():
        sysnative = windir / 'Sysnative'
        if sysnative.is_dir():
            return sysnative
    return windir / 'System32'


def missing_vc_runtime_dlls(sys32: Path | None = None) -> list[str]:
    """Return the missing Microsoft Visual C++ 2015-2022 (x64) runtime DLLs."""
    target = sys32 if sys32 is not None else win_system32_dir()
    if target is None or not target.is_dir():
        return []
    try:
        present = {p.name.lower() for p in target.iterdir()}
        return [dll for dll in VCREDIST_DLLS if dll.lower() not in present]
    except OSError:
        return [dll for dll in VCREDIST_DLLS if not (target / dll).is_file()]


def probe_vcredist() -> Probe | None:
    """Check whether Visual C++ 2015-2022 Redistributable (x64) runtime DLLs exist."""
    sys32 = win_system32_dir()
    if sys32 is None:
        return None
    missing = missing_vc_runtime_dlls(sys32)
    if not missing:
        return Probe(
            'vcredist',
            'Visual C++ Redistributable (x64)',
            'ok',
            str(sys32),
            path=str(sys32),
            pinned='2015-2022 x64',
        )
    return Probe(
        'vcredist',
        'Visual C++ Redistributable (x64)',
        'missing',
        f'missing {", ".join(missing)} in {sys32} — install Microsoft Visual C++ 2015-2022 Redistributable (x64): {VCREDIST_URL}',
        hint=VCREDIST_URL,
        pinned='2015-2022 x64',
    )


def explain_process_exit(returncode: int, exe: Path | str = '') -> str:
    """Translate common Windows NTSTATUS process exit codes into actionable root-cause hints."""
    u32 = returncode & 0xFFFFFFFF
    tool = Path(exe).name if exe else 'tool'
    if u32 == 0xC0000135:
        missing = missing_vc_runtime_dlls()
        if missing:
            return (
                f'{tool} exited with 0xC0000135 (DLL not found): missing {", ".join(missing)} — '
                f'install Microsoft Visual C++ 2015-2022 Redistributable (x64) ({VCREDIST_URL})'
            )
        return (
            f'{tool} exited with 0xC0000135 (a required DLL is missing; '
            f'install Microsoft Visual C++ 2015-2022 Redistributable x64: {VCREDIST_URL})'
        )
    if u32 == 0xC000007B:
        return (
            f'{tool} exited with 0xC000007B (32-bit/64-bit DLL mismatch; '
            f'repair Microsoft Visual C++ 2015-2022 Redistributable x64: {VCREDIST_URL})'
        )
    if u32 == 0xC0000142:
        return f'{tool} exited with 0xC0000142 (DLL initialization failed)'
    return ''


def llvm_version(clang: Path) -> tuple[str, str]:
    """clang's version line and, when it could not be read, why — (version, diagnostics).

    The version is **informational**: the fifth handheld report had a clang that compiles
    (probe_compile green) but whose `--version` exits non-zero with no output on that machine —
    judging the row by --version alone kept a working toolchain red. The row's verdict now comes
    from the compile probe; this function only names the version and, when it cannot, says what
    happened so the next report is conclusive instead of "does not run".
    """
    try:
        r = subprocess.run([str(clang), '--version'], capture_output=True, text=True,
                           errors='replace', timeout=60, **no_window())
    except (OSError, subprocess.SubprocessError) as e:
        return '', f'--version cannot start: {e}'
    if r.returncode != 0:
        hint = explain_process_exit(r.returncode, clang)
        base = (f'--version exit {r.returncode} (0x{r.returncode & 0xFFFFFFFF:08x}), '
                f'output: {(r.stderr or r.stdout or "(empty)")[:200]}')
        return '', f'{hint} ({base})' if hint else base
    # `r.stdout` is None when capture came back empty — `text=True` with no output, or a
    # redirected stdout on Windows. `re.search` then raises TypeError, which used to take the
    # whole dependency check down (the report: "dependency check failed: TypeError: expected
    # string or bytes-like object, got 'NoneType'"). stderr is worth reading too: a clang that
    # writes its banner there still tells us its version.
    text = (r.stdout or '') + (r.stderr or '')
    m = re.search(r'clang version (\d+\.\d+\.\d+)', text)
    if m:
        return m.group(1), ''
    return '', f'--version ran but the output has no version line: {text[:200]!r}'


def clang_compiles(clang: Path) -> tuple[bool, str]:
    """Whether clang can actually produce an object — the check that makes the row trustworthy.

    No SDK on purpose: a bare C file with no includes exercises the compiler and its resource
    directory only, which is the capability every later step depends on. Same shape of probe
    that was green on the machine where --version failed.
    """
    with ascii_temp_dir('nspb-clang-') as td:
        c = Path(td) / 'probe.c'
        o = Path(td) / 'probe.o'
        c.write_text('int dm_clang_probe(void) { return 42; }\n', encoding='utf-8')
        cmd = [str(clang), '-target', f'arm64-apple-ios{IOS_DEPLOYMENT}', '-c', str(c), '-o', str(o)]
        try:
            r = subprocess.run(cmd, capture_output=True, text=True, errors='replace',
                               timeout=180, **no_window())
        except subprocess.TimeoutExpired:
            return False, 'clang timed out on the probe'
        except OSError as e:
            return False, f'cannot run {clang}: {e}'
        if r.returncode != 0:
            hint = explain_process_exit(r.returncode, clang)
            if hint:
                return False, hint
            tail = ((r.stderr or r.stdout or '').strip().splitlines() or ['(no output)'])[-1]
            return False, f'compile exit {r.returncode} (0x{r.returncode & 0xFFFFFFFF:08x}): {tail[:200]}'
        try:
            data = o.read_bytes()
            size = o.stat().st_size      # read inside the temp dir: it is deleted at the with
        except OSError as e:
            return False, f'probe object unreadable: {e}'
    if data[:4] not in (b'\xcf\xfa\xed\xfe', b'\xce\xfa\xed\xfe'):
        return False, f'probe wrote {data[:4].hex()}, not a Mach-O object'
    return True, f'arm64 Mach-O object, {size} bytes'


# ---------------------------------------------------------------- Python

def python_dir() -> Path | None:
    """The interpreter this app installed for itself, if it is there and runs.

    `find_python` on the front-end side prefers it for the same reason it prefers the app's own
    git: a machine with no system Python is exactly the machine that ran the in-app installer,
    and after installing, the interpreter has to be found again without the user editing PATH.
    """
    cands: list[Path] = [
        tools_dir() / f'python-{PYTHON_VERSION}',
        bundled_tools_dir() / f'python-{PYTHON_VERSION}',
    ]
    if cfg := setting('python_dir'):
        p = Path(cfg)
        cands.insert(0, p.parent if p.name.lower() == 'python.exe' else p)
    for root in cands:
        exe = root / 'python.exe'
        if exe.is_file() and _runs_quiet(exe):
            return root
    return None


def _clean_python_env() -> dict[str, str]:
    """Environment for probing an external `python.exe` from a frozen PyInstaller process."""
    env = dict(os.environ)
    meipass = getattr(sys, '_MEIPASS', None) or env.get('_MEIPASS') or env.get('_MEIPASS2')
    is_frozen = bool(getattr(sys, 'frozen', False) or meipass)
    env.pop('_MEIPASS', None)
    env.pop('_MEIPASS2', None)
    env.pop('VIRTUAL_ENV', None)
    env.pop('PYTHONSTARTUP', None)
    env.pop('PIP_USER', None)
    env.pop('PIP_TARGET', None)
    env.pop('PIP_REQUIRE_VIRTUALENV', None)
    if is_frozen:
        env.pop('PYTHONHOME', None)
    if meipass and 'PYTHONPATH' in env:
        meipass_norm = os.path.normcase(os.path.normpath(meipass))
        sep = ';' if (sys.platform.startswith('win') or ';' in env['PYTHONPATH']) else ':'
        kept = [
            d for d in env['PYTHONPATH'].split(sep)
            if d and os.path.normcase(os.path.normpath(d)) != meipass_norm
        ]
        if kept:
            env['PYTHONPATH'] = sep.join(kept)
        else:
            env.pop('PYTHONPATH', None)
    return env


def _runs_quiet(exe: Path) -> bool:
    try:
        r = subprocess.run([str(exe), '-c', 'print(1)'], capture_output=True, text=True,
                           errors='replace', timeout=60, env=_clean_python_env(), **no_window())
    except (OSError, subprocess.SubprocessError):
        return False
    return r.returncode == 0 and (r.stdout or '').strip() == '1'


# ---------------------------------------------------------------- .NET SDK

def dotnet_dir() -> Path | None:
    """The .NET install root (the folder holding `dotnet.exe`).

    Same three levels as everything else: `toolchain.json`, `NSPB_DOTNET_DIR`, then the standard
    locations plus the copy this app downloaded into its own tools folder. The app-managed copy
    comes first among the fixed paths because a machine that has none anywhere else is exactly
    the machine that ran the in-app installer.
    """
    cands: list[Path | str | None] = [setting('dotnet_dir')]
    for own in (bundled_tools_dir() / f'dotnet-{DOTNET_VERSION}',
                tools_dir() / f'dotnet-{DOTNET_VERSION}'):
        if (own / 'dotnet.exe').is_file():
            cands.insert(0, own)
    cands.append(Path(os.environ.get('ProgramFiles', r'C:\Program Files')) / 'dotnet')
    local = os.environ.get('LOCALAPPDATA')
    if local:
        cands.append(Path(local) / 'Microsoft' / 'dotnet')
        cands.append(Path(local) / 'Programs' / 'dotnet')
    for c in cands:
        if c and (Path(c) / 'dotnet.exe').is_file():
            return Path(c)
    if w := shutil.which('dotnet'):
        return Path(w).parent
    return None


def dotnet_sdks(root: Path) -> list[str]:
    """The SDK versions `dotnet --list-sdks` reports, newest first. Empty when it will not run."""
    try:
        r = subprocess.run([str(root / 'dotnet.exe'), '--list-sdks'], capture_output=True,
                           text=True, errors='replace', timeout=120, **no_window())
    except (OSError, subprocess.SubprocessError):
        return []
    if r.returncode != 0:
        return []
    out = []
    for line in (r.stdout or '').splitlines():
        m = re.match(r'(\d+)\.(\d+)\.(\d+)', line.strip())
        if m:
            out.append(m.group(0))
    return sorted(out, key=lambda v: tuple(int(x) for x in v.split('.')), reverse=True)


def csc_tool_args() -> list[str]:
    """MSBuild arguments that run Roslyn as `dotnet csc.dll`, or [] when the SDK's own compiler works.

    Windows 11 build 22000 has incomplete user-mode CET, and .NET 10's coreclr fails fast in every
    apphost it marks CET-compatible: "Your Windows doesn't fully support CET", exit 0x80131506. The SDK's
    `csc.exe` is such an apphost, so `dotnet publish` / `dotnet build` die in
    Microsoft.CSharp.Core.targets before compiling one file — which is how the shader translator's
    on-demand publish (shim.py `_dmsh_xlate_dll`) failed, and `tool_lock.check_tools()` then
    reported "the translator does not run" and stopped the whole shader build. The `dotnet` host
    is not marked, and `dotnet csc.dll` is the same compiler: measured on SDK 10.0.403,
    `csc.exe -?` exits 0x80131506 with that message while `dotnet csc.dll -?` exits 0 and prints its version.

    CscToolExe / CscToolPath are MSBuild's own knobs (Microsoft.CSharp.Core.targets), so neither
    the SDK nor the engine is modified; UseSharedCompilation=false keeps MSBuild off
    VBCSCompiler.exe, another marked apphost. Only the CET message enables this: a compiler that
    fails for any other reason is left to fail visibly rather than papered over.

    The probe's answer is cached in tools_dir() keyed on the compiler's path and stamp, so a
    healthy machine pays one `csc.exe -?` and then nothing.
    """
    root = dotnet_dir()
    if root is None:
        return []
    sdks = dotnet_sdks(root)
    if not sdks:
        return []
    bincore = root / 'sdk' / sdks[0] / 'Roslyn' / 'bincore'
    apphost, dll = bincore / 'csc.exe', bincore / 'csc.dll'
    if not (apphost.is_file() and dll.is_file()):
        return []
    st = apphost.stat()
    # 'v1': bump when the probe below changes, so a cached answer from an older probe is not reused
    key = hashlib.sha256(f'v1\0{apphost}\0{st.st_mtime_ns}\0{st.st_size}'.encode()).hexdigest()[:16]
    cache = tools_dir() / f'csc-cet-{key}.json'
    needed = None
    try:
        needed = json.loads(cache.read_text(encoding='utf-8')).get('needed')
    except (OSError, ValueError, AttributeError):
        pass
    if not isinstance(needed, bool):
        # DOTNET_ROOT as shim.build_env sets it for the real build: without it the apphost looks
        # in C:\Program Files\dotnet and fails with "You must install or update .NET", a different
        # error that would hide the CET one this probe is looking for.
        env = {**os.environ, 'DOTNET_ROOT': str(root), 'DOTNET_ROOT_X64': str(root)}
        try:
            r = subprocess.run([str(apphost), '-?'], capture_output=True, text=True,
                               errors='replace', timeout=120, env=env, **no_window())
        except (OSError, subprocess.SubprocessError):
            return []
        needed = r.returncode != 0 and 'CET' in ((r.stdout or '') + (r.stderr or ''))
        try:
            cache.parent.mkdir(parents=True, exist_ok=True)
            cache.write_text(json.dumps({'needed': needed, 'csc': str(apphost)}), encoding='utf-8')
        except OSError:
            pass   # a read-only tools folder must not stop the build; the probe just repeats
    if not needed:
        return []
    wrap = tools_dir() / 'csc-wrap'
    body = ('@echo off\r\n'
            'rem Generated by nspb_qt.win.toolchain.csc_tool_args: this Windows build has incomplete\r\n'
            'rem CET, so the SDK\'s csc.exe apphost cannot start. Run the same compiler through the\r\n'
            'rem unmarked dotnet host. See that function for the measurement.\r\n'
            f'"{root / "dotnet.exe"}" "{dll}" %*\r\n')
    cmd = wrap / 'csc.cmd'
    data = body.encode('utf-8')
    try:
        if not cmd.is_file() or cmd.read_bytes() != data:   # as shim._write_if_changed
            wrap.mkdir(parents=True, exist_ok=True)
            cmd.write_bytes(data)
    except OSError:
        return []
    return ['-p:UseSharedCompilation=false', '-p:CscToolExe=csc.cmd', f'-p:CscToolPath={wrap}']


def probe_dotnet() -> Probe:
    """`.NET SDK 10`, judged by running `dotnet --list-sdks`, not by finding the exe.

    `nx_extract` targets net10.0 and the shader translator's runtimeconfig is net10.0, so a
    machine with only SDK 8 or 9 builds nothing — and the failure would surface deep inside the
    build as a NuGet error. This row exists because the dependency panel used to have no .NET
    line at all on Windows (the panel's row came from a macOS-only branch), which is exactly the
    bug the handheld report described: "the first dependency, .NET SDK 10, never appears in the
    log".
    """
    root = dotnet_dir()
    if not root:
        return Probe('dotnet', f'.NET SDK {DOTNET_MAJOR}', 'missing',
                     f'dotnet.exe not found (need SDK {DOTNET_MAJOR} for net10.0)',
                     hint=f'downloaded in the app ({DOTNET_ASSET["name"]}, about 287 MB), '
                          'or from dotnet.microsoft.com/download',
                     pinned=DOTNET_VERSION,
                     extra={'download': DOTNET_ASSET})
    sdks = dotnet_sdks(root)
    if not sdks:
        return Probe('dotnet', f'.NET SDK {DOTNET_MAJOR}', 'wrong',
                     f'{root / "dotnet.exe"} does not run (a partial install?)',
                     hint='reinstall the SDK, or delete that folder and let the app fetch one',
                     path=str(root), pinned=DOTNET_VERSION,
                     extra={'download': DOTNET_ASSET})
    major_ok = [v for v in sdks if int(v.split('.')[0]) >= DOTNET_MAJOR]
    if major_ok:
        return Probe('dotnet', f'.NET SDK {DOTNET_MAJOR}', 'ok', f'SDK {major_ok[0]}',
                     path=str(root), version=major_ok[0], pinned=DOTNET_VERSION)
    return Probe('dotnet', f'.NET SDK {DOTNET_MAJOR}', 'wrong',
                 f'found SDK {sdks[0]} at {root}, but nx_extract targets net10.0',
                 hint=f'install SDK {DOTNET_MAJOR} alongside it (the app can download one)',
                 path=str(root), version=sdks[0], pinned=DOTNET_VERSION,
                 extra={'download': DOTNET_ASSET})


# ---------------------------------------------------------------- iPhoneOS SDK

def _sdk_candidates() -> list[Path]:
    cands: list[Path] = []
    for raw in (setting('ios_sdk'), os.environ.get(ENV_SDK)):
        if raw:
            cands.append(Path(raw))
    # what sdk_fetch.py downloads into
    cache = sdk_cache_dir()
    for name in SDK_ACCEPTED:
        cands.append(cache / name)
    if cache.is_dir():
        cands += sorted((p for p in cache.glob('iPhoneOS*.sdk') if p.is_dir()), reverse=True)
    # a folder the user pointed at by hand, holding the .sdk one level down
    for raw in (setting('ios_sdk'), os.environ.get(ENV_SDK)):
        if raw and Path(raw).is_dir():
            cands += sorted((p for p in Path(raw).glob('iPhoneOS*.sdk') if p.is_dir()), reverse=True)
    return cands


def sdk_cache_dir() -> Path:
    base = Path(os.environ.get('LOCALAPPDATA', Path.home() / 'AppData' / 'Local'))
    return base / 'NS Port Builder' / 'sdks'


def _is_symlink_stub_bytes(raw: bytes) -> str | None:
    """Return the relative target string if `raw` looks like a git symlink stub, else None."""
    if not (1 <= len(raw) <= 256) or raw.startswith(b'--- !tapi-tbd'):
        return None
    if any(b in raw for b in (b'\n', b'\r', b'\x00', b' ', b'\t', b';', b'{', b'}', b'#', b':')):
        return None
    try:
        target = raw.decode('utf-8')
    except UnicodeDecodeError:
        return None
    if not target or ':' in target or target in ('.', '..') or target.startswith(('/', '\\')):
        return None
    return target


def repair_tbd_stubs(
    sdk: Path | str,
    log=None,
    *,
    quota=None,
    max_bytes: int | None = None,
    bytes_used: int = 0,
    max_entries: int | None = None,
    entries_used: int = 0,
    error_cls: type[Exception] | None = None,
) -> int:
    """Fix git symlink text stubs (`.tbd`, `.h`, framework dirs) in a Windows SDK checkout.

    An SDK checked out on Windows without `core.symlinks=true` (or before `materialize_symlinks`
    used `toolchain.git_exe()`) leaves every symlink as a small one-line text file naming its
    relative target (`libSystem.tbd` → `libSystem.B.tbd`, `usr/include/pthread.h` →
    `pthread/pthread.h`, `IOKit.framework/Versions/Current` → `A`). Running up to 4 passes
    resolves chained symlinks (`libm.tbd` → `libSystem.tbd` → `libSystem.B.tbd` and
    `Headers` → `Versions/Current/Headers`) without needing git or `.git`.
    """
    sdk_abs = Path(os.path.abspath(os.fspath(sdk)))
    sdk_root = sdk_abs.resolve()
    exc_type = error_cls or ValueError

    def _charge(added_entries: int, added_bytes: int) -> None:
        nonlocal entries_used, bytes_used
        if quota is not None:
            quota.charge(
                added_entries,
                added_bytes,
                label='text-stub materialization',
                error_cls=exc_type,
            )
            return
        entries_used += added_entries
        bytes_used += added_bytes
        if max_entries is not None and entries_used > max_entries:
            raise exc_type(
                f'text-stub materialization exceeds entry limit ({entries_used} > {max_entries})'
            )
        if max_bytes is not None and bytes_used > max_bytes:
            raise exc_type(
                f'text-stub materialization exceeds unpacked size limit ({bytes_used} > {max_bytes} bytes)'
            )

    fixed = 0
    for _pass in range(4):
        round_fixed = 0
        for p in sorted(sdk_root.rglob('*')):
            try:
                if p.is_symlink() or not p.is_file():
                    continue
                st = p.stat()
                if not (1 <= st.st_size <= 256):
                    continue
                target = _is_symlink_stub_bytes(p.read_bytes())
                if not target:
                    continue
                cand = p.parent / target.replace('\\', '/')
                cand_abs = Path(os.path.abspath(os.fspath(cand)))
                if cand_abs == sdk_root or not cand_abs.is_relative_to(sdk_root):
                    continue
                real = cand_abs.resolve()
                p_real = p.resolve()
                if real == p_real or real == sdk_root or not real.is_relative_to(sdk_root):
                    continue
                if real.is_dir():
                    if p_real.is_relative_to(real) or real.is_relative_to(p_real):
                        if error_cls is not None:
                            raise exc_type(f'recursive directory text stub: {p.relative_to(sdk_root)} -> {target!r}')
                        continue
                    items = sorted(real.rglob('*'))
                    p.unlink()
                    p.mkdir(parents=True, exist_ok=True)
                    for item in items:
                        rel_item = item.relative_to(real)
                        dst_item = p / rel_item
                        if item.is_dir():
                            _charge(1, 0)
                            dst_item.mkdir(parents=True, exist_ok=True)
                        elif item.is_file():
                            fsize = max(0, item.stat().st_size)
                            _charge(1, fsize)
                            dst_item.parent.mkdir(parents=True, exist_ok=True)
                            shutil.copyfile(str(item), str(dst_item))
                    round_fixed += 1
                    fixed += 1
                    if log:
                        log(f'repaired dir {p.relative_to(sdk_root)} ← {target}')
                elif real.is_file():
                    real_bytes = real.read_bytes()
                    if _is_symlink_stub_bytes(real_bytes) is not None:
                        continue  # target is itself an unexpanded stub; next pass will resolve it
                    if p.suffix == '.tbd' and real_bytes[:13] != b'--- !tapi-tbd':
                        continue
                    _charge(0, max(0, len(real_bytes) - st.st_size))
                    p.write_bytes(real_bytes)
                    round_fixed += 1
                    fixed += 1
                    if log:
                        log(f'repaired {p.name} ← {target}')
            except OSError:
                continue
        if not round_fixed:
            break
    return fixed


_TBD_REPAIRED = False


def _is_windows() -> bool:
    return os.name == 'nt'


def _is_spaceless_ascii(path: os.PathLike | str) -> bool:
    s = os.fspath(path)
    return bool(s) and s.isascii() and ' ' not in s


def _win_short_path_dir(path: Path) -> Path | None:
    """Return the Windows 8.3 short path when it is an existing space-free ASCII directory."""
    raw = os.fspath(path)
    path_cls = type(path)
    try:
        import ctypes

        windll = getattr(ctypes, 'windll', None)
        if windll is None:
            return None
        kernel32 = windll.kernel32
        buf_len = kernel32.GetShortPathNameW(raw, None, 0)
        if buf_len <= 0:
            return None
        buf = ctypes.create_unicode_buffer(buf_len)
        got = kernel32.GetShortPathNameW(raw, buf, buf_len)
        if 0 < got < buf_len and buf.value:
            cand = path_cls(buf.value)
            if _is_spaceless_ascii(cand) and cand.is_dir():
                return cand
    except (AttributeError, OSError, ValueError):
        pass
    return None


def _sdk_junction_name(sdk: Path) -> str:
    """Build a deterministic space-free ASCII folder name ending in `.sdk`."""
    target_real = os.path.normcase(os.path.realpath(os.fspath(sdk)))
    digest = hashlib.sha256(target_real.encode('utf-8', 'surrogateescape')).hexdigest()[:12]
    raw_name = sdk.name
    stem = raw_name[:-4] if raw_name.lower().endswith('.sdk') else raw_name
    safe_stem = re.sub(r'[^A-Za-z0-9._-]+', '_', stem).strip('._-') or 'iPhoneOS'
    safe_stem = safe_stem[:40]
    return f'{digest}-{safe_stem}.sdk'


def _spaceless_sdk_link_bases(path_cls: type[Path] = Path) -> list[Path]:
    """Candidate persistent parent folders for space-free ASCII SDK junctions on Windows."""
    raw_bases: list[str] = [tempfile.gettempdir()]
    if _is_windows() or 'PUBLIC' in os.environ:
        pub = os.environ.get('PUBLIC', r'C:\Users\Public' if _is_windows() else '')
        if pub:
            sep = '\\' if ('\\' in pub or (len(pub) >= 2 and pub[1] == ':')) else '/'
            raw_bases.append(pub.rstrip('\\/') + sep + 'Temp')
        prog_data = os.environ.get('ProgramData', '')
        if prog_data:
            raw_bases.append(prog_data)
        if os.sep == '\\':
            raw_bases += [r'C:\Windows\Temp', r'C:\Temp']

    seen: set[str] = set()
    out: list[Path] = []
    for base in raw_bases:
        if not base:
            continue
        if os.sep == '/' and not base.startswith('/'):
            continue
        cand = path_cls(base)
        if not _is_spaceless_ascii(cand):
            short_base = _win_short_path_dir(cand)
            if short_base is None:
                continue
            cand = short_base
        key = os.path.normcase(os.fspath(cand))
        if key in seen:
            continue
        seen.add(key)
        out.append(cand / 'nspb-sdk-links')
    return out


def _junction_points_to(link: Path, target_real: str) -> bool:
    try:
        if not link.is_dir():
            return False
        return os.path.normcase(os.path.realpath(os.fspath(link))) == target_real
    except OSError:
        return False


def _remove_junction_only(link: Path) -> bool:
    """Remove a directory junction or symlink entry without ever recursing into its target."""
    for fn in (os.rmdir, os.unlink):
        try:
            fn(link)
            return True
        except FileNotFoundError:
            return True
        except OSError:
            continue
    return not os.path.lexists(link)


def spaceless_sdk_path(sdk: Path) -> Path:
    """Return a space-free pure-ASCII path to `sdk` on Windows, falling back safely to `sdk`.

    Windows installs the SDK under `%LOCALAPPDATA%\\NS Port Builder\\sdks\\iPhoneOS*.sdk`, which
    always contains spaces and may also include non-ASCII username segments. Upstream scripts
    passing `xcrun --show-sdk-path` into `metal.exe`, `clang.exe`, or `ld64.lld` can break on
    those characters. Prefer a zero-side-effect 8.3 short path first, then a persistent NTFS
    directory junction under a space-free ASCII folder, and fall back to `sdk` if neither works.
    """
    sdk = sdk if isinstance(sdk, Path) else Path(sdk)
    if _is_spaceless_ascii(sdk) or not _is_windows():
        return sdk

    short = _win_short_path_dir(sdk)
    if short is not None:
        return short

    path_cls = type(sdk)
    target_real = os.path.normcase(os.path.realpath(os.fspath(sdk)))
    link_name = _sdk_junction_name(sdk)
    for links_dir in _spaceless_sdk_link_bases(path_cls):
        if not _is_spaceless_ascii(links_dir):
            continue
        try:
            os.makedirs(links_dir, exist_ok=True)
        except OSError:
            continue
        link = links_dir / link_name
        if not _is_spaceless_ascii(link):
            continue
        for _attempt in range(2):
            if os.path.lexists(link):
                if _junction_points_to(link, target_real):
                    return link
                if not _remove_junction_only(link):
                    break
            try:
                subprocess.run(
                    ['cmd', '/c', 'mklink', '/J', str(link), str(sdk)],
                    capture_output=True,
                    text=True,
                    errors='replace',
                    timeout=30,
                    **no_window(),
                )
            except (OSError, subprocess.SubprocessError):
                break
            if _junction_points_to(link, target_real):
                return link
    return sdk


def ios_sdk() -> Path | None:
    """The `iPhoneOS<ver>.sdk` folder: a directory with `SDKSettings.json` and stub libraries.

    Accepting only a folder that looks like an SDK keeps a stale or half-extracted download from
    being reported as `ok` and then failing deep inside the build.
    """
    global _TBD_REPAIRED
    for p in _sdk_candidates():
        if is_sdk_dir(p):
            if not _TBD_REPAIRED:
                _TBD_REPAIRED = True
                try:      # a cached SDK from a pre-fix git route carries text stubs; fix once
                    repair_tbd_stubs(p)
                except OSError:
                    pass
            return spaceless_sdk_path(p)
    return None


def is_sdk_dir(p: os.PathLike | str) -> bool:
    """Whether `p` is an iPhoneOS SDK root we can compile and link against."""
    d = Path(p)
    try:
        if not d.is_dir():
            return False
        if not (d / 'SDKSettings.json').is_file() and not (d / 'SDKSettings.plist').is_file():
            return False
        # the SDK must carry at least the UIKit stub: without stubs nothing links
        fw = d / 'System' / 'Library' / 'Frameworks'
        if not fw.is_dir():
            return False
        return any((fw / n).exists() for n in ('UIKit.framework', 'Foundation.framework'))
    except OSError:
        return False


def resolve_sdk_dir(p: os.PathLike | str | None) -> Path | None:
    """Resolve a user-chosen file (`SDKSettings.json`) or folder (`iPhoneOS*.sdk` or its parent)
    to the actual `iPhoneOS*.sdk` directory, or None if no valid SDK is there."""
    if not p:
        return None
    cand = Path(p)
    try:
        if not cand.exists():
            return None
        if cand.is_file():
            cur = cand.parent
            for _ in range(6):
                if is_sdk_dir(cur):
                    return cur
                if cur.parent == cur:
                    break
                cur = cur.parent
            return None
        if is_sdk_dir(cand):
            return cand
        for sub in sorted(cand.glob('iPhoneOS*.sdk'), reverse=True):
            if is_sdk_dir(sub):
                return sub
        for sub in sorted((x for x in cand.iterdir() if x.is_dir()), reverse=True):
            if is_sdk_dir(sub):
                return sub
            for nested in sorted(sub.glob('iPhoneOS*.sdk'), reverse=True):
                if is_sdk_dir(nested):
                    return nested
    except OSError:
        return None
    return None


def sdk_version(sdk: Path) -> tuple[str, str]:
    """(version, build) of an SDK folder, from SDKSettings and the SystemVersion plist."""
    ver = build = ''
    js = Path(sdk) / 'SDKSettings.json'
    if js.is_file():
        try:
            ver = str(json.loads(js.read_text(encoding='utf-8')).get('Version') or '')
        except (OSError, ValueError):
            pass
    if not ver:
        pl = Path(sdk) / 'SDKSettings.plist'
        if pl.is_file():
            try:
                import plistlib
                with open(pl, 'rb') as f:
                    ver = str(plistlib.load(f).get('Version') or '')
            except Exception:
                pass
    sv = Path(sdk) / 'System' / 'Library' / 'CoreServices' / 'SystemVersion.plist'
    if sv.is_file():
        try:
            import plistlib
            with open(sv, 'rb') as f:
                build = str(plistlib.load(f).get('ProductBuildVersion') or '')
        except Exception:
            pass
    return ver, build


def sdk_major(ver: str) -> int:
    try:
        return int(str(ver).split('.')[0])
    except (TypeError, ValueError):
        return 0


def sdk_tree_digest(sdk: Path, limit: int = 4_000_000) -> str:
    """A stable digest of an SDK's identity: its version plus the headers' and stubs' sizes.

    A full SHA-256 over a 2 GB tree takes minutes and would run on every app start, so this
    digests the metadata that actually changes between SDK releases. It is meant to tell two
    SDKs apart (26.0 vs 26.5), not to prove byte equality of a download.
    """
    h = hashlib.sha256()
    ver, build = sdk_version(sdk)
    h.update(f'{ver}\0{build}\0'.encode())
    n = 0
    for root, dirs, files in os.walk(sdk):
        dirs.sort()
        for f in sorted(files):
            if not f.endswith(('.tbd', '.h', '.modulemap', '.json', '.plist')):
                continue
            p = Path(root) / f
            try:
                st = p.stat()
            except OSError:
                continue
            h.update(f'{p.relative_to(sdk).as_posix()}\0{st.st_size}\0'.encode())
            n += 1
            if n >= limit:
                return h.hexdigest()
    return h.hexdigest()


# ---------------------------------------------------------------- Metal

def resolve_metal_dir(p: os.PathLike | str | None) -> Path | None:
    """Resolve a user-chosen file (`metal.exe`, `metallib.exe`) or folder (`Metal Developer Tools`,
    its `bin/` or `ios/` subfolder, or a wrapper folder) to the Metal Developer Tools root."""
    if not p:
        return None
    cand = Path(p)
    try:
        if not cand.exists():
            return None
        if cand.is_file():
            # User picked `metal.exe` or `metallib.exe` (or another binary beside `metal.exe`)
            # inside the file dialog. Step up from the directory holding `metal.exe`.
            cand = cand.parent
        if not cand.is_dir():
            return None
        # User picked `<root>/ios` or `<root>/macos` (must check before `<cand>/bin/metal.exe`,
        # because `<root>/ios` also has `bin/metal.exe` inside it)
        if cand.name.lower() in ('ios', 'macos'):
            parent = cand.parent
            if (parent / 'ios' / 'bin' / 'metal.exe').is_file() or (parent / 'bin' / 'metal.exe').is_file():
                return parent
        # Standard root: `<root>/bin/metal.exe` (5.x/6.x) or `<root>/ios/bin/metal.exe` (4.x)
        if (cand / 'bin' / 'metal.exe').is_file() or (cand / 'ios' / 'bin' / 'metal.exe').is_file():
            return cand
        # User picked `<root>/bin` or `<root>/ios/bin` (or a flat folder holding `metal.exe`)
        if (cand / 'metal.exe').is_file():
            if cand.name.lower() == 'bin':
                up = cand.parent
                if up.name.lower() in ('ios', 'macos'):
                    return up.parent
                return up
            return cand
        # User picked an outer wrapper folder one level above the unpacked root
        for sub in sorted((x for x in cand.iterdir() if x.is_dir()), reverse=True):
            if (sub / 'bin' / 'metal.exe').is_file() or (sub / 'ios' / 'bin' / 'metal.exe').is_file():
                return sub
    except OSError:
        return None
    return None


def metal_dir() -> Path | None:
    """Metal Developer Tools for Windows root (it holds `bin/metal.exe`, or `ios/` + `macos/`)."""
    configured = [setting('metal_dir'), os.environ.get(ENV_METAL)]
    cands: list[Path | str | None] = list(configured)
    cands.append(tools_dir() / 'metal-developer-tools')
    cands.append(bundled_tools_dir() / 'metal-developer-tools')
    for base in (os.environ.get('ProgramFiles'), os.environ.get('ProgramFiles(x86)')):
        if base:
            cands += sorted(glob.glob(os.path.join(base, 'Metal Developer Tools*')), reverse=True)
    for c in cands:
        resolved = resolve_metal_dir(c)
        if resolved is not None:
            return resolved
    # Fall back to the first existing configured folder so `check_all` can report
    # `not found under <mroot>` when a user-configured path holds no `metal.exe`.
    return _first_existing(configured)


def metal_tool(name: str, sdk: str = 'iphoneos') -> Path | None:
    """`metal.exe` / `metallib.exe` for one SDK family.

    `metal-tt` is looked up like any other tool: some Windows Metal builds ship it (32023.850
    has `bin/metal-tt.exe`), older ones do not. When it is absent this returns None, which is
    what makes the caller switch the offline pipeline archive (`pso_offline.py`) off.
    """
    root = metal_dir()
    if root is None:
        return None
    sub = 'ios' if sdk.startswith('iphone') else 'macos'
    pats = (f'{sub}/bin/{name}.exe', f'{sub}/**/bin/{name}.exe', f'**/{sub}/**/{name}.exe',
            f'bin/{name}.exe', f'**/bin/{name}.exe', f'{name}.exe')
    for pat in pats:
        hits = sorted(glob.glob(str(root / pat), recursive=True))
        if hits:
            return Path(hits[0])
    return None


def metal_version() -> str:
    m = metal_tool('metal')
    if not m:
        return ''
    try:
        r = subprocess.run([str(m), '--version'], capture_output=True, text=True,
                           errors='replace', timeout=60, **no_window())
    except (OSError, subprocess.SubprocessError):
        return ''
    text = (r.stdout or '') + (r.stderr or '')
    line = next((ln.strip() for ln in text.splitlines() if ln.strip()), '')
    return line


# ---------------------------------------------------------------- cross-platform tools

def find_exe(name: str) -> Path | None:
    """A Windows build of a cross-platform tool (spirv-cross, zstd, glslangValidator).

    `toolchain.json` may name the folder (`spirv_cross_dir`), because the Vulkan SDK does not
    put its `Bin` on PATH by default.
    """
    d = setting(name.replace('-', '_') + '_dir')
    if d:
        for cand in (Path(d) / f'{name}.exe', Path(d) / 'Bin' / f'{name}.exe', Path(d) / name):
            if cand.is_file():
                return cand
    # the copy this app installed for itself (fetch.install_zstd): not on PATH, so which() alone
    # missed it and the row stayed red after a successful install
    own = tools_dir() / f'zstd-{ZSTD_VERSION}' / f'{name}.exe'
    if name == 'zstd' and own.is_file():
        return own
    if name in ('spirv-cross', 'glslangValidator'):
        env_key = 'NSPB_SPIRV_CROSS' if name == 'spirv-cross' else 'NSPB_GLSLANG_VALIDATOR'
        if env_bin := os.environ.get(env_key):
            p = Path(env_bin)
            if p.is_file():
                return p
        here = Path(__file__).resolve()
        roots = [os.environ.get('NSPB_REPO')]
        for anc in here.parents:
            roots.append(str(anc / 'engine'))
        try:
            from .. import engine as _eng
            roots.extend((_eng.bundled_engine(), _eng.engine_root(str(here.parents[3]))))
        except Exception:
            pass
        for r in roots:
            if r:
                p = Path(r) / 'dm' / 'gfx' / 'tools' / 'spirv_cross_bin' / f'{name}.exe'
                if p.is_file():
                    return p
    for cand in (f'{name}.exe', name):
        if w := shutil.which(cand):
            return Path(w)
    # The Vulkan SDK does not put Bin on PATH, and asking the user to write a JSON path was the
    # old answer to that — unusable for someone who just installed the SDK. Its layout is fixed:
    # %VULKAN_SDK%\Bin, else C:\VulkanSDK\<version>\Bin, newest first.
    if name in ('spirv-cross', 'glslangValidator'):
        roots = [os.environ.get('VULKAN_SDK', '')]
        base = Path(os.environ.get('ProgramFiles', r'C:\Program Files')) / 'VulkanSDK'
        if base.is_dir():
            try:
                roots += [str(base / v) for v in sorted((d.name for d in base.iterdir() if d.is_dir()),
                                                        key=lambda s: [int(x) for x in re.findall(r'\d+', s)] or [0],
                                                        reverse=True)]
            except OSError:
                pass
        for root in roots:
            if not root:
                continue
            for cand in (Path(root) / 'Bin' / f'{name}.exe', Path(root) / f'{name}.exe'):
                if cand.is_file():
                    return cand
    return None


def python_exe() -> str:
    return sys.executable


def std_font() -> Path | None:
    """A TTF with broad Unicode coverage, for the shared-font stand-in (`standard.ttf`).

    Upstream copies macOS's Arial Unicode. On Windows the closest system font is Arial Unicode
    MS when Office installed it, else Arial; both are accepted, and a game whose text needs
    CJK glyphs looks noticeably worse with plain Arial (documented in the README).
    """
    fonts = Path(os.environ.get('WINDIR', r'C:\Windows')) / 'Fonts'
    return _first_existing([setting('std_font'), fonts / 'ARIALUNI.TTF', fonts / 'arialuni.ttf',
                            fonts / 'msyh.ttc', fonts / 'arial.ttf'])


def letter_font() -> Path | None:
    """A bold face used to draw the button icons (`nintendo_ext.ttf`)."""
    fonts = Path(os.environ.get('WINDIR', r'C:\Windows')) / 'Fonts'
    return _first_existing([setting('letter_font'), fonts / 'ARLRDBD.TTF',
                            fonts / 'arialbd.ttf', fonts / 'arial.ttf'])


# ---------------------------------------------------------------- the real probes

def probe_compile(sdk: Path, clang: Path | None = None) -> tuple[bool, str]:
    """Compile a trivial ObjC file for the device and check the object is arm64 Mach-O.

    This is the check that makes the dependency panel trustworthy: a folder that merely looks
    like an SDK, or a clang without the AArch64 backend, fails here instead of twenty minutes
    into a build.
    """
    clang = clang or llvm_tool('clang')
    if not clang:
        return False, 'no clang.exe'
    src = '#import <Foundation/Foundation.h>\nint dm_probe(void) { return 42; }\n'
    with ascii_temp_dir('nspb-probe-') as td:
        c = Path(td) / 'probe.m'
        o = Path(td) / 'probe.o'
        c.write_text(src, encoding='utf-8')
        cmd = [str(clang), '-target', f'arm64-apple-ios{IOS_DEPLOYMENT}', '-isysroot', str(sdk),
               '-fobjc-arc', '-c', str(c), '-o', str(o)]
        try:
            r = subprocess.run(cmd, capture_output=True, text=True, errors='replace',
                               timeout=180, **no_window())
        except subprocess.TimeoutExpired:
            return False, 'clang timed out on the probe'
        except OSError as e:
            return False, f'cannot run {clang}: {e}'
        if r.returncode != 0:
            hint = explain_process_exit(r.returncode, clang)
            if hint:
                return False, hint
            tail = ((r.stderr or r.stdout or '').strip().splitlines() or ['no output'])[-1]
            return False, f'clang refused the probe (exit {r.returncode}, 0x{r.returncode & 0xFFFFFFFF:08x}): {tail[:300]}'
        try:
            head = o.read_bytes()[:32]
        except OSError as e:
            return False, f'clang wrote no object: {e}'
        if len(head) < 32:
            return False, 'clang wrote a truncated object'
        magic, cputype, _sub, filetype = struct.unpack_from('<IIII', head, 0)
        if magic != MACHO_MAGIC_64:
            return False, f'object magic 0x{magic:08x} is not 64-bit Mach-O (0xfeedfacf)'
        if cputype != CPU_TYPE_ARM64:
            return False, f'object cputype 0x{cputype:08x} is not arm64'
        if filetype != 1:   # MH_OBJECT
            return False, f'object filetype {filetype} is not MH_OBJECT'
        return True, f'arm64 Mach-O object, {o.stat().st_size} bytes'


def ascii_temp_dir(prefix: str = 'nspb-'):
    """A temporary directory whose path is pure ASCII, for tools that cannot open anything else.

    Apple's Windows ports of metal.exe and metallib.exe (LLVM-based) fail with
    "LLVM ERROR: Error opening '<path>'" when the path holds characters outside ASCII, and on a
    Chinese Windows the default TEMP is C:\\Users\\<中文名>\\AppData\\Local\\Temp — so the Metal
    probe failed on a machine where the toolchain was installed correctly (the report's two
    screenshots: everything green, Metal Toolchain found, then "metallib failed: LLVM ERROR").
    clang and ld64.lld handle the same path fine, which is why only this probe broke.

    Order: the normal TEMP when it is ASCII (the common case), then the public temp folder, then
    the drive root. The caller gets a TemporaryDirectory that it must keep open for the tool's
    lifetime; the fallbacks are only used when the default really cannot work.
    """
    import tempfile as _tf
    def ok(p: str) -> bool:
        try:
            p.encode('ascii')
            return True
        except UnicodeEncodeError:
            return False
    candidates = [tempfile.gettempdir()]
    if os.name == 'nt' or 'PUBLIC' in os.environ:
        pub = os.environ.get('PUBLIC', r'C:\Users\Public' if os.name == 'nt' else '')
        if pub:
            sep = '\\' if ('\\' in pub or (len(pub) >= 2 and pub[1] == ':')) else '/'
            candidates.append(pub.rstrip('\\/') + sep + 'Temp')
        if os.sep == '\\':
            candidates += [r'C:\Windows\Temp', r'C:\Temp']
    for allow_space in (False, True):
        for base in candidates:
            if not base or not ok(base) or (not allow_space and ' ' in base):
                continue
            if os.sep == '/' and not base.startswith('/'):
                continue
            try:
                os.makedirs(base, exist_ok=True)
                return _tf.TemporaryDirectory(prefix=prefix, dir=base)
            except OSError:
                continue
    # Nothing ASCII is writable: fall back to the default (created first — the caller may be on a
    # system where gettempdir() names a folder that does not exist yet) and let the tool say what
    # it says.
    default = tempfile.gettempdir()
    try:
        os.makedirs(default, exist_ok=True)
    except OSError:
        pass
    return _tf.TemporaryDirectory(prefix=prefix, dir=default)


def probe_metal(sdk: Path) -> tuple[bool, str]:
    """Compile a trivial MSL shader to AIR and then to a .metallib with the Windows tools."""
    metal = metal_tool('metal')
    metallib = metal_tool('metallib')
    if not metal or not metallib:
        return False, 'metal.exe and metallib.exe are not both present'
    src = ('#include <metal_stdlib>\nusing namespace metal;\n'
           'vertex float4 dm_probe_v(uint vid [[vertex_id]]) { return float4(0, 0, 0, 1); }\n')
    with ascii_temp_dir('nspb-metal-') as td:
        m = Path(td) / 'probe.metal'
        a = Path(td) / 'probe.air'
        lib = Path(td) / 'probe.metallib'
        m.write_text(src, encoding='utf-8')
        dep_maj = int(IOS_DEPLOYMENT.split('.')[0])
        maj = min(sdk_major(sdk_version(sdk)[0]) or dep_maj, dep_maj)
        tgt = f'air64-apple-ios{maj}.0'
        for cmd, what in (
            ([str(metal), '-target', tgt, '-fmetal-math-mode=relaxed', '-fpreserve-invariance', '-fwrapv', '-c', str(m), '-o', str(a)], 'metal'),
            ([str(metallib), str(a), '-o', str(lib)], 'metallib'),
        ):
            try:
                r = subprocess.run(cmd, capture_output=True, text=True, errors='replace',
                                   timeout=180, cwd=td, **no_window())
            except subprocess.TimeoutExpired:
                return False, f'{what} timed out'
            except OSError as e:
                return False, f'cannot run {cmd[0]}: {e}'
            if r.returncode != 0:
                if hint := explain_process_exit(r.returncode, cmd[0]):
                    return False, f'{what} failed: {hint}'
                out_text = (r.stderr or '') + '\n' + (r.stdout or '')
                tail = (out_text.strip().splitlines() or ['no output'])[-1]
                if re.search(r'unknown argument|unsupported option|invalid value .* in .*-target', out_text, re.I):
                    return (
                        False,
                        f'{what} failed ({tail[:220]}): installed Metal Developer Tools for Windows is too old — '
                        f'install Metal Developer Tools {METAL_TOOLS_VERSION} ({METAL_TOOLS_URL})',
                    )
                return False, f'{what} failed (exit {r.returncode}, 0x{r.returncode & 0xFFFFFFFF:08x}): {tail[:260]}'
        if not lib.is_file() or lib.stat().st_size == 0:
            return False, 'metallib wrote no output (empty library)'
        return True, f'{lib.stat().st_size} byte metallib for {tgt}'


def link_attempt_summary(r: subprocess.CompletedProcess) -> str:
    """One failed strategy: the exit code plus the output's last lines (all of them, not just
    one — '(no output)' alone was the report's whole diagnostic)."""
    lines = (r.stderr or r.stdout or '').strip().splitlines() or ['(no output)']
    tail = ' | '.join(l.strip() for l in lines[-3:])
    return f'exit {r.returncode} (0x{r.returncode & 0xFFFFFFFF:08x}): {tail[:500]}'


def link_failure_summary(attempts: list[tuple[str, str, list[str]]], lld_line: str,
                         base: list[str], sdk: Path,
                         verbose: list[str] | None = None,
                         t=None) -> str:
    """Every failed strategy, the linker's self-check, the exact command to try by hand, and —
    when the SDK lives under a non-ASCII path — the one hint that has fixed this exact shape
    before: ld64.lld's Windows port can fail to open narrow-char paths silently, while clang's
    front end (the compile probe) handles them fine. `t` is the model's translator: the hint is
    a localization key and must reach the panel translated, not as a raw key.
    """
    parts = [f'link failed {len(attempts)} ways; ld64.lld self-check: {lld_line[:140]}']
    for how, summary, _cmd in attempts:
        parts.append(f'{how}: {summary}')
    parts.append('try by hand: ' + ' '.join([*base, '-fuse-ld=lld', '-o', '%TEMP%\\probe.exe', '<probe.c>']))
    try:
        str(sdk).encode('ascii')
    except UnicodeEncodeError:
        if t: parts.append(t('dep.fix.nonascii'))
    if verbose:
        parts.append('verbose: ' + ' | '.join(verbose))
    return ' — '.join(parts)


def probe_link(sdk: Path, t=None) -> tuple[bool, str]:
    """Link a tiny executable for iOS and check it is an arm64 MH_EXECUTE with an iOS platform.

    Only the linker and the SDK's stubs are exercised, not the game's own code: an undefined
    symbol deep in a huge embed section would be a real bug, not a toolchain check.
    """
    clang = llvm_tool('clang')
    lld, note = ensure_ld64_lld()
    if not clang:
        return False, 'no clang.exe'
    if not lld:
        return False, note or 'no ld64.lld'

    # Step 0: run the linker by itself. A silent clang failure (the report: exit 1, no output on
    # either stream) cannot say whether the linker is broken or clang's drive of it is, and the
    # two have different fixes. lld --version is the smallest probe that separates them.
    try:
        v = subprocess.run([str(lld), '--version'], capture_output=True, text=True,
                           errors='replace', timeout=60, **no_window())
    except OSError as e:
        return False, f'cannot run {lld.name}: {e}'
    lld_self = (v.stdout or v.stderr or '').strip().splitlines()
    lld_line = lld_self[0] if lld_self else f'exit {v.returncode}, no output'
    if v.returncode != 0:
        return False, (f'{lld.name} does not run by itself (exit {v.returncode}): {lld_line[:200]}'
                       ' — reinstall LLVM-MinGW')
    # The link needs libSystem's stub from the SDK that a hollow or partial download lacks; its
    # absence reads as "undefined symbol: puts" (libc) at link time while the COMPILE probe
    # stays green (it needs headers only). Name it before blaming the linker. iOS executables
    # use LC_MAIN, so a real SDK ships no crt*.o at all — checking for one rejected complete SDKs.
    missing = [n for n, there in (
        ('usr/lib/libSystem.tbd', (sdk / 'usr' / 'lib' / 'libSystem.tbd').is_file()),
    ) if not there]
    if missing:
        return False, (f'SDK is missing {", ".join(missing)}: the download is incomplete — '
                       're-download the SDK in the app, or use the xip route (doctor --sdk-xip)')

    src = '#include <stdio.h>\nint main(void) { puts("probe"); return 0; }\n'
    with ascii_temp_dir('nspb-link-') as td:
        c = Path(td) / 'probe.c'
        out = Path(td) / 'probe'
        c.write_text(src, encoding='utf-8')
        target = f'-target arm64-apple-ios{IOS_DEPLOYMENT}'.split()
        base = [str(clang), *target, '-isysroot', str(sdk)]

        # Strategies, in order: the build's own shape first (build_app.link drives the linker
        # with -fuse-ld=lld and the linker's folder on PATH — if the probe cannot link that way,
        # neither can the build), then naming the linker directly, then -B as clang's last
        # resort. Each failure is kept; all three failing produces the full report.
        attempts: list[tuple[str, str, list[str]]] = []   # (strategy, summary, command)
        for how, extra, env in (
                ('fuse-ld (build-style)', ['-fuse-ld=lld'], None),
                ('ld-path', ['-fuse-ld=lld', f'--ld-path={lld}'], None),
                ('-B dir', [f'-B{lld.parent}', '-fuse-ld=lld'], None),
                # Apple's driver adds libSystem itself; a cross driver that does not leaves
                # every libc symbol undefined (the report: puts). Name it explicitly.
                ('explicit -lSystem', ['-fuse-ld=lld', '-lSystem'], None)):
            run_env = dict(os.environ)   # a child on Windows needs the full env (SystemRoot etc.)
            if extra[:1] == ['-fuse-ld=lld'] and how.startswith('fuse-ld'):
                run_env['PATH'] = str(lld.parent) + os.pathsep + run_env.get('PATH', '')
            cmd = [*base, *extra, '-o', str(out), str(c)]
            r = subprocess.run(cmd, capture_output=True, text=True, errors='replace',
                               timeout=180, env=run_env, **no_window())
            if r.returncode == 0:
                how_ok = how
                break
            attempts.append((how, link_attempt_summary(r), cmd))
        else:
            # One more run, verbose: the driver's own link command, the runtime libs it adds
            # (-lSystem, crt) and the library search paths — the three things that decide whether
            # libc (puts) resolves. Capped, since -v prints hundreds of lines.
            rv = subprocess.run([*base, '-fuse-ld=lld', '-v', '-o', str(out), str(c)],
                                capture_output=True, text=True, errors='replace',
                                timeout=180, env=dict(os.environ), **no_window())
            interesting = [l.strip() for l in (rv.stderr or rv.stdout or '').splitlines()
                           if any(k in l for k in ('-lSystem', 'crt', 'Library search',
                                                   'ld64.lld', 'error'))][:12]
            return False, link_failure_summary(attempts, lld_line, base, sdk,
                                               verbose=interesting, t=t)
        try:
            data = out.read_bytes()
        except OSError as e:
            return False, f'no executable written: {e}'
        if len(data) < 32:
            return False, 'linker wrote a truncated file'
        magic, cputype, _sub, filetype = struct.unpack_from('<IIII', data, 0)
        if magic != MACHO_MAGIC_64 or cputype != CPU_TYPE_ARM64:
            return False, f'not an arm64 Mach-O executable (magic 0x{magic:08x})'
        if filetype != MH_EXECUTE:
            return False, f'filetype {filetype} is not MH_EXECUTE'
        plat = macho_platform(data)
        if plat is not None and plat != PLATFORM_IOS:
            return False, f'platform {plat} is not iOS ({PLATFORM_IOS})'
        return True, f'arm64 MH_EXECUTE{"" if plat is None else f", platform {plat}"}, {len(data)} bytes ({how_ok})'


def macho_platform(data: bytes) -> int | None:
    """`LC_BUILD_VERSION`'s platform, or None when the binary has no such load command."""
    try:
        ncmds, _sizeofcmds = struct.unpack_from('<II', data, 16)
    except struct.error:
        return None
    off = 32
    for _ in range(ncmds):
        try:
            cmd, size = struct.unpack_from('<II', data, off)
        except struct.error:
            return None
        if cmd == 0x32:   # LC_BUILD_VERSION
            try:
                return struct.unpack_from('<I', data, off + 8)[0]
            except struct.error:
                return None
        if size < 8:
            return None
        off += size
    return None


# ---------------------------------------------------------------- the whole picture

def check_all(deep: bool = False, t=None) -> list[Probe]:
    """Every component, in the order the dependency panel shows them.

    `deep` adds the compile / link / Metal probes. They take a few seconds, so the panel runs
    them on a background thread; a shallow check is enough to say "not found" fast.
    """
    out: list[Probe] = []
    cfg = load_config()
    if '_error' in cfg:
        out.append(Probe('toolchain_json', 'toolchain.json', 'wrong', cfg['_error'],
                         'fix the JSON, or delete the file to fall back to auto-detection',
                         pinned='', required=False))

    # ---- .NET (the extractor and the shader translator both target net10.0)
    out.append(probe_dotnet())
    if vc := probe_vcredist():
        out.append(vc)

    # ---- LLVM. The verdict is the compile probe (clang_compiles), not --version: the report's
    # machine compiles fine and its --version exits non-zero silently, so a version-only check
    # kept a working toolchain red with "does not run". The version string is decoration; the
    # diagnostics ride along in the detail so the next report names the actual failure.
    root = llvm_dir()
    clang = llvm_tool('clang')
    llvm_compile: tuple[bool, str] | None = None
    if deep and clang:
        llvm_compile = clang_compiles(clang)
    if not root or not clang:
        out.append(Probe(
            'llvm', f'LLVM (clang {LLVM_MINGW_LLVM})', 'missing',
            'clang.exe not found', pinned=LLVM_MINGW_ASSETS['AMD64']['name'],
            extra={'download': LLVM_MINGW_ASSETS.get(_arch(), LLVM_MINGW_ASSETS['AMD64'])}))
    else:
        ver, diag = llvm_version(clang)
        if ver:
            out.append(Probe('llvm', 'LLVM (clang)', 'ok', str(clang), path=str(root), version=ver,
                             pinned=LLVM_MINGW_LLVM))
        elif llvm_compile is not None and llvm_compile[0]:
            # the compiler works; only its self-report does not. Green, with the oddity said out
            # loud — a toolchain the build can use must not read as broken.
            out.append(Probe('llvm', 'LLVM (clang)', 'ok',
                             f'{clang} compiles; --version could not be read: {diag}',
                             path=str(root), pinned=LLVM_MINGW_LLVM))
        else:
            detail = f'{clang} does not run: {diag or "no diagnostics (shallow check)"}'
            if llvm_compile is not None:
                detail += f'; compile probe: {llvm_compile[1]}'
            out.append(Probe('llvm', 'LLVM (clang)', 'wrong', detail,
                             pinned=LLVM_MINGW_LLVM, path=str(root)))

    # ---- the Mach-O linker, which llvm-mingw does not ship under its own name
    lld, lld_note = ensure_ld64_lld()
    if lld:
        out.append(Probe('lld', 'ld64.lld (Mach-O linker)', 'ok', str(lld), hint=lld_note))
    else:
        out.append(Probe('lld', 'ld64.lld (Mach-O linker)', 'missing', lld_note or 'not found',
                         pinned='ships with LLVM as ld.lld.exe; renamed automatically'))

    # ---- the SDK
    sdk = ios_sdk()
    if not sdk:
        out.append(Probe('ios_sdk', f'iPhoneOS SDK {SDK_PINNED[:-4]}', 'missing',
                         'no iPhoneOS*.sdk folder',
                         hint='Download it in the app, or point toolchain.json "ios_sdk" at one',
                         pinned=SDK_PINNED))
    else:
        ver, build = sdk_version(sdk)
        maj = sdk_major(ver)
        if maj >= 26:
            out.append(Probe('ios_sdk', 'iPhoneOS SDK', 'ok', str(sdk), path=str(sdk),
                             version=f'{ver} {build}'.strip(), pinned=SDK_PINNED))
        else:
            out.append(Probe('ios_sdk', 'iPhoneOS SDK', 'wrong',
                             f'{sdk} is iOS {ver or "?"}; the app needs 26.0 or later (Metal 4)',
                             pinned=SDK_PINNED, path=str(sdk), version=ver))
        want = os.environ.get(ENV_SDK_SHA)
        if want:
            got = sdk_tree_digest(sdk)
            out.append(Probe('ios_sdk_sha', 'iPhoneOS SDK digest', 'ok' if got == want.lower() else 'wrong',
                             got if got == want.lower() else f'{got} (expected {want.lower()})',
                             required=False))

    # ---- Metal
    mroot = metal_dir()
    mv = metal_version() if mroot else ''
    metal_ok = bool(metal_tool('metal') and metal_tool('metallib'))
    if metal_ok:
        out.append(Probe('metal', 'Metal Developer Tools', 'ok', str(mroot), path=str(mroot),
                         version=mv, pinned=METAL_TOOLS_VERSION))
    else:
        out.append(Probe('metal', 'Metal Developer Tools', 'missing',
                         f'not found under {mroot}' if mroot else 'metal.exe / metallib.exe not found',
                         hint=METAL_TOOLS_URL, pinned=METAL_TOOLS_VERSION))
    # metal-tt ships in some Windows Metal builds and not others: report which this one is
    out.append(Probe('metal_tt', 'metal-tt (pipeline archive)', 'ok' if metal_tool('metal-tt') else 'missing',
                     'available' if metal_tool('metal-tt') else
                     'not in this Metal Developer Tools build: the offline pipeline archive is disabled here',
                     required=False))

    # ---- the rest of the toolchain
    for name, label, hint, req in (
            ('spirv-cross', 'spirv-cross', 'Vulkan SDK for Windows (vulkan.lunarg.com), or a GitHub release', False),
            ('zstd', 'zstd', 'github.com/facebook/zstd/releases (zstd-*-win64.zip)', True),
            ('glslangValidator', 'glslangValidator', 'only OpenGL games need it (Vulkan SDK ships it)', False)):
        p = find_exe(name)
        out.append(Probe(name, label, 'ok' if p else 'missing', str(p or 'not found'),
                         hint=hint, required=req, path=str(p or '')))

    # ---- fonts
    f = std_font()
    out.append(Probe('std_font', 'standard font (STD_FONT)', 'ok' if f else 'missing', str(f or ''),
                     hint='any TTF with wide Unicode coverage', required=False, path=str(f or '')))

    if deep:
        if sdk and clang:
            # probe_compile itself ran already for the LLVM row (clang_compiles covers the bare
            # compiler); this one adds the SDK to the same probe shape the build uses
            ok, detail = probe_compile(sdk, clang)
            out.append(Probe('probe_compile', 'cross-compile probe', 'ok' if ok else 'wrong', detail))
            ok2, detail2 = probe_link(sdk, t=t)
            out.append(Probe('probe_link', 'cross-link probe', 'ok' if ok2 else 'wrong', detail2))
        if sdk and metal_ok:
            ok3, detail3 = probe_metal(sdk)
            out.append(Probe('probe_metal', 'Metal compile probe', 'ok' if ok3 else 'wrong', detail3))
    return out


def missing_required(probes: list[Probe]) -> list[Probe]:
    return [p for p in probes if p.required and not p.ok]


def _arch() -> str:
    """The llvm-mingw archive to use. Only x86-64 is published by this app.

    A Windows-on-ARM machine runs the x86-64 tools under emulation, which works but is slower;
    there is no ARM64 archive here on purpose (the device population is too small to justify a
    second 186 MB download). host_arch_note() says so in the dependency panel.
    """
    return 'AMD64'


def host_arch_note() -> str | None:
    """A line to show when the host is ARM64 and will run the x86-64 tools emulated."""
    if os.environ.get('PROCESSOR_ARCHITECTURE', '').upper() in ('ARM64', 'AARCH64'):
        return 'Windows on ARM: running the x86-64 toolchain under emulation (slower, works)'
    return None


def download_asset(arch: str | None = None) -> dict:
    a = LLVM_MINGW_ASSETS.get(arch or _arch(), LLVM_MINGW_ASSETS['AMD64'])
    return dict(a, url=f'https://github.com/mstorsjo/llvm-mingw/releases/download/'
                       f'{LLVM_MINGW_VERSION}/{a["name"]}')


def summary() -> str:
    """One line for the log: what was found, in the order it matters."""
    parts = []
    for p in check_all():
        if not p.required:
            continue
        mark = 'ok' if p.ok else p.state
        parts.append(f'{p.name}: {mark}{"" if not p.version else f" {p.version}"}')
    return '; '.join(parts)
