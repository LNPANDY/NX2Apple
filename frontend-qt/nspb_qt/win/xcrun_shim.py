"""`xcrun` for Windows: the subset of the interface the pipeline actually uses.

Mapped calls, and why each needs translating rather than just forwarding:

``xcrun -sdk iphoneos metal ...``
    Metal Developer Tools for Windows' `metal.exe`. Xcode's `-mios-version-min=X` is not
    understood there; the Windows compiler wants an explicit `-target air64-apple-iosX`, so the
    flag is rewritten. A macOS compile with no target gets `air64-apple-macos<version>`.
``xcrun -sdk ... metallib ...``
    `metallib.exe` of the matching toolchain.
``xcrun -sdk iphoneos clang ...``
    LLVM clang with `-target arm64-apple-ios<deployment> -isysroot <SDK>`. `/dev/null` becomes
    `NUL`, because `compile_check.py` uses `-o /dev/null`.
``xcrun [-sdk ...] --show-sdk-version | --show-sdk-build-version | --show-sdk-path``
    Read from the SDK's `SDKSettings.json` / `SystemVersion.plist`.
``xcrun -f <tool>``
    The path of the mapped tool, or exit 1.

Anything else exits 127 with a message naming the call, so an unmapped step shows up in the
build log as a missing tool instead of silently producing a wrong result.

`metal-tt` is resolved like any other tool: some Windows Metal builds ship it (32023.850 has
`bin/metal-tt.exe`), older ones do not. When it is absent the call exits 127 naming it, rather
than pretending it works and producing a half-written pipeline archive.
"""
from __future__ import annotations

import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

# Importable both as `nspb_qt.win.xcrun_shim` and as a plain script (the `.cmd` stand-in runs it
# by path, where there is no package context).
if __package__:
    from . import toolchain as tc
    from . import IOS_DEPLOYMENT as _IOS_DEPLOYMENT
else:                                        # pragma: no cover - script mode
    sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
    from nspb_qt.win import toolchain as tc
    from nspb_qt.win import IOS_DEPLOYMENT as _IOS_DEPLOYMENT

#: Metal targets used when the caller gave none. The iOS one matches what upstream passes as
#: `-mios-version-min=18.0` (a Metal language version, not the app's deployment target).
METAL_IOS_TARGET = '18.0'
METAL_MACOS_TARGET = '15.0'

# CreateProcess takes at most 32767 characters of command line. OpenGL shader builds pass every
# compiled .air file to metallib in one call, which goes over it (WinError 206). Past this size
# the arguments go into a response file, which metallib.exe reads with `@file`.
MAX_COMMAND_LINE = 24000


def response_file_args(args: list[str], rsp: Path, limit: int = MAX_COMMAND_LINE) -> list[str]:
    """Return `args` as they are, or the program plus `@rsp` when the command line is too long.

    Each argument is double-quoted with forward slashes so LLVM's response file reader does not
    treat Windows backslashes as escape characters.
    """
    if sum(len(a) + 1 for a in args) <= limit:
        return args
    lines = []
    for a in args[1:]:
        a = a.replace('\\', '/').replace('"', '\\"')
        lines.append(f'"{a}"')
    rsp.write_text('\n'.join(lines) + '\n', encoding='utf-8')
    return [args[0], f'@{rsp.as_posix()}']


def metal_args(sdk: str, args: list[str]) -> list[str]:
    """Translate Xcode's Metal flags into what the Windows Metal compiler accepts.

    The important one is the target: the Windows `metal.exe` has no implicit OS, so a compile
    without `-target` produces AIR for the host and `metallib` then refuses to link it.
    `-isysroot <sdk>` is stripped because Windows `metal.exe` bundles its own Metal headers and
    splits space-bearing sysroot paths (e.g. `NS Port Builder\\sdks\\...`) inside its frontend.
    """
    out: list[str] = []
    has_target = False
    i = 0
    while i < len(args):
        a = args[i]
        if a == '-isysroot' and i + 1 < len(args):
            i += 2
            continue
        if a.startswith('-isysroot') and len(a) > len('-isysroot'):
            i += 1
            continue
        if a.startswith('-mios-version-min='):
            out += ['-target', f'air64-apple-ios{a.split("=", 1)[1]}']
            has_target = True
            i += 1
            continue
        if a.startswith(('-mmacosx-version-min=', '-mmacos-version-min=')):
            out += ['-target', f'air64-apple-macos{a.split("=", 1)[1]}']
            has_target = True
            i += 1
            continue
        if a in ('-target', '--target') or a.startswith(('-target=', '--target=')):
            has_target = True
        out.append(a)
        i += 1
    if not has_target and not any(a in ('--version', '-v', '--help', '-version') for a in out):
        tgt = (f'air64-apple-ios{tc.setting("metal_ios_target", METAL_IOS_TARGET)}'
               if sdk.startswith('iphone')
               else f'air64-apple-macos{tc.setting("metal_macos_target", METAL_MACOS_TARGET)}')
        out = ['-target', tgt] + out
    return out


def clang_args(args: list[str]) -> list[str]:
    sdk = tc.ios_sdk()
    if not sdk:
        _die('no iPhoneOS SDK (download one in the app, or set "ios_sdk" in toolchain.json)')
    fixed = ['NUL' if a == '/dev/null' else a for a in args]
    dep = tc.setting('ios_deployment', _IOS_DEPLOYMENT)
    return ['-target', f'arm64-apple-ios{dep}', '-isysroot', str(sdk)] + fixed


def _sdk_info(sdk: str, what: str) -> str:
    if sdk.startswith('iphone'):
        p = tc.ios_sdk()
        if not p:
            _die(f'no iPhoneOS SDK for {what}')
        ver, build = tc.sdk_version(p)
        table = {'--show-sdk-path': str(p), '--show-sdk-version': ver,
                 '--show-sdk-build-version': build}
        if what in table:
            return table[what]
        _die(f'unsupported query {what}')
    # macOS: there is no macOS SDK here. The Metal tools' own folder name identifies the
    # toolchain for the caches that key on it.
    root = tc.metal_dir()
    if what == '--show-sdk-path':
        return str(root or '')
    if what == '--show-sdk-version':
        return 'windows-metal-tools'
    if what == '--show-sdk-build-version':
        return root.name if root else 'missing'
    _die(f'unsupported query {what}')


TOOL_MAP = {
    'strip': 'llvm-strip', 'nm': 'llvm-nm', 'otool': 'llvm-otool', 'lipo': 'llvm-lipo',
    'objdump': 'llvm-objdump', 'ar': 'llvm-ar', 'libtool': 'llvm-ar', 'ranlib': 'llvm-ranlib',
    'dsymutil': 'llvm-dsymutil',
}


def find(sdk: str, tool: str) -> Path | None:
    """The Windows executable standing in for one xcrun tool."""
    if tool in ('metal', 'metallib', 'metal-objdump', 'metal-ar', 'metal-pack'):
        return tc.metal_tool(tool, sdk)
    if tool in ('clang', 'clang++'):
        return tc.llvm_tool('clang')
    if tool in ('ld', 'ld64', 'ld64.lld'):
        lld, _note = tc.ensure_ld64_lld()
        return lld
    if tool == 'swiftc':
        return None            # no Swift toolchain: win/ios/Launcher.m replaces Launcher.swift
    if tool == 'actool':
        return None            # the asset catalog is replaced by loose PNGs
    if tool == 'metal-tt':
        # Some Windows Metal builds do ship it (32023.850 has bin/metal-tt.exe), older ones do
        # not. Return what is actually there so the offline pipeline archive runs when it can.
        return tc.metal_tool('metal-tt')
    if tool in TOOL_MAP:
        return tc.llvm_tool(TOOL_MAP[tool])
    return tc.llvm_tool(tool)


def _die(msg: str, code: int = 127) -> None:
    print(f'xcrun (Windows): {msg}', file=sys.stderr)
    raise SystemExit(code)


def _needs_staging(arg: str) -> bool:
    """Whether `arg` contains spaces or non-ASCII characters that break `metal.exe` / `metallib.exe`."""
    return ' ' in arg or not arg.isascii()


def _safe_suffix(p: Path, default: str) -> str:
    name = p.name
    for ext in ('.metallib', '.mtl4a', '.air', '.pch', '.metal', '.dia', '.h'):
        if name.endswith(ext) or f'{ext}.' in name:
            return ext
    sfx = p.suffix
    return sfx if (sfx and not _needs_staging(sfx)) else default


_PCH_STAGE_MAX_KEEP = 16
_PCH_STAGE_MAX_AGE_SECS = 24 * 3600


def _metal_output_path(args: list[str]) -> Path | None:
    """Return the output path specified by `-o <path>` or `-o<path>` in `args`."""
    for i, a in enumerate(args):
        if a == '-o' and i + 1 < len(args):
            return Path(args[i + 1])
        if a.startswith('-o') and len(a) > 2:
            return Path(a[2:])
    return None


def _is_pch_compile(args: list[str]) -> bool:
    """True when `args` compile a Metal precompiled header (`-x metal-header` or `-o *.pch`)."""
    for i, a in enumerate(args):
        if a == '-x' and i + 1 < len(args) and args[i + 1] == 'metal-header':
            return True
        if a == '-xmetal-header':
            return True
    out = _metal_output_path(args)
    return out is not None and out.suffix.lower() == '.pch'


def _needs_metal_staging(rest: list[str]) -> bool:
    """Whether `metal` invocation needs `_run_metal_staged` (spaces/non-ASCII or `.metallib` compile+link)."""
    if '-o' not in rest:
        return False
    if any(_needs_staging(x) for x in rest):
        return True
    out = _metal_output_path(rest)
    return (
        '-c' not in rest
        and not _is_pch_compile(rest)
        and out is not None
        and out.suffix.lower() == '.metallib'
    )


def _cleanup_stale_pch_dirs(base: Path, *, keep_name: str = '', max_keep: int = _PCH_STAGE_MAX_KEEP) -> None:
    """Remove expired `nspb-pch-*` staging directories whose `.pch` origin no longer exists."""
    now = time.time()
    surviving: list[tuple[float, Path]] = []
    try:
        entries = list(base.iterdir())
    except OSError:
        return
    for d in entries:
        if not d.is_dir() or d.is_symlink() or not d.name.startswith('nspb-pch-') or d.name == keep_name:
            continue
        origin_file = d / '.origin'
        remove = False
        try:
            mtime = d.stat().st_mtime
        except OSError:
            continue
        if origin_file.is_file():
            try:
                origin_target = origin_file.read_text(encoding='utf-8', errors='replace').strip()
            except OSError:
                origin_target = ''
            if not origin_target or not Path(origin_target).is_file():
                remove = True
        elif now - mtime > _PCH_STAGE_MAX_AGE_SECS:
            remove = True
        if remove:
            shutil.rmtree(d, ignore_errors=True)
        else:
            surviving.append((mtime, d))
    if len(surviving) > max_keep:
        surviving.sort(key=lambda item: item[0])
        for _mtime, old_dir in surviving[: len(surviving) - max_keep]:
            shutil.rmtree(old_dir, ignore_errors=True)


def _persistent_pch_stage_dir(out_target: Path) -> Path:
    """Return a pure-ASCII staging folder that persists `prefix.h` while `out_target` (.pch) exists.

    Metal writes the source header's path into the `.pch` AST validation table. Deleting the staged
    `prefix.h` as soon as `.pch` finishes causes every subsequent `-include-pch` compile to fail with
    `malformed or corrupted AST file: could not find file '.../prefix.h'`.
    """
    with tc.ascii_temp_dir('nspb-probe-') as probe_dir:
        ascii_base = Path(probe_dir).parent
    digest = hashlib.sha256(os.path.normcase(str(out_target)).encode('utf-8')).hexdigest()[:16]
    stage_dir = ascii_base / f'nspb-pch-{digest}'
    _cleanup_stale_pch_dirs(ascii_base, keep_name=stage_dir.name)
    shutil.rmtree(stage_dir, ignore_errors=True)
    stage_dir.mkdir(parents=True, exist_ok=True)
    return stage_dir


def _run_metal_staged(sdk: str, tool: str, exe: Path, rest: list[str]) -> int:
    """Run `metal.exe` or `metallib.exe` in a pure-ASCII, space-free staging directory.

    Apple's Windows `metal.exe` and `metallib.exe` split input paths on spaces when forwarding
    them to their internal frontend and fail with `LLVM ERROR: Error opening '<path>'` when any
    input or output path contains non-ASCII characters (such as Chinese folder names). Staging
    inputs and outputs in a pure-ASCII `cwd` with plain filenames (`in_0.metal`, `out.air`,
    `out.metallib`) keeps every argument passed to `metal.exe` and `metallib.exe` completely
    ASCII and space-free.
    """
    idx = rest.index('-o')
    if idx + 1 >= len(rest):
        _die('missing output path after -o')
    out_target = Path(rest[idx + 1]).resolve()
    is_pch = (tool == 'metal' and _is_pch_compile(rest))
    compile_and_link = (tool == 'metal' and '-c' not in rest and not is_pch)

    def _execute_in(td_path: Path) -> int:
        td = str(td_path)
        staged: list[str] = []
        in_idx = 0
        i = 0
        while i < len(rest):
            if i == idx:
                i += 2  # skip '-o' and its output path; added back below with a local name
                continue
            a = rest[i]
            if a == '-include-pch' and i + 1 < len(rest):
                pch_arg = rest[i + 1]
                pch_p = Path(pch_arg)
                resolved_pch = str(pch_p.resolve()) if pch_p.exists() else ''
                if resolved_pch and not _needs_staging(resolved_pch):
                    staged.extend(['-include-pch', resolved_pch])
                elif not _needs_staging(pch_arg) and pch_p.is_absolute():
                    staged.extend(['-include-pch', pch_arg])
                else:
                    local_pch = pch_p.name if not _needs_staging(pch_p.name) else f'in_{in_idx}.pch'
                    in_idx += 1
                    if pch_p.is_file():
                        shutil.copyfile(pch_p, td_path / local_pch)
                        for hdr in pch_p.parent.glob('*.h'):
                            if hdr.is_file() and not _needs_staging(hdr.name):
                                shutil.copyfile(hdr, td_path / hdr.name)
                    staged.extend(['-include-pch', local_pch])
                i += 2
                continue
            if not a.startswith('-') and (a.endswith(('.metal', '.air', '.dia', '.pch', '.h', '.mtl4a'))
                                          or (_needs_staging(a) and Path(a).is_file())):
                src_p = Path(a)
                if src_p.suffix.lower() == '.h' and not _needs_staging(src_p.name) and not (td_path / src_p.name).exists():
                    local_name = src_p.name
                else:
                    local_name = f'in_{in_idx}{_safe_suffix(src_p, ".in")}'
                in_idx += 1
                if src_p.is_file():
                    dst_p = td_path / local_name
                    if tool == 'metal-pack':
                        try:
                            os.link(src_p, dst_p)
                        except OSError:
                            shutil.copyfile(src_p, dst_p)
                    else:
                        shutil.copyfile(src_p, dst_p)
                staged.append(local_name)
            else:
                staged.append(a)
            i += 1
        try:
            if compile_and_link and out_target.suffix.lower() == '.metallib':
                ml_exe = find(sdk, 'metallib')
                if not ml_exe:
                    _die(f'no Windows tool for `xcrun -sdk {sdk} metallib`')
                r1 = subprocess.run([str(exe), *staged, '-c', '-o', 'out.air'], cwd=td)
                if r1.returncode != 0:
                    return r1.returncode
                r2 = subprocess.run([str(ml_exe), 'out.air', '-o', 'out.metallib'], cwd=td)
                if r2.returncode != 0:
                    return r2.returncode
                out_local = td_path / 'out.metallib'
            else:
                local_out_name = 'out' + _safe_suffix(out_target, '.out')
                cmd = [str(exe), *staged, '-o', local_out_name]
                if tool == 'metallib':
                    cmd = response_file_args(cmd, td_path / 'metallib.rsp')
                r = subprocess.run(cmd, cwd=td)
                if r.returncode != 0:
                    return r.returncode
                out_local = td_path / local_out_name
            if out_local.is_file():
                out_target.parent.mkdir(parents=True, exist_ok=True)
                if tool == 'metal-pack' or out_target.suffix.lower() == '.mtl4a':
                    try:
                        os.replace(out_local, out_target)
                    except OSError:
                        shutil.copyfile(out_local, out_target)
                        out_local.unlink(missing_ok=True)
                else:
                    shutil.copyfile(out_local, out_target)
                if is_pch:
                    (td_path / '.origin').write_text(str(out_target), encoding='utf-8')
                    out_local.unlink(missing_ok=True)
            return 0
        except OSError as e:
            _die(f'cannot start {exe}: {e}')

    if is_pch:
        pch_dir = _persistent_pch_stage_dir(out_target)
        rc = _execute_in(pch_dir)
        if rc != 0:
            shutil.rmtree(pch_dir, ignore_errors=True)
        return rc

    with tc.ascii_temp_dir('nspb-metal-') as td:
        return _execute_in(Path(td))


def main(argv: list[str] | None = None) -> int:
    sdk = 'macosx'
    a = list(sys.argv[1:] if argv is None else argv)
    if len(a) == 2 and a[0] == '--args-file':
        args_path = Path(a[1])
        try:
            a = json.loads(args_path.read_text(encoding='utf-8'))
        finally:
            try:
                args_path.unlink(missing_ok=True)
            except OSError:
                pass
    while a and a[0].startswith('-'):
        if a[0] in ('-sdk', '--sdk') and len(a) > 1:
            sdk = a[1]
            a = a[2:]
        elif a[0] in ('--show-sdk-version', '--show-sdk-build-version', '--show-sdk-path'):
            print(_sdk_info(sdk, a[0]))
            return 0
        elif a[0] in ('-r', '--run', '--kill-cache'):
            a = a[1:]
        elif a[0] in ('-f', '--find'):
            if len(a) < 2:
                _die('-f needs a tool name')
            t = find(sdk, a[1])
            print(t or '')
            return 0 if t else 1
        elif a[0] == '--version':
            print('xcrun (nspb Windows shim)')
            return 0
        else:
            _die('unsupported option ' + a[0])
    if not a:
        _die('no tool named')
    tool, rest = a[0], a[1:]
    exe = find(sdk, tool)
    if not exe:
        _die(f'no Windows tool for `xcrun -sdk {sdk} {tool}`'
             + (' (this Metal Developer Tools build has no metal-tt.exe)' if tool == 'metal-tt' else
                ' (the app is built with clang + ld64.lld, not Swift or actool)'
                if tool in ('swiftc', 'actool') else
                ' (see the Windows build section of frontend-qt/README.md)'))
    if tool == 'metal':
        rest = metal_args(sdk, rest)
        if _needs_metal_staging(rest):
            return _run_metal_staged(sdk, tool, exe, rest)
    elif tool == 'metallib':
        if '-o' in rest and any(_needs_staging(x) for x in rest):
            return _run_metal_staged(sdk, tool, exe, rest)
        if sum(len(x) + 1 for x in [str(exe), *rest]) > MAX_COMMAND_LINE:
            with tc.ascii_temp_dir('nspb-metallib-') as td:
                cmd = response_file_args([str(exe), *rest], Path(td) / 'metallib.rsp')
                try:
                    return subprocess.run(cmd).returncode
                except OSError as e:
                    _die(f'cannot start {exe}: {e}')
    elif tool == 'metal-pack':
        if '-o' in rest and any(_needs_staging(x) for x in rest):
            return _run_metal_staged(sdk, tool, exe, rest)
    elif tool == 'clang':
        rest = clang_args(rest)
    try:
        return subprocess.run([str(exe)] + rest).returncode
    except OSError as e:
        _die(f'cannot start {exe}: {e}')


if __name__ == '__main__':
    os.environ['NSPB_SHIM_OFF'] = '1'
    raise SystemExit(main())
