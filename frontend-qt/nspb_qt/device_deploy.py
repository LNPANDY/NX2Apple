"""Device deploy for the Qt window: one-click "install NX2Apple on my iPhone/iPad" (signed with the
player's Apple ID through plumesign) and automatic push of freshly built game data into the installed
app, so a build ends with the game ready to play on the device.

Mixed into `Model`; the signals it emits are declared on `Model` (`deviceStateChanged`,
`deviceProgress`, `deviceFinished`, `deviceCodeRequested`). All device work runs on one worker
thread; the window only reads the plain attributes below.

100% original implementation. Cleanroom boundary: no code copied from external repositories.
"""
from __future__ import annotations

import json
import os
import threading
import time
from typing import Iterable

from . import platform_util as pu

S_AUTO = 'deviceAutoDeploy'
S_UDID = 'deviceUdid'
S_PLUMESIGN = 'plumesignPath'
S_BUNDLES = 'deviceShellBundles'       # {udid: installed shell bundle id}
S_STAMPS = 'deviceShellIpaStamps'      # {udid: stamp of the IPA last installed there}


class DeviceDeployMixin:
    # ---- state the window reads -------------------------------------------------------------
    device_busy: bool = False
    device_phase: str = ''          # '', 'install', 'push', 'login'
    device_status: str = ''         # last one-line result / progress text
    device_done: int = 0
    device_total: int = 0
    devices: list = []

    def _device_init(self) -> None:
        self.devices = []
        self.device_busy = False
        self.device_phase = ''
        self.device_status = ''
        self.device_done = 0
        self.device_total = 0
        self._device_lock = threading.RLock()
        self._device_cancel: threading.Event | None = None
        self._device_code_event = threading.Event()
        self._device_code_value: str | None = None
        self._device_pending_auto: list[str] | None = None
        self.device_auto = bool(self.settings_value(S_AUTO, False))
        self.device_udid = str(self.settings_value(S_UDID, '') or '')
        self.plumesign_path = str(self.settings_value(S_PLUMESIGN, '') or '')
        self.finished.connect(self._device_on_finished)
        self.queueBatchCompleted.connect(self._device_on_queue_batch)

    # ---- settings helpers -------------------------------------------------------------------
    def _device_json(self, key: str) -> dict:
        try:
            raw = self.settings.value(key, '', type=str) or ''
            val = json.loads(raw) if raw else {}
            return val if isinstance(val, dict) else {}
        except (TypeError, ValueError):
            return {}

    def _device_json_set(self, key: str, udid: str, value: str) -> None:
        d = self._device_json(key)
        d[udid] = value
        try:
            self.settings.setValue(key, json.dumps(d))
        except Exception:  # noqa: BLE001
            pass

    def set_device_auto(self, on: bool) -> None:
        self.device_auto = bool(on)
        try:
            self.settings.setValue(S_AUTO, self.device_auto)
        except Exception:  # noqa: BLE001
            pass
        self._device_emit_state()

    def set_device_udid(self, udid: str) -> None:
        self.device_udid = udid or ''
        try:
            self.settings.setValue(S_UDID, self.device_udid)
        except Exception:  # noqa: BLE001
            pass
        self._device_emit_state()

    def set_plumesign_path(self, path: str) -> None:
        self.plumesign_path = path or ''
        try:
            self.settings.setValue(S_PLUMESIGN, self.plumesign_path)
        except Exception:  # noqa: BLE001
            pass
        self._device_emit_state()

    # ---- queries ----------------------------------------------------------------------------
    @staticmethod
    def _di():
        from .win import device_install
        return device_install

    def device_supported(self) -> bool:
        return pu.IS_WIN or bool(os.environ.get('NX2APPLE_DEVICE_ANY_OS'))

    def find_plumesign(self) -> str | None:
        extra = [getattr(self, 's2arm_path', '') or '']
        return self._di().find_plumesign(self.plumesign_path, extra)

    def apple_account(self) -> tuple[str, str] | None:
        return self._di().account()

    def refresh_devices(self) -> list:
        di = self._di()
        try:
            self.devices = di.list_devices()
            err = ''
        except di.DeviceError as e:
            self.devices = []
            err = str(e)
        if self.devices and not any(di.udid_key(d.udid) == di.udid_key(self.device_udid) for d in self.devices):
            self.set_device_udid(self.devices[0].udid)
        if err and not self.device_busy:
            self.device_status = self.t('device.serviceMissing')
        elif not self.devices and not self.device_busy:
            self.device_status = self.t('device.none')
        elif not self.device_busy and self.device_status in (self.t('device.none'), self.t('device.serviceMissing')):
            self.device_status = ''
        self._device_emit_state()
        return self.devices

    def selected_device(self):
        di = self._di()
        return di.find_device(self.device_udid, self.devices) if self.devices else None

    def shell_ipa_for_device(self) -> str:
        from .win import shell_export as se
        p = se.ipa_path(self.shell_cache_path)
        return str(p) if p.is_file() else ''

    def device_install_needed(self, udid: str) -> bool:
        ipa = self.shell_ipa_for_device()
        if not ipa:
            return False
        di = self._di()
        return (self._device_json(S_STAMPS).get(udid) != di.ipa_stamp(ipa)
                or not self._device_json(S_BUNDLES).get(udid))

    # ---- actions ----------------------------------------------------------------------------
    def provide_device_code(self, code: str | None) -> None:
        """The window's answer to `deviceCodeRequested` (6 digits, 'sms', or None to cancel)."""
        self._device_code_value = code
        self._device_code_event.set()

    def _ask_code(self, can_sms: bool) -> str | None:
        self._device_code_event.clear()
        self._device_code_value = None
        try:
            self.deviceCodeRequested.emit(bool(can_sms))
        except RuntimeError:
            return None
        cancel = self._device_cancel
        while not self._device_code_event.wait(0.25):
            if cancel is not None and cancel.is_set():
                return None
        return self._device_code_value

    def start_apple_login(self, apple_id: str, password: str) -> bool:
        exe = self.find_plumesign()
        if not exe:
            self.deviceFinished.emit(False, False, self.t('device.noPlumesign'))
            return False

        def job(_cancel: threading.Event) -> str:
            di = self._di()
            email, team = di.login(exe, apple_id, password, self._ask_code, log=self.log)
            return self.t('device.loggedIn', email + (f' ({team})' if team else ''))

        return self._device_start('login', job)

    def start_device_deploy(self, *, install: bool | None = None, title_ids: Iterable[str] | None = None,
                            push_all: bool = False) -> bool:
        """Install (when `install` is True, or None and the IPA changed) and push game data.
        `title_ids` = which games to push; `push_all` = every game with packed data."""
        wanted = [t.strip().upper() for t in (title_ids or []) if t and t.strip()]
        sources = self.shared_app_data_sources()
        if push_all:
            items_src = [(tid, arch) for tid, _n, arch, _sz in sources]
        else:
            items_src = [(tid, arch) for tid, _n, arch, _sz in sources if tid in wanted]

        def job(cancel: threading.Event) -> str:
            di = self._di()
            devs = di.list_devices()
            self.devices = devs
            dev = di.find_device(self.device_udid, devs) or (devs[0] if len(devs) == 1 else None)
            if dev is None:
                raise di.DeviceError(self.t('device.none'), 'device_not_connected')
            if di.udid_key(dev.udid) != di.udid_key(self.device_udid):
                self.device_udid = dev.udid
            notes: list[str] = []
            bid = self._device_json(S_BUNDLES).get(dev.udid, '')
            do_install = install if install is not None else self.device_install_needed(dev.udid)
            if do_install:
                ipa = self.shell_ipa_for_device()
                if not ipa:
                    raise di.DeviceError(self.t('device.noIpa'), 'no_ipa')
                exe = self.find_plumesign()
                if not exe:
                    raise di.DeviceError(self.t('device.noPlumesign'), 'plumesign_missing')
                acct = di.account()
                if acct is None:
                    raise di.DeviceError(self.t('device.needLogin'), 'apple_login_required')
                self._device_set_status('install', self.t('device.installing', dev.label()))
                bundle = di.bundle_for_signing(ipa, acct[1])
                bid = di.sign_and_install(exe, ipa, dev, bundle=bundle, log=self.log)
                self._device_json_set(S_BUNDLES, dev.udid, bid)
                self._device_json_set(S_STAMPS, dev.udid, di.ipa_stamp(ipa))
                notes.append(self.t('device.installed', bid))
            if cancel.is_set():
                raise di.Cancelled()
            if not items_src:
                return ' '.join(notes) or self.t('device.nothingToSend')
            if not bid:
                found = di.installed_shells(dev)
                if not found:
                    raise di.DeviceError(self.t('device.notInstalled'), 'app_not_installed')
                bid = found[0]
                self._device_json_set(S_BUNDLES, dev.udid, bid)
            items = []
            for tid, arch in items_src:
                it = di.game_push_item(tid, arch)
                if it is not None:
                    items.append(it)
            if not items:
                return ' '.join(notes) or self.t('device.nothingToSend')
            self._device_set_status('push', self.t('device.sending', len(items)))
            try:
                n_files, n_bytes = di.push_games(dev, bid, items, progress=self._device_progress,
                                                 log=self.log, cancel=cancel)
            except di.DeviceError as e:
                if e.code != 'app_not_installed' or install is not None:
                    raise
                # The recorded bundle is gone (deleted from the phone): look again, then retry once.
                found = di.installed_shells(dev)
                if not found:
                    raise di.DeviceError(self.t('device.notInstalled'), 'app_not_installed') from e
                bid = found[0]
                self._device_json_set(S_BUNDLES, dev.udid, bid)
                n_files, n_bytes = di.push_games(dev, bid, items, progress=self._device_progress,
                                                 log=self.log, cancel=cancel)
            notes.append(self.t('device.sent', len(items), n_files, _fmt_bytes(n_bytes)))
            return ' '.join(notes)

        return self._device_start('deploy', job)

    def cancel_device_job(self) -> None:
        ev = self._device_cancel
        if ev is not None:
            ev.set()
        self._device_code_event.set()

    # ---- automatic deploy after builds ------------------------------------------------------
    def _device_auto_ready(self) -> bool:
        return (self.device_auto and self.device_supported() and getattr(self, 'target', 'ios') == 'ios'
                and getattr(self, 'ipa_kind', 'shared') == 'shared')

    def _device_on_finished(self, ok: bool, _note: str) -> None:
        if not self._device_auto_ready():
            self._device_pending_auto = None
            return
        if self.build_queue.active and not self.build_queue.finalizing_shell:
            return   # deploy once, when the whole batch (and its shared IPA) is done
        pending = self._device_pending_auto
        if pending is not None:
            self._device_pending_auto = None
            if ok:
                self._device_auto_start(pending or None)
            return
        if ok:
            tid = (getattr(self, 'packed_title_id', '') or '').strip().upper()
            self._device_auto_start([tid] if tid else [])

    def _device_on_queue_batch(self, done: int, _failed: int, _skipped: int) -> None:
        if not self._device_auto_ready() or done <= 0:
            return
        if self.running:
            self._device_pending_auto = []      # the shared IPA is still being packed: wait for finished
        else:
            self._device_auto_start(None)

    def _device_auto_start(self, title_ids: list[str] | None) -> None:
        if self.device_busy:
            return
        if self.find_plumesign() is None and self.device_install_needed(self.device_udid or ''):
            self.log(self.t('device.noPlumesign') + '\n')
        self.log(self.t('device.autoStart') + '\n')
        self.start_device_deploy(install=None, title_ids=title_ids or [], push_all=title_ids is None)

    # ---- worker plumbing --------------------------------------------------------------------
    def _device_start(self, phase: str, job) -> bool:
        with self._device_lock:
            if self.device_busy:
                return False
            self.device_busy = True
            self.device_phase = phase
            self.device_done = 0
            self.device_total = 0
            cancel = threading.Event()
            self._device_cancel = cancel
        self._device_emit_state()

        def run() -> None:
            di = self._di()
            ok, cancelled = False, False
            try:
                info = job(cancel)
                ok = True
            except di.Cancelled:
                cancelled, info = True, self.t('msg.stopped')
            except di.DeviceError as e:
                info = self._device_explain(e)
            except Exception as e:  # noqa: BLE001
                info = str(e)
            with self._device_lock:
                self.device_busy = False
                self.device_phase = ''
                self._device_cancel = None
                self.device_status = info
            self.log(f'[device] {info}\n')
            try:
                self.deviceStateChanged.emit()
                self.deviceFinished.emit(ok, cancelled, info)
            except RuntimeError:
                pass

        threading.Thread(target=run, daemon=True, name='nx2a-device').start()
        return True

    def _device_explain(self, e) -> str:
        hint = {
            'usbmux_unavailable': 'device.serviceMissing',
            'device_pairing_required': 'device.trust',
            'device_locked': 'device.unlock',
            'apple_login_required': 'device.needLogin',
            'signing_server_unreachable': 'device.signServer',
            'certificate_limit': 'device.certLimit',
            'device_space_low': 'device.spaceLow',
        }.get(getattr(e, 'code', ''))
        return f'{self.t(hint)} ({e})' if hint else str(e)

    def _device_set_status(self, phase: str, text: str) -> None:
        self.device_phase = phase
        self.device_status = text
        self.log(f'[device] {text}\n')
        self._device_emit_state()

    _last_dev_emit = 0.0

    def _device_progress(self, done: int, total: int) -> None:
        self.device_done, self.device_total = int(done), int(total)
        now = time.monotonic()
        if done < total and now - self._last_dev_emit < 0.1:
            return
        self._last_dev_emit = now
        try:
            self.deviceProgress.emit(int(done), int(total))
        except RuntimeError:
            pass

    def _device_emit_state(self) -> None:
        try:
            self.deviceStateChanged.emit()
        except (RuntimeError, AttributeError):
            pass


def _fmt_bytes(n: int) -> str:
    for unit in ('B', 'KB', 'MB', 'GB'):
        if n < 1024 or unit == 'GB':
            return f'{n:.0f} {unit}' if unit == 'B' else f'{n:.1f} {unit}'
        n /= 1024
    return f'{n} B'
