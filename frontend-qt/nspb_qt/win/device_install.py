"""One-click install of the shared app (`NX2Apple.ipa`) onto a USB/Wi-Fi connected iPhone or iPad, and
push of built game data (`romfs.img` + `aoc/`) straight into the installed app, from Windows.

Same end-to-end shape as S2Arm's Windows install line (sign + install with the player's Impactor
`plumesign`, then push the resource files over house_arrest + AFC), written for NX2Apple:

* Signing and installing: `plumesign sign --apple-id --register-and-install` (the official command line
  shipped with PlumeImpactor). It uses the Apple ID saved by Impactor / `plumesign account login`
  (`%APPDATA%\\PlumeImpactor\\accounts.json`), registers the device, creates the App ID and the
  development profile, signs and installs. We never store the password: `login()` only pipes it to
  `plumesign account login` once.
* Talking to the device: the Apple Mobile Device service (`usbmuxd`, 127.0.0.1:27015, installed by
  iTunes or the "Apple Devices" app) -> lockdownd (TLS with the saved pair record) -> house_arrest
  (`VendContainer`, falling back to `VendDocuments` since the shell has `UIFileSharingEnabled`) -> AFC.
  Pure Python, no extra binaries.
* Where the data goes: `Documents/games/<TITLEID>/romfs.img` (+ `aoc/**`), which is the shell's
  `ShellHostModel.defaultAppDataRoot()/<titleID>/` layout, so the game shows up ready to play with no
  manual "claim" step. Files are written under a temporary name and renamed when complete, so the app's
  directory watcher never sees half an image.

100% original implementation. Cleanroom boundary: no code copied from external repositories.
"""
from __future__ import annotations

import glob
import json
import os
import plistlib
import re
import shutil
import socket
import ssl
import struct
import subprocess
import tempfile
import threading
import time
import zipfile
from dataclasses import dataclass
from pathlib import Path
from typing import Callable, Iterable

DEFAULT_SHELL_BUNDLE_ID = 'org.nxnative.shell'
SHELL_EXECUTABLE = 'DmShell'
USBMUX_HOST = ('127.0.0.1', 27015)
USBMUX_UNIX = '/var/run/usbmuxd'
LOCKDOWN_PORT = 62078
HOUSE_ARREST = 'com.apple.mobile.house_arrest'
INSTALLATION_PROXY = 'com.apple.mobile.installation_proxy'
APPLE_PID_IPAD = 0x12AB
REMOTE_GAMES = '/Documents/games'
UPLOAD_SUFFIX = '.uploading'          # not `.img`: the shell's catalogue ignores it until the rename
CHUNK = 4 * 1024 * 1024
COMPARE_BYTES = 64 * 1024
FREE_SPACE_MARGIN = 256 * 1024 * 1024

ProgressCb = Callable[[int, int], None]
LogCb = Callable[[str], None]


class DeviceError(Exception):
    """A failure the window can show as is. `code` is a stable identifier for hints and tests."""

    def __init__(self, msg: str, code: str = 'device_failed') -> None:
        super().__init__(msg)
        self.code = code


class Cancelled(DeviceError):
    def __init__(self) -> None:
        super().__init__('cancelled', 'cancelled')


# --------------------------------------------------------------------------------------------------
# usbmuxd
# --------------------------------------------------------------------------------------------------

@dataclass(frozen=True)
class Device:
    udid: str
    connection: str          # 'USB' or 'Network'
    device_id: int           # usbmuxd's number (what plumesign --udid compares against)
    product_id: int = 0
    name: str = ''

    @property
    def kind(self) -> str:
        if self.connection == 'USB' and self.product_id:
            return 'ipad' if self.product_id == APPLE_PID_IPAD else 'iphone'
        return ''

    def label(self) -> str:
        what = self.name or {'ipad': 'iPad', 'iphone': 'iPhone'}.get(self.kind, 'iOS')
        via = 'USB' if self.connection == 'USB' else 'Wi-Fi'
        return f'{what} · {via} · {self.udid[:8]}…'


def _recv_exact(sock, n: int) -> bytes:
    buf = bytearray()
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise DeviceError('the device closed the connection', 'device_disconnected')
        buf += chunk
    return bytes(buf)


def _mux_socket(timeout: float = 5.0):
    try:
        if os.name == 'nt':
            s = socket.create_connection(USBMUX_HOST, timeout)
        else:
            s = socket.socket(socket.AF_UNIX)
            s.settimeout(timeout)
            s.connect(USBMUX_UNIX)
    except OSError as e:
        raise DeviceError(
            f'cannot reach the Apple Mobile Device service ({e}); install iTunes or "Apple Devices"',
            'usbmux_unavailable',
        ) from e
    return s


class _Mux:
    """One usbmuxd conversation (plist protocol, version 1)."""

    def __init__(self, timeout: float = 5.0) -> None:
        self.sock = _mux_socket(timeout)
        self.tag = 0

    def close(self) -> None:
        try:
            self.sock.close()
        except OSError:
            pass

    def send(self, msg: dict) -> None:
        self.tag += 1
        body = plistlib.dumps({
            **msg,
            'ClientVersionString': 'NX2Apple-device',
            'ProgName': 'NX2Apple',
            'kLibUSBMuxVersion': 3,
        })
        self.sock.sendall(struct.pack('<IIII', 16 + len(body), 1, 8, self.tag) + body)

    def recv(self) -> dict:
        hdr = _recv_exact(self.sock, 16)
        length = struct.unpack('<I', hdr[:4])[0]
        return plistlib.loads(_recv_exact(self.sock, length - 16))

    def request(self, msg: dict) -> dict:
        self.send(msg)
        return self.recv()


def _mux_request(msg: dict) -> dict:
    m = _Mux()
    try:
        return m.request(msg)
    finally:
        m.close()


def list_devices() -> list[Device]:
    """Devices usbmuxd knows now; the same phone on USB and Wi-Fi is listed once, USB first."""
    out: dict[str, Device] = {}
    for d in _mux_request({'MessageType': 'ListDevices'}).get('DeviceList', []) or []:
        pr = d.get('Properties') or {}
        udid = str(pr.get('SerialNumber') or '')
        if not udid:
            continue
        dev = Device(
            udid=udid,
            connection=str(pr.get('ConnectionType') or ''),
            device_id=int(d.get('DeviceID') or pr.get('DeviceID') or 0),
            product_id=int(pr.get('ProductID') or 0),
        )
        prev = out.get(udid_key(udid))
        if prev is None or (prev.connection != 'USB' and dev.connection == 'USB'):
            out[udid_key(udid)] = dev
    return sorted(out.values(), key=lambda d: (d.connection != 'USB', d.udid))


def udid_key(udid: str) -> str:
    return str(udid or '').replace('-', '').upper()


def find_device(udid: str = '', devices: Iterable[Device] | None = None) -> Device | None:
    devs = list(devices) if devices is not None else list_devices()
    if udid:
        want = udid_key(udid)
        return next((d for d in devs if udid_key(d.udid) == want), None)
    return devs[0] if devs else None


def read_pair_record(udid: str) -> dict:
    resp = _mux_request({'MessageType': 'ReadPairRecord', 'PairRecordID': udid})
    data = resp.get('PairRecordData')
    if not data:
        raise DeviceError(
            'this computer is not trusted by the device yet: unlock it, tap "Trust" and enter the passcode '
            '(open "Apple Devices" or iTunes once if no prompt appears)',
            'device_pairing_required',
        )
    return plistlib.loads(data)


def _mux_connect(device_id: int, port: int, timeout: float = 15.0):
    m = _Mux(timeout)
    resp = m.request({'MessageType': 'Connect', 'DeviceID': int(device_id), 'PortNumber': socket.htons(port)})
    if resp.get('Number', resp.get('Result', 1)) != 0:
        m.close()
        raise DeviceError(f'cannot open port {port} on the device (usbmuxd {resp.get("Number")})',
                          'device_disconnected')
    sock = m.sock
    sock.settimeout(timeout)
    return sock


def _wrap_tls(sock, pair: dict):
    """TLS with the host certificate and key of the saved pair record (lockdownd / services)."""
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE
    try:
        ctx.set_ciphers('ALL:!aNULL:!eNULL:@SECLEVEL=0')
    except ssl.SSLError:
        pass
    try:
        ctx.minimum_version = ssl.TLSVersion.TLSv1
    except (ValueError, AttributeError):
        pass
    tmp = tempfile.mkdtemp(prefix='nx2a-pair-')
    try:
        cert_p = os.path.join(tmp, 'host.crt')
        key_p = os.path.join(tmp, 'host.key')
        with open(cert_p, 'wb') as f:
            f.write(pair['HostCertificate'])
        with open(key_p, 'wb') as f:
            f.write(pair['HostPrivateKey'])
        ctx.load_cert_chain(cert_p, key_p)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    return ctx.wrap_socket(sock)


class _PlistChannel:
    """4-byte big-endian length + XML plist (lockdownd, house_arrest, installation_proxy)."""

    def __init__(self, sock) -> None:
        self.sock = sock

    def send(self, obj: dict) -> None:
        body = plistlib.dumps(obj)
        self.sock.sendall(struct.pack('>I', len(body)) + body)

    def recv(self) -> dict:
        n = struct.unpack('>I', _recv_exact(self.sock, 4))[0]
        return plistlib.loads(_recv_exact(self.sock, n))

    def close(self) -> None:
        try:
            self.sock.close()
        except OSError:
            pass


class Lockdown:
    def __init__(self, dev: Device) -> None:
        self.dev = dev
        self.pair = read_pair_record(dev.udid)
        self.ch = _PlistChannel(_mux_connect(dev.device_id, LOCKDOWN_PORT))
        self._req({'Request': 'QueryType'})
        resp = self._req({'Request': 'StartSession', 'HostID': self.pair['HostID'],
                          'SystemBUID': self.pair['SystemBUID']})
        if resp.get('Error'):
            err = str(resp['Error'])
            code = 'device_locked' if 'PasswordProtected' in err else 'device_pairing_required'
            raise DeviceError(f'lockdown refused the session ({err}): unlock the device and trust this computer', code)
        if resp.get('EnableSessionSSL'):
            self.ch = _PlistChannel(_wrap_tls(self.ch.sock, self.pair))

    def _req(self, msg: dict) -> dict:
        self.ch.send({'Label': 'NX2Apple', **msg})
        return self.ch.recv()

    def get_value(self, key: str | None = None, domain: str | None = None):
        msg: dict = {'Request': 'GetValue'}
        if key:
            msg['Key'] = key
        if domain:
            msg['Domain'] = domain
        return self._req(msg).get('Value')

    def start_service(self, name: str) -> _PlistChannel:
        resp = self._req({'Request': 'StartService', 'Service': name})
        if resp.get('Error') or not resp.get('Port'):
            err = str(resp.get('Error') or 'no port')
            code = 'device_locked' if 'PasswordProtected' in err else 'device_service_failed'
            raise DeviceError(f'cannot start {name} ({err})', code)
        sock = _mux_connect(self.dev.device_id, int(resp['Port']), timeout=60.0)
        if resp.get('EnableServiceSSL'):
            sock = _wrap_tls(sock, self.pair)
        return _PlistChannel(sock)

    def close(self) -> None:
        self.ch.close()


def device_name(dev: Device) -> str:
    try:
        ld = Lockdown(dev)
        try:
            return str(ld.get_value('DeviceName') or '')
        finally:
            ld.close()
    except (DeviceError, OSError, ssl.SSLError, KeyError, ValueError):
        return ''


# --------------------------------------------------------------------------------------------------
# installation_proxy: which NX2Apple shells are installed
# --------------------------------------------------------------------------------------------------

def installed_shells(dev: Device) -> list[str]:
    """Bundle IDs of installed NX2Apple shells (any signer: plumesign, AltStore, SideStore, Sideloadly)."""
    ld = Lockdown(dev)
    try:
        ch = ld.start_service(INSTALLATION_PROXY)
    finally:
        ld.close()
    found: list[str] = []
    try:
        ch.send({'Command': 'Browse', 'ClientOptions': {
            'ApplicationType': 'User',
            'ReturnAttributes': ['CFBundleIdentifier', 'CFBundleExecutable'],
        }})
        while True:
            resp = ch.recv()
            for app in resp.get('CurrentList') or []:
                bid = str(app.get('CFBundleIdentifier') or '')
                if app.get('CFBundleExecutable') == SHELL_EXECUTABLE or bid.startswith(DEFAULT_SHELL_BUNDLE_ID):
                    found.append(bid)
            if resp.get('Status') == 'Complete' or resp.get('Error'):
                break
    finally:
        ch.close()
    return found


# --------------------------------------------------------------------------------------------------
# AFC over house_arrest
# --------------------------------------------------------------------------------------------------

class AfcError(DeviceError):
    def __init__(self, status: int, what: str = '') -> None:
        super().__init__(f'AFC error {status}{(" on " + what) if what else ""}',
                         'device_space_low' if status == 15 else 'afc_failed')
        self.status = status


AFC_MAGIC = b'CFA6LPAA'
AFC_STATUS, AFC_DATA = 1, 2
AFC_REMOVE_PATH, AFC_MAKE_DIR, AFC_GET_FILE_INFO, AFC_GET_DEVINFO = 8, 9, 10, 11
AFC_FILE_OPEN, AFC_FILE_OPEN_RES, AFC_FILE_READ, AFC_FILE_WRITE = 13, 14, 15, 16
AFC_FILE_SEEK, AFC_FILE_CLOSE, AFC_RENAME_PATH = 17, 20, 24
AFC_MODE_RDONLY, AFC_MODE_WRONLY, AFC_MODE_RW = 1, 3, 2
AFC_ERR_NOT_FOUND = 8


class Afc:
    def __init__(self, sock) -> None:
        self.sock = sock
        self.packet = 0

    def _send(self, op: int, data: bytes = b'', payload: bytes = b'') -> None:
        this_len = 40 + len(data)
        hdr = struct.pack('<8sQQQQ', AFC_MAGIC, this_len + len(payload), this_len, self.packet, op)
        self.packet += 1
        if len(payload) < 65536:
            self.sock.sendall(hdr + data + payload)
        else:
            self.sock.sendall(hdr + data)
            self.sock.sendall(payload)

    def _recv(self) -> tuple[int, bytes]:
        magic, entire, _this, _num, op = struct.unpack('<8sQQQQ', _recv_exact(self.sock, 40))
        if magic != AFC_MAGIC:
            raise DeviceError('unexpected AFC reply', 'afc_failed')
        return op, _recv_exact(self.sock, entire - 40) if entire > 40 else b''

    def call(self, op: int, data: bytes = b'', payload: bytes = b'', what: str = '') -> tuple[int, bytes]:
        self._send(op, data, payload)
        rop, body = self._recv()
        if rop == AFC_STATUS:
            status = struct.unpack('<Q', body[:8])[0] if len(body) >= 8 else 0
            if status:
                raise AfcError(status, what)
        return rop, body

    @staticmethod
    def _kv(body: bytes) -> dict[str, str]:
        parts = body.split(b'\0')
        return {parts[i].decode('utf-8', 'replace'): parts[i + 1].decode('utf-8', 'replace')
                for i in range(0, len(parts) - 1, 2) if parts[i]}

    def file_info(self, path: str) -> dict[str, str] | None:
        try:
            _op, body = self.call(AFC_GET_FILE_INFO, path.encode() + b'\0', what=path)
        except AfcError as e:
            if e.status == AFC_ERR_NOT_FOUND:
                return None
            raise
        return self._kv(body)

    def device_info(self) -> dict[str, str]:
        return self._kv(self.call(AFC_GET_DEVINFO)[1])

    def free_bytes(self) -> int | None:
        try:
            return int(self.device_info().get('FSFreeBytes', ''))
        except (ValueError, DeviceError):
            return None

    def makedirs(self, path: str) -> None:
        cur = ''
        for part in [p for p in path.split('/') if p]:
            cur += '/' + part
            info = self.file_info(cur)
            if info is None:
                self.call(AFC_MAKE_DIR, cur.encode() + b'\0', what=cur)

    def remove(self, path: str) -> None:
        try:
            self.call(AFC_REMOVE_PATH, path.encode() + b'\0', what=path)
        except AfcError as e:
            if e.status != AFC_ERR_NOT_FOUND:
                raise

    def rename(self, src: str, dst: str) -> None:
        self.call(AFC_RENAME_PATH, src.encode() + b'\0' + dst.encode() + b'\0', what=dst)

    def open(self, path: str, mode: int) -> int:
        _op, body = self.call(AFC_FILE_OPEN, struct.pack('<Q', mode) + path.encode() + b'\0', what=path)
        return struct.unpack('<Q', body[:8])[0]

    def close_file(self, handle: int) -> None:
        self.call(AFC_FILE_CLOSE, struct.pack('<Q', handle))

    def seek(self, handle: int, offset: int, whence: int = 0) -> None:
        self.call(AFC_FILE_SEEK, struct.pack('<QQq', handle, whence, offset))

    def read(self, handle: int, size: int) -> bytes:
        _op, body = self.call(AFC_FILE_READ, struct.pack('<QQ', handle, size))
        return body

    def write(self, handle: int, data: bytes) -> None:
        self.call(AFC_FILE_WRITE, struct.pack('<Q', handle), data)

    def read_range(self, path: str, offset: int, size: int) -> bytes:
        h = self.open(path, AFC_MODE_RDONLY)
        try:
            if offset:
                self.seek(h, offset)
            out = bytearray()
            while len(out) < size:
                part = self.read(h, min(CHUNK, size - len(out)))
                if not part:
                    break
                out += part
            return bytes(out)
        finally:
            self.close_file(h)

    def close(self) -> None:
        try:
            self.sock.close()
        except OSError:
            pass


def open_container(dev: Device, bundle_id: str) -> Afc:
    """AFC rooted in the app's container (`VendContainer`), or its Documents (`VendDocuments`)."""
    last = ''
    for cmd in ('VendContainer', 'VendDocuments'):
        ld = Lockdown(dev)
        try:
            ch = ld.start_service(HOUSE_ARREST)
        finally:
            ld.close()
        ch.send({'Command': cmd, 'Identifier': bundle_id})
        resp = ch.recv()
        if resp.get('Status') == 'Complete' and not resp.get('Error'):
            return Afc(ch.sock)
        last = str(resp.get('Error') or resp)
        ch.close()
    code = 'app_not_installed' if 'ApplicationLookupFailed' in last else 'container_unavailable'
    raise DeviceError(f'cannot open the documents of {bundle_id} on the device ({last})', code)


# --------------------------------------------------------------------------------------------------
# Game data push
# --------------------------------------------------------------------------------------------------

@dataclass
class PushItem:
    title_id: str
    files: dict[str, Path]       # remote relative path (under games/<TID>/) -> local file

    @property
    def total(self) -> int:
        return sum(_size(p) for p in self.files.values())


def _size(p: Path) -> int:
    try:
        return p.stat().st_size
    except OSError:
        return 0


_IGNORED_NAMES = frozenset({'.titleid', '.packstamp'})


def game_push_item(title_id: str, archive_dir: str | os.PathLike,
                   primary_image: Callable[[str], Path | None] | None = None) -> PushItem | None:
    """`romfs.img` (the archive's primary image, renamed) plus `aoc/**` and `msl/**` of a packed game archive."""
    d = Path(archive_dir)
    if not d.is_dir():
        return None
    if primary_image is None:
        from . import shell_export as se
        primary_image = se.primary_romfs_image
    img = primary_image(str(d))
    if img is None:
        return None
    files: dict[str, Path] = {'romfs.img': Path(img)}
    for sub in ('aoc', 'msl'):
        root = d / sub
        if not root.is_dir():
            continue
        for dirpath, dirnames, filenames in os.walk(root):
            dirnames[:] = sorted(n for n in dirnames if not n.startswith('.'))
            for name in sorted(filenames):
                low = name.lower()
                if name.startswith('.') or name in _IGNORED_NAMES or low.endswith(('.part', '.partial')) \
                        or '.nxpart' in low:
                    continue
                fp = Path(dirpath) / name
                files[fp.relative_to(d).as_posix()] = fp
    tid = (title_id or '').strip().upper()
    if not re.fullmatch(r'[0-9A-F]{16}', tid):
        raise DeviceError(f'not a title ID: {title_id!r}', 'bad_title_id')
    return PushItem(tid, files)


def _same_remote(afc: Afc, remote: str, local: Path) -> bool:
    """Same size, same first and last 64 KiB: the file on the device is this one (skip re-sending GBs)."""
    info = afc.file_info(remote)
    size = _size(local)
    if not info or info.get('st_ifmt') == 'S_IFDIR':
        return False
    try:
        if int(info.get('st_size', -1)) != size:
            return False
    except ValueError:
        return False
    n = min(COMPARE_BYTES, size)
    with open(local, 'rb') as f:
        head = f.read(n)
        f.seek(max(0, size - n))
        tail = f.read(n)
    return afc.read_range(remote, 0, n) == head and afc.read_range(remote, max(0, size - n), n) == tail


def push_games(dev: Device, bundle_id: str, items: list[PushItem], *,
               progress: ProgressCb | None = None, log: LogCb | None = None,
               cancel: threading.Event | None = None) -> tuple[int, int]:
    """Send every item into `Documents/games/<TID>/` of the installed shell -> (files sent, bytes sent)."""
    say = log or (lambda _m: None)
    total = sum(i.total for i in items)
    done = 0
    sent_files = 0
    sent_bytes = 0
    afc = open_container(dev, bundle_id)
    try:
        # Skip pass first so the free-space check counts only what really has to travel.
        plan: list[tuple[str, Path]] = []
        for it in items:
            base = f'{REMOTE_GAMES}/{it.title_id}'
            for rel, local in sorted(it.files.items(), key=lambda kv: (kv[0] != 'romfs.img', kv[0])):
                remote = f'{base}/{rel}'
                if _same_remote(afc, remote, local):
                    done += _size(local)
                    say(f'[device] up to date: games/{it.title_id}/{rel}')
                else:
                    plan.append((remote, local))
        if progress:
            progress(done, total)
        need = sum(_size(p) for _r, p in plan)
        free = afc.free_bytes()
        if free is not None and need + FREE_SPACE_MARGIN > free:
            raise DeviceError(
                f'not enough space on the device: {need // (1 << 20)} MB needed, {free // (1 << 20)} MB free',
                'device_space_low',
            )
        for remote, local in plan:
            if cancel is not None and cancel.is_set():
                raise Cancelled()
            parent = remote.rsplit('/', 1)[0]
            afc.makedirs(parent)
            tmp = remote + UPLOAD_SUFFIX
            afc.remove(tmp)
            say(f'[device] sending {remote.removeprefix("/Documents/")} ({_size(local) // (1 << 20)} MB)')
            h = afc.open(tmp, AFC_MODE_WRONLY)
            try:
                with open(local, 'rb') as f:
                    while True:
                        if cancel is not None and cancel.is_set():
                            raise Cancelled()
                        buf = f.read(CHUNK)
                        if not buf:
                            break
                        afc.write(h, buf)
                        done += len(buf)
                        sent_bytes += len(buf)
                        if progress:
                            progress(min(done, total), total)
            finally:
                try:
                    afc.close_file(h)
                except DeviceError:
                    pass
            afc.remove(remote)
            afc.rename(tmp, remote)
            sent_files += 1
    finally:
        afc.close()
    if progress:
        progress(total, total)
    return sent_files, sent_bytes


# --------------------------------------------------------------------------------------------------
# plumesign (PlumeImpactor command line): Apple ID, signing, installing
# --------------------------------------------------------------------------------------------------

PLUMESIGN_ENV = 'NX2APPLE_PLUMESIGN'
IMPACTOR_RELEASES = 'https://github.com/khcrysalis/Impactor/releases'
NEED_CODE = re.compile(r'enter (?:the code sent|2fa code)', re.I)
LOGIN_OK = re.compile(r'successfully logged in', re.I)
ALREADY_REGISTERED = re.compile(r'already exists on this team', re.I)
EXPLAIN: tuple[tuple[str, str], ...] = (
    (r'anisette error|dns error|os error 1100[1-4]', 'signing_server_unreachable'),
    (r'session has expired|not logged in|no account|no accounts', 'apple_login_required'),
    (r'incorrect|invalid username|-20101|-22406', 'apple_id_wrong'),
    (r'does not have pairing file|pairing', 'device_pairing_required'),
    (r'9401|is not available', 'app_id_taken'),
    (r'maximum number of apps|-?7460|certificate', 'certificate_limit'),
    (r'passcode|locked', 'device_locked'),
)


def explain(text: str) -> str:
    low = (text or '').lower()
    for pat, code in EXPLAIN:
        if re.search(pat, low):
            return code
    return 'device_install_failed'


def plume_data_dir() -> Path:
    base = os.environ.get('APPDATA') or os.environ.get('XDG_CONFIG_HOME') or os.path.join(
        os.path.expanduser('~'), '.config')
    return Path(base) / 'PlumeImpactor'


def plume_env() -> dict[str, str]:
    # Fixed info level: success is read from plumesign's "Installation complete" line.
    return dict(os.environ, RUST_LOG='info')


def account() -> tuple[str, str] | None:
    """(Apple ID, team ID) selected in Impactor / plumesign's account store, or None when signed out."""
    try:
        store = json.loads((plume_data_dir() / 'accounts.json').read_text(encoding='utf-8'))
    except (OSError, ValueError):
        return None
    if not isinstance(store, dict):
        return None
    accounts = store.get('accounts') or {}
    if not isinstance(accounts, dict) or not accounts:
        return None
    email = str(store.get('selected_account') or '')
    if email not in accounts:
        if len(accounts) != 1:
            return None
        email = next(iter(accounts))
    team = str((accounts.get(email) or {}).get('team_id') or '')
    return email, (team if re.fullmatch(r'[A-Za-z0-9]{10}', team) else '')


def _plumesign_names() -> tuple[str, ...]:
    return ('plumesign.exe', 'plumesign-windows-x86_64.exe') if os.name == 'nt' else ('plumesign',)


def find_plumesign(explicit: str = '', extra_dirs: Iterable[str] = ()) -> str | None:
    """explicit > NX2APPLE_PLUMESIGN / S2A_PLUMESIGN > PATH > next to Impactor or in an S2Arm checkout."""
    cands: list[str] = [explicit, os.environ.get(PLUMESIGN_ENV, ''), os.environ.get('S2A_PLUMESIGN', '')]
    for n in _plumesign_names():
        cands.append(shutil.which(n) or '')
    dirs = [d for d in extra_dirs if d]
    local = os.environ.get('LOCALAPPDATA', '')
    if local:
        dirs += [os.path.join(local, 'NX2Apple', 'tools'), os.path.join(local, 'Programs', 'Impactor'),
                 os.path.join(local, 'Programs', 'PlumeImpactor')]
    for env in ('ProgramFiles', 'ProgramFiles(x86)'):
        if os.environ.get(env):
            dirs += [os.path.join(os.environ[env], 'Impactor'), os.path.join(os.environ[env], 'PlumeImpactor')]
    for d in dirs:
        cands += glob.glob(os.path.join(glob.escape(d), 'plumesign*'))
        cands += glob.glob(os.path.join(glob.escape(d), 'build', '*', 'plumesign*'))
    for c in cands:
        if c and os.path.isfile(c) and (os.name != 'nt' or c.lower().endswith('.exe')):
            return c
    return None


def login(exe: str, apple_id: str, password: str, ask_code: Callable[[bool], str | None],
          log: LogCb | None = None, timeout: float = 900.0) -> tuple[str, str]:
    """`plumesign account login -u <id>`: password and 2FA code go to its standard input only.
    `ask_code(can_sms)` returns the 6-digit code, 'sms', or None to give up. -> (Apple ID, team)."""
    say = log or (lambda _m: None)
    flags = getattr(subprocess, 'CREATE_NO_WINDOW', 0)
    proc = subprocess.Popen([exe, 'account', 'login', '-u', apple_id], stdin=subprocess.PIPE,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, env=plume_env(),
                            creationflags=flags)
    text = bytearray()
    lock = threading.Lock()

    def pump() -> None:
        while True:
            b = proc.stdout.read1(4096) if hasattr(proc.stdout, 'read1') else proc.stdout.read(1)
            if not b:
                return
            with lock:
                text.extend(b)

    th = threading.Thread(target=pump, daemon=True)
    th.start()
    try:
        proc.stdin.write((password + '\n').encode())
        proc.stdin.flush()
    except OSError:
        pass
    answered = 0
    end = time.monotonic() + timeout
    while proc.poll() is None and time.monotonic() < end:
        time.sleep(0.2)
        with lock:
            seen = text.decode('utf-8', 'replace')
        if len(NEED_CODE.findall(seen)) > answered:
            answered = len(NEED_CODE.findall(seen))
            if answered > 3:
                proc.kill()
                raise DeviceError('Apple keeps asking for a new code; sign in with the Apple ID of your own device',
                                  'two_factor_wrong')
            code = ask_code("type 'sms'" in seen.lower())
            if not code:
                proc.kill()
                raise Cancelled()
            try:
                proc.stdin.write((code.strip() + '\n').encode())
                proc.stdin.flush()
            except OSError:
                pass
    if proc.poll() is None:
        proc.kill()
    th.join(2)
    out = text.decode('utf-8', 'replace')
    say('[plumesign] ' + '\n[plumesign] '.join(ln for ln in out.splitlines() if ln.strip() and password not in ln))
    acct = account()
    if proc.returncode == 0 and (LOGIN_OK.search(out) or acct):
        return acct or (apple_id, '')
    code = explain(out)
    tail = [ln for ln in out.splitlines() if ln.strip() and 'RUST_BACKTRACE' not in ln][-1:] or ['(no output)']
    raise DeviceError(f'Apple ID sign-in failed ({code}): {tail[0][-300:]}',
                      code if code != 'device_install_failed' else 'apple_login_failed')


def ipa_bundle_id(ipa: str | os.PathLike) -> str:
    with zipfile.ZipFile(ipa) as z:
        n = next(x for x in z.namelist() if re.fullmatch(r'Payload/[^/]+\.app/Info\.plist', x))
        return str(plistlib.loads(z.read(n))['CFBundleIdentifier'])


def bundle_for_signing(ipa: str | os.PathLike, team: str) -> str:
    """`<ipa bundle id>.<team in lower case>`: stable across reinstalls (plumesign's own suffix is
    upper case and it compares existing App IDs case-sensitively, which breaks the second install)."""
    try:
        base = ipa_bundle_id(ipa)
    except (OSError, KeyError, StopIteration, zipfile.BadZipFile, plistlib.InvalidFileException):
        base = DEFAULT_SHELL_BUNDLE_ID
    team = (team or '').lower()
    if not team or base.lower().endswith('.' + team):
        return base
    return f'{base}.{team}'


def _run(cmd: list[str], log: LogCb) -> tuple[int, str]:
    flags = getattr(subprocess, 'CREATE_NO_WINDOW', 0)
    p = subprocess.run(cmd, capture_output=True, text=True, encoding='utf-8', errors='replace',
                       env=plume_env(), creationflags=flags)
    text = (p.stdout or '') + (p.stderr or '')
    for ln in text.splitlines():
        if ln.strip() and 'DEBUG' not in ln:
            log('[plumesign] ' + ln)
    return p.returncode, text


def _fail(text: str, what: str) -> DeviceError:
    tail = [ln for ln in text.splitlines() if ln.strip() and 'DEBUG' not in ln and 'RUST_BACKTRACE' not in ln][-1:]
    code = explain(text)
    return DeviceError(f'{what} ({code}): {(tail or ["(no output)"])[0][-300:]}', code)


def sign_and_install(exe: str, ipa: str | os.PathLike, dev: Device, *, bundle: str = '',
                     name: str = '', log: LogCb | None = None, retry_wait: float = 3.0) -> str:
    """Sign with the saved Apple ID, register the device, install. -> bundle ID installed on the device."""
    say = log or (lambda _m: None)
    with tempfile.TemporaryDirectory(prefix='nx2a-sign-') as t:
        out = Path(t, 'signed.ipa')

        def sign(register: bool) -> tuple[int, str]:
            cmd = [exe, 'sign', '--package', str(ipa), '--apple-id']
            if register:
                cmd += ['--register-and-install', '--udid', str(dev.device_id)]
            cmd += ['-o', str(out)]
            if name:
                cmd += ['--custom-name', name]
            if bundle:
                cmd += ['--custom-identifier', bundle]
            return _run(cmd, say)

        rc, text = sign(True)
        if (rc or 'Installation complete' not in text) and explain(text) == 'signing_server_unreachable':
            say('[device] signing server unreachable, retrying once')
            time.sleep(retry_wait)
            rc, text = sign(True)
        if rc or 'Installation complete' not in text:
            if not ALREADY_REGISTERED.search(text):
                raise _fail(text, 'signing / installing failed')
            # The device is already on the team (plumesign compares the dashed UDID literally): sign only,
            # then install the signed package.
            say('[device] device already registered on this team: signing only, then installing')
            rc, text = sign(False)
            if rc or not out.is_file():
                raise _fail(text, 'signing failed')
            rc, text = _run([exe, 'device', '--udid', str(dev.device_id), '--install', str(out)], say)
            if rc:
                raise _fail(text, 'installing failed')
        if out.is_file():
            try:
                return ipa_bundle_id(out)
            except (OSError, KeyError, StopIteration, zipfile.BadZipFile, plistlib.InvalidFileException):
                pass
    return bundle or ipa_bundle_id(ipa)


def ipa_stamp(ipa: str | os.PathLike) -> str:
    """Cheap identity of the exported IPA (size + mtime): reinstall only when it changed."""
    try:
        st = os.stat(ipa)
    except OSError:
        return ''
    return f'{st.st_size}:{st.st_mtime_ns}'
