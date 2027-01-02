"""Regression tests for Windows Oodle hardening (#2079 / #2027).

Covers:
1. Multiline `[RED]` + `[dm]` host diagnostic preservation in `driver.py` without misleading
   Mac-host fallback copy when `oodle_emu.py` failed during decompression.
2. Generous `_call_timeout_us` budget for multi-megabyte Oodle Kraken blocks (e.g. 5.6 MB GFPAK).
3. `oodle_emu.serve()` resilience to non-`EmuError` exceptions and dirty `.data` restore on failure.
4. `shim.py` `split.compression.oodle_ask` exit-code capture and bounded auto-restart on host death.
5. Memory-aware Windows Oodle worker concurrency cap in `driver.py`.
6. Port of upstream `hle_oodle.c:oodle_silence_printf` (direct + GOT + fail-closed conflict).
"""
from __future__ import annotations

import io
import os
import stat
import struct
import subprocess
import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
QT = HERE.parent
ROOT = QT.parent
ENGINE = ROOT / 'engine'
sys.path.insert(0, str(QT))

from nspb_qt.win import arm64_emu as E  # noqa: E402
from nspb_qt.win import driver  # noqa: E402
from nspb_qt.win import oodle_emu as OE  # noqa: E402
from nspb_qt.win import shim  # noqa: E402


def _enc_adrp(rd: int, pc: int, target: int) -> int:
    delta = (target & ~0xFFF) - (pc & ~0xFFF)
    imm = delta >> 12
    immlo = imm & 0x3
    immhi = (imm >> 2) & 0x7FFFF
    return 0x90000000 | (immlo << 29) | (immhi << 5) | (rd & 31)


def _enc_add_imm(rd: int, rn: int, imm12: int) -> int:
    return 0x91000000 | ((imm12 & 0xFFF) << 10) | ((rn & 31) << 5) | (rd & 31)


def _enc_ldr_uoff64(rt: int, rn: int, byte_off: int) -> int:
    assert (byte_off & 7) == 0
    return 0xF9400000 | (((byte_off >> 3) & 0xFFF) << 10) | ((rn & 31) << 5) | (rt & 31)


def _enc_cbz(rt: int, pc: int, target: int) -> int:
    rel = (target - pc) // 4
    return 0xB4000000 | ((rel & 0x7FFFF) << 5) | (rt & 31)


def _make_printf_test_module(mode: str = 'direct_ldr') -> tuple[E.Module, int, int]:
    """Build a synthetic in-memory Module exercising `oodle_silence_printf` patterns."""
    ro_off = 0x1000
    data_off = 0x2000
    text_end = 0x400
    base = 0x0800_0000
    img = bytearray(0x3000)

    # Read-only string matching `oodlelzcompressors.cpp`
    str_off = ro_off + 0x40
    s_bytes = b'c:/oodle/oodlelzcompressors.cpp\x00'
    img[str_off:str_off + len(s_bytes)] = s_bytes

    # Printable default printf target inside .text (4-byte aligned)
    default_printf_addr = base + 0x200
    slot_off = data_off + 0x100
    struct.pack_into('<Q', img, slot_off, default_printf_addr)

    fn_start = 0x40
    words: list[int] = []
    pc = fn_start

    def emit(w: int) -> None:
        nonlocal pc
        words.append(w)
        pc += 4

    if mode == 'direct_ldr':
        emit(_enc_adrp(9, pc, slot_off))
        emit(_enc_ldr_uoff64(8, 9, slot_off & 0xFFF))
        cbz_pc = pc
        emit(_enc_cbz(8, cbz_pc, cbz_pc + 16))
        emit(_enc_adrp(0, pc, str_off))
        emit(_enc_add_imm(0, 0, str_off & 0xFFF))
        emit(0xD503201F)  # nop
        emit(0xD65F03C0)  # ret
    elif mode == 'direct_add':
        emit(_enc_adrp(9, pc, slot_off))
        emit(_enc_add_imm(10, 9, slot_off & 0xFFF))
        emit(_enc_ldr_uoff64(8, 10, 0))
        cbz_pc = pc
        emit(_enc_cbz(8, cbz_pc, cbz_pc + 16))
        emit(_enc_adrp(0, pc, str_off))
        emit(_enc_add_imm(0, 0, str_off & 0xFFF))
        emit(0xD503201F)
        emit(0xD65F03C0)
    elif mode == 'got':
        got_off = ro_off + 0x200
        struct.pack_into('<Q', img, got_off, base + slot_off)
        emit(_enc_adrp(9, pc, got_off))
        emit(_enc_ldr_uoff64(10, 9, got_off & 0xFFF))
        emit(_enc_ldr_uoff64(8, 10, 0))
        cbz_pc = pc
        emit(_enc_cbz(8, cbz_pc, cbz_pc + 16))
        emit(_enc_adrp(0, pc, str_off))
        emit(_enc_add_imm(0, 0, str_off & 0xFFF))
        emit(0xD503201F)
        emit(0xD65F03C0)
    elif mode == 'conflict':
        slot2_off = data_off + 0x180
        struct.pack_into('<Q', img, slot2_off, default_printf_addr)
        # Site 1 -> slot_off
        emit(_enc_adrp(9, pc, slot_off))
        emit(_enc_ldr_uoff64(8, 9, slot_off & 0xFFF))
        cbz1 = pc
        emit(_enc_cbz(8, cbz1, cbz1 + 12))
        emit(_enc_adrp(0, pc, str_off))
        emit(_enc_add_imm(0, 0, str_off & 0xFFF))
        # Site 2 -> slot2_off (disagreeing slot!)
        emit(_enc_adrp(9, pc, slot2_off))
        emit(_enc_ldr_uoff64(8, 9, slot2_off & 0xFFF))
        cbz2 = pc
        emit(_enc_cbz(8, cbz2, cbz2 + 12))
        emit(_enc_adrp(0, pc, str_off))
        emit(_enc_add_imm(0, 0, str_off & 0xFFF))
        emit(0xD65F03C0)
    else:
        raise ValueError(mode)

    struct.pack_into(f'<{len(words)}I', img, fn_start, *words)

    # Minimal .eh_frame_hdr with 2 entries: fn_start and text_end
    mod0_off = 0x300
    eh_off = 0x340
    struct.pack_into('<I', img, 4, mod0_off)
    struct.pack_into('<4siiiiii', img, mod0_off, b'MOD0', 0, 0, 0, eh_off - mod0_off, 0, 0)
    # version=1, penc=udata4(0x03), cenc=udata4(0x03), tenc=udata4(0x03)
    struct.pack_into('<BBBB', img, eh_off, 1, 0x03, 0x03, 0x03)
    struct.pack_into('<II', img, eh_off + 4, 0, 2)
    struct.pack_into('<IIII', img, eh_off + 12, fn_start, 0, text_end, 0)

    mod = E.Module(
        'main',
        None,
        base,
        preloaded=(img, text_end, ro_off, data_off, mod0_off, {}),
    )
    return mod, fn_start, slot_off


class WinOodleHardeningTests(unittest.TestCase):
    """Verify all five #2079 / #2027 Windows Oodle reliability improvements."""

    def test_driver_multiline_red_extract_preserves_dm_lines_and_reports_win_emu_failure(self) -> None:
        log_text = (
            'progress: 0/94\n'
            '[RED] bin/archive/field/model/pack/ha_area00_s03_q.gfpak: '
            "the game's decoder in the Mac host failed on a 745089 -> 5599344 byte stream; "
            '---- host output ----\n'
            '[dm] DM_OODLE_SERVE: OodleLZ_Decompress (emulated ARM64 at main+0xcc8750, '
            'win/oodle_emu.py), requests on stdin\n'
            '[dm] [RED] DM_OODLE_SERVE: request 12: emulation timed out at main+0xcc8900 '
            '(limit 35000 ms)\n'
            '[dm] DM_OODLE_SERVE: host process exited with code -1073741819 (0xc0000005)\n'
            ' (its shaders are left out)\n'
            '[RED] 434 file(s) could not be read, their shaders are left out\n'
        )
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            partial = root / 'pkg.partial'
            (partial / 'pkg').mkdir(parents=True)
            log_path = root / 'shader_split.log'
            log_path.write_text(log_text, encoding='utf-8')

            mod = types.ModuleType('fake_upstream')
            mod.BuildError = RuntimeError
            mod.say = lambda *a, **k: None
            mod.run = lambda *a, **k: 0
            mod.rmtree = lambda p: None
            mod.PROG = types.SimpleNamespace(
                stage=lambda *a, **k: None,
                set=lambda *a, **k: None,
                end=lambda *a, **k: None,
                add=lambda *a, **k: None,
            )
            with mock.patch.object(driver, '_UPSTREAM_RUN', None):
                driver.patch(mod, ENGINE)
                with self.assertRaises(RuntimeError) as ctx:
                    mod.run(
                        [sys.executable, str(ENGINE / 'dm/gfx/tools/shader_split.py'),
                         'romfs', 'main', str(partial / 'pkg'), str(partial / 'tables/shader_map.tsv')],
                        log_path,
                    )
            msg = str(ctx.exception)
            self.assertIn('ha_area00_s03_q.gfpak', msg)
            self.assertIn('emulated ARM64 at main+0xcc8750', msg)
            self.assertIn('emulation timed out at main+0xcc8900', msg)
            self.assertIn('0xc0000005', msg)
            self.assertNotIn('must be decoded by booting the game\'s own arm64 code in a Mac host', msg)
            # Our appended Windows guidance must contain no semicolons
            appended = msg.split('0xc0000005)', 1)[-1]
            self.assertNotIn(';', appended)
            self.assertNotIn('；', appended)

    def test_oodle_call_timeout_gives_generous_budget_for_5mb_kraken(self) -> None:
        # 5,599,344 B (~5.34 MiB) GFPAK Kraken entry must get >= 100 s (was 35 s in v1.5.9)
        self.assertGreaterEqual(OE._call_timeout_us(5_599_344), 100_000_000)
        self.assertGreaterEqual(OE._call_timeout_us(0), 60_000_000)
        self.assertGreaterEqual(OE._MAX_CALL_TIMEOUT_US, 600_000_000)

    def test_oodle_serve_catches_non_emu_exceptions_and_stays_alive(self) -> None:
        class _FlakyDec:
            kind = 'OodleLZ_Decompress'
            using_native_dll = False
            mod_name = 'main'
            off = 0x1000
            native_dll = None

            def __init__(self) -> None:
                self.calls = 0

            def run(self, comp: bytes, rl: int, *, legacy_lzna: bool = False) -> bytes | None:
                self.calls += 1
                if self.calls == 1:
                    raise MemoryError('simulated host allocation failure')
                if self.calls == 2:
                    raise RuntimeError('simulated unexpected UcError')
                return b'OK12'[:rl]

        req0 = struct.pack('<QQ', 4, 4) + b'AAAA'
        req1 = struct.pack('<QQ', 4, 4) + b'BBBB'
        req2 = struct.pack('<QQ', 4, 4) + b'CCCC'
        fake_in = types.SimpleNamespace(buffer=io.BytesIO(req0 + req1 + req2))
        out_buf = io.BytesIO()
        fake_out = types.SimpleNamespace(buffer=out_buf)
        err_buf = io.StringIO()

        dec = _FlakyDec()
        with mock.patch.object(sys, 'stdin', fake_in), \
                mock.patch.object(sys, 'stdout', fake_out), \
                mock.patch.object(sys, 'stderr', err_buf):
            rc = OE.serve(dec)  # type: ignore[arg-type]

        self.assertEqual(rc, 1)
        self.assertEqual(dec.calls, 3)
        raw = out_buf.getvalue()
        # Request 0 -> 0, Request 1 -> 0, Request 2 -> 4 + b'OK12'
        r0, r1, r2 = struct.unpack_from('<QQQ', raw, 0)
        self.assertEqual((r0, r1, r2), (0, 0, 4))
        self.assertEqual(raw[24:], b'OK12')
        err_text = err_buf.getvalue()
        self.assertIn('MemoryError', err_text)
        self.assertIn('RuntimeError', err_text)

    def test_shim_oodle_ask_records_exit_code_and_auto_restarts_bounded(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            old_local = os.environ.get('LOCALAPPDATA')
            os.environ['LOCALAPPDATA'] = str(root / 'local')
            try:
                env = shim.build_env(python_exe=sys.executable)
                sd = shim.shim_dir()
                sc = (sd / 'sitecustomize.py').read_text(encoding='utf-8').replace(
                    "if os.name == 'nt'", "if True", 1)
                (sd / 'sitecustomize.py').write_text(sc, encoding='utf-8')

                # Fake host script that dies silently with exit 42 on run #1, then succeeds on run #2.
                counter_file = root / 'runs.txt'
                flaky_host = root / 'fake_host.py'
                flaky_host.write_text(
                    '#!/usr/bin/env python3\n'
                    'import os, struct, sys\n'
                    f'cf = {str(counter_file)!r}\n'
                    'n = int(open(cf).read()) if os.path.exists(cf) else 0\n'
                    'open(cf, "w").write(str(n + 1))\n'
                    'print("[dm] DM_OODLE_SERVE: fake host ready", file=sys.stderr, flush=True)\n'
                    'hdr = sys.stdin.buffer.read(16)\n'
                    'if not hdr: sys.exit(0)\n'
                    'cl, rl = struct.unpack("<QQ", hdr)\n'
                    '_ = sys.stdin.buffer.read(cl)\n'
                    'if n == 0:\n'
                    '    os._exit(42)\n'
                    'sys.stdout.buffer.write(struct.pack("<Q", rl) + (b"Z" * rl))\n'
                    'sys.stdout.buffer.flush()\n',
                    encoding='utf-8',
                )
                flaky_host.chmod(flaky_host.stat().st_mode | stat.S_IXUSR)

                # Always-crashing host script (exit 139) to verify restart limit + exit-code log.
                crash_counter = root / 'crash_runs.txt'
                crash_host = root / 'crash_host.py'
                crash_host.write_text(
                    '#!/usr/bin/env python3\n'
                    'import os, sys\n'
                    f'cf = {str(crash_counter)!r}\n'
                    'n = int(open(cf).read()) if os.path.exists(cf) else 0\n'
                    'open(cf, "w").write(str(n + 1))\n'
                    'print("[dm] DM_OODLE_SERVE: crash host ready", file=sys.stderr, flush=True)\n'
                    'os._exit(139)\n',
                    encoding='utf-8',
                )
                crash_host.chmod(crash_host.stat().st_mode | stat.S_IXUSR)

                # Case 1: first host dies silently -> auto-restarts once and decodes cleanly.
                env1 = dict(env)
                env1['DM_OODLE_HOST'] = str(flaky_host)
                env1['DM_OODLE_MODULES'] = str(root)
                probe1 = (
                    f'import sys; sys.path.insert(0, {str(ENGINE / "dm/gfx/tools")!r}); '
                    f'sys.path.insert(0, {str(ENGINE / "dm/tools")!r}); '
                    'from split import compression as C; '
                    'out, gone = C.oodle_ask(b"1234", 8); '
                    'assert out == b"Z" * 8 and gone is False, (out, gone); '
                    'C.oodle_stop(); print("RECOVERED")'
                )
                r1 = subprocess.run([sys.executable, '-c', probe1], env=env1,
                                    capture_output=True, text=True, timeout=30)
                self.assertEqual(r1.returncode, 0, f'stdout={r1.stdout}\nstderr={r1.stderr}')
                self.assertIn('RECOVERED', r1.stdout)
                self.assertEqual(int(counter_file.read_text().strip()), 2)

                # Case 2: always crashing -> stops after bounded restarts and logs exit code 139.
                env2 = dict(env)
                env2['DM_OODLE_HOST'] = str(crash_host)
                env2['DM_OODLE_MODULES'] = str(root)
                probe2 = (
                    f'import sys; sys.path.insert(0, {str(ENGINE / "dm/gfx/tools")!r}); '
                    f'sys.path.insert(0, {str(ENGINE / "dm/tools")!r}); '
                    'from split import compression as C; '
                    'out, gone = C.oodle_ask(b"1234", 8); '
                    'said = C.oodle_said(); '
                    'assert out is None and gone is True, (out, gone); '
                    'print("SAID:" + said)'
                )
                r2 = subprocess.run([sys.executable, '-c', probe2], env=env2,
                                    capture_output=True, text=True, timeout=30)
                self.assertEqual(r2.returncode, 0, f'stdout={r2.stdout}\nstderr={r2.stderr}')
                self.assertIn('139', r2.stdout)
                self.assertIn('0x0000008b', r2.stdout.lower())
                # 1 initial launch + 2 restarts = 3 total spawns (never infinite loop)
                self.assertEqual(int(crash_counter.read_text().strip()), 3)
            finally:
                if old_local is None:
                    os.environ.pop('LOCALAPPDATA', None)
                else:
                    os.environ['LOCALAPPDATA'] = old_local

    def test_driver_oodle_worker_cap_adapts_to_available_memory_and_env_override(self) -> None:
        self.assertEqual(driver._oodle_worker_cap({}, cpu_count=16, avail_mem_bytes=6 << 30), 4)
        self.assertEqual(driver._oodle_worker_cap({}, cpu_count=16, avail_mem_bytes=3 << 30), 2)
        self.assertEqual(driver._oodle_worker_cap({}, cpu_count=16, avail_mem_bytes=1 << 30), 1)
        self.assertEqual(driver._oodle_worker_cap({}, cpu_count=16, avail_mem_bytes=32 << 30), 8)
        self.assertEqual(driver._oodle_worker_cap({'NSPB_OODLE_WORKERS': '3'}, cpu_count=16, avail_mem_bytes=32 << 30), 3)

        # End-to-end inside driver.patch().split_shaders
        mod = types.ModuleType('fake_upstream')
        mod.BuildError = RuntimeError
        mod.say = lambda *a, **k: None
        mod.run = lambda *a, **k: 0
        mod.rmtree = lambda *a, **k: None
        mod.PROG = types.SimpleNamespace(
            stage=lambda *a, **k: None, set=lambda *a, **k: None,
            end=lambda *a, **k: None, add=lambda *a, **k: None,
        )
        seen_envs: list[dict[str, str]] = []
        mod.split_shaders = lambda py_, repo_, roms, mains, pkg, env, logs, g, prov=False, oodle=None, *a, **kw: (
            seen_envs.append(dict(env)) or 'ok'
        )
        with mock.patch.object(driver, '_UPSTREAM_RUN', None):
            driver.patch(mod, ENGINE)
        with mock.patch.object(OE, 'has_decoder', return_value=True), \
                mock.patch.object(OE, 'find_native_oodle_dll', return_value=None), \
                mock.patch.object(driver, '_available_memory_bytes', return_value=(4608 << 20)):
            mod.split_shaders('py', ENGINE, ['rom'], ['main'], Path('pkg'),
                              {'J': '61'}, Path('logs'), None, False, lambda: {})
        self.assertEqual(seen_envs[-1]['J'], '3')

    def test_oodle_silence_printf_clears_direct_and_got_slots_and_fails_closed_on_conflict(self) -> None:
        class _FakeMachine:
            def __init__(self) -> None:
                self.writes: list[tuple[int, bytes]] = []

            def write(self, addr: int, data: bytes) -> None:
                self.writes.append((addr, bytes(data)))

        for mode in ('direct_ldr', 'direct_add', 'got'):
            mod, fn_start, slot_off = _make_printf_test_module(mode)
            fm = _FakeMachine()
            silenced = OE.silence_oodle_printf(fm, mod, fn_start)  # type: ignore[arg-type]
            self.assertEqual(silenced, slot_off, f'mode={mode} failed to silence slot')
            self.assertEqual(struct.unpack_from('<Q', mod.img, slot_off)[0], 0)
            self.assertIn((mod.base + slot_off, b'\x00' * 8), fm.writes)

        # Disagreeing slots must fail closed without clearing either slot
        mod_c, fn_c, slot_c = _make_printf_test_module('conflict')
        before = struct.unpack_from('<Q', mod_c.img, slot_c)[0]
        fm_c = _FakeMachine()
        self.assertIsNone(OE.silence_oodle_printf(fm_c, mod_c, fn_c))  # type: ignore[arg-type]
        self.assertEqual(struct.unpack_from('<Q', mod_c.img, slot_c)[0], before)
        self.assertEqual(fm_c.writes, [])


if __name__ == '__main__':
    unittest.main()
