"""Tests for Windows one-click iPhone/iPad shell install, signing, and .img auto-import."""
from __future__ import annotations

import plistlib
import tempfile
import threading
import unittest
import zipfile
from pathlib import Path
from unittest import mock

from nspb_qt.win import device_install as di


def _make_ipa(path: Path, bundle_id: str = 'org.nxnative.shell') -> Path:
    with zipfile.ZipFile(path, 'w') as z:
        z.writestr(
            'Payload/DmShell.app/Info.plist',
            plistlib.dumps({'CFBundleIdentifier': bundle_id}),
        )
    return path


class _FakeAfc:
    """In-memory AFC stub implementing the subset used by `push_games`."""

    def __init__(self, *, free: int = 10 * 1024**3) -> None:
        self.files: dict[str, bytearray] = {}
        self.dirs: set[str] = {'/', '/Documents', '/Documents/games'}
        self.free = free
        self._handles: dict[int, tuple[str, int]] = {}
        self._next_h = 1
        self.closed = False

    def file_info(self, path: str) -> dict[str, str] | None:
        if path in self.dirs:
            return {'st_ifmt': 'S_IFDIR', 'st_size': '0'}
        if path in self.files:
            return {'st_ifmt': 'S_IFREG', 'st_size': str(len(self.files[path]))}
        return None

    def free_bytes(self) -> int:
        return self.free

    def makedirs(self, path: str) -> None:
        cur = ''
        for part in [p for p in path.split('/') if p]:
            cur += '/' + part
            self.dirs.add(cur)

    def remove(self, path: str) -> None:
        self.files.pop(path, None)

    def rename(self, src: str, dst: str) -> None:
        self.files[dst] = self.files.pop(src)

    def open(self, path: str, mode: int) -> int:
        h = self._next_h
        self._next_h += 1
        if mode == di.AFC_MODE_WRONLY:
            self.files[path] = bytearray()
        self._handles[h] = (path, mode)
        return h

    def write(self, handle: int, data: bytes) -> None:
        path, _ = self._handles[handle]
        self.files[path].extend(data)

    def close_file(self, handle: int) -> None:
        self._handles.pop(handle, None)

    def read_range(self, path: str, offset: int, size: int) -> bytes:
        return bytes(self.files[path][offset:offset + size])

    def close(self) -> None:
        self.closed = True


class TestDeviceInstall(unittest.TestCase):
    def test_list_devices_prefers_usb_over_network(self) -> None:
        raw = {
            'DeviceList': [
                {'DeviceID': 2, 'Properties': {'SerialNumber': '00008110-0011223344', 'ConnectionType': 'Network'}},
                {'DeviceID': 5, 'Properties': {'SerialNumber': '000081100011223344', 'ConnectionType': 'USB', 'ProductID': 0x12AB}},
                {'DeviceID': 7, 'Properties': {'SerialNumber': 'AAAABBBBCCCCDDDD', 'ConnectionType': 'USB', 'ProductID': 0x12A8}},
            ]
        }
        with mock.patch.object(di, '_mux_request', return_value=raw):
            devs = di.list_devices()
        self.assertEqual(len(devs), 2)
        by_key = {di.udid_key(d.udid): d for d in devs}
        ipad = by_key['000081100011223344']
        self.assertEqual(ipad.connection, 'USB')
        self.assertEqual(ipad.device_id, 5)
        self.assertEqual(ipad.kind, 'ipad')
        self.assertIn('iPad', ipad.label())
        iphone = by_key['AAAABBBBCCCCDDDD']
        self.assertEqual(iphone.kind, 'iphone')
        self.assertIs(di.find_device('00008110-0011223344', devs), ipad)

    def test_bundle_for_signing_is_lowercase_and_idempotent(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            ipa = _make_ipa(Path(tmp) / 'NX2Apple.ipa', 'org.nxnative.shell')
            bid = di.bundle_for_signing(ipa, 'AB12CD34EF')
            self.assertEqual(bid, 'org.nxnative.shell.ab12cd34ef')
            ipa2 = _make_ipa(Path(tmp) / 'NX2Apple2.ipa', bid)
            self.assertEqual(di.bundle_for_signing(ipa2, 'AB12CD34EF'), bid)

    def test_explain_maps_known_errors(self) -> None:
        self.assertEqual(di.explain('Anisette error: dns error'), 'signing_server_unreachable')
        self.assertEqual(di.explain('Your session has expired. Please log in.'), 'apple_login_required')
        self.assertEqual(di.explain('device does not have pairing file'), 'device_pairing_required')
        self.assertEqual(di.explain('Error 9401: Identifier is not available'), 'app_id_taken')

    def test_game_push_item_renames_img_and_filters_parts(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            arch = Path(tmp) / 'MyGame'
            arch.mkdir()
            (arch / 'MyGame.img').write_bytes(b'ROMFS' * 100)
            (arch / 'MyGame.img.nxpart0').write_bytes(b'partial')
            (arch / '.titleid').write_text('0100123456789000', encoding='utf-8')
            aoc = arch / 'aoc' / '0100123456789001'
            aoc.mkdir(parents=True)
            (aoc / 'dlc.bin').write_bytes(b'DLC')
            (aoc / 'tmp.part').write_bytes(b'skip')

            item = di.game_push_item('0100123456789000', arch)
            self.assertIsNotNone(item)
            assert item is not None
            self.assertEqual(sorted(item.files.keys()), ['aoc/0100123456789001/dlc.bin', 'romfs.img'])
            self.assertEqual(item.files['romfs.img'].name, 'MyGame.img')

    def test_push_games_uploads_skips_identical_and_checks_space(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            img = Path(tmp) / 'game.img'
            img.write_bytes(b'0123456789abcdef' * 2048)
            item = di.PushItem('0100ABCDEF012345', {'romfs.img': img})
            dev = di.Device(udid='U1', connection='USB', device_id=1)

            afc = _FakeAfc()
            prog: list[tuple[int, int]] = []
            with mock.patch.object(di, 'open_container', return_value=afc):
                n_files, n_bytes = di.push_games(dev, 'org.nxnative.shell.team', [item],
                                                 progress=lambda d, t: prog.append((d, t)))
            self.assertEqual(n_files, 1)
            self.assertEqual(n_bytes, img.stat().st_size)
            self.assertTrue(afc.closed)
            self.assertIn('/Documents/games/0100ABCDEF012345/romfs.img', afc.files)
            self.assertNotIn('/Documents/games/0100ABCDEF012345/romfs.img.uploading', afc.files)
            self.assertEqual(prog[-1], (img.stat().st_size, img.stat().st_size))

            # Second push with same content skips re-upload.
            afc.closed = False
            with mock.patch.object(di, 'open_container', return_value=afc):
                n_files2, n_bytes2 = di.push_games(dev, 'org.nxnative.shell.team', [item])
            self.assertEqual((n_files2, n_bytes2), (0, 0))

            # Insufficient space raises DeviceError('device_space_low').
            low_afc = _FakeAfc(free=1024)
            with mock.patch.object(di, 'open_container', return_value=low_afc):
                with self.assertRaises(di.DeviceError) as ctx:
                    di.push_games(dev, 'org.nxnative.shell.team', [item])
            self.assertEqual(ctx.exception.code, 'device_space_low')

    def test_sign_and_install_falls_back_when_already_registered(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            ipa = _make_ipa(Path(tmp) / 'NX2Apple.ipa')
            dev = di.Device(udid='U1', connection='USB', device_id=3)
            calls: list[list[str]] = []

            def fake_run(cmd: list[str], _log) -> tuple[int, str]:
                calls.append(cmd)
                if len(calls) == 1:
                    return 1, 'Error 35: device already exists on this team'
                if len(calls) == 2:
                    out_idx = cmd.index('-o') + 1
                    _make_ipa(Path(cmd[out_idx]), 'org.nxnative.shell.team123456')
                    return 0, 'Signed ok'
                return 0, 'Installed'

            with mock.patch.object(di, '_run', side_effect=fake_run):
                bid = di.sign_and_install('plumesign.exe', ipa, dev, bundle='org.nxnative.shell.team123456')
            self.assertEqual(bid, 'org.nxnative.shell.team123456')
            self.assertEqual(len(calls), 3)
            self.assertIn('--register-and-install', calls[0])
            self.assertNotIn('--register-and-install', calls[1])
            self.assertEqual(calls[2][1], 'device')


class _FakeSignal:
    def __init__(self) -> None:
        self._cbs: list = []

    def connect(self, cb) -> None:
        self._cbs.append(cb)

    def emit(self, *args) -> None:
        for cb in list(self._cbs):
            cb(*args)


class _FakeSettings:
    def __init__(self) -> None:
        self._d: dict[str, object] = {}

    def value(self, key: str, default=None, type=None):  # noqa: A002
        return self._d.get(key, default)

    def setValue(self, key: str, val) -> None:
        self._d[key] = val


class _FakeQueue:
    active = False
    finalizing_shell = False


class TestDeviceDeployMixin(unittest.TestCase):
    def test_auto_deploy_runs_after_finished_and_skips_unchanged_ipa(self) -> None:
        from nspb_qt.device_deploy import DeviceDeployMixin

        class _Host(DeviceDeployMixin):
            def __init__(self, shell_cache: str, arch_dir: str) -> None:
                self.settings = _FakeSettings()
                self.target = 'ios'
                self.ipa_kind = 'shared'
                self.shell_cache_path = shell_cache
                self.packed_title_id = '0100112233445566'
                self.running = False
                self.build_queue = _FakeQueue()
                self.finished = _FakeSignal()
                self.queueBatchCompleted = _FakeSignal()
                self.deviceStateChanged = _FakeSignal()
                self.deviceProgress = _FakeSignal()
                self.deviceFinished = _FakeSignal()
                self.deviceCodeRequested = _FakeSignal()
                self._arch = arch_dir
                self.logs: list[str] = []
                self._device_init()

            def settings_value(self, key: str, default=None):
                return self.settings.value(key, default)

            def t(self, key: str, *args) -> str:
                return f'{key}:{args}' if args else key

            def log(self, msg: str) -> None:
                self.logs.append(msg)

            def shared_app_data_sources(self):
                return [('0100112233445566', 'Game', self._arch, 448)]

        with tempfile.TemporaryDirectory() as tmp:
            export_dir = Path(tmp) / 'export'
            export_dir.mkdir()
            _make_ipa(export_dir / 'NX2Apple.ipa')
            arch = Path(tmp) / 'arch'
            arch.mkdir()
            (arch / 'romfs.img').write_bytes(b'IMGDATA' * 64)

            m = _Host(tmp, str(arch))
            m.set_device_auto(True)

            dev = di.Device(udid='DEV-0001', connection='USB', device_id=9)
            done_ev = threading.Event()
            results: list[tuple[bool, bool, str]] = []
            m.deviceFinished.connect(lambda ok, c, info: (results.append((ok, c, info)), done_ev.set()))

            with (
                mock.patch.object(m, 'device_supported', return_value=True),
                mock.patch.object(m, 'find_plumesign', return_value='plumesign.exe'),
                mock.patch.object(di, 'list_devices', return_value=[dev]),
                mock.patch.object(di, 'account', return_value=('user@example.com', 'TEAM123456')),
                mock.patch.object(di, 'sign_and_install', return_value='org.nxnative.shell.team123456') as m_sign,
                mock.patch.object(di, 'push_games', return_value=(1, 448)) as m_push,
            ):
                m.finished.emit(True, '')
                self.assertTrue(done_ev.wait(5.0))
                self.assertTrue(results[-1][0])
                self.assertEqual(m_sign.call_count, 1)
                self.assertEqual(m_push.call_count, 1)

                # Second build with the same IPA stamp should skip reinstalling the shell, only push .img.
                done_ev.clear()
                m.finished.emit(True, '')
                self.assertTrue(done_ev.wait(5.0))
                self.assertTrue(results[-1][0])
                self.assertEqual(m_sign.call_count, 1)
                self.assertEqual(m_push.call_count, 2)


if __name__ == '__main__':
    unittest.main()
