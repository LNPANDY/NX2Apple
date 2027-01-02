"""State, dependency detection and the build runner. No UI here: the window connects to signals."""
from __future__ import annotations

import json
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import threading
import time
import zipfile
import zlib
from collections.abc import Callable
from dataclasses import dataclass, field
from enum import Enum
from pathlib import Path

from PySide6.QtCore import QSettings, Q_ARG, QMetaObject, QObject, Qt, QThread, Signal, Slot

_REAL_QSETTINGS = QSettings


class _IsolatedTestSettings:
    """Per-instance in-memory settings used under unittest unless a test explicitly patches QSettings."""

    def __init__(self) -> None:
        self._store: dict[str, object] = {}

    def value(self, key: str, default: object = None, type: type | None = None) -> object:  # noqa: A002
        val = self._store.get(key, default)
        if type is not None and val is not None:
            if type is bool and isinstance(val, str):
                return val.lower() in ('1', 'true', 'yes')
            try:
                return type(val)
            except (TypeError, ValueError):
                return default
        return val

    def setValue(self, key: str, value: object) -> None:
        self._store[key] = value

    def remove(self, key: str) -> None:
        self._store.pop(key, None)

    def sync(self) -> None:
        pass

from . import app_update
from . import archive_guard as ag
from . import build_failure as bf
from . import build_notes
from . import build_queue as bq
from . import engine
from . import input_staging
from . import inputs
from . import library as lib
from . import nsz_setup
from . import platform_util as pu
from . import post_build_cleanup as pbc
from . import romfs_languages
from . import s2arm_builder
from . import upstream_store
from .i18n import Lang
from .l10n import adapt_windows_text, ios_env_file_text, t


# ---------------------------------------------------------------- dependency rows

class DepState(Enum):
    OK = 'ok'
    MISSING = 'missing'
    OLD = 'old'          # present but unusable (a too-old interpreter, a stub launcher)


@dataclass
class Dep:
    id: str
    title_key: str
    hint_key: str
    state: DepState = DepState.MISSING
    detail: str = ''            # a path, or a localisation key, or "key:arg"
    install: list[str] = field(default_factory=list)   # command that fixes it, empty = manual
    installing: bool = False
    required: bool = True       # a missing optional row (spirv-cross for Metal games, glslangValidator)
                                # is not part of "缺 N 项": it does not stop the build in front of you
    pick_key: str = ''          # a manual row the user can point at a folder ('ios_sdk', 'metal_dir'):
                                # the panel grows a Choose button; the pick is validated and remembered
    fix_hint: str = ''          # an L10n key set when this row's install failed: what to do next
    last_error: str = ''        # the tool's own last error line, shown under the row (Mac parity)
    install_stage: str = ''     # short localized stage summary (e.g. "Step 1/3 · Downloading Python 45%")
    install_detail: str = ''    # detailed progress line (e.g. "Downloading python-3.12.8 — 12 / 26 MB (45%)")
    install_pct: int | None = None  # current sub-stage percentage (0..100), None when indeterminate
    queue_index: int = 0        # 1-based queue position during install_all_missing (0 = not queued)

    @property
    def ok(self) -> bool:
        return self.state is DepState.OK


# ---------------------------------------------------------------- build stages

@dataclass
class Stage:
    name: str
    state: str = 'pending'      # pending | running | done | failed
    detail: str = ''
    percent: float = 0.0
    id: int = 0


_STAGE_LINE_RE = re.compile(r'^(?:([✓✗⚠])\s*)?\[(\d+)/(\d+)\]\s+(.+)$')
_PSO_BASES_CACHE: tuple[tuple[str, int, float], int] | None = None
_PSO_BASES_LOCK = threading.Lock()
_PSO_LOG_BATCH_RE = re.compile(r'pso_offline: \S+: batch (\d+)/(\d+): (ready|\d+ bases)')
_PSO_LOG_MERGE_RE = re.compile(r'pso_offline: \S+: merging (\d+) batches')


def _pso_progress_from_logs(root: Path, cutoff: float) -> tuple[int, int, bool] | None:
    """Parse exact `(done, total, merging)` counts from `pso_offline.py`'s own log lines when present."""
    logs_dir = root / 'logs'
    best_log: Path | None = None
    best_mtime = -1.0
    for name in ('pso_offline_mac.log', 'build_ipa.log', 'build_framework.log', 'prepare_xcode.log'):
        cand = logs_dir / name
        try:
            st = cand.stat()
        except OSError:
            continue
        if st.st_size > 0 and st.st_mtime >= cutoff and st.st_mtime >= best_mtime:
            best_log = cand
            best_mtime = st.st_mtime
    if best_log is None:
        return None
    try:
        text = best_log.read_text(encoding='utf-8', errors='replace')
    except OSError:
        return None
    done = 0
    total = 0
    merging = False
    for line in text.splitlines():
        m = _PSO_LOG_BATCH_RE.search(line)
        if m:
            idx, tot, kind = int(m.group(1)), int(m.group(2)), m.group(3)
            if tot > 0:
                total = tot
                done = idx if kind == 'ready' else max(0, idx - 1)
                merging = False
            continue
        m2 = _PSO_LOG_MERGE_RE.search(line)
        if m2:
            tot = int(m2.group(1))
            if tot > 0:
                total = tot
                done = tot
                merging = True
    return (done, total, merging) if total > 0 else None


def pso_archive_progress(work_dir: str, batch_size: int = 1000) -> tuple[int, int, bool] | None:
    """Batch progress of pso_offline.py read from its log or work directory when native counts are absent."""
    global _PSO_BASES_CACHE
    if not work_dir or batch_size <= 0:
        return None
    root = Path(work_dir)
    chosen_work: Path | None = None
    root_mtime = -1.0
    root_size = 0
    for cand in (root / 'pso' / 'mac-work', root / 'ipa' / 'build' / 'ios' / 'pso' / 'work'):
        js = cand / 'bases.mtl4-json'
        try:
            st = js.stat()
        except OSError:
            continue
        if st.st_size > 0 and st.st_mtime >= root_mtime:
            chosen_work = cand
            root_mtime = st.st_mtime
            root_size = st.st_size
    if chosen_work is None:
        return None
    cutoff = root_mtime - 2.0

    # 1. Prefer `pso_offline.py`'s own batch log lines when present
    from_log = _pso_progress_from_logs(root, cutoff)
    if from_log is not None:
        return from_log

    # 2. Fall back to `batches.<arch>/NNNNN/`. Return None when no `batches.*` directory exists yet
    # so single-invocation `metal-tt` neither reads `bases.mtl4-json` nor shows a stuck "0 / N" at 0%.
    try:
        arch_dirs = [p for p in chosen_work.iterdir() if p.is_dir() and p.name.startswith('batches.') and len(p.name) > 8]
    except OSError:
        return None
    if not arch_dirs:
        return None
    chosen_arch_dir = max(arch_dirs, key=lambda p: p.stat().st_mtime if p.exists() else 0.0)
    arch = chosen_arch_dir.name[len('batches.'):]
    try:
        first_bst = (chosen_arch_dir / '00001' / 'bases.mtl4-json').stat()
    except OSError:
        return None
    if first_bst.st_mtime < cutoff:
        return None

    js_path = str(chosen_work / 'bases.mtl4-json')
    cache_key = (js_path, root_size, root_mtime)
    with _PSO_BASES_LOCK:
        cached = _PSO_BASES_CACHE
    if cached is not None and cached[0] == cache_key:
        bases_count = cached[1]
    else:
        try:
            data = Path(js_path).read_bytes()
        except OSError:
            return None
        bases_count = data.count(b'"vertex_function_descriptor"')
        if bases_count > 0:
            with _PSO_BASES_LOCK:
                _PSO_BASES_CACHE = (cache_key, bases_count)
    if bases_count <= batch_size:
        return None
    total = (bases_count - 1) // batch_size + 1
    done = 0
    for idx in range(1, total + 1):
        bdir = chosen_arch_dir / f'{idx:05d}'
        try:
            bst = (bdir / 'bases.mtl4-json').stat()
        except OSError:
            break
        if bst.st_mtime < cutoff:
            break
        if (bdir / f'{arch}.mtl4a.partial').exists() or not (bdir / f'key.{arch}').exists():
            break
        try:
            ast = (bdir / f'{arch}.mtl4a').stat()
        except OSError:
            break
        if ast.st_size <= 0:
            break
        done = idx
    pack_log = chosen_work / f'metal-pack.{arch}.log'
    try:
        merging = done == total and pack_log.stat().st_mtime >= cutoff
    except OSError:
        merging = False
    return (done, total, merging)


# ---------------------------------------------------------------- the model

class Model(QObject):
    """Everything the window reads, and every action it can take.

    Long work runs on a thread and reports through signals, so the window never blocks: Qt
    requires UI updates on the main thread, and a build takes minutes.
    """

    depsChanged = Signal()
    stagesChanged = Signal()
    logAppended = Signal(str)
    repoChanged = Signal()
    runningChanged = Signal(bool)
    finished = Signal(bool, str)          # ok, note
    appUpdateFound = Signal(str, str)     # tag, url
    appRelaunching = Signal()
    libraryChanged = Signal()
    driveCopyStateChanged = Signal()
    driveCopyProgress = Signal(object, object)   # done_bytes, total_bytes
    driveCopyFinished = Signal(bool, bool, str)  # ok, cancelled, info
    upstreamStateChanged = Signal()
    queueChanged = Signal()
    queueBatchCompleted = Signal(int, int, int)  # done, failed, skipped

    #: Set by the window: asks for a folder (QFileDialog lives in the UI layer) and returns the
    #: path, or '' when the user cancelled. `pick_dep_folder` calls it, so the model stays UI-free.
    ask_folder: Callable[[str], str] | None = None
    #: Same, for a file ('Metal Developer Tools*.zip' the user downloaded from Apple).
    ask_file: Callable[[str], str] | None = None
    ask_sdk_archive: Callable[[str], str] | None = None
    _metal_zip: Path | None = None
    _sdk_archive: Path | None = None

    def __init__(self, *, queue_file: str | os.PathLike | None = None) -> None:
        super().__init__()
        if 'unittest' in sys.modules and QSettings is _REAL_QSETTINGS:
            self.settings = _IsolatedTestSettings()
        else:
            self.settings = QSettings('NS Port Builder', 'NSPortBuilder')
        self.lang = Lang.initial()
        self.repo_path = self._find_repo()
        self.python_path, self.python_ok, self.python_ver = pu.find_python()
        self.dotnet_path, self.dotnet_ok = pu.find_dotnet()
        self.deps: list[Dep] = []
        self.deps_checked = False
        self._install_all_running = False
        self.install_all_step = 0
        self.install_all_total = 0
        self.install_all_pct = 0
        self.stages: list[Stage] = []
        self.running = False
        self.log_tail = ''
        self.engine_syncing = False   # tools/engine.py sync runs: the window shows a status line
        self.engine_failure: bf.Failure | None = None   # how the last sync stopped (engine.py's failure_kind), shown as a failure row with Try again
        self.failure: bf.Failure | None = None   # the script's known early stop (build_failure.py), None for any other
        self._last_build_inputs: tuple[str, ...] = ()
        self.override = bf.OverrideState()      # "Build anyway": one confirmed --allow-* for the next build
        self._last_error = ''   # the last real log line: the failure note names it (issue #52)
        self._is_fast_refresh = False
        self._fast_refresh_gen = 0
        self._fast_refresh_tid = ''
        self._fast_refresh_out_dir = ''
        self._fast_refresh_game_name = ''
        self._fast_refresh_external_img = ''
        self._defer_shell_export = False
        self._queued_external_img_path = ''
        self.drive_folder = ''
        self.game_dir = ''
        self.base_path = ''
        self.update_path = ''
        self.dlc_paths: list[str] = []
        self.keys_path = ''
        saved_upstream = self.settings.value('buildUpstream', 'nxnative', type=str)
        self.s2arm_path = self.settings.value('s2armPath', '', type=str)
        if not s2arm_builder.is_usable_tree(self.s2arm_path):
            managed = upstream_store.usable_managed_path('s2arm')
            if managed:
                self.s2arm_path = managed
        self.upstream_auto_switch_revision = 0
        def _safe_emit_upstream() -> None:
            try:
                self.upstreamStateChanged.emit()
            except RuntimeError:
                pass

        self._upstream_coordinator = upstream_store.UpstreamDownloadCoordinator(
            is_running=lambda: self.running,
            on_installed=self._on_upstream_installed,
            on_changed=_safe_emit_upstream,
        )
        self._upstream_version_checker = upstream_store.UpstreamVersionChecker(
            on_changed=_safe_emit_upstream,
        )
        self.upstream_states = self._upstream_coordinator.states
        self._upstream_lock = self._upstream_coordinator._lock
        if s2arm_builder.feature_enabled() and saved_upstream == 's2arm' and s2arm_builder.is_usable_tree(self.s2arm_path):
            self.build_upstream = 's2arm'
        else:
            self.build_upstream = 'nxnative'
        self.game_folder: inputs.GameFolderContents | None = None   # a game chosen as a folder of files or a NUP (no keys needed)
        self.game_folder_problem = ''   # why a chosen game folder cannot be built, shown on the base row
        self.out_dir = ''
        self.ipa_path = ''
        self.archive_path = ''
        self.mac_app_path = ''
        self.needs_replace_old_img_reminder = False
        self.updated_img_path = ''
        self.target = 'ios'   # 'ios' (an IPA) or 'mac-app' (a double-clickable Mac app; macOS only)
        raw_fetch_cheats = self.settings.value('autoFetchCheats', True)
        if isinstance(raw_fetch_cheats, str):
            self.auto_fetch_cheats = raw_fetch_cheats.strip().lower() not in ('0', 'false', 'no', 'off')
        else:
            self.auto_fetch_cheats = bool(raw_fetch_cheats)
        self._queued_auto_fetch_cheats: bool | None = None
        self._queued_cheat_dir = ''
        self._queued_cheat_file = ''
        raw_sep_romfs = self.settings.value('oneGameSeparateRomfs', False)
        if isinstance(raw_sep_romfs, str):
            self.separate_romfs = raw_sep_romfs.strip().lower() in ('1', 'true', 'yes', 'on')
        else:
            self.separate_romfs = bool(raw_sep_romfs)
        self._queued_separate_romfs: bool | None = None
        self.ipa_kind = 'shared'   # 'shared' (shell.ipaShared), 'oneGame' (shell.ipaOneGame), or 'framework' (shell.ipaFramework)
        self.export_bundle_id = str(self.settings.value('exportBundleID', '') or '').strip()
        self.library = lib.GameLibrary()
        self.library.sync_ios_shell_state(self.shell_cache_path)
        self.artwork = lib.ArtworkStore(on_updated=lambda _tid: self._emit_library_changed())
        self.repo_busy = False
        self.repo_behind: int | None = None
        self.repo_status = ''
        self.app_update: app_update.Release | None = None
        self.app_update_busy = False
        self.app_update_progress: float | None = None
        self.app_update_status = ''
        self._app_update_checked = False
        self.defender_busy = False
        self.defender_status_msg = ''
        self.defender_status_ok = False
        self._defender_gen = 0
        self._defender_lock = threading.RLock()
        self._defender_callbacks: dict[int, Callable[[bool, bool, str], None]] = {}
        self._proc: subprocess.Popen | None = None
        self._thread: threading.Thread | None = None
        self._build_cancelled = False
        self.drive_copying = False
        self.drive_copy_cancelling = False
        self.drive_copy_done = 0
        self.drive_copy_total = 0
        self.drive_copy_game = ''
        self.drive_copy_tid = ''
        self._drive_copy_cancel: threading.Event | None = None
        self._drive_copy_thread: threading.Thread | None = None
        self._drive_copy_lock = threading.RLock()
        self._drive_copy_gen = 0
        self._line_buf = ''
        self._pso_lock = threading.RLock()
        self._pso_poll_gen = 0
        self._pso_native_progress = False
        self._pso_poll_stop: threading.Event | None = None
        # Every log line also goes to a file, so a user on a handheld can send one file instead of
        # copying text out of the window. One file per run, overwritten at start; the path is shown
        # in the log's first line so it can be found.
        try:
            # LOCALAPPDATA is set on every normal Windows session, but a stripped environment
            # (a service, a scheduled task, this project's own test harness) may lack it: fall
            # back to the home directory rather than failing to start over a log file.
            if pu.IS_WIN:
                root = Path(os.environ.get('LOCALAPPDATA') or (Path.home() / 'AppData' / 'Local'))
                base = root / 'NS Port Builder' / 'logs'
            else:
                base = Path.home() / 'Library' / 'Logs' / 'NS Port Builder'
            base.mkdir(parents=True, exist_ok=True)
            self.log_path = base / 'last-run.log'
            self.log_path.write_text('', encoding='utf-8')
        except OSError:
            self.log_path = None

        if queue_file is not None:
            resolved_qfile: Path | None = Path(queue_file)
        elif 'unittest' in sys.modules and not os.environ.get('NSPB_STATE_DIR'):
            resolved_qfile = None
        else:
            resolved_qfile = bq.default_queue_file()
        self.build_queue = bq.BuildQueueStore(
            file_path=resolved_qfile,
            busy=lambda: bool(self.running or self.engine_syncing),
            start_entry=self.start_build_from_queue_entry,
            cancel_running=self.cancel_build,
            repack_shared_shell=self.start_repack_shell_ipa,
            on_changed=self._emit_queue_changed,
            on_batch_completed=self._emit_queue_batch_completed,
            schedule_next=self._schedule_queue_next,
        )
        self.finished.connect(self._on_finished_for_queue)

    # ---- strings

    def t(self, key: str, *args: object) -> str:
        res = t(key, self.lang, *args)
        if pu.IS_WIN or getattr(self, 'target_platform', 'ios') == 'ios':
            res = adapt_windows_text(key, res, getattr(self.lang, 'code', ''))
        return res

    # ---- shell cache folder (mirrors BuildStore+ShellRoot.swift)

    @staticmethod
    def default_shell_cache_path() -> str:
        return str(lib.default_state_dir() / 'shell')

    @property
    def shell_cache_path(self) -> str:
        saved = self.settings.value('shellRoot', '', type=str)
        if saved and saved.strip():
            return saved.strip()
        return self.default_shell_cache_path()

    @property
    def shell_cache_is_default(self) -> bool:
        try:
            return Path(self.shell_cache_path).resolve() == Path(self.default_shell_cache_path()).resolve()
        except OSError:
            return self.shell_cache_path == self.default_shell_cache_path()

    def move_shell_cache(self, target_dir: str, *, exact_dest: bool = False) -> tuple[bool, str]:
        if self.running:
            return False, self.t('shellCache.busy')
        if not target_dir or not target_dir.strip():
            return False, self.t('shellCache.problem.readOnly')
        src = Path(self.shell_cache_path)
        raw_target = Path(target_dir.strip())
        dst = raw_target if (exact_dest or raw_target.name.lower() == 'shell') else (raw_target / 'shell')
        try:
            src_res = src.resolve()
            dst_res = dst.resolve()
        except OSError:
            src_res, dst_res = src, dst
        if src_res == dst_res:
            return False, self.t('shellCache.problem.same')
        if src_res in dst_res.parents:
            return False, self.t('shellCache.problem.inside')
        try:
            if src.exists():
                if dst.exists() and any(dst.iterdir()):
                    return False, self.t('shellCache.problem.taken')
                dst.parent.mkdir(parents=True, exist_ok=True)
                shutil.copytree(src, dst, dirs_exist_ok=True)
                shutil.rmtree(src, ignore_errors=True)
            else:
                dst.mkdir(parents=True, exist_ok=True)
        except OSError as e:
            return False, self.t('shellCache.failed', str(e), str(src))
        default_res = Path(self.default_shell_cache_path()).resolve()
        if dst_res == default_res:
            self.settings.setValue('shellRoot', '')
        else:
            self.settings.setValue('shellRoot', str(dst))
        self.library.sync_ios_shell_state(self.shell_cache_path, persist=True)
        self._emit_library_changed()
        self.repoChanged.emit()
        return True, self.t('shellCache.moved', str(dst))

    def reset_shell_cache_default(self) -> tuple[bool, str]:
        return self.move_shell_cache(self.default_shell_cache_path(), exact_dest=True)

    def settings_value(self, key: str, default: bool | None = None) -> bool | None:
        v = self.settings.value(key, '', type=str)
        return default if v == '' else v.lower() == 'true'

    def settings_set(self, key: str, value: bool) -> None:
        self.settings.setValue(key, 'true' if value else 'false')

    def toggle_lang(self) -> None:
        self.lang = self.lang.other
        self.repoChanged.emit()
        self.depsChanged.emit()

    def set_lang(self, lang: Lang) -> None:
        self.lang = lang
        self.repoChanged.emit()
        self.depsChanged.emit()

    @Slot()
    def _emit_library_changed(self) -> None:
        try:
            if QThread.currentThread() is self.thread():
                self.libraryChanged.emit()
            else:
                QMetaObject.invokeMethod(self, '_emit_library_changed', Qt.QueuedConnection)
        except RuntimeError:
            pass

    @Slot()
    def _emit_deps_changed(self) -> None:
        try:
            if QThread.currentThread() is self.thread():
                self.depsChanged.emit()
            else:
                QMetaObject.invokeMethod(self, '_emit_deps_changed', Qt.QueuedConnection)
        except RuntimeError:
            pass

    @Slot()
    def _emit_repo_changed(self) -> None:
        try:
            if QThread.currentThread() is self.thread():
                self.repoChanged.emit()
            else:
                QMetaObject.invokeMethod(self, '_emit_repo_changed', Qt.QueuedConnection)
        except RuntimeError:
            pass

    @Slot()
    def _emit_queue_changed(self) -> None:
        try:
            if QThread.currentThread() is self.thread():
                self.queueChanged.emit()
            else:
                QMetaObject.invokeMethod(self, '_emit_queue_changed', Qt.QueuedConnection)
        except RuntimeError:
            pass

    @Slot(int, int, int)
    def _emit_queue_batch_completed(self, done_c: int, fail_c: int, skip_c: int) -> None:
        try:
            if QThread.currentThread() is self.thread():
                self.queueBatchCompleted.emit(done_c, fail_c, skip_c)
            else:
                QMetaObject.invokeMethod(
                    self,
                    '_emit_queue_batch_completed',
                    Qt.QueuedConnection,
                    Q_ARG(int, done_c),
                    Q_ARG(int, fail_c),
                    Q_ARG(int, skip_c),
                )
        except RuntimeError:
            pass

    def _schedule_queue_next(self, _fn: Callable[[], None]) -> None:
        try:
            QMetaObject.invokeMethod(self, '_run_queue_next', Qt.QueuedConnection)
        except RuntimeError:
            pass

    @Slot()
    def _run_queue_next(self) -> None:
        self.build_queue.process_next()

    @Slot(bool, str)
    def _on_finished_for_queue(self, ok: bool, note: str) -> None:
        self.build_queue.on_build_finished(
            ok,
            note,
            stopped=bool(getattr(self, '_build_cancelled', False)),
        )

    def can_enqueue_current_game(self) -> bool:
        if self.game_folder is not None:
            return not bool(self.game_folder_problem)
        return bool(self.base_path)

    def snapshot_current_queue_entry(self) -> bq.QueueEntry | None:
        """Take an immutable queue snapshot of the Builds form's current game selection."""
        folder = self.game_folder
        if folder is not None:
            if self.game_folder_problem:
                return None
            tid = folder.title_id_hex if folder.has_title_id else inputs.build_key(folder.script_input, self.keys_path)
            newest = folder.newest_update
            name = bq._resolve_display_name(
                tid,
                folder.script_input,
                engine_path=self.engine_path,
                library=self.library,
            )
            return bq.QueueEntry(
                title_id=tid,
                name=name,
                base_path=folder.base_path,
                update_path=newest[1] if newest else '',
                dlc_paths=[p for _, p in folder.dlc],
                keys_path='',
                game_dir=folder.script_input,
                is_game_folder=True,
                out_dir=self.out_dir,
                target=self.target,
                ipa_kind=self.ipa_kind,
                separate_romfs=self.separate_romfs,
                upstream=self.build_upstream,
                auto_fetch_cheats=self.auto_fetch_cheats,
            )
        if not self.base_path:
            return None
        tid = inputs.build_key(self.base_path, self.keys_path)
        name = bq._resolve_display_name(
            tid,
            self.base_path,
            engine_path=self.engine_path,
            library=self.library,
        )
        return bq.QueueEntry(
            title_id=tid,
            name=name,
            base_path=self.base_path,
            update_path=self.update_path,
            dlc_paths=list(self.dlc_paths),
            keys_path=self.keys_path,
            game_dir=self.game_dir or str(Path(self.base_path).parent),
            is_game_folder=False,
            out_dir=self.out_dir,
            target=self.target,
            ipa_kind=self.ipa_kind,
            separate_romfs=self.separate_romfs,
            upstream=self.build_upstream,
            auto_fetch_cheats=self.auto_fetch_cheats,
        )

    def enqueue_current_game(self, *, auto_start: bool = False) -> bool:
        entry = self.snapshot_current_queue_entry()
        if entry is None:
            return False
        return self.build_queue.enqueue([entry], auto_start=auto_start) > 0

    def default_games_output_dir(self) -> str:
        """Default output folder for new and batch builds: Settings Games folder first, then active out_dir."""
        games_folder = (getattr(self.library, 'games_folder', '') or '').strip()
        if games_folder and os.path.isdir(games_folder):
            return games_folder
        out_dir = (self.out_dir or '').strip()
        if out_dir and os.path.isdir(out_dir):
            return out_dir
        return ''

    def enqueue_discovered_games(self, games: list[bq.DiscoveredGame], *, auto_start: bool = False) -> int:
        if not games:
            return 0
        import uuid as _uuid
        batch_id = _uuid.uuid4().hex
        default_out = self.default_games_output_dir()
        entries = [
            g.to_queue_entry(
                out_dir=bq.resolve_batch_out_dir(g, library=self.library, default_out_dir=default_out),
                target=self.target,
                ipa_kind=self.ipa_kind,
                separate_romfs=self.separate_romfs,
                upstream=self.build_upstream,
                auto_fetch_cheats=self.auto_fetch_cheats,
                keys_path=self.keys_path,
                batch_id=batch_id,
            )
            for g in games
        ]
        return self.build_queue.enqueue(entries, auto_start=auto_start)

    def start_build_from_queue_entry(
        self,
        entry: bq.QueueEntry,
        defer_shell_export: bool = False,
    ) -> str | None:
        """Apply a queued entry's snapshot and launch its build. Returns None on launch, or a failure reason."""
        if self.running or self.engine_syncing:
            return self.t('queue.cannotStart')
        if self.deps_checked and not self.all_deps_ok:
            return self.t('status.installFirst')
        if entry.upstream == 's2arm':
            if not s2arm_builder.feature_enabled() or not s2arm_builder.is_usable_tree(self.s2arm_path):
                return self.t('upstream.s2armMissing')
        elif not self.repo_ok:
            return self.t('msg.repoInvalidEmpty')

        self.build_upstream = entry.upstream
        self.target = entry.target
        self.ipa_kind = entry.ipa_kind
        self.out_dir = entry.out_dir

        if entry.is_game_folder:
            src = entry.game_dir or entry.base_path
            if not src or os.path.islink(src) or not os.path.exists(src):
                return self.t('queue.cannotStart')
            self.take_game_folder(src)
            if self.game_folder_problem:
                return self.game_folder_problem
            if self.game_folder is None:
                return self.t('queue.cannotStart')
        else:
            if not entry.base_path or os.path.islink(entry.base_path) or not os.path.isfile(entry.base_path):
                return self.t('status.needInputs')
            eff_keys = entry.keys_path or self.keys_path
            if not eff_keys or os.path.islink(eff_keys) or not os.path.isfile(eff_keys):
                return self.t('status.needInputs')
            if entry.update_path and os.path.islink(entry.update_path):
                return self.t('queue.cannotStart')
            if any(dp and os.path.islink(dp) for dp in entry.dlc_paths):
                return self.t('queue.cannotStart')
            self.leave_game_folder()
            self.base_path = entry.base_path
            self.update_path = entry.update_path
            self.dlc_paths = list(entry.dlc_paths)
            self.keys_path = eff_keys
            self.game_dir = entry.game_dir or str(Path(entry.base_path).parent)
            self._emit_repo_changed()

        self._defer_shell_export = bool(defer_shell_export and entry.target == 'ios' and entry.ipa_kind == 'shared')
        self._queued_auto_fetch_cheats = entry.auto_fetch_cheats
        self._queued_cheat_dir = entry.cheat_dir
        self._queued_cheat_file = entry.cheat_file
        self._queued_separate_romfs = entry.separate_romfs
        started_async = False
        try:
            self.start_build()
            started_async = bool(self.running or self.engine_syncing)
        finally:
            if not started_async:
                self._defer_shell_export = False
                self._queued_auto_fetch_cheats = None
                self._queued_cheat_dir = ''
                self._queued_cheat_file = ''
                self._queued_separate_romfs = None
        if not started_async and self.build_queue.running_entry is not None:
            if self.build_queue.running_entry.id == entry.id:
                return self.t('queue.cannotStart')
        return None

    def load_game_from_library(self, game: lib.LibraryGame) -> None:
        base = (game.inputs.get('base') or [''])[0]
        if base and inputs.is_game_folder_candidate(base):
            self.take_game_folder(base)
        else:
            self.leave_game_folder()
            self.base_path = base
            self.update_path = (game.inputs.get('update') or [''])[0]
            self.dlc_paths = list(game.inputs.get('dlc') or [])
            keys = (game.inputs.get('keys') or [''])[0]
            if keys:
                self.keys_path = keys
        games_folder = (getattr(self.library, 'games_folder', '') or '').strip()
        default_out = games_folder if (games_folder and os.path.isdir(games_folder)) else ''
        self.out_dir = lib.resolve_game_output_dir(game, default_out_dir=default_out)
        self.ipa_path = game.ipa_path if game.has_ipa else ''
        arch = game.archive_path if game.has_archive else ''
        if (not arch or Path(arch).name == 'romfs') and re.fullmatch(r'[0-9A-Fa-f]{16}', game.title_id or ''):
            base_parent = Path(self.game_folder.folder) if self.game_folder is not None else (
                Path(self.base_path).parent if self.base_path else None)
            root = Path(self.out_dir) if self.out_dir else base_parent
            if root is not None:
                found_arch = lib.find_game_archive_dir(str(root), game.title_id, game.name)
                if found_arch:
                    cand = Path(found_arch)
                    if (
                        pbc.primary_romfs_image(cand) is not None
                        or (cand / 'romfs').is_dir()
                        or (cand / 'aoc').is_dir()
                    ):
                        arch = str(cand)
        self.archive_path = arch
        self.effective_work_dir = ''
        self.library.select(game.title_id)
        self.repoChanged.emit()

    # ---- repository

    @staticmethod
    def is_repo(d: str) -> bool:
        return engine.is_checkout(d)   # a checkout with tools/engine.py, a synced engine/, or an engine tree (#214)

    @property
    def engine_path(self) -> str:
        """The folder holding dm/ and scripts/: the checkout's engine/, or an engine tree itself (engine.py's rule)."""
        return engine.engine_root(self.repo_path)

    def sync_engine(self, then: Callable[[bool], None] | None = None) -> None:
        """Run `tools/engine.py sync` on a thread when engine/ is stale (after a pull, at the start, before a build that
        needs it). A no-op for a checkout from before #214 or a current engine/. `then(ok)` runs after it."""
        if getattr(self, '_engine_syncing', False):
            if then: then(True)
            return
        if not engine.is_stale(self.repo_path):
            self.engine_failure = None
            if then: then(True)
            return
        py = self.python_path or ('python' if pu.IS_WIN else '/usr/bin/python3')
        cmd = engine.sync_command(self.repo_path, py)
        self._engine_syncing = True
        self.engine_syncing = True
        self.engine_failure = None
        self.log('$ ' + ' '.join(cmd) + '\n')
        self.repoChanged.emit()   # the window shows the status line

        def work() -> None:
            # The sync drives git throughout (hooks, fetch, patch, pack), and Windows may have
            # no git at all — the same player this app installed PortableGit for during the
            # clone. Install it here too, and put it on the child's PATH: engine.py and
            # tools/patches.py spawn `git` by name, and a GUI launch inherits no PATH to find
            # it on (the sync failed with WinError 2 before either step ran).
            extra: dict[str, str] | None = None
            if pu.IS_WIN:
                git = self._ensure_windows_git()
                if not git:
                    self._engine_syncing = False
                    self.engine_syncing = False
                    self.engine_failure = bf.Failure(engine.ENGINE_SYNC)
                    self._emit_repo_changed()
                    if then: then(False)
                    return
                extra = {'PATH': str(Path(git).parent) + os.pathsep + pu.child_env()['PATH']}
            ok, kind = engine.run_sync(cmd, self.repo_path, self.log, env=pu.child_env(extra), **pu.no_window_kwargs())
            self._engine_syncing = False
            self.engine_syncing = False
            self.engine_failure = None if ok else bf.Failure(kind or engine.ENGINE_SYNC)
            self._emit_repo_changed()
            if then: then(ok)

        threading.Thread(target=work, daemon=True).start()

    def retry_engine_sync(self) -> None:
        """The failure row's Try again: clears the row and runs the sync again."""
        if self.engine_syncing:
            return
        self.engine_failure = None
        self.sync_engine()
        self.repoChanged.emit()

    def _find_repo(self) -> str:
        bundled = engine.bundled_engine()
        if bundled:
            return bundled
        saved = os.environ.get('NSPB_REPO', '')
        if self.is_repo(saved):
            return saved
        seeds = [Path.cwd(), Path(__file__).resolve().parents[2], Path.home()]
        for base in ('Documents', 'Desktop', ''):
            seeds.append(Path.home() / base / 'NX2Apple' if base else Path.home() / 'NX2Apple')
        for s in seeds:
            d = Path(s)
            for _ in range(4):
                if self.is_repo(str(d)):
                    return str(d)
                if d.parent == d:
                    break
                d = d.parent
        return ''

    @property
    def repo_ok(self) -> bool:
        return self.is_repo(self.repo_path)

    @property
    def uses_bundled_engine(self) -> bool:
        return bool(engine.bundled_engine())

    @property
    def repo_is_git(self) -> bool:
        return not self.uses_bundled_engine and bool(self.repo_path) and Path(self.repo_path, '.git').exists()

    def supports_work_dir(self) -> bool:
        """Whether the checkout's build script declares --work-dir (an upstream checkout or an
        old ZIP does not; passing it there stops at argparse — issue #5)."""
        f = Path(self.engine_path, 'scripts', 'build_ipa_from_nsp.py')
        if not f.is_file() and engine.has_engine_tool(self.repo_path):
            return True   # engine/ is not made yet: the fork's engine always has --work-dir (patch 0007)
        try:
            text = f.read_text(encoding='utf-8', errors='replace')
        except OSError:
            return False
        return "'--work-dir'" in text or '"--work-dir"' in text

    def supports_romfs_from(self) -> bool:
        """Whether the checkout's build script declares --romfs-from (#708)."""
        f = Path(self.engine_path, 'scripts', 'build_ipa_from_nsp.py')
        if not f.is_file() and engine.has_engine_tool(self.repo_path):
            return True
        try:
            text = f.read_text(encoding='utf-8', errors='replace')
        except OSError:
            return False
        return "'--romfs-from'" in text or '"--romfs-from"' in text

    def supports_romfs_mode(self) -> bool:
        """Whether the checkout's build script declares `--romfs` (`bundle` / `separate`)."""
        f = Path(self.engine_path, 'scripts', 'build_ipa_from_nsp.py')
        if not f.is_file() and engine.has_engine_tool(self.repo_path):
            return True
        try:
            text = f.read_text(encoding='utf-8', errors='replace')
        except OSError:
            return False
        return "'--romfs'" in text or '"--romfs"' in text

    def set_separate_romfs(self, enabled: bool) -> None:
        val = bool(enabled)
        self.separate_romfs = val
        try:
            self.settings.setValue('oneGameSeparateRomfs', val)
        except Exception:
            pass

    def supports_shell_framework(self) -> bool:
        return (Path(self.engine_path, 'dm', 'ios', 'Shell').is_dir()
                or Path(self.engine_path, 'dm', 'ios', 'framework').is_dir()
                or Path(self.engine_path, 'dm', 'ios', 'shell').is_dir())

    def set_auto_fetch_cheats(self, enabled: bool) -> None:
        val = bool(enabled)
        self.auto_fetch_cheats = val
        try:
            self.settings.setValue('autoFetchCheats', val)
        except Exception:
            pass

    def supports_cheat_dir(self) -> bool:
        f = Path(self.engine_path, 'scripts', 'build_ipa_from_nsp.py')
        if not f.is_file() and engine.has_engine_tool(self.repo_path):
            return True
        try:
            text = f.read_text(encoding='utf-8', errors='replace')
        except OSError:
            return False
        return "'--cheat-dir'" in text or '"--cheat-dir"' in text

    def supports_fetch_cheats(self) -> bool:
        f = Path(self.engine_path, 'scripts', 'build_ipa_from_nsp.py')
        if not f.is_file() and engine.has_engine_tool(self.repo_path):
            return True
        try:
            text = f.read_text(encoding='utf-8', errors='replace')
        except OSError:
            return False
        return "'--fetch-cheats'" in text or '"--fetch-cheats"' in text

    # ---- dependencies

    def check_deps(self) -> None:
        self.deps_checked = False
        self.sync_engine()   # at the start: a checkout whose engine/ is missing or older than its pin (#214)
        threading.Thread(target=self._check_deps_worker, daemon=True).start()

    def _check_deps_worker(self) -> None:
        """Build the dependency rows off the UI thread.

        Any exception has to leave the panel in a finished state: an unhandled one killed this
        thread while `deps_checked` stayed False, so the panel sat on "Checking…" forever and the
        handheld report read "Check again does nothing". A failed check now says so.
        """
        try:
            if not getattr(self, 'is_s2arm_selected', False):
                engine.ensure_bundled_engine_pruned(self.engine_path or None)
            self._check_deps()
        except RuntimeError:
            return
        except Exception as e:                     # noqa: BLE001 - a check must never be fatal
            import traceback
            self.log(f'dependency check failed: {type(e).__name__}: {e}\n')
            self.log(traceback.format_exc() + '\n')
            self.deps = []
            self.deps_checked = True
            self._emit_deps_changed()

    def _python_row(self, py: str, py_ok: bool, py_ver: str) -> Dep:
        """The interpreter row: fine, missing packages, missing interpreter, or too old.

        "Too old" is wrong when the machine has no interpreter at all — the report's handheld
        fails `python3 --version`, and the old two-placeholder string rendered with one argument
        put a literal %@ on screen. A missing interpreter is its own state, and on Windows its
        fix is the in-app installer.
        """
        is_s2arm = self.is_s2arm_selected
        if py_ok and is_s2arm:
            missing_s2a = s2arm_builder.missing_python_packages(py, tree=getattr(self, 's2arm_path', ''))
            if missing_s2a:
                return Dep(
                    'python',
                    'dep.python',
                    'dep.python.hint',
                    DepState.MISSING,
                    'dep.python.s2armMissing:' + ', '.join(missing_s2a),
                    install=[py, '-m', 'pip', 'install', *missing_s2a],
                )
        if py_ok:
            return Dep('python', 'dep.python', 'dep.python.hint', DepState.OK, py)
        if py_ver and pu._ver_tuple(py_ver) >= pu.MIN_PYTHON:
            pkgs = ['lz4', 'capstone', 'unicorn', 'fonttools', 'zbic', 'backports.zstd', 'nsz']
            if is_s2arm:
                for p in s2arm_builder.PIP_PACKAGES:
                    if p.lower() not in {x.lower() for x in pkgs}:
                        pkgs.append(p)
            return Dep('python', 'dep.python', 'dep.python.hint', DepState.MISSING,
                       f'dep.python.missing:{py} ({py_ver})',
                       install=[py, '-m', 'pip', 'install', *pkgs])
        if pu.IS_WIN:
            return Dep('python', 'dep.python', 'dep.python.hint', DepState.MISSING,
                       f'dep.python.none:{py or "python3"}',
                       install=['__win__:python'])
        return Dep('python', 'dep.python', 'dep.python.hint', DepState.OLD,
                   f'dep.python.old:{py_ver or "?"}')

    def _check_deps(self) -> None:
        deps: list[Dep] = []

        # Python + packages. The Windows refinement (the interpreter the app installed for
        # itself) happens in `_windows_deps`, which is the only place allowed to load the
        # Windows-only modules.
        py, py_ok, py_ver = pu.find_python()
        self.python_path, self.python_ok, self.python_ver = py, py_ok, py_ver
        deps.append(self._python_row(py, py_ok, py_ver))

        # .NET. On Windows the row comes from `_windows_deps()` instead: there the check has to be
        # "SDK 10 or newer is installed" (nx_extract targets net10.0) and the fix is an in-app
        # download, neither of which `find_dotnet` knows about. This generic row is what the
        # Windows panel used to be missing entirely — the handheld report's first line,
        # ".NET SDK 10 never appears in the log", came from exactly that gap.
        dn = dn_ok = None
        if not pu.IS_WIN:
            if self.is_s2arm_selected:
                dn, dn_ok, req_ver, old_ver = s2arm_builder.find_dotnet_for_s2arm(tree=getattr(self, 's2arm_path', ''))
                if dn_ok:
                    dn_detail = dn
                    dn_state = DepState.OK
                elif old_ver:
                    dn_detail = 'dep.dotnet.s2armOld:' + old_ver + ':' + req_ver
                    dn_state = DepState.OLD
                else:
                    dn_detail = 'dep.dotnet.s2armMissing:' + req_ver
                    dn_state = DepState.MISSING
                dn_install = [] if dn_ok else [
                    '/bin/bash', '-c',
                    'curl -sSL https://dot.net/v1/dotnet-install.sh -o /tmp/di.sh && chmod +x /tmp/di.sh && /tmp/di.sh --channel 10.0 --install-dir $HOME/.dotnet',
                ]
                deps.append(Dep('dotnet', 'dep.dotnet', 'dep.dotnet.hint', dn_state, dn_detail, install=dn_install))
            else:
                dn, dn_ok = pu.find_dotnet()
                deps.append(Dep('dotnet', 'dep.dotnet', 'dep.dotnet.hint',
                                DepState.OK if dn_ok else DepState.MISSING,
                                dn if dn_ok else 'dep.dotnet.missing'))

        # Xcode (macOS) or the cross toolchain (Windows)
        if pu.IS_WIN:
            deps.extend(self._windows_deps(deps))
        else:
            xc = pu.xcode_ok()
            sdk = xc and pu.ios_sdk_ok()
            deps.append(Dep('xcode', 'dep.xcode', 'dep.xcode.hint',
                            DepState.OK if sdk else DepState.MISSING,
                            '' if sdk else ('dep.xcode.noSDK' if xc else ''),
                            install=[] if sdk else (['/usr/bin/xcodebuild', '-downloadPlatform', 'iOS'] if xc else [])))
            mtl = pu.metal_toolchain_ok()
            deps.append(Dep('metal', 'dep.metal', 'dep.metal.hint',
                            DepState.OK if mtl else DepState.MISSING,
                            '' if mtl else 'dep.metal.missing',
                            install=[] if mtl else ['/usr/bin/xcodebuild', '-downloadComponent', 'MetalToolchain']))

            # the remaining command-line tools (xcodegen is macOS-only: the Windows build packs
            # the app directly and needs no project file)
            for tool, key in (('xcodegen', 'dep.xcodegen'), ('zstd', 'dep.zstd'),
                              ('spirv-cross', 'dep.spirv')):
                found = pu.find_tool(tool)
                deps.append(Dep('tool:' + tool, key, key + '.hint',
                                DepState.OK if found else DepState.MISSING, found or ''))

        # Carry the in-flight flag across the rebuild. `check_deps` runs on a timer, at the end of
        # every install, and whenever the user presses "Check again" — and each of those replaces
        # every Dep object. Without this, a row being installed came back as a fresh `installing
        # = False` row, so the panel showed an Install button for a download that was still
        # running and pressing it started a second one (the report: "I installed LLVM and the SDK
        # several times"). Two downloads into one folder is also how a half-unpacked toolchain
        # appears on disk.
        running = {d.id for d in self.deps if d.installing}
        for d in deps:
            if d.id in running:
                d.installing = True
        # The failure note and live progress belong to the row, and a check (which rebuilds every
        # row) must not wipe them: they clear when that row finishes or installs successfully.
        previous = {d.id: d for d in self.deps}
        for d in deps:
            p = previous.get(d.id)
            if p is not None:
                if p.installing:
                    d.install_stage = p.install_stage
                    d.install_detail = p.install_detail
                    d.install_pct = p.install_pct
                if not d.ok:
                    d.queue_index = p.queue_index
                    d.last_error, d.fix_hint = p.last_error, p.fix_hint

        self.deps = deps
        # The panel can only show one row at a time; the log keeps every detail, so a report sent
        # from a handheld always carries the full probe text (the truncated link row is why this
        # exists).
        for d in deps:
            if not d.ok and d.detail:
                # three placeholders, three args: a mismatch makes t() fall back to the raw
                # "dependency %@: [%@] %@" line (the report's log had it six times)
                name = d.title_key.replace('dep.', '').replace('.hint', '')
                detail_text = self.format_dep_detail(d.detail).replace('\n', ' | ')
                self.log(self.t('dep.row.log', name, d.state.value, detail_text) + '\n')
        if not pu.IS_WIN:
            # On Windows `_windows_deps` already set python_path (the interpreter the app
            # installed, which find_python without its candidates cannot see) and dotnet_path
            # from the toolchain probes; assigning the plain find_python result here overwrote
            # the interpreter with the bare fallback "python", and the venv step then ran
            # "python -m venv" — which is exactly how it failed on the report's machine.
            self.python_path, self.python_ok, self.python_ver = py, py_ok, py_ver
            self.dotnet_path, self.dotnet_ok = dn, dn_ok
        self.deps_checked = True
        self._emit_deps_changed()
        if getattr(sys, 'frozen', False) and not self._app_update_checked:
            self._app_update_checked = True
            self.check_app_update(silent=True)

    @property
    def all_deps_ok(self) -> bool:
        """Every required row passed — and an empty list is not "all good".

        `all([])` is True, so when the dependency check threw and left `self.deps = []` (the
        handler below), the panel reported "All ready" while nothing had been checked at all.
        The handheld report was exactly that: ".NET and LLVM installed, then it says every
        dependency is fine — I have not even installed Metal." A check that produced no rows has
        proved nothing, so it is not a pass.
        """
        if not self.deps_checked or not self.deps:
            return False
        # Required rows only. An optional one (spirv-cross and glslangValidator, which only an OpenGL game
        # uses) never stops a build: counting it kept the button grey on a machine whose panel said
        # "everything required is installed", with nothing on screen to say why.
        return all(d.ok for d in self.deps if d.required)

    # ---- Windows toolchain rows

    def _windows_deps(self, deps: list[Dep]) -> list[Dep]:
        """The Windows cross toolchain, in the order it matters.

        The checks come from `nspb_qt.win.toolchain`, which runs the real compilers for the
        probes (a clang that produces an arm64 Mach-O object, an `ld64.lld` that links an
        executable, `metal.exe` that builds a `.metallib`) rather than trusting a path. That is
        what turns "the panel says ok" into "the build will get past the first step".

        `nspb_qt.win` is imported inside this method, and only here: on macOS the package is
        never touched, so nothing Windows-specific can break a Mac start-up.
        """
        from .win import toolchain as wtc     # local import: macOS never loads it

        out: list[Dep] = []
        probes = wtc.check_all(deep=True, t=self.t)   # t: the failure summaries' hint keys reach the panel translated

        # Re-do the Python row now that the toolchain can speak: the interpreter this app
        # installed for itself is not on PATH and not in Program Files, so the row built before
        # this point reported "no usable Python" on the very machine that had just installed one
        # (and after such an install, this is what makes the row go green).
        own = wtc.python_dir()
        if own:
            py2, ok2, ver2 = pu.find_python([str(own / 'python.exe')])
            if py2 != (self.deps[0].detail if self.deps else None):
                deps[0] = self._python_row(py2, ok2, ver2)
            self.python_path, self.python_ok, self.python_ver = py2, ok2, ver2
        by_id = {p.id: p for p in probes}

        def state(p) -> DepState:
            return DepState.OK if p.ok else (DepState.OLD if p.state == 'wrong' else DepState.MISSING)

        # .NET first: it is what the extractor and the shader translator run on, and it is the
        # row the Windows panel did not have at all before (a macOS-only branch produced it).
        p = by_id.get('dotnet')
        if p:
            detail = p.detail if not p.ok else (p.version or p.path or 'ok')
            out.append(Dep('dotnet', 'dep.dotnet', 'dep.dotnet.hint', state(p), detail,
                           install=[] if p.ok else ['__win__:dotnet']))
            # the build passes DOTNET_ROOT to its children; this is the only place that knows
            # about the copy the app installed for itself
            if p.path:
                self.dotnet_path, self.dotnet_ok = str(Path(p.path) / 'dotnet.exe'), p.ok
            else:
                self.dotnet_path, self.dotnet_ok = 'dotnet', False

        p = by_id.get('vcredist')
        if p:
            out.append(Dep('vcredist', 'dep.vcredist', 'dep.vcredist.hint', state(p),
                           (p.path or 'ok') if p.ok else (p.detail or '')))

        # LLVM (+ the Mach-O linker, which comes from the same folder)
        p = by_id.get('llvm')
        if p:
            detail = p.path if p.ok else (p.detail or '')
            # A missing LLVM is installable in-app: fetch.install_llvm downloads the pinned
            # LLVM-MinGW and verifies its SHA-256. The marker tells install_dep to run that
            # instead of a command line.
            install = [] if p.ok else ['__win__:llvm']
            out.append(Dep('llvm', 'dep.llvm', 'dep.llvm.hint', state(p), detail,
                           install=install))
        p = by_id.get('lld')
        if p:
            out.append(Dep('lld', 'dep.lld', 'dep.lld.hint', state(p),
                           p.detail if not p.ok else (p.path or 'ok')))

        # the SDK. Apple's SDK cannot be redistributed by us; the in-app download (the
        # xybp888/iOS-SDKs checkout) needs no Apple ID and is the default fix, and Choose lets a
        # user with Apple's own SDK point at it instead — validated and written to
        # toolchain.json, so the choice survives restarts.
        p = by_id.get('ios_sdk')
        if p:
            detail = ''
            if p.ok:
                detail = p.path
            elif p.state == 'wrong':
                detail = p.detail
            can_upgrade = p.ok and wtc.sdk_major(p.version) < wtc.sdk_major(wtc.SDK_PINNED[8:-4])
            install = ['__win__:ios_sdk'] if (not p.ok or can_upgrade) else []
            out.append(Dep('ios_sdk', 'dep.iossdk', 'dep.iossdk.hint', state(p), detail,
                           install=install, pick_key='' if p.ok else 'ios_sdk'))

        # Metal. The hint is the Windows one: on macOS this row says
        # `xcodebuild -downloadComponent`, which is an Apple ID login away on Windows
        # (developer.apple.com → "Metal Developer Tools for Windows").
        p = by_id.get('metal')
        if p:
            out.append(Dep('metal', 'dep.metal', 'dep.metal.hint.win', state(p),
                           (p.path or 'ok') if p.ok else (p.detail or ''),
                           pick_key='' if p.ok else 'metal_dir'))

        # the probes: one row each, so a broken toolchain names the step that fails
        for pid, key in (('probe_compile', 'dep.probe.compile'),
                         ('probe_link', 'dep.probe.link'),
                         ('probe_metal', 'dep.probe.metal')):
            p = by_id.get(pid)
            if p:
                out.append(Dep(pid, key, key + '.hint',
                               DepState.OK if p.ok else DepState.MISSING, p.detail))

        # Cross-platform tools. zstd is required (every build unpacks with it) and installable
        # in-app. spirv-cross is needed only by an OpenGL game and glslangValidator only by that
        # same path, so neither is required: a Metal title builds without them, and counting them
        # in "缺 N 项" told a user with a complete Metal toolchain that three things were wrong
        # (the report's screenshot: only spirv-cross was genuinely absent).
        #
        # Both are marked optional but shown in the state they are really in — a green dot on a
        # tool that is not installed read as "present" and hid the one row worth acting on.
        for pid, key, hint, req, install in (
                ('spirv-cross', 'dep.spirv.win', 'dep.spirv.hint.win', False, []),
                ('zstd', 'dep.zstd.win', 'dep.zstd.hint.win', True, ['__win__:zstd']),
                ('glslangValidator', 'dep.glslang', 'dep.glslang.hint', False, [])):
            p = by_id.get(pid)
            if p:
                d = Dep(pid, key, hint,
                        DepState.OK if p.ok else DepState.MISSING,
                        p.path if p.ok else (self.t('dep.optionalMissing') if not req else ''),
                        install=[] if p.ok else install, required=req)
                out.append(d)
        # Windows-on-ARM gets a visible note: the tools are x86-64 and run emulated.
        if note := wtc.host_arch_note():
            out.append(Dep('host_arch', 'dep.hostArch', 'dep.hostArch.hint',
                           DepState.OK, note))
        return out


    # ---- repository download and updates (the SwiftUI app has these; parity matters) ----

    REPO_URL = 'https://github.com/LNPANDY/NX2Apple.git'

    def git_binary(self) -> str | None:
        """The git to use: on Windows the app's own PortableGit first (it may have downloaded
        one), then a system install; on macOS whatever PATH and the usual places give."""
        if pu.IS_WIN:
            from .win import toolchain as wtc
            found = wtc.git_exe()
            return str(found) if found else None
        return pu._which('git')

    def _ensure_windows_git(self) -> str | None:
        """The git for engine.py's sync on Windows: the app's own PortableGit, installed here
        when the player has none (the same one clone_repo installs). None when the install
        failed, with the reason logged. engine.py and tools/patches.py spawn `git` by name, so
        the caller also puts its folder on the child's PATH."""
        git = self.git_binary()
        if git:
            return git
        try:
            from .win import fetch as wf
            self.log(self.t('repo.gitInstalling') + '\n')
            self._emit_repo_changed()
            wf.install_git(log=lambda s: self.log(str(s) + '\n'))
        except Exception as e:
            self.log(f'git install failed: {e}\n')
            return None
        return self.git_binary()

    def clone_repo(self, dest: str | None = None) -> None:
        """Shallow-clone the project into ~/NX2Apple (or `dest`) and select it.

        Shallow on purpose: a quarter of the bytes and a third of the time of a full clone, and
        fetch/pull keep working on it. Runs on a thread with its progress in the log.
        """
        if self.uses_bundled_engine:
            return
        git = self.git_binary()
        if not git:
            if not pu.IS_WIN:
                self.repoChanged.emit()
                self.log(self.t('repo.gitMissing') + '\n')
                return
            # Windows with no git at all: fetch PortableGit, then carry on with the clone. This is
            # the one case where "one click" has to install something first; it needs no
            # administrator rights and no installer.
            self.repo_busy = True
            self.repoChanged.emit()
            self.log(self.t('repo.gitInstalling') + '\n')

            def install_then_clone() -> None:
                ok = False
                try:
                    from .win import fetch as wf
                    path = wf.install_git(log=lambda s: self.log(str(s) + '\n'),
                                          progress=lambda d, t_: self.log(
                                              f'  {d // 1048576} MB' +
                                              (f' / {t_ // 1048576} MB ({d * 100 // t_}%)' if t_ else '') + '\n'))
                    ok = Path(path).is_file()
                except Exception as e:
                    self.log(self.t('repo.gitInstallFail', str(e)) + '\n')
                self.repo_busy = False
                self._emit_repo_changed()
                if ok:
                    self.clone_repo(dest)      # now git exists: the normal path
                else:
                    self.log(self.t('repo.gitMissing') + '\n')

            threading.Thread(target=install_then_clone, daemon=True).start()
            return
        target = dest or str(Path.home() / 'NX2Apple')
        if Path(target).exists():
            if self.is_repo(target):
                self.repo_path = target
                self.repoChanged.emit()
            else:
                self.log(self.t('repo.destBusy', target) + '\n')
            return
        self.repo_busy = True
        self.repoChanged.emit()
        self.log(f'$ git clone --depth 1 {self.REPO_URL} {target}\n')

        def work() -> None:
            ok = False
            try:
                p = subprocess.Popen([git, 'clone', '--depth', '1', '--single-branch', '--progress',
                                      self.REPO_URL, target],
                                     stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
                                     encoding='utf-8', errors='replace', env=pu.child_env(),
                                     **pu.no_window_kwargs())
                assert p.stdout is not None
                for line in p.stdout:
                    self.log(line.replace('\r', '\n'))
                p.wait()
                ok = p.returncode == 0
            except OSError as e:
                self.log(f'{e}\n')
            self.repo_busy = False
            if ok and self.is_repo(target):
                self.repo_path = target
                self.sync_engine()
            elif not ok:
                shutil.rmtree(target, ignore_errors=True)   # a failed clone leaves a stub
            self._emit_repo_changed()

        threading.Thread(target=work, daemon=True).start()

    def update_repo(self) -> None:
        """Fetch, and fast-forward when there is anything to fast-forward.

        One button, because "check" and "pull" were never two decisions: the only reason to press
        the first was to find out whether to press the second, and a user who has just been told
        "12 new commits" is going to press it. Reported as "why does Check for updates not just
        pull — the extra Pull button is pointless", and it is right.

        The order still matters and is unchanged: `fetch` first (that is what learns about
        origin/main), then `rev-list` to see the gap, then `pull --ff-only` only when the gap is
        non-zero. `--ff-only` never merges and never touches local commits, so a checkout with
        changes of its own is refused rather than rewritten.

        git's own progress is streamed: over a slow link the fetch alone takes tens of seconds and
        the button used to go grey in silence.
        """
        if not self.repo_ok or not self.repo_is_git:
            return
        git = self.git_binary()
        if not git:
            return
        self.repo_busy = True
        self.repo_status = self.t('repo.checking')
        self.repoChanged.emit()
        self.log(self.t('repo.checking') + '\n')

        def stream(args: list[str], what: str) -> bool:
            """Run git, logging its output as it arrives (progress uses \\r)."""
            self.log(f'$ git -C {self.repo_path} {" ".join(args)}\n')
            try:
                p = subprocess.Popen([git, '-C', self.repo_path] + args,
                                     stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                     text=True, errors='replace', encoding='utf-8',
                                     env=pu.child_env(), **pu.no_window_kwargs())
                assert p.stdout is not None
                # git rewrites one progress line per percent per phase ("Counting objects: 7%",
                # "Receiving objects: 62%", …). Logging each of those turned one fetch into
                # hundreds of lines (reported). Keep the phase changes, the final 100%, and every
                # fifth percent; drop the rest.
                seen: dict[str, int] = {}
                for line in p.stdout:
                    for s in line.replace('\r', '\n').split('\n'):
                        s = s.strip()
                        if not s:
                            continue
                        m = re.match(r'^(remote: )?([A-Za-z][\w ]*?):\s+(\d+)%', s)
                        if m:
                            phase, pct = m.group(2), int(m.group(3))
                            last = seen.get(phase)
                            if pct != 100 and last is not None and pct < last + 5:
                                continue
                            seen[phase] = pct
                        self.log(s + '\n')
                p.wait()
                return p.returncode == 0
            except OSError as e:
                self.log(f'{e}\n')
                return False

        def work() -> None:
            try:
                if not stream(['fetch', '--progress', 'origin', 'main'], 'fetch'):
                    self.repo_status = self.t('repo.netFail')
                    return
                try:
                    r = subprocess.run([git, '-C', self.repo_path, 'rev-list', '--count',
                                        'HEAD..origin/main'],
                                       capture_output=True, text=True, errors='replace',
                                       env=pu.child_env(), **pu.no_window_kwargs())
                    behind = int(r.stdout.strip() or 0) if r.returncode == 0 else -1
                except (OSError, ValueError):
                    behind = -1
                if behind < 0:
                    self.repo_status = self.t('repo.netFail')
                    return
                self.repo_behind = behind
                if behind == 0:
                    self.repo_status = self.t('repo.upToDate')
                    self.log(self.repo_status + '\n')
                    return
                self.repo_status = self.t('repo.pulling')
                self._emit_repo_changed()
                self.log(self.t('repo.pulling') + '\n')
                if stream(['pull', '--ff-only', 'origin', 'main'], 'pull'):
                    self.repo_behind = 0
                    self.repo_status = self.t('repo.pulled')
                    self.sync_engine()   # the pull may have moved the pin or the patches
                else:
                    self.repo_status = self.t('repo.pullFail')
                self.log(self.repo_status + '\n')
            finally:
                self.repo_busy = False
                self._emit_repo_changed()

        threading.Thread(target=work, daemon=True).start()

    # ---- app self-update (Windows release zip check + in-place swap) ----

    def check_app_update(self, silent: bool = False) -> None:
        """Check GitHub's latest release for a newer Windows build."""
        if self.app_update_busy:
            return
        self.app_update_busy = True
        if not silent:
            self.app_update_status = self.t('app.checking')
            try:
                self.repoChanged.emit()
            except RuntimeError:
                pass

        def work() -> None:
            try:
                data = app_update.fetch_latest_json()
                outcome = app_update.check_release(data, current=app_update.APP_VERSION)
                if outcome.kind == 'found' and outcome.release is not None:
                    rel = outcome.release
                    self.app_update = rel
                    if getattr(sys, 'frozen', False):
                        self.app_update_status = self.t('app.found', rel.tag)
                    else:
                        self.app_update_status = self.t('app.devBuild', rel.tag)
                    self.log(self.app_update_status + '\n')
                    try:
                        self.appUpdateFound.emit(rel.tag, rel.html_url)
                    except RuntimeError:
                        pass
                elif outcome.kind == 'no_asset':
                    if not silent:
                        self.app_update_status = self.t('app.noAsset', outcome.tag)
                elif outcome.kind == 'unreachable':
                    if not silent:
                        self.app_update_status = self.t('app.netFail')
                else:
                    if not silent:
                        self.app_update_status = self.t('app.upToDate')
            finally:
                self.app_update_busy = False
                self._emit_repo_changed()

        threading.Thread(target=work, daemon=True).start()

    def perform_app_update(self) -> None:
        """Download, verify, unpack, and relaunch the staged Windows release."""
        rel = self.app_update
        if rel is None or self.app_update_busy:
            return
        if self.running:
            self.app_update_status = self.t('app.waitForBuild')
            try:
                self.repoChanged.emit()
            except RuntimeError:
                pass
            return
        if not (pu.IS_WIN and getattr(sys, 'frozen', False)):
            self.app_update_status = self.t('app.devBuild', rel.tag)
            try:
                self.repoChanged.emit()
            except RuntimeError:
                pass
            return

        self.app_update_busy = True
        self.app_update_progress = 0.0
        self.app_update_status = self.t('app.downloading', rel.tag)
        self.log(self.app_update_status + '\n')
        try:
            self.repoChanged.emit()
        except RuntimeError:
            pass

        def on_progress(done_bytes: int, total_bytes: int) -> None:
            if total_bytes > 0 and done_bytes >= 0:
                frac = min(max(done_bytes / total_bytes, 0.0), 1.0)
                self.app_update_progress = frac
                pct = int(round(frac * 100))
                self.app_update_status = self.t('app.downloading', f'{pct}%' if pct > 0 else rel.tag)
                self._emit_repo_changed()
            self.log(
                f'  {done_bytes // 1048576} MB'
                + (f' / {total_bytes // 1048576} MB ({done_bytes * 100 // total_bytes}%)' if total_bytes else '')
                + '\n'
            )

        def work() -> None:
            try:
                from .win import fetch as wf
                root = app_update.fresh_staging_root()
                zip_path = root / 'update.zip'
                try:
                    wf.download(
                        rel.url,
                        zip_path,
                        sha256=app_update.digest_hex(rel.digest),
                        progress=on_progress,
                        log=lambda msg: self.log(msg.rstrip('\n') + '\n'),
                    )
                except TypeError as exc:
                    self.log(f'{exc}\n')
                    self.app_update_status = self.t('app.unpackFail', rel.tag)
                    raise
                except Exception as exc:
                    self.log(f'{exc}\n')
                    self.app_update_status = self.t('app.stageNetFail', rel.tag)
                    return

                try:
                    staged = app_update.stage_zip(zip_path, rel, root, require_digest=False)
                except app_update.StageError as err:
                    if err.key == 'app.digestMismatch':
                        self.app_update_status = self.t('app.digestMismatch', rel.tag)
                    elif err.key == 'app.noDigest':
                        self.app_update_status = self.t('app.noDigest', rel.tag)
                    elif err.key == 'app.notOurApp':
                        self.app_update_status = self.t('app.notOurApp', rel.tag)
                    else:
                        self.app_update_status = self.t('app.unpackFail', rel.tag)
                    self.log(self.app_update_status + '\n')
                    return

                self.app_update_status = self.t('app.relaunching', rel.tag)
                self.log(self.app_update_status + '\n')
                if app_update.relaunch_windows_update(staged):
                    try:
                        self.appRelaunching.emit()
                    except RuntimeError:
                        pass
                else:
                    self.app_update_status = self.t('app.relaunchFail', rel.tag)
                    self.log(self.app_update_status + '\n')
            finally:
                self.app_update_busy = False
                self.app_update_progress = None
                self._emit_repo_changed()

        threading.Thread(target=work, daemon=True).start()

    # ---- Windows Defender build exclusions ----

    @property
    def show_defender_ui(self) -> bool:
        return bool(pu.IS_WIN or os.environ.get('NSPB_SHOW_DEFENDER_ROW') == '1')

    def _current_build_dirs(self, title_id: str | None = None) -> tuple[str, str]:
        import ntpath
        import os
        folder = getattr(self, 'game_folder', None)
        base_path = getattr(self, 'base_path', '')
        out_dir = getattr(self, 'out_dir', '')
        if folder is not None:
            base_dir = folder.folder
        elif base_path:
            if '\\' in base_path and os.sep != '\\':
                base_dir = ntpath.dirname(base_path)
            else:
                parent = str(Path(base_path).parent)
                base_dir = parent if parent not in ('', '.') else ''
        else:
            base_dir = getattr(self, 'game_dir', '') or ''
        tid_hex = title_id or (self.build_key if (folder is not None or base_path) else '')
        work_root = out_dir or base_dir
        if tid_hex and work_root:
            if '\\' in work_root and os.sep != '\\':
                work_dir = ntpath.join(work_root, f'{tid_hex}_build')
            else:
                work_dir = str(Path(work_root, f'{tid_hex}_build'))
        else:
            work_dir = ''
        return base_dir, work_dir

    def defender_info(self, *, title_id: str | None = None) -> tuple[str, list[str], list[str]]:
        from .win import defender as wdef
        base_dir, work_dir = self._current_build_dirs(title_id=title_id)
        lib_obj = getattr(self, 'library', None)
        games_folder = getattr(lib_obj, 'games_folder', '') if lib_obj is not None else ''
        repo_dir = self.repo_path if getattr(self, 'repo_ok', False) else ''
        return wdef.exclusions_status(
            games_folder=games_folder,
            work_dir=work_dir,
            out_dir=getattr(self, 'out_dir', ''),
            base_dir=base_dir,
            shell_cache_dir=getattr(self, 'shell_cache_path', ''),
            repo_dir=repo_dir,
        )

    def defender_recorded_info(self) -> tuple[list[str], list[str]]:
        from .win import defender as wdef
        return wdef.load_recorded_state()

    def should_prompt_defender_before_build(self, *, title_id: str | None = None) -> bool:
        if not self.show_defender_ui:
            return False
        if self.settings_value('defenderPromptDismissed', False):
            return False
        state, folders, _procs = self.defender_info(title_id=title_id)
        return state != 'ready' and bool(folders)

    @Slot(int, bool, bool, str)
    def _invoke_defender_done(self, gen: int, ok: bool, cancelled: bool, msg: str) -> None:
        lock = getattr(self, '_defender_lock', None)
        if lock is None:
            return
        with lock:
            if gen != getattr(self, '_defender_gen', 0):
                return
            cb = getattr(self, '_defender_callbacks', {}).pop(gen, None)
        if cb is not None:
            cb(ok, cancelled, msg)

    def _defender_failure_message(self, res: object) -> str:
        err_code = getattr(res, 'error_code', '')
        if err_code == 'service_inactive':
            return self.t('defender.msg.inactive')
        if err_code == 'tamper_blocked':
            return self.t('defender.msg.tamperBlocked')
        return self.t('defender.msg.failed', getattr(res, 'error', ''))

    def apply_defender_exclusions(
        self,
        *,
        title_id: str | None = None,
        on_done: Callable[[bool, bool, str], None] | None = None,
        runner=None,
    ) -> None:
        if getattr(self, 'defender_busy', False):
            return
        if not hasattr(self, '_defender_lock'):
            self._defender_lock = threading.RLock()
        if not hasattr(self, '_defender_callbacks'):
            self._defender_callbacks = {}
        _state, folders, procs = self.defender_info(title_id=title_id)
        with self._defender_lock:
            self._defender_gen = getattr(self, '_defender_gen', 0) + 1
            gen = self._defender_gen
            self.defender_busy = True
            self.defender_status_ok = False
            self.defender_status_msg = self.t('defender.msg.waiting')
            if on_done is not None:
                self._defender_callbacks[gen] = on_done
        self._emit_repo_changed()
        self._emit_deps_changed()

        def work() -> None:
            from .win import defender as wdef
            kw = {'runner': runner} if runner is not None else {}
            res = wdef.apply_exclusions(folders, procs, **kw)
            with self._defender_lock:
                if gen != getattr(self, '_defender_gen', 0):
                    return
                self.defender_busy = False
                if res.ok:
                    self.defender_status_ok = True
                    msg = self.t('defender.msg.added', len(res.added_paths), len(res.added_processes))
                elif res.cancelled:
                    self.defender_status_ok = False
                    msg = self.t('defender.msg.cancelled')
                else:
                    self.defender_status_ok = False
                    if getattr(res, 'error_code', '') == 'service_inactive':
                        self.settings_set('defenderPromptDismissed', True)
                    msg = self._defender_failure_message(res)
                self.defender_status_msg = msg
            self.log(msg + '\n')
            self._emit_repo_changed()
            self._emit_deps_changed()
            try:
                if QThread.currentThread() is self.thread():
                    self._invoke_defender_done(gen, res.ok, res.cancelled, msg)
                else:
                    QMetaObject.invokeMethod(
                        self,
                        '_invoke_defender_done',
                        Qt.QueuedConnection,
                        Q_ARG(int, gen),
                        Q_ARG(bool, res.ok),
                        Q_ARG(bool, res.cancelled),
                        Q_ARG(str, msg),
                    )
            except RuntimeError:
                pass

        threading.Thread(target=work, daemon=True).start()

    def remove_defender_exclusions(
        self,
        *,
        on_done: Callable[[bool, bool, str], None] | None = None,
        runner=None,
    ) -> None:
        if getattr(self, 'defender_busy', False):
            return
        if not hasattr(self, '_defender_lock'):
            self._defender_lock = threading.RLock()
        if not hasattr(self, '_defender_callbacks'):
            self._defender_callbacks = {}
        with self._defender_lock:
            self._defender_gen = getattr(self, '_defender_gen', 0) + 1
            gen = self._defender_gen
            self.defender_busy = True
            self.defender_status_ok = False
            self.defender_status_msg = self.t('defender.msg.waiting')
            if on_done is not None:
                self._defender_callbacks[gen] = on_done
        self._emit_repo_changed()
        self._emit_deps_changed()

        def work() -> None:
            from .win import defender as wdef
            kw = {'runner': runner} if runner is not None else {}
            res = wdef.remove_exclusions(**kw)
            with self._defender_lock:
                if gen != getattr(self, '_defender_gen', 0):
                    return
                self.defender_busy = False
                if res.ok:
                    self.defender_status_ok = True
                    self.settings_set('defenderPromptDismissed', False)
                    msg = self.t('defender.msg.removed')
                elif res.cancelled:
                    self.defender_status_ok = False
                    msg = self.t('defender.msg.cancelled')
                else:
                    self.defender_status_ok = False
                    msg = self._defender_failure_message(res)
                self.defender_status_msg = msg
            self.log(msg + '\n')
            self._emit_repo_changed()
            self._emit_deps_changed()
            try:
                if QThread.currentThread() is self.thread():
                    self._invoke_defender_done(gen, res.ok, res.cancelled, msg)
                else:
                    QMetaObject.invokeMethod(
                        self,
                        '_invoke_defender_done',
                        Qt.QueuedConnection,
                        Q_ARG(int, gen),
                        Q_ARG(bool, res.ok),
                        Q_ARG(bool, res.cancelled),
                        Q_ARG(str, msg),
                    )
            except RuntimeError:
                pass

        threading.Thread(target=work, daemon=True).start()

    # ---- installing what is missing ----

    def install_dep(self, dep: Dep) -> None:
        """Run one dependency's fix on a thread, streaming its output to the log.

        Two kinds of fix:
        - a Windows toolchain row carries a '__win__:<what>' marker and is downloaded in-process
          (nspb_qt.win.fetch), because there is no command line to run;
        - everything else carries an argv list that is spawned.

        `dep.installing` is the flag install_all_missing waits on, so every path must clear it —
        including the error paths, or a sequential run would stall on a row that failed instantly.
        """
        if not dep.install:
            return
        if dep.installing:
            # A second click while this row is already downloading. The button is disabled while
            # it runs, but a rebuild of the panel (check_deps) used to hand out a fresh row, and
            # two writers into one staging folder produce a broken toolchain.
            self.log(self.t('dep.install.begin', dep.id) + ' — ' +
                     self.t('dep.installing') + '\n')
            return
        if dep.install[0].startswith('__win__:'):
            self._install_win(dep, dep.install[0].split(':', 1)[1])
            return
        dep.installing = True
        dep._install_done = False  # type: ignore[attr-defined]
        dep.queue_index = 0
        if dep.id == 'python':
            self._set_dep_progress(
                dep,
                self.t('dep.stage.pyInstall'),
                self.t('dep.detail.pyInstall', self.python_ver or '3.12'),
                10,
                item_overall_pct=40,
                force=True,
            )
        else:
            self._set_dep_progress(dep, self.t('dep.installing'), '', 0, item_overall_pct=0, force=True)

        def work() -> None:
            ok = True
            detail = 'venv / package install failed'
            try:
                if dep.id == 'python':
                    ok = self._make_venv(self.python_path, dep=dep)
                    if not ok and pu.IS_WIN:
                        # An existing system Python 3.12 on Windows may lack a working ensurepip/venv
                        # or carry a broken site configuration. Fall back in-place (on the same worker
                        # thread so `install_all_missing` stays sequential) to the app-managed
                        # Python 3.12.10 and rebuild the venv from it.
                        try:
                            from .win import fetch as wf, toolchain as wtc
                            self.log('System Python venv setup failed — installing app-managed Python '
                                     f'{wtc.PYTHON_VERSION}...\n')
                            vdir = pu.venv_dir()
                            if vdir.exists():
                                shutil.rmtree(vdir, ignore_errors=True)
                            py_ver = wtc.PYTHON_VERSION

                            def py_log(s: object) -> None:
                                msg = str(s)
                                self.log(msg + '\n')
                                if 'installing Python' in msg or 'unpacking standalone' in msg:
                                    self._set_dep_progress(
                                        dep,
                                        self.t('dep.stage.pyInstall'),
                                        self.t('dep.detail.pyInstall', py_ver),
                                        50,
                                        item_overall_pct=45,
                                        force=True,
                                    )

                            path = wf.install_python(
                                log=py_log,
                                progress=self._stage_progress_logger(
                                    dep, self.t('dep.phase.download'),
                                    wtc.PYTHON_ASSET['name'],
                                    phase='py_download', py_version=py_ver))
                            self.log(self.t('dep.python.done', str(path)) + '\n')
                            py_exe = Path(path) / 'python.exe' if Path(path).is_dir() else Path(path)
                            self.python_path = str(py_exe)
                            ok = self._make_venv(str(py_exe), dep=dep)
                        except Exception as e:
                            detail = f'{type(e).__name__}: {e}'
                            ok = False
                else:
                    self.log('$ ' + ' '.join(dep.install) + '\n')
                    try:
                        p = subprocess.Popen(dep.install, stdout=subprocess.PIPE,
                                             stderr=subprocess.STDOUT, text=True,
                                             encoding='utf-8', errors='replace', env=pu.child_env(),
                                             **pu.no_window_kwargs())
                        assert p.stdout is not None
                        for line in p.stdout:
                            self.log(line)
                        p.wait()
                        ok = p.returncode == 0
                        if not ok:
                            detail = f'exit {p.returncode}'
                    except OSError as e:
                        self.log(f'{e}\n')
                        detail = str(e)
                        ok = False
                if not ok:
                    self.log(self.t('dep.install.fail', detail) + '\n')
                    self._record_install_failure(dep, detail)
            finally:
                self._clear_installing(dep)
                self._emit_deps_changed()
                self.check_deps()
                dep._install_done = True  # type: ignore[attr-defined]

        threading.Thread(target=work, daemon=True).start()

    def format_dep_detail(self, detail: str) -> str:
        """Translate internal `dep.*` detail markers into localized text for the UI and log."""
        if detail == 'dep.xcode.noSDK':
            return self.t('dep.xcode.noSDK')
        if detail.startswith('dep.python.old:'):
            ver = detail.split(':', 1)[1]
            return self.t('dep.python.old', ver, f'{pu.MIN_PYTHON[0]}.{pu.MIN_PYTHON[1]}')
        if detail.startswith('dep.python.missing:'):
            py = detail.split(':', 1)[1]
            return self.t('dep.python.missing', py)
        if detail.startswith('dep.python.notFound:'):
            need = detail.split(':', 1)[1]
            return self.t('dep.python.notFound', need, need)
        if detail.startswith('dep.python.none:'):
            found = detail.split(':', 1)[1]
            return self.t('dep.python.none', found)
        if detail.startswith('dep.python.s2armMissing:'):
            pkgs = detail.split(':', 1)[1]
            return self.t('dep.python.s2armMissing', pkgs)
        if detail.startswith('dep.dotnet.s2armOld:'):
            _, got, need = detail.split(':', 2)
            return self.t('dep.dotnet.s2armOld', got, need)
        if detail.startswith('dep.dotnet.s2armMissing:'):
            need = detail.split(':', 1)[1]
            return self.t('dep.dotnet.s2armMissing', need)
        if detail.startswith('dep.metal.other:'):
            _, got, tested = detail.split(':', 2)
            return self.t('dep.metal.other', got, tested)
        return detail

    def _clear_installing(self, dep: Dep) -> None:
        """Drop `installing` and transient progress on every row with this id, wherever it lives.

        `check_deps` may have rebuilt the rows mid-install (the user pressing Check again, or the
        end-of-install refresh racing the panel): the flag was carried forward onto the NEW
        object, while the installer only clears the one it holds — so the row stayed grey ("Install"
        disabled) forever. The screenshot's LLVM row, grey with its install already failed, was
        exactly that.
        """
        for target in [dep] + [r for r in getattr(self, 'deps', []) if r.id == dep.id]:
            target.installing = False
            target.install_stage = ''
            target.install_detail = ''
            target.install_pct = None
            target.queue_index = 0

    def _set_dep_progress(self, dep: Dep, stage: str = '', detail: str = '',
                          pct: int | None = None, *,
                          item_overall_pct: int | None = None,
                          force: bool = False) -> None:
        """Update live stage text, detail line, and progress bar percentage for `dep` and emit `depsChanged`."""
        if pct is not None:
            pct = max(0, min(100, int(pct)))
        changed = (
            dep.install_stage != stage
            or dep.install_detail != detail
            or dep.install_pct != pct
        )
        for target in [dep] + [r for r in getattr(self, 'deps', []) if r.id == dep.id]:
            target.install_stage = stage
            target.install_detail = detail
            target.install_pct = pct
        if getattr(self, '_install_all_running', False):
            total_steps = max(1, int(getattr(self, 'install_all_total', 1) or 1))
            curr_step = max(1, min(total_steps, int(getattr(self, 'install_all_step', 1) or 1)))
            sub = item_overall_pct if item_overall_pct is not None else (pct if pct is not None else 0)
            sub = max(0, min(100, int(sub)))
            new_overall = ((curr_step - 1) * 100 + sub) // total_steps
            if new_overall > getattr(self, 'install_all_pct', 0):
                self.install_all_pct = min(100, new_overall)
                changed = True
        if changed or force:
            emit_fn = getattr(self, '_emit_deps_changed', None)
            if callable(emit_fn):
                emit_fn()
            else:
                sig = getattr(self, 'depsChanged', None)
                if sig is not None and hasattr(sig, 'emit'):
                    try:
                        sig.emit()
                    except RuntimeError:
                        pass

    def _stage_progress_logger(self, dep: Dep, label: str, artifact_name: str, *,
                               phase: str = 'download',
                               py_version: str = ''):
        """Wrap `_progress_logger(label)` so every 1% step also updates `dep`'s UI progress bar."""
        base_log = self._progress_logger(label)
        ui_seen = {'pct': -1}

        def report(done: int, total: int) -> None:
            base_log(done, total)
            if not total:
                return
            pct = max(0, min(100, done * 100 // total))
            if pct == ui_seen['pct']:
                return
            ui_seen['pct'] = pct
            done_mb = done // 1048576
            total_mb = max(1, total // 1048576)
            if phase == 'py_download':
                stage = self.t('dep.stage.pyDownload', pct)
                detail = self.t('dep.detail.pyDownload', py_version or '3.12', done_mb, total_mb, pct)
                overall_sub = pct * 40 // 100
            elif phase == 'unpack':
                stage = self.t('dep.stage.unpack', pct)
                detail = self.t('dep.detail.unpack', artifact_name, done_mb, total_mb, pct)
                overall_sub = 55 + pct * 45 // 100
            else:
                stage = self.t('dep.stage.download', pct)
                detail = self.t('dep.detail.download', artifact_name, done_mb, total_mb, pct)
                overall_sub = pct * 55 // 100
            self._set_dep_progress(dep, stage, detail, pct, item_overall_pct=overall_sub)

        return report

    def _install_win(self, dep: Dep, what: str) -> None:
        """Download and unpack a Windows toolchain piece, with progress in the log and UI.

        Every step logs before and after itself: the report that prompted this said only
        '--- LLVM-MinGW ---' and then nothing, which gave no clue whether the download had
        started, finished, or thrown.
        """
        dep.installing = True
        dep._install_done = False  # type: ignore[attr-defined]
        dep.queue_index = 0
        for r in getattr(self, 'deps', []):
            if r.id == dep.id:
                r.installing = True
                r.queue_index = 0
        if what == 'python':
            self._set_dep_progress(
                dep,
                self.t('dep.stage.pyDownload', 0),
                self.t('dep.python.downloading'),
                0,
                item_overall_pct=0,
                force=True,
            )
        elif what in ('ios_sdk_archive', 'metal_zip'):
            arc_Obj = self._sdk_archive if what == 'ios_sdk_archive' else self._metal_zip
            arc_name = arc_Obj.name if arc_Obj else what
            self._set_dep_progress(
                dep,
                self.t('dep.stage.unpack', 0),
                self.t('dep.metal.unpacking', arc_name),
                0,
                item_overall_pct=55,
                force=True,
            )
        else:
            self._set_dep_progress(
                dep,
                self.t('dep.stage.download', 0),
                self.t(dep.title_key),
                0,
                item_overall_pct=0,
                force=True,
            )

        def work() -> None:
            ok = False
            try:
                from .win import fetch as wf, toolchain as wtc
                self.log(self.t('dep.install.begin', dep.id) + '\n')
                if what == 'dotnet':
                    self.log(self.t('dep.dotnet.downloading') + '\n')
                    name = wtc.DOTNET_ASSET['name']
                    path = wf.install_dotnet(
                        log=lambda s: self.log(str(s) + '\n'),
                        progress=self._stage_progress_logger(
                            dep, self.t('dep.phase.download'), name, phase='download'),
                        unpack_progress=self._stage_progress_logger(
                            dep, self.t('dep.phase.unpack'), name, phase='unpack'))
                    self.log(self.t('dep.dotnet.done', str(path)) + '\n')
                    ok = True
                elif what == 'python':
                    self.log(self.t('dep.python.downloading') + '\n')
                    py_ver = wtc.PYTHON_VERSION

                    def py_log(s: object) -> None:
                        msg = str(s)
                        self.log(msg + '\n')
                        if 'installing Python' in msg:
                            self._set_dep_progress(
                                dep,
                                self.t('dep.stage.pyInstall'),
                                self.t('dep.detail.pyInstall', py_ver),
                                50,
                                item_overall_pct=45,
                                force=True,
                            )

                    path = wf.install_python(
                        log=py_log,
                        progress=self._stage_progress_logger(
                            dep, self.t('dep.phase.download'),
                            wtc.PYTHON_ASSET['name'],
                            phase='py_download', py_version=py_ver))
                    self.log(self.t('dep.python.done', str(path)) + '\n')
                    py_exe = Path(path) / 'python.exe' if Path(path).is_dir() else Path(path)
                    self.python_path = str(py_exe)
                    ok = self._make_venv(str(py_exe))
                    if not ok:
                        detail = 'venv / package install failed'
                        self.log(self.t('dep.install.fail', detail) + '\n')
                        self._record_install_failure(dep, detail)
                elif what == 'llvm':
                    self.log(self.t('dep.llvm.downloading') + '\n')
                    name = wtc.LLVM_MINGW_ASSETS.get('AMD64', {}).get('name', 'LLVM-MinGW')
                    path = wf.install_llvm(
                        log=lambda s: self.log(str(s) + '\n'),
                        progress=self._stage_progress_logger(
                            dep, self.t('dep.phase.download'), name, phase='download'),
                        unpack_progress=self._stage_progress_logger(
                            dep, self.t('dep.phase.unpack'), name, phase='unpack'))
                    self.log(self.t('dep.llvm.done', str(path)) + '\n')
                    ok = True
                elif what == 'zstd':
                    name = wtc.ZSTD_ASSET['name']
                    path = wf.install_zstd(
                        log=lambda s: self.log(str(s) + '\n'),
                        progress=self._stage_progress_logger(
                            dep, self.t('dep.phase.download'), name, phase='download'),
                        unpack_progress=self._stage_progress_logger(
                            dep, self.t('dep.phase.unpack'), name, phase='unpack'))
                    self.log(f'zstd installed: {path}\n')
                    ok = True
                elif what == 'ios_sdk':
                    self.log(self.t('dep.iossdk.downloading') + '\n')
                    from .win import sdk_fetch as sf
                    sdk_name = f'{wtc.SDK_PINNED}.zip'
                    try:
                        path = sf.install_sdk(
                            log=lambda s: self.log(str(s) + '\n'),
                            progress=self._stage_progress_logger(
                                dep, self.t('dep.phase.download'), sdk_name, phase='download'),
                            unpack_progress=self._stage_progress_logger(
                                dep, self.t('dep.phase.unpack'), sdk_name, phase='unpack'),
                            fallback_git=False)
                    except Exception as zip_err:
                        self.log(f'{zip_err}\n')
                        try:
                            if not (wtc.git_exe() or shutil.which('git')):
                                self.log(self.t('dep.git.downloading') + '\n')
                                gpath = wf.install_git(
                                    log=lambda s: self.log(str(s) + '\n'),
                                    progress=self._stage_progress_logger(
                                        dep, self.t('dep.phase.download'), 'PortableGit', phase='download'))
                                self.log(self.t('dep.git.done', str(gpath)) + '\n')
                            path = sf.clone_sdk(log=lambda s: self.log(str(s) + '\n'))
                        except Exception as git_err:
                            zip_msg = sf.summarize_error(str(zip_err), limit=220)
                            git_msg = sf.summarize_error(str(git_err), limit=240)
                            raise sf.SdkError(
                                f'release zip failed ({zip_msg}) | git fallback failed ({git_msg})'
                            ) from git_err
                    self.log(self.t('dep.iossdk.done', str(path)) + '\n')
                    ok = True
                elif what == 'ios_sdk_archive':
                    from .win import sdk_fetch as sf
                    arc = self._sdk_archive
                    self.log(self.t('dep.metal.unpacking', arc.name) + '\n')
                    if arc.suffix.lower() == '.xip':
                        dest = sf.extract_xip(arc, log=lambda s: self.log(str(s) + '\n'))
                    else:
                        dest = sf.install_sdk_from_zip(
                            arc,
                            log=lambda s: self.log(str(s) + '\n'),
                            unpack_progress=self._stage_progress_logger(
                                dep, self.t('dep.phase.unpack'), arc.name, phase='unpack'))
                    wtc.save_config('ios_sdk', str(dest))
                    self.log(self.t('dep.iossdk.done', str(dest)) + '\n')
                    ok = True
                elif what == 'metal_zip':
                    # Apple's tools are Apple-ID-gated: the browser download is the licensed
                    # path, the app does the unpack and remembers the folder.
                    self.log(self.t('dep.metal.unpacking', self._metal_zip.name) + '\n')
                    from .win import fetch as wf
                    dest = wf.install_metal_from_zip(self._metal_zip,
                                                     log=lambda s: self.log(str(s) + '\n'))
                    wtc.save_config('metal_dir', str(dest))
                    self.log(self.t('dep.metal.done', str(dest)) + '\n')
                    ok = True
                else:
                    self.log(f'unknown Windows install target: {what}\n')
            except Exception as e:
                # DownloadError, OSError, ImportError, a missing attribute: all reported with the
                # type so a bug report names the failure without guessing.
                import traceback
                detail = f'{type(e).__name__}: {e}'
                self.log(self.t('dep.install.fail', detail) + '\n')
                self.log(traceback.format_exc() + '\n')
                self._record_install_failure(dep, detail)
            self._clear_installing(dep)
            emit_fn = getattr(self, '_emit_deps_changed', None)
            if callable(emit_fn):
                emit_fn()
            else:
                self.depsChanged.emit()
            self.check_deps()
            dep._install_done = True  # type: ignore[attr-defined]

        threading.Thread(target=work, daemon=True).start()

    def _record_install_failure(self, dep: Dep, detail: str) -> None:
        """Say why an install failed and what to do, under the row itself (Mac parity).

        The log already carries the traceback; the row gets the one-line error plus a fix chosen
        from it — network for downloads, disk space for unpacks — so the player needs no log
        reading for the two cases that cover most of them.
        """
        fix = self._classify_install_failure(detail)
        for r in self.deps:
            if r.id == dep.id:
                r.last_error = detail
                r.fix_hint = fix

    @staticmethod
    def _classify_install_failure(detail: str) -> str:
        """The fix hint for one install failure, from its text (network, disk space, else the log)."""
        low = detail.lower()
        if 'timed out' in low or 'connection' in low or 'resolve host' in low or 'network' in low:
            return 'dep.fix.network'
        if 'no space' in low or 'disk full' in low or 'errno 28' in low:
            return 'dep.fix.diskspace'
        return 'dep.fix.log'

    def pick_dep_folder(self, dep: Dep) -> None:
        """A folder the user chose for one manual row: validated now, remembered in
        `toolchain.json`, then a fresh check re-reads it.

        Validation before saving keeps a wrong pick from silently becoming the configured answer
        (the SDK probe would then say `wrong` with a confusing version note on every start).
        """
        if not dep.pick_key:
            return
        from .win import toolchain as wtc
        if dep.pick_key == 'metal_dir':
            # The Metal zip is a file, not a folder: the ask_file callback (the window's file
            # dialog filters *.zip) takes the browser download straight away. An already
            # unpacked folder is equally accepted.
            ask_file = self.ask_file
            if ask_file is None:
                return
            picked = ask_file(self.t('dep.pick.metal_dir.title'))
            if not picked:
                return
            if picked.lower().endswith('.zip'):
                return self.install_metal_zip(Path(picked))
            return self._save_metal_folder(Path(picked))
        if dep.pick_key == 'ios_sdk':
            ask_sdk = self.ask_sdk_archive or self.ask_folder
            if ask_sdk is None:
                return
            folder = ask_sdk(self.t('dep.pick.ios_sdk.title'))
            if not folder:
                return
            if folder.lower().endswith(('.zip', '.xip')):
                return self.install_ios_sdk_archive(Path(folder))
            match = wtc.resolve_sdk_dir(folder)
            if match is None:
                self.log(self.t('dep.pick.iossdk.invalid', folder) + '\n')
                return
            try:
                from .win import sdk_fetch as sf
                sf.repair_tbd_stubs(match)
            except OSError:
                pass
            ver, _build = wtc.sdk_version(match)
            wtc.save_config('ios_sdk', str(match))
            self.log(self.t('dep.pick.iossdk.saved', match) + '\n')
            if ver:
                self.log(self.t('dep.pick.iossdk.version', ver) + '\n')
            self.check_deps()
            return
        ask = self.ask_folder
        if ask is None:
            return   # no window attached (tests): nothing to ask with
        folder = ask(self.t('dep.pick.' + dep.pick_key + '.title'))
        if not folder:
            return
        wtc.save_config(dep.pick_key, folder)
        self.log(self.t('dep.pick.saved', folder) + '\n')
        self.check_deps()

    def _save_metal_folder(self, folder: Path) -> None:
        """A folder or executable (`metal.exe` / `metallib.exe`) the user chose: resolve to the
        Metal Developer Tools root that `metal_dir()` accepts."""
        from .win import toolchain as wtc
        resolved = wtc.resolve_metal_dir(folder)
        if resolved is None:
            self.log(self.t('dep.pick.metal.invalid', str(folder)) + '\n')
            return
        wtc.save_config('metal_dir', str(resolved))
        self.log(self.t('dep.pick.saved', str(resolved)) + '\n')
        self.check_deps()

    def install_ios_sdk_archive(self, archive_path: Path) -> None:
        """Unpack an `iPhoneOS*.sdk.zip` or `Xcode_*.xip` the user downloaded and remember the SDK."""
        if not archive_path.is_file():
            self.log(self.t('dep.pick.iossdk.invalid', str(archive_path)) + '\n')
            return
        self._sdk_archive = archive_path
        dep = next((d for d in self.deps if d.id == 'ios_sdk'), None)
        if dep is None:
            return
        self._install_win(dep, 'ios_sdk_archive')

    def install_metal_zip(self, zip_path: Path) -> None:
        """Unpack the Apple zip the player downloaded and remember the folder (the one manual
        dependency on Windows: Apple-ID-gated, so the app cannot fetch it itself)."""
        if not zip_path.is_file():
            self.log(self.t('dep.pick.metal.invalid', str(zip_path)) + '\n')
            return
        self._metal_zip = zip_path
        dep = next((d for d in self.deps if d.id == 'metal'), None)
        if dep is None:
            return
        self._install_win(dep, 'metal_zip')

    def _progress_logger(self, label: str):
        """A progress callback that logs at 5% steps, not on every chunk.

        The download calls back once per MiB, so a 287 MB SDK produced ~280 lines at 1% each and
        buried everything else in the log (reported). Each call gets its own counter, so the
        download and the unpack that follows both start at 0% and each produce about ten lines.
        """
        seen = {'pct': -5}

        def report(done: int, total: int) -> None:
            if not total:
                return
            pct = done * 100 // total
            if pct == seen['pct'] or (pct < seen['pct'] + 5 and pct != 100):
                return
            seen['pct'] = pct
            self.log(f'  {label} {pct}%  ({done // 1048576} / {total // 1048576} MB)\n')

        return report

    @staticmethod
    def bundled_wheels() -> Path | None:
        """The wheel folder shipped in the Windows zip (`wheels/` beside the exe).

        The build packages (lz4, capstone, fonttools, nsz, backports.zstd) are downloaded by the
        release workflow at packaging time, so the venv step installs from disk with no network
        and no PyPI — the same "the app carries it" promise the Mac's bundled CPython makes.
        Source runs have no such folder and fall back to PyPI.
        """
        cands: list[Path] = []
        meipass = getattr(sys, '_MEIPASS', None)
        if meipass:
            cands.append(Path(meipass))
            cands.append(Path(meipass).parent)
        cands.append(Path(sys.executable).parent)
        for base in cands:
            w = Path(base) / 'wheels'
            if w.is_dir() and any(w.glob('*.whl')):
                return w
        return None

    @staticmethod
    def _pip_args(pkgs: list[str], wheels: Path | None) -> list[str]:
        """pip's arguments: offline from the bundled wheels when they cover the packages."""
        if wheels:
            return ['install', '--no-index', '--find-links', str(wheels)] + pkgs
        return ['install'] + pkgs

    def _make_venv(self, base: str, dep: Dep | None = None) -> bool:
        """Create or reuse the app's venv and install the build packages into it."""
        if dep is None:
            dep = next((d for d in getattr(self, 'deps', []) if d.id == 'python' and d.installing), None)
        can_prog = dep is not None and hasattr(self, '_set_dep_progress') and hasattr(self, 't')
        vpy = pu.venv_python()
        if Path(vpy).is_file():
            ver = pu._python_version(vpy)
            vt = pu._ver_tuple(ver) if ver else (0, 0)
            if not ver or vt < pu.MIN_PYTHON or (pu.IS_WIN and vt != (3, 12)):
                # A venv an older app made from Apple's 3.9 (issue #75), or a Windows venv created
                # from a non-3.12 system interpreter that cannot install the bundled cp312 wheels:
                # moved aside, never deleted, because the folder is the user's. Only when a base
                # can build a new one.
                new_base = pu.venv_base(base)
                if new_base is None or new_base == vpy:
                    self.log(f'{pu.venv_dir()} is older than Python {pu.MIN_PYTHON[0]}.'
                             f'{pu.MIN_PYTHON[1]} and no newer Python was found to rebuild it from\n')
                    return False
                vdir = pu.venv_dir()
                aside = vdir.with_name(f'{vdir.name}.old-{time.strftime("%Y%m%d-%H%M%S")}')
                try:
                    vdir.rename(aside)
                except OSError as e:
                    self.log(f'could not move {vdir} aside: {e}\n')
                    return False
                self.log(f'moved the old venv to {aside}\n')
        def _cancelled() -> bool:
            return bool(getattr(self, '_build_cancelled', False))

        def _set_proc(proc: subprocess.Popen | None) -> None:
            if hasattr(self, '_proc'):
                self._proc = proc

        created_vdir = False
        if not Path(vpy).is_file():
            # The panel's last resort is /usr/bin/python3 (3.9) or the venv path itself, and
            # neither can run `-m venv`: the row used to stay red however often Install ran.
            base = pu.venv_base(base)
            if base is None:
                self.log(f'no Python {pu.MIN_PYTHON[0]}.{pu.MIN_PYTHON[1]} or newer to create '
                         f'{pu.venv_dir()} from\n')
                return False
            if can_prog and dep is not None:
                bver = pu._python_version(base) or '3.12'
                self._set_dep_progress(
                    dep,
                    self.t('dep.stage.pyInstall'),
                    self.t('dep.detail.pyInstall', bver),
                    75,
                    item_overall_pct=55,
                    force=True,
                )
            vdir = pu.venv_dir()
            vdir_existed = vdir.exists()
            vdir.parent.mkdir(parents=True, exist_ok=True)
            self.log(f'$ {base} -m venv {vdir}\n')
            if pu._runs is not pu._ORIG_RUNS:
                if not pu._runs(base, ['-m', 'venv', str(vdir)]):
                    if not vdir_existed:
                        shutil.rmtree(vdir, ignore_errors=True)
                    self.log('venv creation failed\n')
                    return False
            else:
                rc_venv, was_cancelled, venv_out = nsz_setup.stream_command(
                    [base, '-m', 'venv', str(vdir)],
                    env=pu.proxy_env(pu.child_env()),
                    log=self.log,
                    is_cancelled=_cancelled,
                    on_proc=_set_proc,
                    popen_cls=subprocess.Popen,
                )
                if was_cancelled or rc_venv != 0:
                    if not vdir_existed:
                        shutil.rmtree(vdir, ignore_errors=True)
                    if was_cancelled:
                        self.log('venv creation cancelled\n')
                    else:
                        kind = nsz_setup.classify_pip_error(venv_out)
                        if kind == 'other':
                            kind = 'venv'
                        self.log(nsz_setup.format_failure_guidance(kind, base, venv_out))
                    return False
            created_vdir = not vdir_existed

        def _cleanup_partial_venv() -> None:
            if created_vdir:
                shutil.rmtree(pu.venv_dir(), ignore_errors=True)

        ver_str = pu._python_version(vpy)
        ver = pu._ver_tuple(ver_str)
        pkgs = ['lz4', 'capstone', 'unicorn', 'fonttools', 'zbic', 'nsz']
        if ver < (3, 14):
            pkgs.insert(5, 'backports.zstd')
        wheels_fn = getattr(self, 'bundled_wheels', Model.bundled_wheels)
        wheels = wheels_fn()
        last_pip_out = ''
        for attempt_wheels in ([wheels, None] if wheels else [None]):
            if _cancelled():
                _cleanup_partial_venv()
                return False
            args = self._pip_args(pkgs, attempt_wheels)
            self.log(f'$ {vpy} -m pip {" ".join(args)}'
                     + ('' if attempt_wheels else '  (from PyPI)') + '\n')
            if can_prog and dep is not None:
                self._set_dep_progress(
                    dep,
                    self.t('dep.stage.pyPkgs', 0),
                    self.t('dep.detail.pyPkgs', 0, len(pkgs), pkgs[0]),
                    0,
                    item_overall_pct=60,
                    force=True,
                )
            p: subprocess.Popen | None = None
            pip_lines: list[str] = []
            try:
                pip_env = pu.proxy_env(
                    pu.child_env({'PIP_CONFIG_FILE': os.devnull} if attempt_wheels else None)
                )
                p = subprocess.Popen([vpy, '-m', 'pip'] + args, stdout=subprocess.PIPE,
                                     stderr=subprocess.STDOUT, text=True, encoding='utf-8',
                                     errors='replace', env=pip_env, **pu.process_group_kwargs())
                _set_proc(p)
                if _cancelled():
                    pu.kill_process_tree(p)
                assert p.stdout is not None
                seen_pkgs: list[str] = []
                for line in p.stdout:
                    pip_lines.append(line)
                    self.log(line)
                    if _cancelled():
                        pu.kill_process_tree(p)
                        break
                    if can_prog and dep is not None:
                        low = line.lower()
                        for pk in pkgs:
                            pk_low = pk.lower()
                            pk_norm = pk_low.replace('.', '_').replace('-', '_')
                            if (pk_low in low or pk_norm in low) and pk not in seen_pkgs:
                                seen_pkgs.append(pk)
                                cnt = len(seen_pkgs)
                                pct = min(95, max(10, cnt * 100 // len(pkgs)))
                                summary = f"{pk} ({', '.join(seen_pkgs)})" if cnt > 1 else pk
                                self._set_dep_progress(
                                    dep,
                                    self.t('dep.stage.pyPkgs', pct),
                                    self.t('dep.detail.pyPkgs', cnt, len(pkgs), summary),
                                    pct,
                                    item_overall_pct=60 + pct * 40 // 100,
                                )
                p.wait()
                last_pip_out = ''.join(pip_lines)
                if _cancelled():
                    _cleanup_partial_venv()
                    return False
                if p.returncode == 0:
                    if can_prog and dep is not None:
                        self._set_dep_progress(
                            dep,
                            self.t('dep.stage.pyPkgs', 100),
                            self.t('dep.detail.pyPkgs', len(pkgs), len(pkgs), ', '.join(pkgs)),
                            100,
                            item_overall_pct=100,
                            force=True,
                        )
                    return True
            except OSError as e:
                self.log(f'{e}\n')
                _cleanup_partial_venv()
                return False
            finally:
                _set_proc(None)
                if p is not None:
                    if _cancelled() or (callable(getattr(p, 'poll', None)) and p.poll() is None):
                        pu.kill_process_tree(p)
                    close_out = getattr(getattr(p, 'stdout', None), 'close', None)
                    if callable(close_out):
                        try:
                            close_out()
                        except OSError:
                            pass
        if last_pip_out:
            kind = nsz_setup.classify_pip_error(last_pip_out)
            self.log(nsz_setup.format_failure_guidance(kind, vpy, last_pip_out))
        _cleanup_partial_venv()
        return False

    def install_all_missing(self) -> None:
        """Install every missing dependency, one at a time, in order — and re-scan between passes.

        Genuinely sequential: each installer runs on its own thread, so an earlier version
        started them all at once and their downloads interleaved in the log (reported from a
        handheld: LLVM and SDK lines mixed). Order also matters for correctness — the SDK is
        fetched with git, which the git row may be installing.

        **Passes, not a snapshot.** One pass over a snapshot list stopped after the SDK: every
        row after it (Metal, spirv-cross, zstd, the link probe) has no in-app installer, so the
        loop skipped them all and nothing else ran — including the Python *packages* step, whose
        row had changed under the interpreter the same pass had just installed. The plan is now:
        scan → install what is missing and installable → re-scan → repeat, until a pass makes no
        progress. An id that failed is not retried in a later pass; a row whose fix changed
        (interpreter in → "pip install the packages") is picked up by the next pass.

        The row object is resolved by id at every step: `check_deps()` replaces every `Dep`
        after each install, and the panel renders those new objects — flags landing on a
        snapshot are invisible to the UI.
        """
        if not self.deps_checked or getattr(self, '_install_all_running', False):
            return
        initial_rows = [d for d in self.deps if not d.ok and d.install]
        if not initial_rows:
            return
        for idx, d in enumerate(initial_rows, 1):
            d.queue_index = idx
        self._install_all_running = True
        self.install_all_step = 1
        self.install_all_total = len(initial_rows)
        self.install_all_pct = 0
        try:
            self.depsChanged.emit()
        except RuntimeError:
            pass

        def run_all() -> None:
            try:
                # attempted is keyed by (id, fix): an id may legitimately come back in a later
                # pass with a DIFFERENT fix — installing the Python interpreter turns its row
                # into "pip install the packages", which is exactly the step install-all must
                # then run (the report: only the interpreter was installed, the packages step
                # needed a second click on the row).
                attempted: dict[str, tuple] = {}
                started_ids: list[str] = []
                while True:
                    def pending(d) -> bool:
                        if d.ok or not d.install:
                            return False
                        return attempted.get(d.id) != tuple(d.install)
                    rows = [d for d in self.deps if pending(d)]
                    if not rows:
                        break
                    progressed = False
                    for d in rows:
                        live = next((r for r in self.deps if r.id == d.id), None)
                        if live is None or live.ok or not live.install or live.installing:
                            continue
                        if attempted.get(live.id) == tuple(live.install):
                            continue
                        attempted[live.id] = tuple(live.install)
                        if live.id not in started_ids:
                            started_ids.append(live.id)
                        if len(started_ids) > self.install_all_total:
                            self.install_all_total = len(started_ids)
                        self.install_all_step = started_ids.index(live.id) + 1
                        base_pct = ((self.install_all_step - 1) * 100) // max(self.install_all_total, 1)
                        if base_pct > self.install_all_pct:
                            self.install_all_pct = base_pct
                        self.log(f'--- {self.t(live.title_key)} ---\n')
                        self.install_dep(live)
                        progressed = True
                        waited = 0.0
                        while (
                            not getattr(live, '_install_done', True)
                            or live.installing
                            or any(r.id == live.id and r.installing for r in self.deps)
                        ) and waited < 1800:
                            time.sleep(0.1)
                            waited += 0.1
                        if live.installing or any(r.id == live.id and r.installing for r in self.deps):
                            self.log(self.t('dep.installTimeout') + '\n')
                        # Wait for the post-install check_deps() worker thread so the next step or
                        # pass sees the refreshed self.deps rows (e.g. lld green after llvm, or a
                        # second-stage python fix).
                        check_wait = 0.0
                        while not self.deps_checked and check_wait < 60.0:
                            time.sleep(0.05)
                            check_wait += 0.05
                        done_pct = (self.install_all_step * 100) // max(self.install_all_total, 1)
                        if done_pct > self.install_all_pct:
                            self.install_all_pct = min(100, done_pct)
                    if not progressed:
                        break
                self.check_deps()      # one refresh at the end, with everything in place
                end_wait = 0.0
                while not self.deps_checked and end_wait < 60.0:
                    time.sleep(0.05)
                    end_wait += 0.05
            finally:
                for r in getattr(self, 'deps', []):
                    r.queue_index = 0
                self._install_all_running = False
                self.install_all_step = 0
                self.install_all_total = 0
                self.install_all_pct = 0
                self._emit_deps_changed()

        threading.Thread(target=run_all, daemon=True).start()

    @Slot(bool, str)
    def _build_after_sync(self, ok: bool, title_id: str) -> None:
        if ok and not engine.needs_sync_before_build(self.repo_path):
            self.start_build(title_id=title_id or None)
        else:
            self.finished.emit(False, self.t('msg.repoInvalidEmpty'))

    @Slot(str)
    def _emit_log(self, s: str) -> None:
        """Main-thread half of log(): see log() for why the hop exists."""
        self.logAppended.emit(s)

    def log(self, s: str) -> None:
        """Append to the window's log and to the log file.

        The file is what makes a bug report possible from a handheld, where copying text out of
        the window is painful: one path, one file, sent as-is.

        The signal is emitted from worker threads (every installer and the build runner). A Qt
        signal crossing threads is delivered through the receiver's event loop, and a connection
        made to a plain Python callable has no receiver object to queue against — the emission is
        then dropped. That is what made a real Windows run show only the stage header while the
        log file received everything. QMetaObject.invokeMethod with QueuedConnection hands the
        call to the main thread explicitly, which works regardless of how the slot is connected.
        """
        try:
            if QThread.currentThread() is self.thread():
                self.logAppended.emit(s)
            else:
                QMetaObject.invokeMethod(self, '_emit_log', Qt.QueuedConnection,
                                         Q_ARG(str, s))
        except RuntimeError:
            return
        if getattr(self, 'log_path', None):
            try:
                with open(self.log_path, 'a', encoding='utf-8', errors='replace') as f:
                    f.write(s)
            except OSError:
                self.log_path = None      # one failure disables the file, not the app

    # ---- inputs

    def scan_game_dir(self, d: str) -> None:
        """Pick the four inputs out of a folder (and its subfolders, one level): a base NSP,
        an update, DLCs and prod.keys, by the naming the dumps use."""
        if inputs.is_game_folder_candidate(d):
            self.take_game_folder(d)
            return
        self.leave_game_folder()
        self.game_dir = d
        root = Path(d)
        if not root.is_dir():
            return
        files: list[Path] = []
        for p in sorted(root.iterdir()):
            if p.is_file():
                files.append(p)
            elif p.is_dir():
                files += [q for q in sorted(p.iterdir()) if q.is_file()]
        self.keys_path = next((str(f) for f in files if f.name.lower() == 'prod.keys'), self.keys_path)
        found = inputs.classify(files, keys_path=self.keys_path)
        self.base_path = str(found['base']) if found['base'] else ''
        self.update_path = str(found['update']) if found['update'] else ''
        self.dlc_paths = [str(f) for f in found['dlc']]
        self.repoChanged.emit()

    # ---- a game as a folder of its files or a NUP (Switch 2 games), see inputs.scan_game_folder

    def take_game_folder(self, path: str) -> None:
        """Fill the rows from a game folder or a NUP file, or show the reason it cannot be built on the base row."""
        resolved = inputs.resolve_game_folder(path)
        self.game_dir = str(Path(resolved).parent) if resolved.lower().endswith('.nup') else resolved
        self.game_folder = None
        self.game_folder_problem = ''
        self.base_path = self.update_path = ''
        self.dlc_paths = []
        found = inputs.scan_game_folder(resolved)
        if isinstance(found, inputs.GameFolderProblem):
            self.game_folder_problem = self.t(found.l10n_key, *found.args)
        else:
            why = self.game_folder_engine_problem(found)
            if why:
                self.game_folder_problem = why
            else:
                self.game_folder = found
                self.base_path = found.base_path
                newest = found.newest_update
                self.update_path = newest[1] if newest else ''
                self.dlc_paths = [p for _, p in found.dlc]
        self.repoChanged.emit()

    def leave_game_folder(self) -> None:
        """Back to packages: the folder's rows are emptied, so a picked package never mixes with them."""
        if self.game_folder is None and not self.game_folder_problem:
            return
        self.game_folder = None
        self.game_folder_problem = ''
        self.base_path = self.update_path = ''
        self.dlc_paths = []

    def game_folder_engine_problem(self, found: 'inputs.GameFolderContents') -> str:
        """What the engine lacks for this game: the packer (an older engine) or a profile for the game. '' when nothing,
        and before the engine exists (the build asks again)."""
        if self.is_s2arm_selected:
            return ''
        eng = self.engine_path
        if not eng or not Path(eng, 'dm').is_dir():
            return ''
        builds = inputs.engine_builds_nups(eng) if found.nup else inputs.engine_builds_folders(eng)
        if not builds:
            return self.t('folder.engineOldNUP' if found.nup else 'folder.engineOld')
        if found.has_title_id and not inputs.engine_has_profile(found.title_id, eng):
            return self.t('folder.noProfile', found.title_id_hex)
        return ''

    def input_row_text(self, key: str) -> str | None:
        """A row's text while a game folder is chosen, None otherwise (the row then shows its files as for packages)."""
        f = self.game_folder
        if f is None:
            return None
        if key == 'base':
            if f.nup is None:
                return self.t('folder.base', f.title_id_hex)
            return self.t('folder.nupBase', f.title_id_hex) if f.has_title_id else self.t('folder.nupBaseNoID')
        if key == 'update':
            newest = f.newest_update
            if newest is None:
                return self.t('data.notSelectedOptional')
            return (self.t('folder.updates', newest[0], len(f.updates)) if len(f.updates) > 1
                    else self.t('folder.update', newest[0]))
        if key == 'dlc':
            return self.t('folder.dlc', len(f.dlc)) if f.dlc else self.t('data.notSelectedDlc')
        if key == 'keys':
            return self.t('folder.keys')
        return None

    @property
    def build_key(self) -> str:
        """The name of the work folder and the app (<key>_build, <key>.app): the folder's title ID, else the base package's."""
        if getattr(self, '_is_fast_refresh', False) and getattr(self, '_fast_refresh_tid', ''):
            return self._fast_refresh_tid
        f = self.game_folder
        if f is None:
            return inputs.build_key(self.base_path, self.keys_path)
        return f.title_id_hex if f.has_title_id else inputs.build_key(f.script_input, self.keys_path)

    @staticmethod
    def _file_stat_sig(path: str) -> tuple[str, int, int] | None:
        if not path:
            return None
        try:
            ap = os.path.abspath(path)
            st = os.stat(ap)
        except OSError:
            return None
        if not stat.S_ISREG(st.st_mode):
            return None
        return (ap, st.st_size, st.st_mtime_ns)

    def _cached_key_verdict(self):
        base_sig = self._file_stat_sig(self.base_path)
        keys_sig = self._file_stat_sig(self.keys_path)
        if base_sig is None or keys_sig is None or base_sig[1] < 0x400:
            return None
        upd_sig = self._file_stat_sig(self.update_path)
        dlc_sigs = tuple(s for p in self.dlc_paths if (s := self._file_stat_sig(p)) is not None)
        cache_key = (base_sig, upd_sig, dlc_sigs, keys_sig)
        cached = getattr(self, '_keycheck_cache', None)
        if cached is not None and cached[0] == cache_key:
            return cached[1]
        from . import features as _feat
        verdict = _feat.KeyCheck.check(self.keys_path, self.base_path, self.update_path, list(self.dlc_paths))
        self._keycheck_cache = (cache_key, verdict)
        return verdict

    def prebuild_block_reason(self) -> str:
        """Return a localized pre-build block reason when keys are known to be insufficient or free disk space is too low."""
        if (
            self.target == 'ios'
            and self.ipa_kind == 'shared'
            and self.has_invalid_export_bundle_id()
        ):
            return self.t('shell.invalidBundleID')
        if getattr(self, '_is_fast_refresh', False):
            return ''
        if self.game_folder is None and self.base_path and self.keys_path:
            verdict = self._cached_key_verdict()
            if verdict is not None:
                if verdict.kind == 'unreadableKeys':
                    return self.t('keycheck.unreadable')
                if verdict.kind == 'missingHeaderKey':
                    return self.t('keycheck.noHeaderKey')
                if verdict.kind == 'wrongHeaderKey':
                    part_name = self.t('keycheck.part.' + (verdict.part or 'base'))
                    return self.t('keycheck.wrongHeaderKey', part_name)
                if verdict.kind == 'missingKey':
                    part_name = self.t('keycheck.part.' + (verdict.part or 'base'))
                    msg = self.t('keycheck.tooOld', part_name, verdict.key)
                    if verdict.firmware:
                        msg += ' ' + self.t('keycheck.firmware', verdict.firmware)
                    return msg

        total_in = 0
        has_compressed = False
        if self.game_folder is not None:
            if self.game_folder.nup:
                sig = self._file_stat_sig(self.game_folder.nup)
                if sig is not None:
                    total_in = sig[1]
        elif self.base_path:
            for p in (self.base_path, self.update_path, *self.dlc_paths):
                sig = self._file_stat_sig(p)
                if sig is not None:
                    total_in += sig[1]
                    if p.lower().endswith(('.nsz', '.xcz')):
                        has_compressed = True

        if total_in >= 0x400:
            factor = 3.5 if has_compressed else 2.2
            probe_dir = self.out_dir or (
                self.game_folder.folder if self.game_folder is not None else str(Path(self.base_path).parent)
            )
            # A build again into the same folder keeps the game files it extracted before
            reused = lib.BuildFolder.finished_extraction(str(Path(probe_dir, f'{self.build_key}_build')))
            needed = max(0, int(total_in * factor) - reused)
            free = lib.DriveCopy.free_space(probe_dir)
            if free > 0 and free < needed:
                return self.t('status.lowDiskSpace', lib.format_bytes(needed), lib.format_bytes(free))
        return ''

    @property
    def is_s2arm_selected(self) -> bool:
        return s2arm_builder.feature_enabled() and getattr(self, 'build_upstream', 'nxnative') == 's2arm'

    @property
    def uses_external_upstream_repo(self) -> bool:
        return self.is_s2arm_selected and s2arm_builder.is_usable_tree(getattr(self, 's2arm_path', ''))

    def is_upstream_installed(self, kind: str) -> bool:
        if kind == 'nxnative':
            return True
        if kind == 's2arm':
            return s2arm_builder.is_usable_tree(getattr(self, 's2arm_path', ''))
        return False

    def upstream_state(self, kind: str) -> tuple[str, float | None, str]:
        return self._upstream_coordinator.state(kind, installed=self.is_upstream_installed(kind))

    def select_upstream(self, kind: str) -> bool:
        if self.running:
            return False
        prev = getattr(self, 'build_upstream', 'nxnative')
        if kind == 'nxnative':
            self.build_upstream = 'nxnative'
            self.settings.setValue('buildUpstream', 'nxnative')
            self.upstreamStateChanged.emit()
            if prev != 'nxnative':
                self.check_deps()
            return True
        if kind == 's2arm' and s2arm_builder.feature_enabled() and self.is_upstream_installed('s2arm'):
            if self._upstream_coordinator.is_busy('s2arm'):
                return False
            self.build_upstream = 's2arm'
            self.settings.setValue('buildUpstream', 's2arm')
            self.upstreamStateChanged.emit()
            if prev != 's2arm':
                self.check_deps()
            return True
        return False

    def upstream_local_receipt(self, kind: str) -> upstream_store.UpstreamVersionReceipt | None:
        tree_path = getattr(self, 's2arm_path', '') if kind == 's2arm' else ''
        local = upstream_store.read_local_receipt(kind, tree_path, repo_path=self.repo_path)
        remote = self._upstream_version_checker.remote_info(kind)
        if (
            local is not None
            and remote is not None
            and local.commit
            and upstream_store.normalized_commit(local.commit) == upstream_store.normalized_commit(remote.commit)
            and remote.version
            and local.version != remote.version
        ):
            upgraded = upstream_store.UpstreamVersionReceipt(
                commit=local.commit,
                version=remote.version,
                installed_at=local.installed_at,
            )
            if tree_path:
                try:
                    upstream_store.write_version_receipt(tree_path, upgraded)
                except OSError:
                    pass
            return upgraded
        return local

    def upstream_remote_info(self, kind: str) -> upstream_store.UpstreamRemoteInfo | None:
        return self._upstream_version_checker.remote_info(kind)

    def upstream_has_update(self, kind: str) -> bool:
        if upstream_store.upstream_is_builtin(kind) or not self.is_upstream_installed(kind):
            return False
        if self._upstream_coordinator.is_busy(kind):
            return False
        return upstream_store.has_update(
            self.upstream_local_receipt(kind),
            self.upstream_remote_info(kind),
        )

    def upstream_version_badge(self, kind: str) -> str:
        return upstream_store.compact_badge_text(
            kind,
            self.upstream_local_receipt(kind),
            update_available=self.upstream_has_update(kind),
            builtin_fallback=self.t('upstream.builtinBadge'),
            installed_fallback=self.t('upstream.installedBadge'),
        )

    def upstream_update_tooltip(self, kind: str) -> str:
        if not self.upstream_has_update(kind):
            return ''
        remote = self.upstream_remote_info(kind)
        if remote is None:
            return ''
        return self.t('upstream.updateAvailableHelp', remote.tooltip_detail)

    def check_upstream_updates(
        self,
        *,
        kinds: tuple[str, ...] | list[str] | None = None,
        force: bool = False,
        fetch_text: Callable[[str], str | bytes | None] | None = None,
    ) -> list[threading.Thread]:
        allowed = set(upstream_store.available_upstreams())
        raw_kinds = upstream_store.available_upstreams() if kinds is None else kinds
        target_kinds = tuple(k for k in raw_kinds if k in allowed)
        return self._upstream_version_checker.check_async(
            target_kinds,
            is_installed=self.is_upstream_installed,
            is_busy=self._upstream_coordinator.is_busy,
            force=force,
            fetch_text=fetch_text,
        )

    def _on_upstream_installed(self, kind: str, installed_dir: Path) -> None:
        if kind == 's2arm':
            self.s2arm_path = str(installed_dir)
            self.settings.setValue('s2armPath', self.s2arm_path)
        receipt = upstream_store.read_version_receipt(installed_dir)
        if receipt is not None and receipt.commit:
            self._upstream_version_checker.clear_if_stale_after_install(kind, receipt.commit)
        if not self.running:
            self.upstream_auto_switch_revision += 1
            self.select_upstream(kind)

    def cancel_upstream_download(self, kind: str) -> bool:
        return self._upstream_coordinator.cancel(kind)

    def download_upstream(
        self,
        kind: str,
        *,
        downloader: Callable[..., None] | None = None,
    ) -> threading.Thread | None:
        if kind not in upstream_store.available_upstreams() or kind == 'nxnative':
            return None
        known_remote = self.upstream_remote_info(kind)
        return self._upstream_coordinator.start_download(kind, remote_info=known_remote, downloader=downloader)

    @property
    def can_build(self) -> bool:
        upstream_repo_ok = self.uses_external_upstream_repo
        if getattr(self, '_is_fast_refresh', False):
            return (self.repo_ok or upstream_repo_ok) and self.all_deps_ok and not self.running
        # a game folder needs no keys, a refused one cannot build
        inputs_ready = self.game_folder is not None or (bool(self.base_path) and bool(self.keys_path))
        if not ((self.repo_ok or upstream_repo_ok) and inputs_ready and self.all_deps_ok and not self.running):
            return False
        return not bool(self.prebuild_block_reason())

    # ---- build

    def _package_inputs(self) -> tuple[str, ...]:
        return (self.repo_path, self.base_path, self.update_path, *self.dlc_paths)

    @property
    def selectable_titles(self) -> tuple[str, ...]:
        if self.failure and self._last_build_inputs == self._package_inputs():
            return self.failure.title_ids
        return ()

    def fast_refresh_status(self, title_id: str, out_dir: str | None = None) -> dict[str, Any]:
        """Check fast-refresh availability for a title ID via the persistent seed cache."""
        from . import build_seed_cache
        tid = title_id.strip().upper()
        seed_root = build_seed_cache.default_seed_root()
        info = build_seed_cache.inspect_seed(seed_root, tid, engine_path=self.engine_path)
        if info.get('valid'):
            return {
                'can_refresh': True,
                'valid': True,
                'needs_adopt': False,
                'path_type': info.get('path_type', 'B'),
                'chain_match': info.get('chain_match', False),
                'chain': info.get('chain', ''),
                'gfx_api': info.get('gfx_api', ''),
                'seed_dir': str(info.get('seed_dir', '')),
                'reason': None,
            }

        out_d = out_dir or self.out_dir or '.'
        work_dir = Path(out_d, f'{tid}_build')
        cands = build_seed_cache.prefill_candidates(tid, out_d, work_dir=work_dir)
        has_legacy_markers = (
            bool(cands)
            or (work_dir / 'build').is_dir()
            or (work_dir / 'data').is_dir()
            or (work_dir / 'extract').is_dir()
            or (work_dir / 'shader' / 'ios').is_dir()
            or (work_dir / 'shader' / 'cache').is_dir()
            or (work_dir / 'shader' / 'pkg').is_dir()
        )
        if work_dir.is_dir() and has_legacy_markers:
            return {
                'can_refresh': True,
                'valid': False,
                'needs_adopt': True,
                'path_type': 'B',
                'chain_match': False,
                'chain': '',
                'gfx_api': '',
                'work_dir': str(work_dir),
                'reason': 'legacy work folder can be adopted into build seed',
            }

        return {
            'can_refresh': False,
            'valid': False,
            'needs_adopt': False,
            'path_type': 'B',
            'reason': info.get('reason') or f'no seed or legacy build found for {tid}',
        }

    @staticmethod
    def _extract_romfs_from_existing_ipa(
        ipa_paths: list[str],
        stage_dir: Path,
        *,
        log_fn: Callable[[str], None] | None = None,
        cancel_check: Callable[[], bool] | None = None,
    ) -> Path | None:
        """Safely stream `Payload/DmIOS.app/romfs.img` out of an existing bundled `.ipa` for `--romfs-from`."""
        created_stage = not stage_dir.exists()
        seen: set[str] = set()
        for raw in ipa_paths:
            if cancel_check is not None and cancel_check():
                if created_stage and stage_dir.exists():
                    shutil.rmtree(stage_dir, ignore_errors=True)
                return None
            p_str = (raw or '').strip()
            if not p_str:
                continue
            norm = os.path.normcase(os.path.abspath(p_str))
            if norm in seen:
                continue
            seen.add(norm)
            ipa_p = Path(p_str)
            if ipa_p.is_symlink() or not ipa_p.is_file():
                continue
            try:
                with zipfile.ZipFile(ipa_p, 'r') as zf:
                    target_info: zipfile.ZipInfo | None = None
                    for info in zf.infolist():
                        if info.is_dir():
                            continue
                        is_sym = ((info.external_attr >> 16) & 0o170000) == 0o120000
                        if is_sym:
                            continue
                        norm_member = info.filename.replace('\\', '/').strip('/')
                        if norm_member == 'Payload/DmIOS.app/romfs.img' or norm_member.lower() == 'payload/dmios.app/romfs.img':
                            target_info = info
                            break
                    if target_info is None or target_info.file_size <= 0:
                        continue
                    probe = stage_dir
                    while not probe.exists() and probe.parent != probe:
                        probe = probe.parent
                    try:
                        free_bytes = shutil.disk_usage(probe).free
                        if free_bytes < target_info.file_size + (128 << 20):
                            if log_fn:
                                log_fn(f'skipping romfs extraction from {ipa_p.name}: insufficient free disk space\n')
                            continue
                    except OSError:
                        pass
                    stage_dir.mkdir(parents=True, exist_ok=True)
                    part = stage_dir / '.romfs.img.partial'
                    out_img = stage_dir / 'romfs.img'
                    written = 0
                    aborted = False
                    try:
                        with zf.open(target_info, 'r') as zsrc, open(part, 'wb') as zdst:
                            while True:
                                if cancel_check is not None and cancel_check():
                                    aborted = True
                                    break
                                chunk = zsrc.read(1 << 20)
                                if not chunk:
                                    break
                                if cancel_check is not None and cancel_check():
                                    aborted = True
                                    break
                                zdst.write(chunk)
                                written += len(chunk)
                        if aborted:
                            return None
                        if written > 0:
                            os.replace(part, out_img)
                            return out_img
                    finally:
                        part.unlink(missing_ok=True)
                        if aborted and created_stage and stage_dir.exists():
                            shutil.rmtree(stage_dir, ignore_errors=True)
            except (zipfile.BadZipFile, OSError, ValueError, EOFError, zlib.error, RuntimeError, NotImplementedError):
                continue
        if created_stage and stage_dir.exists():
            try:
                if not any(stage_dir.iterdir()):
                    stage_dir.rmdir()
            except OSError:
                pass
        return None

    def _collect_one_game_romfs_images(
        self,
        *,
        tid: str,
        out_d: str,
        resolved_game_name: str,
        work_dir: str,
        lib_game: Any,
        primary_ipa_path: str,
    ) -> list[Path]:
        """Collect existing `.img` paths (never `.ipa`) eligible for `--romfs-from` in oneGame mode."""
        from . import build_seed_cache
        raw_sources: list[Path] = []
        if self._fast_refresh_external_img:
            raw_sources.append(Path(self._fast_refresh_external_img))
        raw_sources.extend(
            build_seed_cache.find_romfs_candidates(
                tid, out_d, game_name=resolved_game_name, work_dir=work_dir
            )
        )
        for reusable in pbc.reusable_romfs_images(out_d, tid):
            raw_sources.append(Path(reusable))
        if lib_game is not None:
            if getattr(lib_game, 'archive_path', ''):
                arch_img = pbc.primary_romfs_image(lib_game.archive_path)
                if arch_img is not None:
                    raw_sources.append(arch_img)
            if getattr(lib_game, 'app_path', ''):
                raw_sources.append(Path(lib_game.app_path))
            if getattr(lib_game, 'ipa_path', ''):
                lib_ipa = Path(lib_game.ipa_path)
                raw_sources.append(lib_ipa.with_name(f'{lib_ipa.stem}-romfs') / 'romfs.img')
        if primary_ipa_path:
            p_ipa = Path(primary_ipa_path)
            raw_sources.append(p_ipa.with_name(f'{p_ipa.stem}-romfs') / 'romfs.img')

        out: list[Path] = []
        seen: set[tuple[object, ...]] = set()
        for src in raw_sources:
            cand: Path | None = None
            if src.is_file() and not src.is_symlink() and src.suffix.lower() == '.img':
                cand = src
            elif src.is_dir() and not src.is_symlink() and src.suffix.lower() == '.app':
                for rel in (
                    Path('Contents', 'Resources', 'romfs.img'),
                    Path('Contents', 'PlugIns', 'GameData.bundle', 'Contents', 'Resources', 'romfs.img'),
                ):
                    app_rfs = src / rel
                    if app_rfs.is_file() and not app_rfs.is_symlink():
                        cand = app_rfs
                        break
            if cand is None:
                continue
            key = build_seed_cache.file_identity_key(cand)
            if key not in seen:
                seen.add(key)
                out.append(cand)
        return out

    @staticmethod
    def _is_valid_dlc_img_name(name: str) -> bool:
        if not name or not name.lower().endswith('.img'):
            return False
        stem = name[:-4]
        return bool(re.fullmatch(r'[1-9][0-9]{0,3}', stem)) and int(stem) <= 2000

    @staticmethod
    def _is_valid_aoc_dir(path: Path, work_dir: str | Path = '') -> bool:
        if not path or path.is_symlink() or not path.is_dir():
            return False
        if work_dir:
            try:
                resolved = path.resolve()
                ext_base = Path(work_dir).resolve() / 'external-dlc'
                for forbidden in (
                    ext_base,
                    ext_base.with_suffix('.partial'),
                    ext_base.with_suffix('.old.partial'),
                ):
                    if resolved == forbidden or resolved.is_relative_to(forbidden):
                        return False
            except OSError:
                return False
        try:
            entries = sorted(path.iterdir(), key=lambda p: p.name)
        except OSError:
            return False
        for entry in entries:
            if entry.name.startswith('.') or entry.is_symlink() or not entry.is_file():
                continue
            if not Model._is_valid_dlc_img_name(entry.name):
                continue
            try:
                with open(entry, 'rb') as f:
                    if f.read(8) == b'DMROMFS1':
                        return True
            except OSError:
                continue
        return False

    def _collect_aoc_dir(
        self,
        *,
        tid: str,
        out_d: str,
        resolved_game_name: str,
        work_dir: str,
        lib_game: Any,
        existing_app: str | None = None,
        primary_ipa_path: str = '',
    ) -> Path | None:
        """Discover an existing valid `aoc/` directory (`<1..2000>.img`) for `--from-seed`."""
        from . import build_seed_cache
        candidates: list[Path] = []
        seen: set[tuple[object, ...]] = set()

        def add_dir(p: Path | None) -> None:
            if p is None:
                return
            try:
                key = build_seed_cache.file_identity_key(p)
            except OSError:
                key = ('path', os.path.normcase(os.path.abspath(p)))
            if key not in seen:
                seen.add(key)
                candidates.append(p)

        if lib_game is not None and getattr(lib_game, 'archive_path', ''):
            add_dir(Path(lib_game.archive_path) / 'aoc')
        if out_d:
            games_root = Path(out_d, 'games')
            if resolved_game_name:
                safe = pbc.sanitize_game_name(resolved_game_name, tid)
                add_dir(games_root / safe / 'aoc')
                add_dir(games_root / resolved_game_name / 'aoc')
            if games_root.is_dir():
                try:
                    for sub in sorted(games_root.iterdir(), key=lambda p: p.name):
                        if sub.is_dir() and not sub.is_symlink() and not sub.name.startswith('.'):
                            claimed = pbc.folder_claimed_title_id(sub)
                            if claimed and claimed.upper() == tid.upper():
                                add_dir(sub / 'aoc')
                except OSError:
                    pass
            add_dir(games_root / tid / 'aoc')
            add_dir(games_root / tid.lower() / 'aoc')

        for ipa_s in (primary_ipa_path, getattr(lib_game, 'ipa_path', '') if lib_game else '', str(Path(out_d, f'{tid}.ipa')) if out_d else ''):
            if ipa_s:
                ip = Path(ipa_s)
                add_dir(ip.with_name(f'{ip.stem}-romfs') / 'aoc')

        app_cands: list[Path] = []
        if existing_app:
            app_cands.append(Path(existing_app))
        if lib_game is not None and getattr(lib_game, 'app_path', ''):
            app_cands.append(Path(lib_game.app_path))
        if out_d:
            if resolved_game_name:
                safe = pbc.sanitize_game_name(resolved_game_name, tid)
                app_cands.append(Path(out_d, f'{safe}.app'))
                app_cands.append(Path(out_d, f'{resolved_game_name}.app'))
            app_cands.append(Path(out_d, f'{tid}.app'))
        for ap in app_cands:
            add_dir(ap / 'Contents' / 'PlugIns' / 'AddOnContent.bundle' / 'Contents' / 'Resources' / 'aoc')
            add_dir(ap / 'Contents' / 'Resources' / 'aoc')

        if work_dir:
            add_dir(Path(work_dir, 'aoc'))

        for cand in candidates:
            if self._is_valid_aoc_dir(cand, work_dir=work_dir):
                return cand
        return None

    @staticmethod
    def _extract_aoc_from_existing_ipa(
        ipa_paths: list[str],
        stage_dir: Path,
        *,
        cancel_check: Callable[[], bool] | None = None,
    ) -> Path | None:
        """Safely stream `Payload/*.app/aoc/<1..2000>.img` out of an existing `.ipa` into `stage_dir`."""
        created_stage = not stage_dir.exists()
        seen: set[str] = set()
        pat = re.compile(r'^Payload/[^/]+\.app/aoc/([1-9][0-9]{0,3}\.img)$', re.IGNORECASE)
        for raw in ipa_paths:
            if cancel_check is not None and cancel_check():
                if created_stage and stage_dir.exists():
                    shutil.rmtree(stage_dir, ignore_errors=True)
                return None
            p_str = (raw or '').strip()
            if not p_str:
                continue
            norm = os.path.normcase(os.path.abspath(p_str))
            if norm in seen:
                continue
            seen.add(norm)
            ipa_p = Path(p_str)
            if ipa_p.is_symlink() or not ipa_p.is_file():
                continue
            try:
                with zipfile.ZipFile(ipa_p, 'r') as zf:
                    targets: list[tuple[zipfile.ZipInfo, str]] = []
                    total_bytes = 0
                    for info in zf.infolist():
                        if info.is_dir():
                            continue
                        is_sym = ((info.external_attr >> 16) & 0o170000) == 0o120000
                        if is_sym:
                            continue
                        norm_member = info.filename.replace('\\', '/').strip('/')
                        if ':' in norm_member or '..' in norm_member.split('/'):
                            continue
                        m = pat.fullmatch(norm_member)
                        if not m or info.file_size <= 8:
                            continue
                        idx_num = int(m.group(1)[:-4])
                        if idx_num < 1 or idx_num > 2000:
                            continue
                        total_bytes += int(info.file_size)
                        targets.append((info, f'{idx_num}.img'))
                    if not targets:
                        continue
                    probe = stage_dir
                    while not probe.exists() and probe.parent != probe:
                        probe = probe.parent
                    try:
                        if shutil.disk_usage(probe).free < total_bytes + (128 << 20):
                            continue
                    except OSError:
                        pass
                    stage_dir.mkdir(parents=True, exist_ok=True)
                    extracted_any = False
                    aborted = False
                    for info, out_name in targets:
                        part = stage_dir / f'.{out_name}.partial'
                        out_img = stage_dir / out_name
                        try:
                            with zf.open(info, 'r') as zsrc, open(part, 'wb') as zdst:
                                head = zsrc.read(8)
                                if head != b'DMROMFS1':
                                    continue
                                zdst.write(head)
                                while True:
                                    if cancel_check is not None and cancel_check():
                                        aborted = True
                                        break
                                    chunk = zsrc.read(1 << 20)
                                    if not chunk:
                                        break
                                    zdst.write(chunk)
                            if aborted:
                                break
                            os.replace(part, out_img)
                            extracted_any = True
                        finally:
                            part.unlink(missing_ok=True)
                    if aborted:
                        if created_stage and stage_dir.exists():
                            shutil.rmtree(stage_dir, ignore_errors=True)
                        return None
                    if extracted_any and Model._is_valid_aoc_dir(stage_dir):
                        return stage_dir
                    if created_stage and stage_dir.exists():
                        shutil.rmtree(stage_dir, ignore_errors=True)
            except (zipfile.BadZipFile, OSError, ValueError, EOFError, zlib.error, RuntimeError, NotImplementedError):
                if created_stage and stage_dir.exists():
                    shutil.rmtree(stage_dir, ignore_errors=True)
                continue
        return None

    def _stage_one_game_separate_romfs(self, work_dir: str, ipa_path: str, title_id: str = '') -> str:
        """Expose `<work>/extract/v*/RomFS.img` beside a separate-RomFS `.ipa` if present."""
        if not work_dir or not ipa_path:
            return ''
        ext_dir = Path(work_dir, 'extract')
        src_img: Path | None = None
        if ext_dir.is_dir():
            try:
                vdirs = sorted(
                    (d for d in ext_dir.iterdir() if d.is_dir() and d.name.startswith('v') and d.name[1:].isdigit()),
                    key=lambda d: int(d.name[1:]),
                    reverse=True,
                )
            except OSError:
                vdirs = []
            for vd in vdirs:
                cand = pbc.extracted_romfs_image(vd)
                if cand is not None:
                    src_img = cand
                    break
        ipa_p = Path(ipa_path)
        dest_dir = ipa_p.with_name(f'{ipa_p.stem}-romfs')
        dest_img = dest_dir / 'romfs.img'
        if src_img is None:
            if not dest_img.is_file() or dest_img.is_symlink():
                return ''
            from . import build_seed_cache, refresh_flow
            eff_tid = (title_id or '').strip().upper() or ipa_p.stem.strip().upper()
            seed_root = build_seed_cache.default_seed_root()
            exp_id = ''
            if eff_tid:
                seed_id_file = seed_root / eff_tid / 'romfs.img.id'
                if seed_id_file.is_file() and not seed_id_file.is_symlink():
                    try:
                        for ln in seed_id_file.read_text(encoding='utf-8', errors='replace').splitlines():
                            s = ln.strip()
                            if refresh_flow.parse_romfs_identity(s) is not None:
                                exp_id = s
                                break
                    except OSError:
                        pass
                if not exp_id:
                    meta_id = build_seed_cache.inspect_seed(seed_root, eff_tid).get('romfs_identity')
                    if isinstance(meta_id, str) and refresh_flow.parse_romfs_identity(meta_id.strip()) is not None:
                        exp_id = meta_id.strip()
            dest_id_file = Path(f'{dest_img}.id')
            if exp_id:
                if dest_id_file.is_file() and not dest_id_file.is_symlink():
                    try:
                        dest_lines = [ln.strip() for ln in dest_id_file.read_text(encoding='utf-8', errors='replace').splitlines() if ln.strip()]
                        if exp_id in dest_lines:
                            return str(dest_img)
                    except OSError:
                        pass
                return str(dest_img) if refresh_flow.matches_romfs_identity(dest_img, exp_id) else ''
            if dest_id_file.is_file() and not dest_id_file.is_symlink():
                try:
                    for ln in dest_id_file.read_text(encoding='utf-8', errors='replace').splitlines():
                        if refresh_flow.parse_romfs_identity(ln.strip()) is not None:
                            return str(dest_img)
                except OSError:
                    pass
            return str(dest_img) if refresh_flow.compute_romfs_identity(dest_img) is not None else ''
        try:
            pbc.link_or_copy_file(src_img, dest_img)
            src_id = Path(f'{src_img}.id')
            dest_id = Path(f'{dest_img}.id')
            if src_id.is_file():
                pbc.link_or_copy_file(src_id, dest_id)
            else:
                dest_id.unlink(missing_ok=True)
            return str(dest_img)
        except OSError:
            return str(src_img)

    def _finalize_one_game_output(self, tid: str, *, separate_romfs: bool) -> str:
        """Clean staging and emit the completion note for bundled or separate oneGame IPA builds."""
        ipa_exists = bool(self.ipa_path) and Path(self.ipa_path).is_file()
        if separate_romfs:
            staged_img = self._stage_one_game_separate_romfs(self.effective_work_dir, self.ipa_path, title_id=tid) if ipa_exists else ''
            if ipa_exists:
                pbc.clean_work_dir(self.effective_work_dir, remove_extracted_romfs=False)
            if staged_img:
                self.log(self.t('shell.oneGameSeparatePathNote', staged_img) + '\n')
            self._record_library_ios_completion(tid)
            return self.t('shell.oneGameSeparateDone', self.ipa_path)
        if ipa_exists:
            pbc.clean_work_dir(self.effective_work_dir, remove_extracted_romfs=True)
        self._record_library_ios_completion(tid)
        return self.t('shell.oneGameDone', self.ipa_path)

    def start_fast_refresh(
        self,
        title_id: str,
        *,
        out_dir: str | None = None,
        game_name: str = '',
        target: str | None = None,
        external_img_path: str | None = None,
        export_shell_at_end: bool = True,
        auto_fetch_cheats: bool | None = None,
        cheat_dir: str | None = None,
        cheat_file: str | None = None,
        separate_romfs: bool | None = None,
    ) -> bool:
        """Run a fast-refresh build from a persistent build seed without requiring NSPs or prod.keys."""
        if self.running:
            return False
        from . import build_seed_cache
        from . import cheats as cheats_mod
        from . import refresh_flow
        if not build_seed_cache.supports_build_seed(self.engine_path):
            err = self.t('msg.noWorkDir') or 'engine does not support --from-seed'
            self._last_error = err
            self.finished.emit(False, err)
            return False

        tid = title_id.strip().upper()
        if target is not None and target.strip():
            self.target = refresh_flow.normalize_refresh_target(target)
        eff_target = refresh_flow.normalize_refresh_target(self.target)
        eff_auto_fetch = self.auto_fetch_cheats if auto_fetch_cheats is None else bool(auto_fetch_cheats)
        eff_supports_cheat_dir = self.supports_cheat_dir()
        eff_supports_fetch_cheats = self.supports_fetch_cheats()
        explicit_cheat_dir = (cheat_dir or '').strip()
        explicit_cheat_file = (cheat_file or '').strip()

        lib_game = next((g for g in self.library.games if (g.title_id or '').upper() == tid), None)
        seed_root = build_seed_cache.default_seed_root()
        out_d = (out_dir or '').strip() or (self.out_dir or '').strip()
        if not out_d and lib_game is not None:
            if lib_game.output_dir:
                out_d = lib_game.output_dir
            elif lib_game.app_path:
                out_d = str(Path(lib_game.app_path).parent)
            elif lib_game.archive_path and Path(lib_game.archive_path).parent.name == 'games':
                out_d = str(Path(lib_game.archive_path).parent.parent)
        if not out_d:
            out_d = str(seed_root.parent / 'refresh-builds')
        work_dir = str(Path(out_d, f'{tid}_build'))
        resolved_game_name = game_name.strip() or (lib_game.name if lib_game is not None else '')
        lib_app_path = lib_game.app_path if (lib_game is not None and lib_game.app_path) else ''
        eng_path = self.engine_path
        py = self.python_path or ('python' if pu.IS_WIN else '/usr/bin/python3')
        dotnet_path = self.dotnet_path
        dotnet_ok = self.dotnet_ok
        ipa_kind = self.ipa_kind
        mac_app = eff_target == 'mac-app'
        use_shell_fw = not mac_app and ipa_kind in ('shared', 'framework') and self.supports_shell_framework()
        if not mac_app and ipa_kind == 'shared' and self.has_invalid_export_bundle_id():
            err = self.t('shell.invalidBundleID')
            self._last_error = err
            self.finished.emit(False, err)
            return False
        if use_shell_fw and ipa_kind == 'shared' and pu.IS_WIN:
            from .win import shell_export as se
            tpl = se.find_shell_template(
                self.engine_path,
                root=self.shell_cache_path,
                log=self.log,
                allow_build=False,
            )
            if tpl is None or not (tpl / se.SCHEME).is_file():
                err = self.t('shell.exportFailed', f'missing {se.APP_NAME} template')
                self._last_error = err
                self.finished.emit(False, err)
                return False
        eff_separate_romfs = bool(
            not mac_app
            and ipa_kind == 'oneGame'
            and (self.separate_romfs if separate_romfs is None else separate_romfs)
            and self.supports_romfs_mode()
        )
        drive_folder_snap = getattr(self, 'drive_folder', '')
        ext_img_clean = (external_img_path or '').strip()

        self._fast_refresh_gen = getattr(self, '_fast_refresh_gen', 0) + 1
        gen = self._fast_refresh_gen
        self._is_fast_refresh = True
        self._fast_refresh_tid = tid
        self._fast_refresh_out_dir = out_d
        self._fast_refresh_game_name = resolved_game_name
        self._fast_refresh_external_img = ''
        self._defer_shell_export = (not export_shell_at_end) if ipa_kind == 'shared' else False
        if not self._defer_shell_export:
            self.needs_replace_old_img_reminder = False
            self.updated_img_path = ''
        self.mac_app_path = self.ipa_path = self.archive_path = ''
        self.effective_work_dir = work_dir
        self._build_cancelled = False
        self.running = True
        try:
            self.runningChanged.emit(True)
        except RuntimeError:
            pass
        self._stop_pso_poll()
        with self._ensure_pso_lock():
            self.stages = []
        self.log_tail = ''
        self._last_error = ''
        self.failure = None
        try:
            self.stagesChanged.emit()
        except RuntimeError:
            pass

        def _aborted() -> bool:
            return bool(
                getattr(self, '_build_cancelled', False)
                or getattr(self, '_fast_refresh_gen', 0) != gen
            )

        def run_build() -> tuple[bool, str]:
            if _aborted():
                return False, self.t('msg.stopped')
            engine.ensure_bundled_engine_pruned(eng_path or None)
            Path(out_d).mkdir(parents=True, exist_ok=True)

            status = build_seed_cache.inspect_seed(seed_root, tid, engine_path=eng_path)
            if not status.get('valid') and Path(work_dir).is_dir():
                adopt_tool = Path(eng_path, 'dm', 'tools', 'build_seed.py')
                if adopt_tool.is_file():
                    adopt_cmd = [
                        py,
                        str(adopt_tool),
                        'adopt',
                        '--title-id', tid,
                        '--work-dir', work_dir,
                        '--seed-cache-dir', str(seed_root),
                    ]
                    romfs_cands = list(
                        build_seed_cache.find_romfs_candidates(
                            tid, out_d, game_name=resolved_game_name, work_dir=work_dir
                        )
                    )
                    if ext_img_clean and os.path.isfile(ext_img_clean) and not os.path.islink(ext_img_clean):
                        romfs_cands.insert(0, Path(ext_img_clean))
                    found_img = False
                    found_app = False
                    for c in romfs_cands:
                        if not found_img and c.is_file() and c.suffix.lower() == '.img':
                            adopt_cmd += ['--img-path', str(c)]
                            found_img = True
                        elif not found_app and c.is_dir() and c.suffix.lower() == '.app':
                            adopt_cmd += ['--app-path', str(c)]
                            found_app = True
                        if found_img and found_app:
                            break
                    if _aborted():
                        return False, self.t('msg.stopped')
                    self.log(f'adopting legacy build into seed cache: {" ".join(adopt_cmd)}\n')
                    try:
                        adopt_env = pu.child_env({'PYTHONPATH': str(Path(eng_path, 'dm', 'tools'))})
                        if pu.IS_WIN:
                            try:
                                from .win import shim as wshim
                                adopt_env = wshim.build_env(adopt_env, python_exe=py)
                            except Exception as e:
                                self.log(f'[shim] could not prepare the Windows shim: {e}\n')
                            adopt_env['NSPB_REPO'] = eng_path
                        res = subprocess.run(
                            adopt_cmd,
                            capture_output=True,
                            text=True,
                            errors='replace',
                            env=adopt_env,
                            **pu.no_window_kwargs(),
                        )
                        if _aborted():
                            return False, self.t('msg.stopped')
                        if res.returncode == 0:
                            self.log('seed cache adoption succeeded\n')
                            status = build_seed_cache.inspect_seed(seed_root, tid, engine_path=eng_path)
                        else:
                            self.log(f'seed adoption output: {res.stderr or res.stdout}\n')
                    except Exception as e:
                        self.log(f'seed adoption error: {e}\n')

            if _aborted():
                return False, self.t('msg.stopped')

            prefill_cands = list(
                build_seed_cache.prefill_candidates(
                    tid, out_d, game_name=resolved_game_name, work_dir=work_dir
                )
            )
            drive_reused_name = ''
            if ext_img_clean and os.path.isfile(ext_img_clean) and not os.path.islink(ext_img_clean):
                self._fast_refresh_external_img = ext_img_clean
                ext_p = Path(ext_img_clean)
                if ext_p not in prefill_cands:
                    prefill_cands.insert(0, ext_p)
                drive_reused_name = ext_p.name
            elif not mac_app and not prefill_cands and drive_folder_snap:
                exp_id = refresh_flow._find_expected_romfs_identity(
                    seed_root, tid, out_d, resolved_game_name, work_dir
                )
                drive_hit = refresh_flow.scan_drive_for_matching_img(drive_folder_snap, tid, exp_id)
                if _aborted():
                    return False, self.t('msg.stopped')
                if drive_hit:
                    self._fast_refresh_external_img = drive_hit
                    hit_p = Path(drive_hit)
                    prefill_cands.insert(0, hit_p)
                    drive_reused_name = hit_p.name

            if _aborted():
                return False, self.t('msg.stopped')

            if pu.IS_WIN:
                entry = ['-m', 'nspb_qt.win.driver']
                cwd = str(Path(__file__).resolve().parents[1])
            else:
                entry = [str(Path(eng_path, 'scripts', 'build_ipa_from_nsp.py'))]
                cwd = eng_path

            args = entry + [
                '--from-seed',
                '--title-id', tid,
                '--seed-cache-dir', str(seed_root),
                '--work-dir', work_dir,
                '--progress', 'lines',
            ]

            ipa_romfs_stage_dir: Path | None = None
            ipa_aoc_stage_dir: Path | None = None
            existing_app: str | None = None
            if mac_app:
                args += ['--platform', 'mac-app']
                cand_name = resolved_game_name or self._resolve_archive_game_name(work_dir, tid)
                if lib_app_path and Path(lib_app_path).is_dir():
                    existing_app = lib_app_path
                elif cand_name and (Path(out_d, f'{cand_name}.app')).is_dir():
                    existing_app = str(Path(out_d, f'{cand_name}.app'))
                elif (Path(out_d, f'{tid}.app')).is_dir():
                    existing_app = str(Path(out_d, f'{tid}.app'))

                self.mac_app_path = existing_app or str(Path(out_d, f'{cand_name or tid}.app'))
                args += ['-o', self.mac_app_path]

                romfs_sources = list(
                    build_seed_cache.find_romfs_candidates(
                        tid, out_d, game_name=resolved_game_name, work_dir=work_dir
                    )
                )
                if existing_app and Path(existing_app).is_dir() and Path(existing_app) not in romfs_sources:
                    romfs_sources.insert(0, Path(existing_app))
                if self._fast_refresh_external_img:
                    romfs_sources.insert(0, Path(self._fast_refresh_external_img))
                for r_src in romfs_sources:
                    if r_src.is_file() and r_src.suffix.lower() == '.img':
                        args += ['--romfs-from', str(r_src)]
                        break
                    elif r_src.is_dir() and r_src.suffix.lower() == '.app':
                        app_rfs = pbc._mac_app_romfs_image(r_src)
                        if app_rfs is not None:
                            args += ['--romfs-from', str(app_rfs)]
                            break
            elif use_shell_fw:
                sf_dir = Path(work_dir, 'shell-framework')
                if sf_dir.is_dir():
                    for old_fw in sf_dir.glob('DmGame*.framework'):
                        shutil.rmtree(old_fw, ignore_errors=True)
                args += ['--shell-framework', str(sf_dir)]
            else:
                self.ipa_path = lib.one_game_ipa_path(out_d, tid)
                if eff_separate_romfs:
                    args += ['--romfs', 'separate', '-o', self.ipa_path]
                else:
                    args += ['-o', self.ipa_path]
                    one_game_imgs = self._collect_one_game_romfs_images(
                        tid=tid,
                        out_d=out_d,
                        resolved_game_name=resolved_game_name,
                        work_dir=work_dir,
                        lib_game=lib_game,
                        primary_ipa_path=self.ipa_path,
                    )
                    if not one_game_imgs:
                        stage_dir = Path(work_dir, 'tmp', 'ipa-romfs')
                        stage_existed_before = stage_dir.exists()
                        ipa_cands = [
                            self.ipa_path,
                            lib_game.ipa_path if (lib_game is not None and lib_game.has_ipa) else '',
                            str(Path(out_d, f'{tid}.ipa')),
                        ]
                        extracted_img = self._extract_romfs_from_existing_ipa(
                            ipa_cands, stage_dir, log_fn=self.log, cancel_check=_aborted
                        )
                        if extracted_img is not None or (not stage_existed_before and stage_dir.exists()):
                            ipa_romfs_stage_dir = stage_dir
                        if _aborted():
                            if ipa_romfs_stage_dir is not None:
                                shutil.rmtree(ipa_romfs_stage_dir, ignore_errors=True)
                            return False, self.t('msg.stopped')
                        if extracted_img is not None:
                            one_game_imgs.append(extracted_img)
                    for r_img in one_game_imgs:
                        args += ['--romfs-from', str(r_img)]

            aoc_dir = self._collect_aoc_dir(
                tid=tid,
                out_d=out_d,
                resolved_game_name=resolved_game_name,
                work_dir=work_dir,
                lib_game=lib_game,
                existing_app=existing_app,
                primary_ipa_path=self.ipa_path,
            )
            if aoc_dir is None:
                aoc_stage_dir = Path(work_dir, 'tmp', 'ipa-aoc')
                aoc_stage_existed = aoc_stage_dir.exists()
                aoc_ipa_cands = [
                    self.ipa_path,
                    lib_game.ipa_path if (lib_game is not None and lib_game.has_ipa) else '',
                    str(Path(out_d, f'{tid}.ipa')),
                ]
                extracted_aoc = self._extract_aoc_from_existing_ipa(
                    aoc_ipa_cands, aoc_stage_dir, cancel_check=_aborted
                )
                if extracted_aoc is not None or (not aoc_stage_existed and aoc_stage_dir.exists()):
                    ipa_aoc_stage_dir = aoc_stage_dir
                if _aborted():
                    if ipa_romfs_stage_dir is not None:
                        shutil.rmtree(ipa_romfs_stage_dir, ignore_errors=True)
                    if ipa_aoc_stage_dir is not None:
                        shutil.rmtree(ipa_aoc_stage_dir, ignore_errors=True)
                    return False, self.t('msg.stopped')
                if extracted_aoc is not None:
                    aoc_dir = extracted_aoc

            if aoc_dir is None and bool(status.get('has_aoc')):
                if ipa_romfs_stage_dir is not None:
                    shutil.rmtree(ipa_romfs_stage_dir, ignore_errors=True)
                if ipa_aoc_stage_dir is not None:
                    shutil.rmtree(ipa_aoc_stage_dir, ignore_errors=True)
                err_msg = self.t('msg.fastRefreshMissingAoc')
                self.log(f'{err_msg}\n')
                return False, err_msg

            if aoc_dir is not None:
                args += ['--aoc-dir', str(aoc_dir)]

            try:
                seen_prefill: set[tuple[object, ...]] = set()
                for cand in prefill_cands:
                    c_str = str(cand)
                    c_key = build_seed_cache.file_identity_key(cand)
                    if c_key not in seen_prefill:
                        seen_prefill.add(c_key)
                        args += ['--prefill-msl', c_str]

                known_bid = cheats_mod.CheatFiles.read_build_id(
                    work_dir=work_dir,
                    ipa_path=lib_game.ipa_path if (lib_game is not None and lib_game.has_ipa) else None,
                    title_id=tid,
                    seed_root=seed_root,
                )
                cheat_args, _ = cheats_mod.CheatFiles.prepare_build_cheat_args(
                    title_id=tid,
                    work_dir=work_dir,
                    archive_dir=lib_game.archive_path if (lib_game is not None and lib_game.has_archive) else None,
                    build_id=known_bid,
                    auto_fetch=eff_auto_fetch,
                    supports_cheat_dir=eff_supports_cheat_dir,
                    supports_fetch_cheats=eff_supports_fetch_cheats,
                    explicit_cheat_dir=explicit_cheat_dir or None,
                    explicit_cheat_file=explicit_cheat_file or None,
                    is_ios=not mac_app,
                )
                if '--fetch-cheats' in cheat_args:
                    self.log(self.t('msg.fetchCheatsOn') + '\n')
                args += cheat_args

                if not mac_app:
                    try:
                        Path(work_dir).mkdir(parents=True, exist_ok=True)
                        env_file = Path(work_dir, '_env.txt')
                        env_file.write_text(
                            ios_env_file_text(self.lang),
                            encoding='utf-8',
                        )
                        args += ['--env-file', str(env_file)]
                    except OSError as e:
                        self.log(self.t('msg.bcEnvFailed', str(e)) + '\n')

                if drive_reused_name:
                    self.log(self.t('imgGuide.driveReused', drive_reused_name) + '\n')
                self.log(self.t('msg.running', py + ' ' + ' '.join(args)) + '\n')

                env = pu.child_env()
                if ipa_kind == 'oneGame' and not mac_app:
                    if eff_separate_romfs:
                        env.pop('DM_FULL_ROMFS', None)
                        env['DM_COPY_ROMFS'] = 'NO'
                    else:
                        env.pop('DM_COPY_ROMFS', None)
                        env['DM_FULL_ROMFS'] = '1'
                else:
                    env.pop('DM_FULL_ROMFS', None)
                    env.pop('DM_COPY_ROMFS', None)
                droot = pu.dotnet_root(dotnet_path) if dotnet_ok else None
                if droot:
                    env['DOTNET_ROOT'] = droot
                    env['DOTNET_ROOT_ARM64'] = droot
                if pu.IS_WIN:
                    try:
                        from .win import shim as wshim
                        env = wshim.build_env(env, python_exe=py)
                        cwd = str(wshim.clean_pkg_root(wshim.shim_dir()))
                        ok_shim, why = wshim.verify_shim(env)
                        if not ok_shim:
                            self.log(f'[shim] {why}\n')
                    except Exception as e:
                        self.log(f'[shim] could not prepare the Windows shim: {e}\n')
                    env['NSPB_REPO'] = eng_path

                if _aborted():
                    if ipa_romfs_stage_dir is not None:
                        shutil.rmtree(ipa_romfs_stage_dir, ignore_errors=True)
                    if ipa_aoc_stage_dir is not None:
                        shutil.rmtree(ipa_aoc_stage_dir, ignore_errors=True)
                    return False, self.t('msg.stopped')
            except BaseException:
                if ipa_romfs_stage_dir is not None:
                    shutil.rmtree(ipa_romfs_stage_dir, ignore_errors=True)
                if ipa_aoc_stage_dir is not None:
                    shutil.rmtree(ipa_aoc_stage_dir, ignore_errors=True)
                raise

            ok = False
            proc: subprocess.Popen | None = None
            spool_dir: str | None = None
            run_env = env
            try:
                if pu.IS_WIN:
                    spool_dir = tempfile.mkdtemp(prefix='nspb-spool-')
                    run_env = {**env, 'NSPB_SPOOL_DIR': spool_dir}
                proc = subprocess.Popen([py] + args, cwd=cwd,
                                        stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                        text=True, encoding='utf-8', errors='replace',
                                        bufsize=1, env=run_env,
                                        **pu.process_group_kwargs())
                self._proc = proc
                if _aborted():
                    pu.kill_process_tree(proc)
                assert proc.stdout is not None
                for line in proc.stdout:
                    self._on_line(line.rstrip('\n'))
                proc.wait()
                ok = proc.returncode == 0 and not _aborted()
            except OSError as e:
                self.log(f'{e}\n')
            finally:
                poll_fn = getattr(proc, 'poll', None)
                still_running = (poll_fn() is None) if callable(poll_fn) else False
                if proc is not None and (not ok or still_running):
                    pu.kill_process_tree(proc)
                if spool_dir:
                    shutil.rmtree(spool_dir, ignore_errors=True)
                if ipa_romfs_stage_dir is not None:
                    shutil.rmtree(ipa_romfs_stage_dir, ignore_errors=True)
                if ipa_aoc_stage_dir is not None:
                    shutil.rmtree(ipa_aoc_stage_dir, ignore_errors=True)
                close_out = getattr(getattr(proc, 'stdout', None), 'close', None)
                if callable(close_out):
                    try:
                        close_out()
                    except Exception:
                        pass
                self._proc = None

            if ok:
                for st in self.stages:
                    if st.state == 'running':
                        st.state = 'done'
                try:
                    self.stagesChanged.emit()
                except RuntimeError:
                    pass
                if mac_app:
                    ok = bool(self.mac_app_path) and Path(self.mac_app_path).exists()
                    note = self.t('target.macDone' if ok else 'target.missingApp')
                    if ok:
                        pbc.clean_work_dir(self.effective_work_dir, remove_extracted_romfs=True)
                        g_name = resolved_game_name or self._resolve_archive_game_name(self.effective_work_dir, tid)
                        self.library.upsert(lib.LibraryGame(
                            title_id=tid,
                            name=g_name,
                            app_path=self.mac_app_path,
                            output_dir=out_d,
                            last_built_at=time.time(),
                        ))
                        self.library.selected_id = tid
                        self.library.save()
                        self._emit_library_changed()
                elif ipa_kind == 'framework':
                    ok_pack, pack_note = self.pack_archive(tid, export_shell=False)
                    if not ok_pack:
                        return False, pack_note
                    return self._export_standalone_framework(tid, out_dir=out_d, fallback_name=resolved_game_name)
                elif ipa_kind != 'oneGame':
                    return self.pack_archive(tid, export_shell=use_shell_fw)
                else:
                    if not self.ipa_path:
                        self.ipa_path = str(Path(out_d, f'{tid}.ipa'))
                    note = self._finalize_one_game_output(tid, separate_romfs=eff_separate_romfs)
            else:
                if self.stages:
                    self.stages[-1].state = 'failed'
                    try:
                        self.stagesChanged.emit()
                    except RuntimeError:
                        pass
                if _aborted():
                    note = self.t('msg.stopped')
                else:
                    last = getattr(self, '_last_error', '')
                    note = self.t('msg.buildFailedReason', last) if last else self.t('msg.buildFailed')
                    known = bf.classify(self.log_tail, keys_readable=self._keys_readable())
                    if known.kind != bf.UNKNOWN:
                        self.failure = known
                        note = self.failure_what(known)
            return ok, note

        def work() -> None:
            try:
                ok, note = run_build()
            except Exception as e:
                self.log(f'{e}\n')
                if self.stages:
                    self.stages[-1].state = 'failed'
                    try:
                        self.stagesChanged.emit()
                    except RuntimeError:
                        pass
                ok, note = False, self.t('msg.buildFailedReason', str(e))
            finally:
                self.running = False
                self._is_fast_refresh = False
                self._fast_refresh_tid = ''
                self._fast_refresh_out_dir = ''
                self._fast_refresh_game_name = ''
                self._fast_refresh_external_img = ''
                self._defer_shell_export = False
                try:
                    self.runningChanged.emit(False)
                except RuntimeError:
                    pass
            try:
                self.finished.emit(ok, note)
            except RuntimeError:
                pass

        self._thread = threading.Thread(target=work, daemon=True)
        self._thread.start()
        return True

    def can_fast_bake_cheats(self, title_id: str, *, work_dir: str | None = None, out_dir: str | None = None) -> tuple[bool, str]:
        """Check whether a game can run a ~10s `--from-seed` cheat bake right now."""
        if self.running:
            return False, self.t('cheats.fastBakeBusy')
        from . import build_seed_cache
        if not build_seed_cache.supports_build_seed(self.engine_path) or not self.supports_cheat_dir():
            return False, self.t('cheats.fastBakeToolsOld')
        tid = (title_id or '').strip().upper()
        if not tid:
            return False, self.t('cheats.fastBakeNoSeed')
        info = self.fast_refresh_status(tid, out_dir=out_dir)
        if info.get('can_refresh') and info.get('valid'):
            return True, ''
        eff_work_dir = work_dir or info.get('work_dir') or ''
        if eff_work_dir and os.path.isdir(eff_work_dir) and info.get('needs_adopt'):
            return True, ''
        return False, self.t('cheats.fastBakeNoSeed')

    def start_fast_bake_cheats(
        self,
        title_id: str,
        *,
        cheat_dir: str | None = None,
        cheat_file: str | None = None,
        work_dir: str | None = None,
        out_dir: str | None = None,
        game_name: str = '',
        separate_romfs: bool | None = None,
    ) -> tuple[bool, str]:
        """Launch a ~10s fast refresh focused on baking the user's selected iOS cheats."""
        tid = (title_id or '').strip().upper()
        resolved_out_dir = out_dir
        if not (resolved_out_dir or '').strip() and work_dir and tid and Path(work_dir).name.upper() == f'{tid}_BUILD':
            resolved_out_dir = str(Path(work_dir).parent)
        ok, why = self.can_fast_bake_cheats(title_id, work_dir=work_dir, out_dir=resolved_out_dir)
        if not ok:
            return False, why
        if self.running:
            return False, self.t('cheats.fastBakeBusy')
        self._last_error = ''
        early_errors: list[str] = []

        def _capture_early(succeeded: bool, note: str) -> None:
            if not succeeded and note:
                early_errors.append(note)

        self.finished.connect(_capture_early)
        try:
            started = self.start_fast_refresh(
                title_id,
                out_dir=resolved_out_dir,
                game_name=game_name,
                target='ios',
                auto_fetch_cheats=False,
                cheat_dir=cheat_dir,
                cheat_file=cheat_file,
                separate_romfs=separate_romfs,
            )
        finally:
            try:
                self.finished.disconnect(_capture_early)
            except Exception:
                pass
        if started is False or (not self.running and early_errors):
            return False, (early_errors[-1] if early_errors else (self._last_error or self.t('queue.cannotStart')))
        return True, ''

    def start_build(self, *, title_id: str | None = None) -> None:
        if self.running or (title_id is not None and title_id not in self.selectable_titles):
            return
        self._build_cancelled = False
        self._fast_refresh_gen = getattr(self, '_fast_refresh_gen', 0) + 1
        queued_ext_img = (getattr(self, '_queued_external_img_path', '') or '').strip()
        self._queued_external_img_path = ''
        queued_fetch = self._queued_auto_fetch_cheats
        queued_cdir = self._queued_cheat_dir
        queued_cfile = self._queued_cheat_file
        queued_sep_romfs = self._queued_separate_romfs
        self._queued_auto_fetch_cheats = None
        self._queued_cheat_dir = ''
        self._queued_cheat_file = ''
        self._queued_separate_romfs = None
        self._fast_refresh_external_img = ''
        self.needs_replace_old_img_reminder = False
        self.updated_img_path = ''
        self._last_error = ''
        self.failure = None
        if self.is_s2arm_selected:
            if not self.s2arm_path:
                self.finished.emit(False, self.t('upstream.s2armMissing'))
                return
            if not s2arm_builder.is_usable_tree(self.s2arm_path):
                self.finished.emit(False, self.t('upstream.s2armInvalid', self.s2arm_path))
                return
        elif not self.repo_ok:
            self.finished.emit(False, self.t('msg.repoInvalidEmpty'))
            return
        if self.game_folder is None and not self.base_path:
            return
        block = self.prebuild_block_reason()
        if block:
            self.finished.emit(False, block)
            return
        if not self.is_s2arm_selected and engine.needs_sync_before_build(self.repo_path):
            # engine/ is the only engine and is stale or missing: make it, then build (a failed sync names its fix in the log)
            def _on_synced(ok: bool) -> None:
                if ok and queued_ext_img:
                    self._queued_external_img_path = queued_ext_img
                if ok:
                    self._queued_auto_fetch_cheats = queued_fetch
                    self._queued_cheat_dir = queued_cdir
                    self._queued_cheat_file = queued_cfile
                    self._queued_separate_romfs = queued_sep_romfs
                QMetaObject.invokeMethod(
                    self, '_build_after_sync', Qt.QueuedConnection, Q_ARG(bool, ok), Q_ARG(str, title_id or '')
                )

            self.sync_engine(_on_synced)
            return
        py = self.python_path or ('python' if pu.IS_WIN else '/usr/bin/python3')
        folder = self.game_folder
        if folder is not None:
            why = self.game_folder_engine_problem(folder)
            if why:
                self.finished.emit(False, why)
                return
        base_dir = folder.folder if folder is not None else str(Path(self.base_path).parent)
        # a game folder or a NUP goes to the script as it is: nothing is staged and no file is a package
        all_files = [] if folder is not None else [f for f in ([self.base_path, self.update_path] + list(self.dlc_paths)) if f]
        dirs = {str(Path(f).parent) for f in all_files}
        picked = {Path(f).name for f in all_files}
        unpicked: list[str] = []
        if folder is None:
            try:
                unpicked = sorted(
                    n for n in os.listdir(base_dir)
                    if not n.startswith('._')
                    and Path(n).suffix.lower() in inputs.GAME_SUFFIXES
                    and n not in picked
                    and Path(base_dir, n).is_file()
                )
            except OSError:
                unpicked = []
        staged = list(all_files)
        if folder is None:
            base_tid = int(title_id, 16) if title_id else (
                inputs.title_id(Path(self.base_path).name)
                or inputs.package_title_id(self.base_path, self.keys_path)
            )
            if base_tid is not None:
                app = base_tid & ~0xFFF
                upd_candidates: list[str] = []
                for f in unpicked:
                    ftid = inputs.title_id(f) or inputs.package_title_id(Path(base_dir, f), self.keys_path)
                    if ftid is None or inputs.owner(ftid) != app:
                        continue
                    low = ftid & 0xFFF
                    if low == 0:
                        continue
                    if low == 0x800:
                        if not self.update_path:
                            upd_candidates.append(f)
                        continue
                    if ftid <= app:
                        continue
                    staged.append(str(Path(base_dir, f)))
                if upd_candidates:
                    best_upd = max(upd_candidates, key=lambda n: (inputs.update_version(n), n))
                    staged.append(str(Path(base_dir, best_upd)))

        self._last_build_inputs = self._package_inputs()
        tid_hex = title_id or self.build_key
        work_dir = str(Path(self.out_dir or base_dir, f'{tid_hex}_build'))

        input_dir = folder.script_input if folder is not None else base_dir
        if folder is None and (
            len(dirs) > 1
            or bool(unpicked)
            or any(input_staging.needs_lowercase_name(f) for f in staged if f)
        ):
            # (a .NSP or .Xci file goes through it too, under a lowercase extension: the script's glob misses it, #554)
            # files from different folders or a shared ROMs folder: a stable folder of links per game, so the script sees
            # one game and its fingerprints match on the next build (#58, #132)
            staging = input_staging.folder(work_dir)
            if input_staging.sync(staged, staging, hard_links=True) == 0:
                self.finished.emit(False, self.t('msg.stagingFailed'))
                return
            input_dir = staging
            if unpicked:
                self.log(self.t('msg.stagedFromSharedFolder', Path(self.base_path).name) + '\n')

        if self.is_s2arm_selected:
            Path(work_dir).mkdir(parents=True, exist_ok=True)
            events_file = str(Path(work_dir, 's2a-events.jsonl'))
            is_unencrypted = (
                folder is not None
                or Path(input_dir).suffix.lower() == '.nup'
                or Path(self.base_path).suffix.lower() == '.nup'
            )
            resolved_dir, _used_staging = s2arm_builder.resolve_source_input(
                input_dir,
                work_dir=work_dir,
                hard_links=True,
            )
            if not resolved_dir:
                self.finished.emit(False, self.t('msg.stagingFailed'))
                return
            input_dir = resolved_dir
            self._build_cancelled = False
            self.running = True
            self.runningChanged.emit(True)
            with self._ensure_pso_lock():
                self.stages = []
            self.log_tail = ''
            self.stagesChanged.emit()

            s2arm_tree = self.s2arm_path
            keys_path = self.keys_path
            target = self.target

            def run_s2arm() -> tuple[bool, str]:
                from . import s2arm_bootstrap

                def _cancelled() -> bool:
                    return bool(getattr(self, '_build_cancelled', False))

                def _log_line(line: str) -> None:
                    self._on_line(line)

                env = s2arm_bootstrap.env_with_git_proxy_safety(pu.child_env())

                # 1. Single-commit local git repo for extracted ZIP snapshots
                s2arm_bootstrap.ensure_git_repo(s2arm_tree)
                if _cancelled():
                    return False, self.t('msg.stopped')

                # 2. Dedicated `<s2arm>/.venv` matching exact requirements*.txt pins + cmake/ninja/(meson)
                venv_ok, _venv_skipped, s2a_py, venv_log = s2arm_bootstrap.ensure_s2arm_venv(
                    s2arm_tree,
                    py,
                    env=env,
                    on_line=_log_line,
                )
                if _cancelled():
                    return False, self.t('msg.stopped')
                if not venv_ok:
                    if venv_log and not self.log_tail:
                        self.log(venv_log + '\n')
                    missing = s2arm_builder.missing_python_packages(s2a_py, tree=s2arm_tree)
                    missing_tools = s2arm_bootstrap.missing_venv_build_tools(s2a_py)
                    detail = ', '.join(missing + missing_tools) or ', '.join(s2arm_bootstrap.FALLBACK_PYTHON_SPECS)
                    return False, self.t('dep.python.s2armMissing', detail)

                # 3. Official .NET 10 SDK (skips Homebrew dotnet on POSIX, auto-installs if missing)
                dn_path, dn_ok, dn_err = s2arm_bootstrap.ensure_dotnet_for_s2arm(
                    s2arm_tree,
                    env=env,
                    on_line=_log_line,
                )
                if _cancelled():
                    return False, self.t('msg.stopped')
                if not dn_ok:
                    req_ver, _ = s2arm_builder.sdk_requirement(s2arm_tree)
                    if dn_err:
                        self.log(dn_err + '\n')
                    return False, self.t('dep.dotnet.s2armMissing', req_ver)

                extra_path_bins: list[str] = [str(Path(s2a_py).parent)]
                if dn_path and Path(dn_path).is_file():
                    dn_dir = str(Path(dn_path).parent)
                    extra_path_bins.append(dn_dir)
                    env['DOTNET_ROOT'] = dn_dir
                    if not pu.IS_WIN:
                        env['DOTNET_ROOT_ARM64'] = dn_dir

                def _prepend_path(dirs: list[str]) -> None:
                    existing = [d for d in env.get('PATH', '').split(os.pathsep) if d]
                    merged: list[str] = []
                    seen: set[str] = set()
                    for d in dirs + existing:
                        if d and d not in seen:
                            seen.add(d)
                            merged.append(d)
                    env['PATH'] = os.pathsep.join(merged)

                _prepend_path(extra_path_bins)

                # 4. Prepare `<s2arm>/build/rewriter-deps` and export `S2A_REWRITER_DEPS`
                deps_ok, _deps_skipped, deps_dir, deps_log = s2arm_bootstrap.ensure_rewriter_deps(
                    s2arm_tree,
                    s2a_py,
                    env=env,
                    on_line=_log_line,
                )
                if _cancelled():
                    return False, self.t('msg.stopped')
                if not deps_ok:
                    if deps_log:
                        self.log(deps_log + '\n')
                    return False, self.t('msg.buildFailedReason', 'S2Arm rewriter-deps')
                if deps_dir:
                    env['S2A_REWRITER_DEPS'] = deps_dir

                bash_exe = '/bin/bash'
                if pu.IS_WIN:
                    # 5W. Windows: S2A_ENGINE, Git Bash (S2A_BASH + PATH), and 7 open shared fonts (S2A_FONTS)
                    env['S2A_ENGINE'] = s2arm_tree
                    git_bash = s2arm_bootstrap.find_git_bash_windows()
                    if git_bash:
                        env['S2A_BASH'] = git_bash
                        _prepend_path([str(Path(git_bash).parent)])
                    if not str(env.get('S2A_FONTS') or '').strip():
                        fonts_dir = lib.default_state_dir() / 's2arm-openfonts'
                        f_ok, _f_skip, resolved_fonts, f_log = s2arm_bootstrap.ensure_open_fonts_windows(
                            s2arm_tree,
                            s2a_py,
                            fonts_dir,
                            env=env,
                            on_line=_log_line,
                        )
                        if _cancelled():
                            return False, self.t('msg.stopped')
                        if not f_ok:
                            if f_log:
                                self.log(f_log + '\n')
                            return False, self.t('msg.buildFailedReason', 'S2Arm open fonts')
                        if resolved_fonts:
                            env['S2A_FONTS'] = resolved_fonts
                else:
                    # 5P. POSIX: modern Bash >= 4 (+ shim) and macOS SPIRV / pinned zstd 1.5.7 tools
                    modern_bash = s2arm_bootstrap.ensure_modern_bash(env=env, on_line=_log_line)
                    if _cancelled():
                        return False, self.t('msg.stopped')
                    if not modern_bash:
                        return False, self.t('msg.buildFailedReason', 'Bash 5')
                    bash_exe = modern_bash
                    env['SHELL'] = modern_bash
                    shim_dir = s2arm_bootstrap.link_bash_shim(modern_bash, s2arm_tree)
                    if shim_dir:
                        _prepend_path([shim_dir])
                    rt_ok, _rt_skip, rt_bin, zstd_lib, rt_log = s2arm_bootstrap.ensure_runtime_tools(
                        s2arm_tree,
                        s2a_py,
                        env=env,
                        on_line=_log_line,
                    )
                    if _cancelled():
                        return False, self.t('msg.stopped')
                    if not rt_ok:
                        if rt_log:
                            self.log(rt_log + '\n')
                        return False, self.t('msg.buildFailedReason', 'SPIRV / zstd tools')
                    if rt_bin:
                        _prepend_path(([shim_dir] if shim_dir else []) + [rt_bin])
                    if zstd_lib:
                        env['S2A_ZSTD_LIB'] = zstd_lib

                cmd_argv, cwd, extra_env = s2arm_builder.build_command(
                    s2arm_tree,
                    python_exe=s2a_py,
                    source_input=input_dir,
                    keys_path=keys_path,
                    is_unencrypted=is_unencrypted,
                    work_dir=work_dir,
                    target=target,
                    title_id=tid_hex,
                    events_file=events_file,
                    bash_exe=bash_exe,
                )
                env.update(extra_env)
                env = s2arm_builder.apply_concurrency_defaults(env)
                self.log(self.t('msg.running', ' '.join(cmd_argv)) + '\n')

                ok = False
                rc = -1
                proc: subprocess.Popen | None = None
                try:
                    proc = subprocess.Popen(
                        cmd_argv,
                        cwd=cwd,
                        stdout=subprocess.PIPE,
                        stderr=subprocess.STDOUT,
                        text=True,
                        encoding='utf-8',
                        errors='replace',
                        bufsize=1,
                        env=env,
                        **pu.process_group_kwargs(),
                    )
                    self._proc = proc
                    if _cancelled():
                        pu.kill_process_tree(proc)
                    assert proc.stdout is not None
                    for line in proc.stdout:
                        self._on_line(line.rstrip('\n'))
                    rc = proc.wait()
                    ok = rc == 0 and not _cancelled()
                except OSError as e:
                    self.log(f'{e}\n')
                finally:
                    poll_fn = getattr(proc, 'poll', None)
                    still_running = (poll_fn() is None) if callable(poll_fn) else False
                    if proc is not None and (not ok or still_running):
                        pu.kill_process_tree(proc)
                    self._proc = None
                self._flush_lines()
                events_text = ''
                if Path(events_file).is_file():
                    try:
                        events_text = Path(events_file).read_text(encoding='utf-8', errors='replace')
                    except OSError:
                        pass
                summary = s2arm_builder.parse_events(events_text) if events_text else None
                if ok:
                    for st in self.stages:
                        if st.state == 'running':
                            st.state = 'done'
                    self.stagesChanged.emit()
                    ipa = summary.get('ipa') if summary else None
                    root = summary.get('root') if summary else None
                    if ipa and Path(ipa).exists():
                        self.ipa_path = ipa
                        note = self.t('msg.ipaAt', ipa)
                    elif root and Path(root).exists():
                        note = self.t('upstream.s2armMacDone', root)
                    else:
                        note = self.t('upstream.s2armDone')
                else:
                    if self.stages:
                        self.stages[-1].state = 'failed'
                        self.stagesChanged.emit()
                    err = s2arm_builder.last_error(self.log_tail, events_text=events_text)
                    note = self.t('msg.buildFailedReason', err) if err else self.t('msg.buildFailed', rc)
                return ok, note

            def work_s2arm() -> None:
                try:
                    ok, note = run_s2arm()
                except Exception as e:
                    self.log(f'{e}\n')
                    if self.stages:
                        self.stages[-1].state = 'failed'
                        self.stagesChanged.emit()
                    ok, note = False, self.t('msg.buildFailedReason', str(e))
                finally:
                    self.running = False
                    try:
                        self.runningChanged.emit(False)
                    except RuntimeError:
                        pass
                try:
                    self.finished.emit(ok, note)
                except RuntimeError:
                    pass

            self._thread = threading.Thread(target=work_s2arm, daemon=True)
            self._thread.start()
            return

        needs_nsz = any(Path(f).suffix.lower() in ('.nsz', '.xcz')
                        for f in staged if f)

        # On Windows the upstream script is started through the driver, which loads it as a
        # module and replaces the steps that assume a Mac (see nspb_qt/win/driver.py). The
        # options are identical, so the command line stays comparable between the platforms.
        if pu.IS_WIN:
            entry = ['-m', 'nspb_qt.win.driver']
            cwd = str(Path(__file__).resolve().parents[1])
        else:
            entry = [str(Path(self.engine_path, 'scripts', 'build_ipa_from_nsp.py'))]
            cwd = self.engine_path
        # a game folder's files are not encrypted: no -k, the keys are not asked for
        args = entry + [input_dir] + ([] if folder is not None else ['-k', self.keys_path]) + ['--progress', 'lines']
        if title_id:
            args += ['--title-id', title_id]
        has_work_dir = self.supports_work_dir()
        if has_work_dir:
            args += ['--work-dir', work_dir]
        else:
            self.log(self.t('msg.noWorkDir') + '\n')
        has_valid_queued_ext = bool(
            queued_ext_img and os.path.isfile(queued_ext_img) and not os.path.islink(queued_ext_img)
        )
        if has_valid_queued_ext:
            self._fast_refresh_external_img = queued_ext_img
        if folder is None and self.supports_romfs_from():
            romfs_imgs = list(pbc.reusable_romfs_images(self.out_dir or base_dir, tid_hex))
            if has_valid_queued_ext and queued_ext_img not in romfs_imgs:
                romfs_imgs.insert(0, queued_ext_img)
            for img in romfs_imgs:
                args += ['--romfs-from', img]
        # A Mac app is a different output, not a different pipeline: --platform mac-app runs the
        # same steps and then packs dm/mac/pack_app.py's result. Its -o names the .app, and the
        # RomFS is inside it, so the archive step is skipped below.
        self.ipa_path = self.archive_path = self.mac_app_path = ''
        mac_app = self.target == 'mac-app'
        self.effective_work_dir = work_dir if has_work_dir else str(Path(base_dir if folder is not None else input_dir, f'{tid_hex}_build'))
        use_shell_fw = not mac_app and self.ipa_kind in ('shared', 'framework') and self.supports_shell_framework()
        eff_separate_romfs = bool(
            not mac_app
            and self.ipa_kind == 'oneGame'
            and (self.separate_romfs if queued_sep_romfs is None else queued_sep_romfs)
            and self.supports_romfs_mode()
        )
        if mac_app:
            args += ['--platform', 'mac-app']
            self.mac_app_path = str(Path(self.out_dir or base_dir, f'{tid_hex}.app'))
            args += ['-o', self.mac_app_path]
        elif use_shell_fw:
            if self.ipa_kind == 'shared':
                from .win import shell_export as se
                tpl = se.find_shell_template(
                    self.engine_path,
                    root=self.shell_cache_path,
                    log=self.log,
                    allow_build=False,
                )
                if tpl is None or not (tpl / se.SCHEME).is_file():
                    self._fast_refresh_external_img = ''
                    self.finished.emit(False, self.t('shell.exportFailed', f'missing {se.APP_NAME} template'))
                    return
            sf_dir = Path(self.effective_work_dir, 'shell-framework')
            if sf_dir.is_dir():
                for old_fw in sf_dir.glob('DmGame*.framework'):
                    shutil.rmtree(old_fw, ignore_errors=True)
            args += ['--shell-framework', str(sf_dir)]
        elif self.out_dir or title_id:
            self.ipa_path = lib.one_game_ipa_path(self.out_dir or base_dir, tid_hex)
            if eff_separate_romfs:
                args += ['--romfs', 'separate']
            args += ['-o', self.ipa_path]
        elif eff_separate_romfs:
            args += ['--romfs', 'separate']
        if not mac_app:
            try:
                Path(self.effective_work_dir).mkdir(parents=True, exist_ok=True)
                env_file = Path(self.effective_work_dir, '_env.txt')
                env_file.write_text(
                    ios_env_file_text(self.lang),
                    encoding='utf-8',
                )
                args += ['--env-file', str(env_file)]
            except OSError as e:
                self.log(self.t('msg.bcEnvFailed', str(e)) + '\n')

        from . import cheats as cheats_mod
        eff_auto_fetch = self.auto_fetch_cheats if queued_fetch is None else bool(queued_fetch)
        known_bid = cheats_mod.CheatFiles.read_build_id(
            work_dir=self.effective_work_dir,
            ipa_path=self.ipa_path or None,
            title_id=tid_hex,
        )
        cheat_args, _ = cheats_mod.CheatFiles.prepare_build_cheat_args(
            title_id=tid_hex,
            work_dir=self.effective_work_dir,
            build_id=known_bid,
            auto_fetch=eff_auto_fetch,
            supports_cheat_dir=self.supports_cheat_dir(),
            supports_fetch_cheats=self.supports_fetch_cheats(),
            explicit_cheat_dir=queued_cdir or None,
            explicit_cheat_file=queued_cfile or None,
            is_ios=not mac_app,
        )
        if '--fetch-cheats' in cheat_args:
            self.log(self.t('msg.fetchCheatsOn') + '\n')
        args += cheat_args
        flag = self.override.take()   # for this build only: the next one asks again
        args = bf.arguments(args, flag)

        input_game = None
        if self.base_path:
            input_game = self.library.remember_inputs(
                base_path=self.base_path,
                update_path=self.update_path,
                dlc_paths=self.dlc_paths,
                keys_path=self.keys_path,
                output_dir=self.out_dir,
                repo_path=self.engine_path,
                title_id=title_id,
            )
            self._emit_library_changed()

        self._build_cancelled = False
        self.running = True
        self.runningChanged.emit(True)
        self._stop_pso_poll()
        with self._ensure_pso_lock():
            self.stages = []
        self.log_tail = ''
        self._last_error = ''
        self.failure = None
        self.override.cancel()
        self.stagesChanged.emit()
        if flag:
            self.log(self.t('fail.override.note', flag) + '\n')
        if has_valid_queued_ext:
            self.log(self.t('imgGuide.driveReused', os.path.basename(queued_ext_img)) + '\n')

        def run_build() -> tuple[bool, str]:
            engine.ensure_bundled_engine_pruned(self.engine_path or None)
            active_py = py
            build_cwd = cwd
            if needs_nsz:
                def _nsz_log(text: str) -> None:
                    self.log(text)
                    self.log_tail = (self.log_tail + text)[-12000:]
                    stripped = text.strip()
                    if stripped:
                        self._last_error = stripped[:200]

                nsz_res = nsz_setup.ensure_nsz_for_build(
                    py=active_py,
                    log=_nsz_log,
                    make_venv=lambda base: self._make_venv(base),
                    bundled_wheels=getattr(self, 'bundled_wheels', Model.bundled_wheels),
                    installing_notice=self.t('msg.installingNsz'),
                    is_cancelled=lambda: bool(getattr(self, '_build_cancelled', False)),
                    on_proc=lambda proc: setattr(self, '_proc', proc),
                    popen_cls=subprocess.Popen,
                )
                if nsz_res.cancelled or getattr(self, '_build_cancelled', False):
                    return False, self.t('msg.stopped')
                if not nsz_res.ok:
                    msg_key, msg_args = nsz_setup.failure_message_spec(nsz_res, active_py)
                    return False, self.t(msg_key, *msg_args)
                if nsz_res.python_path:
                    active_py = nsz_res.python_path
                if nsz_res.switched_venv:
                    self.python_path = active_py
                    self.python_ok = True

            self.log(self.t('msg.running', active_py + ' ' + ' '.join(args)) + '\n')

            env = pu.child_env()
            if self.ipa_kind == 'oneGame' and not mac_app:
                if eff_separate_romfs:
                    env.pop('DM_FULL_ROMFS', None)
                    env['DM_COPY_ROMFS'] = 'NO'
                else:
                    env.pop('DM_COPY_ROMFS', None)
                    env['DM_FULL_ROMFS'] = '1'
            else:
                env.pop('DM_FULL_ROMFS', None)
                env.pop('DM_COPY_ROMFS', None)
            droot = pu.dotnet_root(self.dotnet_path) if self.dotnet_ok else None
            if droot:
                env['DOTNET_ROOT'] = droot
                env['DOTNET_ROOT_ARM64'] = droot
            if pu.IS_WIN:
                # The shim folder goes first on PATH/PYTHONPATH so the tools the pipeline spawns by
                # name (xcrun, xcodebuild, which, dmsh_xlate, python3) resolve to the Windows
                # stand-ins, and the child interpreters load sitecustomize. Failing here stops the
                # build before it wastes time instead of twenty minutes in.
                try:
                    from .win import shim as wshim
                    env = wshim.build_env(env, python_exe=active_py)
                    build_cwd = str(wshim.clean_pkg_root(wshim.shim_dir()))
                    ok_shim, why = wshim.verify_shim(env)
                    if not ok_shim:
                        self.log(f'[shim] {why}\n')
                except Exception as e:      # a broken shim must be visible, not fatal
                    self.log(f'[shim] could not prepare the Windows shim: {e}\n')
                env['NSPB_REPO'] = self.engine_path

            ok = False
            proc: subprocess.Popen | None = None
            spool_dir: str | None = None
            run_env = env
            try:
                if pu.IS_WIN:
                    from .win import big_result as wbig
                    spool_dir = wbig.create_spool_dir(env=env)
                    run_env = {**env, 'NSPB_SPOOL_DIR': spool_dir}
                proc = subprocess.Popen([active_py] + args, cwd=build_cwd,
                                        stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                        text=True, encoding='utf-8', errors='replace',
                                        bufsize=1, env=run_env,
                                        **pu.process_group_kwargs())
                self._proc = proc
                if getattr(self, '_build_cancelled', False):
                    pu.kill_process_tree(proc)
                assert proc.stdout is not None
                for line in proc.stdout:
                    self._on_line(line.rstrip('\n'))
                proc.wait()
                ok = proc.returncode == 0 and not getattr(self, '_build_cancelled', False)
            except OSError as e:
                self.log(f'{e}\n')
            finally:
                poll_fn = getattr(proc, 'poll', None)
                still_running = (poll_fn() is None) if callable(poll_fn) else False
                if proc is not None and (not ok or still_running):
                    pu.kill_process_tree(proc)
                if spool_dir:
                    ag.safe_rmtree(spool_dir, ignore_errors=True)
                close_out = getattr(getattr(proc, 'stdout', None), 'close', None)
                if callable(close_out):
                    try:
                        close_out()
                    except OSError:
                        pass
                self._stop_pso_poll()
                self._proc = None
            self._flush_lines()
            if ok and mac_app:
                ok = bool(self.mac_app_path) and Path(self.mac_app_path).exists()
                note = self.t('target.macDone' if ok else 'target.missingApp')
                if ok:
                    pbc.clean_work_dir(self.effective_work_dir, remove_extracted_romfs=True)
                    if input_game:
                        input_game.app_path = self.mac_app_path
                        self.library.upsert(input_game)
                        self._emit_library_changed()
            elif ok:
                for st in self.stages:
                    if st.state == 'running':
                        st.state = 'done'
                self.stagesChanged.emit()
                if self.ipa_kind == 'oneGame' and not self.ipa_path:
                    self.ipa_path = self._resolve_one_game_ipa_path(base_dir, input_dir, tid_hex)
                if self.ipa_kind == 'framework':
                    ok_pack, pack_note = self.pack_archive(title_id, export_shell=False)
                    if not ok_pack:
                        return False, pack_note
                    return self._export_standalone_framework(title_id)
                if self.ipa_kind != 'oneGame':
                    return self.pack_archive(title_id, export_shell=use_shell_fw)
                if not self.ipa_path:
                    self.ipa_path = str(Path(base_dir, f'{tid_hex}.ipa'))
                note = self._finalize_one_game_output(title_id, separate_romfs=eff_separate_romfs)
            else:
                if self.stages:
                    self.stages[-1].state = 'failed'
                    self.stagesChanged.emit()
                # The last real line says more than the exit code: "Build failed (exit code 1)"
                # on its own sent a reporter looking for a log that was not on screen (#52)
                last = getattr(self, '_last_error', '')
                note = self.t('msg.buildFailedReason', last) if last else self.t('msg.buildFailed')
                known = bf.classify(self.log_tail, keys_readable=self._keys_readable())
                if known.kind != bf.UNKNOWN:   # a known early stop: the window explains it and offers the next step
                    self.failure = known
                    note = self.failure_what(known)
            return ok, note

        def work() -> None:
            try:
                ok, note = run_build()
            except Exception as e:
                self.log(f'{e}\n')
                if self.stages:
                    self.stages[-1].state = 'failed'
                    self.stagesChanged.emit()
                ok, note = False, self.t('msg.buildFailedReason', str(e))
            finally:
                self.running = False
                self._defer_shell_export = False
                self._fast_refresh_external_img = ''
                self._queued_external_img_path = ''
                self.runningChanged.emit(False)
            self.finished.emit(ok, note)

        self._thread = threading.Thread(target=work, daemon=True)
        self._thread.start()

    def failure_what(self, f: 'bf.Failure') -> str:
        """The first sentence of a failure's hint (it names the game of a 32-bit program when the message does)."""
        if f.kind == bf.A32_PROGRAM and f.game:
            return self.t('fail.a32Program.whatNamed', f.game)
        if f.kind == bf.DISK_FULL and f.detail:
            return self.t('fail.diskFull.whatNeeds', f.detail)
        if f.kind == bf.PSO_DISK_FULL and f.detail:
            return self.t('fail.psoDiskFull.whatNeeds', f.detail)
        if f.kind == bf.APP_ID_LIMIT and f.detail:
            return self.t('fail.appIDLimit.whatUntil', f.detail)
        if f.kind == bf.WIN_PREREQ and f.detail:
            return self.t('fail.winPrereq.whatNamed', f.detail)
        if f.kind == bf.NO_IOS_SHADERS and f.detail:
            return self.t('fail.noIOSShaders.whatDetail', f.detail)
        return self.t(f.what_key)

    def _keys_readable(self) -> bool | None:
        """Whether the chosen keys file can be opened: None when none is chosen."""
        if not self.keys_path:
            return None
        try:
            with open(self.keys_path, 'rb'):
                return True
        except OSError:
            return False

    def failure_folder(self, f: 'bf.Failure') -> str:
        """The folder "Show folder" opens: the one with the game files, else the one the message names. For a full disk the
        build folder (`<title ID>_build`) when it is there, since that is where the space went."""
        game_dir = str(Path(self.base_path).parent) if self.base_path else ''
        folder = game_dir or (f.detail if f.kind == bf.NO_TITLE_ID else '') or ''
        if f.kind == bf.DISK_FULL and game_dir:
            try:
                built = sorted(p.name for p in Path(game_dir).iterdir() if p.name.endswith('_build') and p.is_dir())
            except OSError:
                built = []
            if built:
                folder = str(Path(game_dir, built[0]))
        return folder

    def fix_failure(self, f: 'bf.Failure') -> None:
        """The failure card's fix buttons run the dependency rows' own fixes (install_dep, as Settings does)."""
        if f.kind == bf.TRANSLATOR:
            row = next((d for d in self.deps if d.id == 'dotnet'), None)
            if row:
                self.install_dep(row)
        elif f.kind == bf.ZBIC:
            # the python row's own fix (a venv with the packages, zbic among them): the row may read OK, so the command is built here
            self.install_dep(Dep('python', 'dep.python', 'dep.python.hint', DepState.MISSING,
                                 install=[self.python_path, '-m', 'pip', 'install', 'zbic']))
        elif f.kind == bf.IOS_SDK and not pu.IS_WIN:
            self.install_dep(Dep('xcode', 'dep.xcode', 'dep.xcode.hint', DepState.MISSING,
                                 install=['/usr/bin/xcodebuild', '-downloadPlatform', 'iOS']))

    def cancel_build(self) -> None:
        self._build_cancelled = True
        self._stop_pso_poll()
        proc = self._proc
        if proc is not None:
            pu.kill_process_tree(proc)

    @staticmethod
    def _resolve_one_game_ipa_path(base_dir: str, input_dir: str, tid_hex: str) -> str:
        cand = lib.one_game_ipa_path(base_dir, tid_hex)
        staged = bool(
            input_dir and base_dir
            and os.path.abspath(input_dir) != os.path.abspath(base_dir)
        )
        if not staged and os.path.isfile(cand):
            return cand
        search_dirs = (input_dir, base_dir) if staged else (base_dir,)
        for search_dir in search_dirs:
            if not search_dir or not os.path.isdir(search_dir):
                continue
            try:
                ipas = sorted(
                    (p for p in Path(search_dir).glob('*.ipa') if p.is_file()),
                    key=lambda p: p.stat().st_mtime_ns,
                    reverse=True,
                )
            except OSError:
                ipas = []
            matched = next(
                (str(p) for p in ipas if lib.reveal_ipa_path(
                    ipa_kind='oneGame', shell_cache='', out_dir='', build_key='', last_ipa=str(p)
                )),
                '',
            )
            if matched:
                if os.path.abspath(search_dir) != os.path.abspath(base_dir):
                    dest_ipa = os.path.join(base_dir, os.path.basename(matched))
                    try:
                        os.replace(matched, dest_ipa)
                        matched = dest_ipa
                    except OSError:
                        pass
                return matched
        return cand

    # ---- the script's own progress lines

    def _ensure_pso_lock(self) -> threading.RLock:
        lock = getattr(self, '_pso_lock', None)
        if lock is None:
            lock = threading.RLock()
            self._pso_lock = lock
        return lock

    def _is_pso_stage_text(self, text: str) -> bool:
        low = text.lower()
        return 'pipeline archive' in low or 'game framework' in low or self.t('stage.pipeline_archive').lower() in low

    def _start_pso_poll(self) -> None:
        lock = self._ensure_pso_lock()
        with lock:
            self._stop_pso_poll()
            self._pso_native_progress = False
            gen = self._pso_poll_gen
            stop_ev = threading.Event()
            self._pso_poll_stop = stop_ev
        self.poll_pso_archive()

        def loop() -> None:
            while not stop_ev.wait(1.0):
                with lock:
                    if getattr(self, '_pso_native_progress', False) or getattr(self, '_pso_poll_gen', 0) != gen:
                        break
                self.poll_pso_archive()

        threading.Thread(target=loop, daemon=True).start()

    def _stop_pso_poll(self) -> None:
        with self._ensure_pso_lock():
            self._pso_poll_gen = getattr(self, '_pso_poll_gen', 0) + 1
            ev = getattr(self, '_pso_poll_stop', None)
            if ev is not None:
                ev.set()
                self._pso_poll_stop = None

    def _on_line(self, line: str) -> None:
        """Feed one line of the build's output: stage lines move the stage list, everything
        else goes to the log (which is what the window shows)."""
        self.log(line + '\n')
        self.log_tail = (self.log_tail + line + '\n')[-12000:]   # what the classifier reads on a failure
        body = re.sub(r'^\[\d\d:\d\d:\d\d\]\s*', '', line).strip()
        # The last line that was not stage bookkeeping: a failed build's summary used to be the
        # bare exit code ("Build failed (exit code 1)"), which told the reporter nothing and sent
        # them looking for a log that a short window had below the fold (issue #52)
        m_stage = _STAGE_LINE_RE.match(body)
        is_stage = m_stage is not None
        if body and not is_stage:
            self._last_error = body[:200]
        if body.startswith('output IPA:'):
            self.ipa_path = body.split(':', 1)[1].strip()
        lock = self._ensure_pso_lock()
        if not is_stage:
            action = ''
            with lock:
                for st in self.stages:
                    if st.state == 'running':
                        if not (self._is_pso_stage_text(st.name) and st.percent > 0):
                            st.detail = body[:120]
                        if body.lower().startswith('pipeline archive for'):
                            action = 'start'
                        elif _PSO_LOG_BATCH_RE.search(body) or _PSO_LOG_MERGE_RE.search(body):
                            action = 'poll'
                        break
            if action == 'start':
                self._start_pso_poll()
            elif action == 'poll':
                self.poll_pso_archive()
            return

        assert m_stage is not None
        prefix_mark = m_stage.group(1)
        k = int(m_stage.group(2))
        rest = m_stage.group(4).strip()
        status_mark = prefix_mark
        if status_mark is None:
            for sym in ('✗', '⚠', '✓'):
                if sym in rest:
                    status_mark = sym
                    break

        if status_mark is not None:
            emit_changed = False
            with lock:
                existing = next((st for st in self.stages if st.id == k), None)
                if existing is None and self.stages and self.stages[-1].id == 0 and self.stages[-1].state == 'running':
                    existing = self.stages[-1]
                    existing.id = k
                self._stop_pso_poll()
                summary = ''
                head = rest
                if '): ' in head:
                    head, summary = head.split('): ', 1)
                    head = head + ')'
                    summary = summary.strip()
                head = re.sub(r'\s*\([^()]*\)\s*$', '', head)
                head = re.sub(r'[✓✗⚠]', '', head).strip()
                target_state = 'failed' if status_mark == '✗' else 'done'
                if existing is not None:
                    if head and not existing.name:
                        existing.name = head
                    existing.state = target_state
                    if target_state == 'done' and existing.percent > 0:
                        existing.percent = 100.0
                    if summary:
                        existing.detail = summary
                    emit_changed = True
                elif head:
                    self.stages.append(
                        Stage(
                            id=k,
                            name=head,
                            state=target_state,
                            detail=summary,
                            percent=100.0 if target_state == 'done' else 0.0,
                        )
                    )
                    emit_changed = True
            if emit_changed:
                self.stagesChanged.emit()
            return

        # Running line: initial stage start, step change ("…"), percentage update ("66%"), or uncounted heartbeat (": 0:30")
        pct_m = re.search(r'(\d+(?:\.\d+)?)%', rest)
        should_start_poll = False
        with lock:
            existing = next((st for st in self.stages if st.id == k), None)
            if existing is not None:
                existing.state = 'running'
                if pct_m:
                    if self._is_pso_stage_text(existing.name) or self._is_pso_stage_text(rest):
                        self._pso_native_progress = True
                        self._stop_pso_poll()
                    existing.percent = min(float(pct_m.group(1)), 100.0)
                    after = build_notes.strip_not_cached(rest[pct_m.end():].lstrip(' ·,:'))
                    if after:
                        existing.detail = after
                elif rest.endswith(' …'):
                    clean_name = rest[:-2].strip()
                    if clean_name:
                        existing.name = clean_name
                    if self._is_pso_stage_text(clean_name):
                        if not getattr(self, '_pso_native_progress', False) and getattr(self, '_pso_poll_stop', None) is None:
                            should_start_poll = True
                    else:
                        self._stop_pso_poll()
                elif ': ' in rest:
                    _head_part, hb_detail = rest.split(': ', 1)
                    if not (self._is_pso_stage_text(existing.name) and existing.percent > 0):
                        existing.detail = build_notes.strip_not_cached(hb_detail.strip())
            else:
                for st in self.stages:
                    if st.state == 'running':
                        st.state = 'done'
                clean_name = re.sub(r'\s+…$', '', rest).strip()
                detail = ''
                pct = 0.0
                if pct_m:
                    pct = min(float(pct_m.group(1)), 100.0)
                    clean_name = rest[:pct_m.start()].rstrip(' ·:')
                    detail = build_notes.strip_not_cached(rest[pct_m.end():].lstrip(' ·,:'))
                elif ': ' in clean_name:
                    clean_name, detail = [p.strip() for p in clean_name.split(': ', 1)]
                    detail = build_notes.strip_not_cached(detail)
                self.stages.append(Stage(id=k, name=clean_name, state='running', detail=detail, percent=pct))
                if self._is_pso_stage_text(clean_name):
                    if pct_m:
                        self._pso_native_progress = True
                        self._stop_pso_poll()
                    else:
                        should_start_poll = True
                else:
                    self._stop_pso_poll()
        if should_start_poll:
            self._start_pso_poll()
        self.stagesChanged.emit()

    def poll_pso_archive(self) -> None:
        """Update the running Pipeline archive stage from pso_offline.py's work folder when present."""
        lock = self._ensure_pso_lock()
        with lock:
            if getattr(self, '_pso_native_progress', False):
                return
            work = getattr(self, 'effective_work_dir', '')
            if not work:
                return
            st = next(
                (
                    s for s in reversed(self.stages)
                    if s.state == 'running'
                    and (self._is_pso_stage_text(s.name) or self._is_pso_stage_text(s.detail))
                ),
                None,
            )
            if st is None:
                return
            gen = getattr(self, '_pso_poll_gen', 0)
            stage_id = st.id
        prog = pso_archive_progress(work)
        if prog is None:
            return
        done, total, merging = prog
        pct = min(done / total * 100.0, 99.0)
        unit = self.t('prog.unit.batches')
        note = (' · ' + self.t('prog.note.merging')) if merging else ''
        detail = f'{done:,} / {total:,} {unit}{note}'
        changed = False
        with lock:
            if getattr(self, '_pso_native_progress', False):
                return
            if getattr(self, '_pso_poll_gen', 0) != gen:
                return
            if getattr(self, 'effective_work_dir', '') != work:
                return
            if st not in self.stages or st.id != stage_id or st.state != 'running':
                return
            if not (self._is_pso_stage_text(st.name) or self._is_pso_stage_text(st.detail)):
                return
            if st.percent != pct or st.detail != detail:
                st.percent = pct
                st.detail = detail
                changed = True
        if changed:
            try:
                self.stagesChanged.emit()
            except RuntimeError:
                pass

    def _flush_lines(self) -> None:
        self._line_buf = ''

    # ---- the archive step (what makes a 16 GB game installable)

    def _verified_title_id(self, work: str = '', title_id: str | None = '') -> str:
        if re.fullmatch(r'[0-9A-Fa-f]{16}', title_id or ''):
            return (title_id or '').upper()

        def _from_work(w: str) -> str:
            if not w:
                return ''
            try:
                from .win import shell_export as se
                fw = se.built_framework(w)
                if fw is not None:
                    ftid = se.title_id_of_framework(fw)
                    if re.fullmatch(r'[0-9A-Fa-f]{16}', ftid or ''):
                        return ftid.upper()
                    mp = fw / 'game.manifest.json'
                    if mp.is_file():
                        data = json.loads(mp.read_text(encoding='utf-8'))
                        mtid = str(data.get('title_id') or '').strip() if isinstance(data, dict) else ''
                        if re.fullmatch(r'[0-9A-Fa-f]{16}', mtid):
                            return mtid.upper()
            except Exception:
                pass
            lp = Path(w, 'Gen', 'launcher.json')
            if lp.is_file():
                try:
                    data = json.loads(lp.read_text(encoding='utf-8'))
                    ltid = str((data.get('title_id') or data.get('game')) or '').strip() if isinstance(data, dict) else ''
                    if re.fullmatch(r'[0-9A-Fa-f]{16}', ltid):
                        return ltid.upper()
                except Exception:
                    pass
            return ''

        if work:
            wtid = _from_work(work)
            if wtid:
                return wtid
        arch = getattr(self, 'archive_path', '') or ''
        if arch:
            ap = Path(arch)
            if ap.parent.name == 'games':
                if re.fullmatch(r'[0-9A-Fa-f]{16}', ap.name):
                    return ap.name.upper()
                claimed = pbc.folder_claimed_title_id(ap)
                if re.fullmatch(r'[0-9A-Fa-f]{16}', claimed):
                    return claimed.upper()
        sel = self.library.selected
        if sel is not None and re.fullmatch(r'[0-9A-Fa-f]{16}', sel.title_id or ''):
            sel_base = (sel.inputs.get('base') or [''])[0]
            cur_base = self.game_folder.folder if self.game_folder is not None else self.base_path
            if not cur_base or not sel_base or os.path.normcase(os.path.abspath(sel_base)) == os.path.normcase(os.path.abspath(cur_base)):
                return sel.title_id.upper()
        bk = self.build_key
        if re.fullmatch(r'[0-9A-Fa-f]{16}', bk or ''):
            return bk.upper()
        wtid = _from_work(getattr(self, 'effective_work_dir', ''))
        if wtid:
            return wtid
        return (title_id or bk or 'game')

    @property
    def packed_title_id(self) -> str:
        return self._verified_title_id()

    def effective_archive_path(self) -> str:
        def _has_archive_data(d: str) -> bool:
            return bool(d) and os.path.isdir(d) and (
                pbc.primary_romfs_image(d) is not None
                or os.path.isdir(os.path.join(d, 'romfs'))
                or os.path.isdir(os.path.join(d, 'aoc'))
            )

        if _has_archive_data(self.archive_path):
            return self.archive_path
        tid = self._verified_title_id()
        roots: list[str] = []
        if self.out_dir:
            roots.append(self.out_dir)
        if self.game_folder is not None and self.game_folder.folder:
            roots.append(self.game_folder.folder)
        elif self.base_path:
            roots.append(os.path.dirname(self.base_path))
        if re.fullmatch(r'[0-9A-Fa-f]{16}', tid or ''):
            gname = self._drive_game_name(tid)
            for r in roots:
                found = lib.find_game_archive_dir(r, tid, gname)
                if _has_archive_data(found):
                    return found
        for r in roots:
            cand = os.path.join(r, 'romfs')
            if pbc.primary_romfs_image(cand) is not None or os.path.isdir(cand):
                return cand
        return ''

    @staticmethod
    def _copy_archive_files(
        archive_dir: str,
        dest_root: str,
        title_id: str,
        *,
        game_name: str = '',
        shell_root: str = '',
        origins: dict[str, str] | None = None,
        progress_cb: Callable[[int, int], None] | None = None,
        cancel_event: threading.Event | None = None,
    ) -> tuple[bool, bool, str]:
        """Copy game data files into `<dest_root>/<SafeName>/` via partial trailer update or `.part` staging.

        Returns `(ok, cancelled, info)`. If cancelled or an I/O error occurs mid-stream, any
        partially written `.part` file and newly created empty folders are removed before returning
        so an external drive never retains a truncated `.img`.
        """
        tid_clean = title_id.strip().upper()
        plan = lib.DriveCopy.plan_transfer(
            archive_dir,
            dest_root,
            tid_clean,
            game_name=game_name,
            shell_root=shell_root,
            origins=origins,
        )
        files = plan.files
        if not files:
            return False, False, 'No game data files found'
        dest_dir = plan.dest_dir
        dest_abs = os.path.abspath(dest_dir)

        for rel in sorted(files):
            norm_rel = rel.replace('\\', '/')
            parts = norm_rel.split('/')
            if (
                not norm_rel
                or norm_rel.startswith('/')
                or ':' in norm_rel
                or any(p in ('', '.', '..') for p in parts)
            ):
                return False, False, f'Invalid archive entry path: {rel}'
            dst_cand = os.path.abspath(os.path.join(dest_dir, *parts))
            if os.path.commonpath([dest_abs, dst_cand]) != dest_abs or dst_cand == dest_abs:
                return False, False, f'Invalid archive entry path: {rel}'

        preflight_err = lib.DriveCopy.preflight_copy(
            files,
            dest_root,
            tid_clean,
            game_name=game_name,
            dest_dir=dest_dir,
            reusable=plan.reusable,
            existing_sizes=plan.existing_sizes,
        )
        if preflight_err is not None:
            return False, False, preflight_err

        if cancel_event is not None and cancel_event.is_set():
            return False, True, ''

        lib.DriveCopy.upgrade_legacy_folder_if_needed(plan, tid_clean)

        total = plan.bytes_to_copy
        done = 0
        if progress_cb is not None:
            progress_cb(0, total)

        dest_existed = os.path.exists(dest_dir)
        created_dirs: list[str] = []
        staged_parts: list[tuple[str, str, str]] = []
        active_part = ''

        def _ensure_dir(d: str) -> None:
            missing: list[str] = []
            cur = os.path.abspath(d)
            root_stop = os.path.abspath(dest_root)
            while cur and not os.path.exists(cur):
                missing.append(cur)
                if cur == root_stop:
                    break
                parent = os.path.dirname(cur)
                if parent == cur:
                    break
                cur = parent
            os.makedirs(d, exist_ok=True)
            for m_dir in reversed(missing):
                if m_dir not in created_dirs:
                    created_dirs.append(m_dir)

        def _rollback_staging() -> None:
            nonlocal active_part
            paths_to_remove = [active_part] if active_part else []
            paths_to_remove.extend(p for p, _dst, _src in staged_parts)
            active_part = ''
            for p in paths_to_remove:
                if p and os.path.exists(p):
                    try:
                        os.remove(p)
                    except OSError:
                        pass
            if not dest_existed and os.path.exists(dest_dir):
                shutil.rmtree(dest_dir, ignore_errors=True)
            else:
                for m_dir in reversed(created_dirs):
                    try:
                        os.rmdir(m_dir)
                    except OSError:
                        pass

        chunk_size = 4 * 1024 * 1024
        try:
            _ensure_dir(dest_dir)
            if tid_clean:
                pbc.write_title_id_marker(dest_dir, tid_clean)
            for rel, _sz in sorted(files.items()):
                if cancel_event is not None and cancel_event.is_set():
                    _rollback_staging()
                    return False, True, ''
                parts = rel.replace('\\', '/').split('/')
                src = plan.origins.get(rel) or os.path.join(archive_dir, *parts)
                dst = os.path.join(dest_dir, *parts)
                if rel in plan.reusable:
                    continue
                if rel in plan.partial_bases and os.path.isfile(dst):
                    base_sz = plan.partial_bases[rel]

                    def _advance_chunk(n_bytes: int) -> None:
                        nonlocal done
                        done += n_bytes
                        if progress_cb is not None:
                            progress_cb(done, total)

                    ok_part, canc_part = lib.DriveCopy.partial_overwrite_trailer(
                        src,
                        dst,
                        base_sz,
                        chunk_size=chunk_size,
                        on_chunk=_advance_chunk,
                        cancel_event=cancel_event,
                    )
                    if canc_part:
                        dest_existed = True
                        _rollback_staging()
                        return False, True, ''
                    if ok_part:
                        dest_existed = True
                        continue

                _ensure_dir(os.path.dirname(dst))
                for stale_suffix in ('.part', '.partial'):
                    stale = dst + stale_suffix
                    if os.path.exists(stale):
                        try:
                            os.remove(stale)
                        except OSError:
                            pass
                active_part = dst + '.part'
                cancelled_mid = False
                with open(src, 'rb') as fin, open(active_part, 'wb') as fout:
                    while True:
                        if cancel_event is not None and cancel_event.is_set():
                            cancelled_mid = True
                            break
                        buf = fin.read(chunk_size)
                        if not buf:
                            break
                        fout.write(buf)
                        done += len(buf)
                        if progress_cb is not None:
                            progress_cb(done, total)
                    if not cancelled_mid:
                        fout.flush()
                        try:
                            os.fsync(fout.fileno())
                        except OSError:
                            pass
                if cancelled_mid or (cancel_event is not None and cancel_event.is_set()):
                    _rollback_staging()
                    return False, True, ''
                staged_parts.append((active_part, dst, src))
                active_part = ''

            for part_file, dst, src in staged_parts:
                try:
                    os.replace(part_file, dst)
                except PermissionError:
                    if os.path.exists(dst):
                        os.chmod(dst, 0o666)
                        os.replace(part_file, dst)
                    else:
                        raise
                try:
                    shutil.copystat(src, dst)
                except OSError:
                    pass
            staged_parts.clear()
            if progress_cb is not None:
                progress_cb(total, total)
            return True, False, dest_dir
        except OSError as e:
            _rollback_staging()
            return False, False, str(e)
        finally:
            if active_part or staged_parts:
                _rollback_staging()

    def _drive_game_name(self, tid: str) -> str:
        sel = self.library.selected
        if sel is not None and (sel.title_id or '').upper() == tid.upper() and sel.name:
            return sel.name
        for g in self.library.games:
            if (g.title_id or '').upper() == tid.upper() and g.name:
                return g.name
        return (
            lib.GameFolder.profile_name(tid, self.engine_path)
            or (lib.clean_game_name(self.base_path) if self.base_path else '')
            or tid
        )

    def copy_archive_to_drive(
        self,
        dest_root: str,
        progress_cb: Callable[[int, int], None] | None = None,
        *,
        cancel_event: threading.Event | None = None,
    ) -> tuple[bool, str]:
        arch = self.effective_archive_path()
        if not arch or not dest_root:
            return False, ''
        tid = self.packed_title_id
        ok, cancelled, info = self._copy_archive_files(
            arch,
            dest_root,
            tid,
            game_name=self._drive_game_name(tid),
            shell_root=self.shell_cache_path,
            progress_cb=progress_cb,
            cancel_event=cancel_event,
        )
        if cancelled:
            return False, self.t('msg.stopped')
        return ok, info

    def shared_app_data_sources(self) -> list[tuple[str, str, str, int]]:
        """Return `(title_id, name, archive_path, total_bytes)` for every game with packed data."""
        seen: set[str] = set()
        out: list[tuple[str, str, str, int]] = []
        shell_root = self.shell_cache_path
        for g in self.library.games:
            tid = (g.title_id or '').strip().upper()
            arch = (g.archive_path or '').strip()
            if not tid or tid in seen or not arch or not os.path.isdir(arch):
                continue
            files, _origins = lib.DriveCopy.collect_transfer_files(
                arch,
                shell_root=shell_root,
                title_id=tid,
            )
            clean_files = {
                rel: sz for rel, sz in files.items() if not rel.lower().endswith(('.part', '.partial'))
            }
            if not clean_files:
                continue
            seen.add(tid)
            out.append((tid, g.name or self._drive_game_name(tid), arch, sum(clean_files.values())))
        curr_arch = self.effective_archive_path()
        curr_tid = (self.packed_title_id or '').strip().upper()
        if curr_tid and curr_tid not in seen and curr_arch and os.path.isdir(curr_arch):
            files, _origins = lib.DriveCopy.collect_transfer_files(
                curr_arch,
                shell_root=shell_root,
                title_id=curr_tid,
            )
            clean_files = {
                rel: sz for rel, sz in files.items() if not rel.lower().endswith(('.part', '.partial'))
            }
            if clean_files:
                out.append((curr_tid, self._drive_game_name(curr_tid), curr_arch, sum(clean_files.values())))
        return out

    def built_shell_games(self) -> list:
        """Return built `ShellGame` entries in `shell.json` whose frameworks still exist on disk."""
        from .win import shell_export as se

        shell_lib = se.ShellLibrary.load(self.shell_cache_path)
        shell_lib.drop_missing()
        return shell_lib.games

    def export_built_label(self, count: int | None = None) -> str:
        """Return the localized Export IPA button label carrying the count of built shell games."""
        if count is None:
            count = len(self.built_shell_games())
        return self.t('shell.exportBuilt', count)

    def set_export_bundle_id(self, value: str) -> None:
        """Persist the optional custom Bundle ID used when exporting the shared shell IPA."""
        self.export_bundle_id = str(value or '').strip()
        self.settings.setValue('exportBundleID', self.export_bundle_id)

    def has_invalid_export_bundle_id(self) -> bool:
        """True when a non-empty custom export Bundle ID is not a valid reverse-domain identifier."""
        from .win import shell_export as se

        trimmed = se.normalize_custom_bundle_id(self.export_bundle_id)
        return bool(trimmed) and not se.is_valid_bundle_id(trimmed)

    def can_export_built_games(self) -> bool:
        """True when shared-app IPA repacking can run without rebuilding any game."""
        return (
            not self.running
            and self.target == 'ios'
            and self.ipa_kind == 'shared'
            and not self.has_invalid_export_bundle_id()
            and bool(self.repo_ok)
            and bool(self.built_shell_games())
        )

    def stale_shell_frameworks(self) -> list:
        """Return built shell games whose shader chain differs from the current engine."""
        if not self.repo_ok:
            return []
        from .win import shell_export as se

        return se.find_stale_frameworks(self.shell_cache_path, self.engine_path)

    def repack_built_shell_ipa(self) -> tuple[bool, str]:
        """Synchronously repack `<shell_cache>/export/NX2Apple.ipa` from already-built frameworks."""
        from .win import shell_export as se

        def on_stage(stage_name: str, state: str) -> None:
            for st in self.stages:
                if st.name == stage_name:
                    st.state = state
                    self.stagesChanged.emit()
                    return
            self.stages.append(Stage(name=stage_name, state=state))
            self.stagesChanged.emit()

        py = self.python_path or sys.executable
        ok, out_ipa, msg, _notes = se.repack_built_shell(
            root=self.shell_cache_path,
            repo=self.engine_path,
            python_exe=py,
            banners_dir=self.artwork.banners_dir,
            custom_artworks=dict(self.artwork.custom_paths),
            custom_bundle_id=self.export_bundle_id,
            t_func=self.t,
            log=self.log,
            stage_cb=on_stage,
        )
        if ok:
            self.ipa_path = out_ipa
            self.library.sync_ios_shell_state(self.shell_cache_path, persist=True)
            self._emit_library_changed()
        return ok, msg

    def start_repack_shell_ipa(self) -> bool:
        """Repack the shared IPA on a background thread and report via `runningChanged` / `finished`."""
        if not self.can_export_built_games():
            return False
        self._build_cancelled = False
        self._last_error = ''
        self.failure = None
        self.stages = []
        self.stagesChanged.emit()
        self.running = True
        self.runningChanged.emit(True)

        def worker() -> None:
            try:
                ok, msg = self.repack_built_shell_ipa()
            except Exception as exc:  # noqa: BLE001
                ok, msg = False, str(exc)
            QMetaObject.invokeMethod(
                self,
                '_finish_repack_shell_ipa',
                Qt.QueuedConnection,
                Q_ARG(bool, ok),
                Q_ARG(str, msg),
            )

        threading.Thread(target=worker, daemon=True).start()
        return True

    @Slot(bool, str)
    def _finish_repack_shell_ipa(self, ok: bool, msg: str) -> None:
        self.running = False
        self.runningChanged.emit(False)
        self.finished.emit(ok, msg)

    def start_drive_copy(self, dest_root: str, *, archive_dir: str = '') -> bool:
        """Start copying the packed game archive to `dest_root` on a background worker thread."""
        arch = archive_dir or self.effective_archive_path()
        if not arch or not dest_root or not os.path.isdir(arch):
            return False
        return self.start_batch_drive_copy(dest_root, [(self.packed_title_id, arch)])

    def start_batch_drive_copy(self, dest_root: str, items: list[tuple[str, str]]) -> bool:
        """Copy one or more `(title_id, archive_dir)` items sequentially on a background worker thread."""
        valid = [(tid.strip().upper(), arch) for tid, arch in items if tid.strip() and arch and os.path.isdir(arch)]
        if not valid or not dest_root:
            return False
        lock = getattr(self, '_drive_copy_lock', None)
        if lock is None:
            lock = threading.RLock()
            self._drive_copy_lock = lock
        first_tid, _first_arch = valid[0]
        first_name = self._drive_game_name(first_tid)
        shell_root = self.shell_cache_path
        with lock:
            if getattr(self, 'drive_copying', False):
                return False
            self._drive_copy_gen = getattr(self, '_drive_copy_gen', 0) + 1
            gen = self._drive_copy_gen
            cancel_ev = threading.Event()
            self._drive_copy_cancel = cancel_ev
            self.drive_copying = True
            self.drive_copy_cancelling = False
            self.drive_copy_done = 0
            self.drive_copy_total = 0
            self.drive_copy_game = first_name if len(valid) == 1 else f'1/{len(valid)} · {first_name}'
            self.drive_copy_tid = first_tid
        try:
            self.driveCopyStateChanged.emit()
        except RuntimeError:
            pass

        last_emit = [0.0]
        last_pct = [-1]

        def report_overall(done: int, total: int) -> None:
            pct = int(min(100, (done * 100) // total)) if total > 0 else 0
            now = time.monotonic()
            if done != 0 and done < total and pct == last_pct[0] and (now - last_emit[0]) < 0.05:
                return
            with lock:
                if self._drive_copy_gen != gen or not self.drive_copying or cancel_ev.is_set():
                    return
                self.drive_copy_done = done
                self.drive_copy_total = total
                last_pct[0] = pct
                last_emit[0] = now
            try:
                self.driveCopyProgress.emit(done, total)
            except RuntimeError:
                pass

        def worker() -> None:
            try:
                game_names = {tid: self._drive_game_name(tid) for tid, _arch in valid}
                if len(valid) > 1:
                    _net_needed, batch_err = lib.DriveCopy.preflight_batch_copy(
                        valid,
                        dest_root,
                        shell_root=shell_root,
                        game_names=game_names,
                        t_func=self.t,
                    )
                    if batch_err is not None:
                        raise RuntimeError(batch_err)
                per_item_totals: list[int] = []
                for tid, arch in valid:
                    item_plan = lib.DriveCopy.plan_transfer(
                        arch,
                        dest_root,
                        tid,
                        game_name=game_names.get(tid, ''),
                        shell_root=shell_root,
                    )
                    per_item_totals.append(item_plan.bytes_to_copy)
                overall_total = sum(per_item_totals)
                completed_bytes = 0
                ok, cancelled, info = True, False, dest_root
                for idx, (tid, arch) in enumerate(valid):
                    if cancel_ev.is_set():
                        ok, cancelled, info = False, True, ''
                        break
                    gname = game_names.get(tid) or self._drive_game_name(tid)
                    with lock:
                        if self._drive_copy_gen == gen and self.drive_copying:
                            self.drive_copy_tid = tid
                            self.drive_copy_game = (
                                gname if len(valid) == 1 else f'{idx + 1}/{len(valid)} · {gname}'
                            )
                    base_done = completed_bytes

                    def on_item_progress(item_done: int, _item_total: int, base: int = base_done) -> None:
                        report_overall(min(overall_total, base + item_done), overall_total)

                    ok, cancelled, info = self._copy_archive_files(
                        arch,
                        dest_root,
                        tid,
                        game_name=gname,
                        shell_root=shell_root,
                        progress_cb=on_item_progress,
                        cancel_event=cancel_ev,
                    )
                    if not ok:
                        break
                    completed_bytes = min(overall_total, base_done + per_item_totals[idx])
                if ok and len(valid) > 1:
                    info = dest_root
            except Exception as exc:  # noqa: BLE001
                ok, cancelled, info = False, False, str(exc)
            with lock:
                if self._drive_copy_gen != gen:
                    return
                if len(valid) > 1:
                    self.drive_copy_tid = '*'
                self.drive_copying = False
                self.drive_copy_cancelling = False
                self._drive_copy_cancel = None
                self._drive_copy_thread = None
            try:
                self.driveCopyStateChanged.emit()
                self.driveCopyFinished.emit(ok, cancelled, info)
            except RuntimeError:
                pass

        th = threading.Thread(target=worker, daemon=True)
        with lock:
            if self._drive_copy_gen == gen and self.drive_copying:
                self._drive_copy_thread = th
        th.start()
        return True

    def cancel_drive_copy(self) -> None:
        """Request cancellation of the active background drive copy."""
        lock = getattr(self, '_drive_copy_lock', None)
        if lock is None:
            return
        changed = False
        with lock:
            if getattr(self, 'drive_copying', False) and self._drive_copy_cancel is not None:
                if not self.drive_copy_cancelling:
                    self.drive_copy_cancelling = True
                    changed = True
                self._drive_copy_cancel.set()
        if changed:
            try:
                self.driveCopyStateChanged.emit()
            except RuntimeError:
                pass

    def _resolve_archive_game_name(self, work: str, tid: str) -> str:
        tid_up = (tid or '').strip().upper()
        if work:
            try:
                from .win import shell_export as se
                fw = se.built_framework(work)
                if fw is not None:
                    mp = fw / 'game.manifest.json'
                    if mp.is_file():
                        data = json.loads(mp.read_text(encoding='utf-8'))
                        if isinstance(data, dict):
                            mname = str(data.get('name') or '').strip()
                            if mname:
                                return mname
            except Exception:
                pass
        for g in self.library.games:
            if (g.title_id or '').upper() == tid_up and g.name and g.name.upper() != tid_up:
                return g.name
        prof = lib.GameFolder.profile_name(tid_up, self.engine_path)
        if prof:
            return prof
        if getattr(self, '_is_fast_refresh', False):
            return getattr(self, '_fast_refresh_game_name', '') or tid_up or tid
        if self.game_folder is not None and self.game_folder.folder:
            cleaned = lib.clean_game_name(self.game_folder.folder)
            if cleaned:
                return cleaned
        if self.base_path:
            cleaned = lib.clean_game_name(self.base_path)
            if cleaned:
                return cleaned
        return tid_up or tid

    @staticmethod
    def _migrate_legacy_game_archive(games_root: Path, tid_up: str, dest_p: Path, out_img: Path) -> None:
        if not tid_up or not re.fullmatch(r'[0-9A-Fa-f]{16}', tid_up):
            return
        legacy_p = games_root / tid_up
        if not legacy_p.is_dir() or pbc._same_location(legacy_p, dest_p):
            return
        try:
            if not dest_p.exists():
                games_root.mkdir(parents=True, exist_ok=True)
                os.replace(legacy_p, dest_p)
                leg_img = dest_p / 'romfs.img'
                if leg_img.is_file() and not out_img.is_file() and not pbc._same_location(leg_img, out_img):
                    os.replace(leg_img, out_img)
                    leg_id = dest_p / 'romfs.img.id'
                    if leg_id.is_file():
                        os.replace(leg_id, Path(f'{out_img}.id'))
                return

            dest_p.mkdir(parents=True, exist_ok=True)
            leg_img = legacy_p / 'romfs.img'
            if leg_img.is_file() and not out_img.is_file():
                os.replace(leg_img, out_img)
                leg_id = legacy_p / 'romfs.img.id'
                if leg_id.is_file() and not Path(f'{out_img}.id').is_file():
                    os.replace(leg_id, Path(f'{out_img}.id'))
            leg_aoc = legacy_p / 'aoc'
            dst_aoc = dest_p / 'aoc'
            if leg_aoc.is_dir() and not dst_aoc.exists():
                os.replace(leg_aoc, dst_aoc)
            rem = [c for c in legacy_p.iterdir() if not c.name.startswith('.')]
            if not rem:
                shutil.rmtree(legacy_p, ignore_errors=True)
        except OSError:
            pass

    @staticmethod
    def _locate_ios_msl_source(
        work: str,
        tid: str,
        repo_path: str = '',
    ) -> tuple[str, str | None, str | None, bool] | None:
        """Return `(msl_src_path, gfx_api, chain, multi_program)` for iOS trailer injection, or `None`."""
        if not work:
            return None
        work_p = Path(work)
        tid_up = (tid or '').strip().upper()

        cache_dir = work_p / 'shell-framework' / '.msl-cache'
        cache_candidates: list[Path] = []
        if tid_up:
            exact = cache_dir / f'{tid_up}.json'
            if exact.is_file():
                cache_candidates.append(exact)
        if not cache_candidates and cache_dir.is_dir():
            try:
                jsons = sorted(p for p in cache_dir.glob('*.json') if p.is_file())
            except OSError:
                jsons = []
            if len(jsons) == 1:
                cache_candidates.append(jsons[0])

        for cp in cache_candidates:
            try:
                meta = json.loads(cp.read_text(encoding='utf-8'))
            except (OSError, ValueError, UnicodeDecodeError):
                continue
            if not isinstance(meta, dict):
                continue
            rec_tid = str(meta.get('title_id') or '').strip().upper()
            if tid_up and rec_tid and rec_tid != tid_up:
                continue
            lib_p = str(meta.get('lib_path') or '').strip()
            msl_root = str(meta.get('msl_root') or '').strip()
            src_cand = (
                lib_p if (lib_p and os.path.exists(lib_p))
                else (msl_root if (msl_root and os.path.exists(msl_root)) else '')
            )
            if not src_cand:
                continue
            api_raw = str(meta.get('gfx_api') or '').strip().lower()
            gfx_api: str | None = api_raw if api_raw in ('nvn', 'vulkan', 'gl') else None
            ch_raw = str(meta.get('chain') or '').strip()
            chain: str | None = ch_raw if ch_raw else None
            multi_prog = bool(meta.get('multi_program', False))
            return (src_cand, gfx_api, chain, multi_prog)

        # Fallback: inspect `<work>/shader/ios` or `build/ios/dmsh_b` (mirroring Mac BuildStore+Archive.swift)
        manifest_api: str | None = None
        manifest_chain: str | None = None
        expected_chain: str | None = None
        try:
            from .win import shell_export as se
            fw = se.built_framework(work)
            if fw is not None:
                mp = fw / 'game.manifest.json'
                if mp.is_file():
                    mdata = json.loads(mp.read_text(encoding='utf-8'))
                    if isinstance(mdata, dict):
                        api_raw = str(mdata.get('gfx_api') or '').strip().lower()
                        if api_raw in ('nvn', 'vulkan', 'gl'):
                            manifest_api = api_raw
                        ch_raw = str(mdata.get('chain') or mdata.get('shader_chain') or '').strip()
                        if ch_raw:
                            manifest_chain = ch_raw if ch_raw.startswith('b-') else f'b-{ch_raw}'
                if manifest_api is None:
                    lp_fw = fw / 'dm' / 'launcher.json'
                    if lp_fw.is_file():
                        ldata = json.loads(lp_fw.read_text(encoding='utf-8'))
                        if isinstance(ldata, dict):
                            api_raw = str(ldata.get('gfx_api') or '').strip().lower()
                            if api_raw in ('nvn', 'vulkan', 'gl'):
                                manifest_api = api_raw
            if manifest_chain:
                expected_chain = manifest_chain
            elif repo_path:
                dm_ch = se._dm_chain(Path(repo_path))
                if dm_ch:
                    expected_chain = dm_ch if dm_ch.startswith('b-') else f'b-{dm_ch}'
        except Exception:
            expected_chain = manifest_chain

        shader_ios = work_p / 'shader' / 'ios'
        if shader_ios.is_dir():
            try:
                visible = sorted(
                    (
                        c for c in shader_ios.iterdir()
                        if not c.name.startswith('.')
                        and '.tmp' not in c.name
                        and not c.name.endswith('.key')
                    ),
                    key=lambda p: p.name,
                )
            except OSError:
                visible = []

            prog_dirs = [c for c in visible if c.is_dir() and re.fullmatch(r'p\d+', c.name)]
            if prog_dirs:
                eff_api = manifest_api
                sub_chains: set[str] = set()
                if eff_api is None:
                    sub_apis: set[str] = set()
                    for pd in prog_dirs:
                        try:
                            for sc in pd.iterdir():
                                if sc.name.startswith('.') or '.tmp' in sc.name:
                                    continue
                                if sc.is_dir() and sc.name == 'vk':
                                    sub_apis.add('vulkan')
                                elif sc.is_dir() and sc.name == 'gl':
                                    sub_apis.add('gl')
                                elif sc.name.startswith('b-'):
                                    sub_apis.add('nvn')
                                    stem = sc.name[:-4] if sc.name.endswith('.img') else sc.name
                                    sub_chains.add(stem)
                        except OSError:
                            pass
                    if len(sub_apis) == 1:
                        eff_api = next(iter(sub_apis))
                eff_chain = expected_chain if (eff_api is None or eff_api == 'nvn') else None
                if eff_chain is None and (eff_api is None or eff_api == 'nvn') and len(sub_chains) == 1:
                    eff_chain = next(iter(sub_chains))
                return (str(shader_ios), eff_api, eff_chain, True)

            if manifest_api == 'vulkan' and (shader_ios / 'vk').exists():
                return (str(shader_ios / 'vk'), 'vulkan', None, False)
            if manifest_api == 'gl' and (shader_ios / 'gl').exists():
                return (str(shader_ios / 'gl'), 'gl', None, False)

            if expected_chain and manifest_api in (None, 'nvn'):
                dir_cand = shader_ios / expected_chain
                img_cand = shader_ios / f'{expected_chain}.img'
                if dir_cand.exists():
                    return (str(dir_cand), 'nvn', expected_chain, False)
                if img_cand.exists():
                    return (str(img_cand), 'nvn', expected_chain, False)

            if manifest_api in (None, 'nvn'):
                nvn_stems: list[str] = []
                for c in visible:
                    if c.name.startswith('b-'):
                        stem = c.name[:-4] if c.name.endswith('.img') else c.name
                        if stem not in nvn_stems:
                            nvn_stems.append(stem)
                if nvn_stems:
                    def _stem_key(s: str) -> tuple[float, str]:
                        dp = shader_ios / s
                        p = dp if dp.exists() else (shader_ios / f'{s}.img')
                        try:
                            return (p.stat().st_mtime, s)
                        except OSError:
                            return (0.0, s)

                    chosen_stem = max(nvn_stems, key=_stem_key)
                    dp = shader_ios / chosen_stem
                    src_p = dp if dp.exists() else (shader_ios / f'{chosen_stem}.img')
                    return (str(src_p), 'nvn', chosen_stem, False)

            if (shader_ios / 'vk').exists():
                return (str(shader_ios / 'vk'), 'vulkan', None, False)
            if (shader_ios / 'gl').exists():
                return (str(shader_ios / 'gl'), 'gl', None, False)

        for rel_dmsh in (Path('build', 'ios', 'dmsh_b'), Path('ipa', 'build', 'ios', 'dmsh_b')):
            dmsh_b = work_p / rel_dmsh
            if not dmsh_b.is_dir():
                continue
            try:
                files = [c for c in dmsh_b.iterdir() if not c.name.startswith('.')]
            except OSError:
                continue
            if (dmsh_b / 'vk').is_dir():
                return (str(dmsh_b / 'vk'), 'vulkan', None, False)
            if (dmsh_b / 'gl').is_dir():
                return (str(dmsh_b / 'gl'), 'gl', None, False)
            has_payload = any(
                c.name != '_b_build.json'
                and (c.name.endswith('.metallib') or c.name.endswith('.tsv') or c.name.endswith('.json'))
                for c in files
            )
            if not has_payload:
                continue
            eff_api = manifest_api or 'nvn'
            eff_chain = expected_chain if eff_api == 'nvn' else None
            return (str(dmsh_b), eff_api, eff_chain, False)

        return None

    def _run_cancellable_tool(
        self,
        cmd: list[str],
        *,
        env: dict[str, str],
        stream_log: bool = False,
    ) -> tuple[bool, list[str]]:
        """Run a packaging/injection child process under `self._proc` with cancellation support."""
        if getattr(self, '_build_cancelled', False):
            return False, []
        proc: subprocess.Popen | None = None
        lines: list[str] = []
        ok = False
        try:
            proc = subprocess.Popen(
                cmd,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
                encoding='utf-8',
                errors='replace',
                env=env,
                **pu.process_group_kwargs(),
            )
            self._proc = proc
            if getattr(self, '_build_cancelled', False):
                pu.kill_process_tree(proc)
            assert proc.stdout is not None
            for line in proc.stdout:
                lines.append(line)
                if stream_log:
                    self.log(line)
            proc.wait()
            ok = proc.returncode == 0 and not getattr(self, '_build_cancelled', False)
            return ok, lines
        except OSError as exc:
            self.log(f'{exc}\n')
            return False, lines
        finally:
            poll_fn = getattr(proc, 'poll', None)
            still_running = (poll_fn() is None) if callable(poll_fn) else False
            if proc is not None and (not ok or still_running):
                pu.kill_process_tree(proc)
            close_out = getattr(getattr(proc, 'stdout', None), 'close', None)
            if callable(close_out):
                try:
                    close_out()
                except OSError:
                    pass
            self._proc = None

    def _inject_msl_trailer(self, out_img: Path, msl_info: tuple[str, str | None, str | None, bool]) -> bool:
        """Append (or replace) the `DMMSLTR1` shader trailer on `out_img`, breaking shared hardlinks only when modifying."""
        if getattr(self, '_build_cancelled', False):
            return False
        msl_src, gfx_api, chain, multi_prog = msl_info
        py_exe = self.python_path
        if not py_exe:
            from .win import shell_export as se
            py_exe = se._resolve_python_exe(self.python_path)
        tool_path = str(Path(self.engine_path, 'dm', 'tools', 'romfs_image.py'))
        env = pu.child_env({'PYTHONPATH': str(Path(self.engine_path, 'dm', 'tools'))})
        opts: list[str] = []
        if gfx_api:
            opts += ['--gfx-api', gfx_api]
        if chain:
            opts += ['--chain', chain]
        if multi_prog:
            opts.append('--multi-program')

        action: str | None = None
        proc_inspect: subprocess.Popen | None = None
        try:
            from . import build_seed_cache
            proc_inspect = subprocess.Popen(
                [py_exe, '-I', tool_path, '--inspect-msl', str(out_img)],
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                encoding='utf-8',
                errors='replace',
                env=env,
                **pu.process_group_kwargs(),
            )
            self._proc = proc_inspect
            if getattr(self, '_build_cancelled', False):
                pu.kill_process_tree(proc_inspect)
            inspect_out, _ = proc_inspect.communicate()
            if (
                proc_inspect.returncode == 0
                and not getattr(self, '_build_cancelled', False)
                and inspect_out.strip()
            ):
                inspect_info = json.loads(inspect_out.strip())
                action = build_seed_cache.trailer_action(
                    inspect_info,
                    gfx_api or '',
                    chain or '',
                    multi_program=multi_prog,
                )
        except Exception:
            action = None
        finally:
            poll_fn = getattr(proc_inspect, 'poll', None)
            if proc_inspect is not None and callable(poll_fn) and poll_fn() is None:
                pu.kill_process_tree(proc_inspect)
            self._proc = None

        if getattr(self, '_build_cancelled', False):
            return False
        if action == 'skip':
            self.log(f'shader trailer up to date ({chain or gfx_api}): reuse without rewrite\n')
            return True

        pbc.ensure_unshared_file(out_img)
        modes = [f'--{action}-msl'] if action in ('append', 'replace') else ['--append-msl', '--replace-msl']
        for idx, mode_flag in enumerate(modes):
            if getattr(self, '_build_cancelled', False):
                return False
            cmd = [py_exe, '-I', tool_path, mode_flag, str(out_img), msl_src] + opts
            ok, lines = self._run_cancellable_tool(cmd, env=env, stream_log=False)
            if getattr(self, '_build_cancelled', False):
                return False
            if ok:
                for line in lines:
                    self.log(line)
                return True
            if idx == len(modes) - 1:
                for line in lines:
                    self.log(line)
        return False

    def _with_replace_old_img_reminder(self, note: str) -> str:
        if not getattr(self, 'needs_replace_old_img_reminder', False):
            return note
        if getattr(self, '_defer_shell_export', False):
            return note
        img_p = getattr(self, 'updated_img_path', '') or ''
        img_name = os.path.basename(img_p) if img_p else 'romfs.img'
        reminder = self.t('imgGuide.replaceOldImgBody', img_name)
        if reminder in (note or ''):
            return note
        return f'{note}\n{reminder}' if note else reminder

    def pack_archive(self, title_id: str | None = None, *, export_shell: bool = False) -> tuple[bool, str]:
        """Run the final shared-build step on the build worker."""
        if getattr(self, '_build_cancelled', False):
            return False, self.t('msg.stopped')
        work = getattr(self, 'effective_work_dir', '')
        tid = self._verified_title_id(work, title_id)
        tid_is_hex = bool(re.fullmatch(r'[0-9A-Fa-f]{16}', tid or ''))
        tid_up = tid.upper() if tid_is_hex else tid
        extract = Path(work, 'extract') if work else Path('')
        versions: list[tuple[int, Path]] = []
        if work and extract.is_dir():
            for d in sorted(extract.iterdir()):
                if d.is_dir() and d.name.startswith('v') and (
                        (d / 'RomFS').is_dir()
                        or (d / 'RomFS.defaults.img').is_file()
                        or (d / 'RomFS.img').is_file()):
                    try:
                        versions.append((int(d.name[1:]), d))
                    except ValueError:
                        pass
            versions.sort(key=lambda x: x[0])

        if getattr(self, '_is_fast_refresh', False):
            fr_out = getattr(self, '_fast_refresh_out_dir', '') or self.out_dir
            base_parent = Path(fr_out or '.')
        else:
            fr_out = self.out_dir
            base_parent = (
                Path(self.game_folder.folder)
                if self.game_folder is not None
                else (Path(self.base_path).parent if self.base_path else Path(self.out_dir or '.'))
            )
        is_games_layout = export_shell or bool(title_id) or tid_is_hex
        if is_games_layout:
            games_root = Path(fr_out or base_parent, 'games')
            game_name = self._resolve_archive_game_name(work, tid_up)
            folder_name = pbc.archive_directory_name(game_name, tid_up, games_root)
            dest_p = games_root / folder_name
            dest = str(dest_p)
            out_img = dest_p / f'{folder_name}.img'
            self._migrate_legacy_game_archive(games_root, tid_up, dest_p, out_img)
        else:
            dest_p = Path(fr_out or base_parent, 'romfs')
            dest = str(dest_p)
            out_img = dest_p / 'romfs.img'

        msl_info = (
            self._locate_ios_msl_source(work, tid_up, self.engine_path)
            if self.target != 'mac-app'
            else None
        )

        ext_img = getattr(self, '_fast_refresh_external_img', '') or getattr(self, '_queued_external_img_path', '')

        if not versions and not out_img.is_file():
            if ext_img and os.path.isfile(ext_img) and not os.path.islink(ext_img) and msl_info is not None:
                self.stages.append(Stage(name=self.t('prog.archiveShort'), state='running'))
                self.stagesChanged.emit()
                ok_ext = self._inject_msl_trailer(Path(ext_img), msl_info)
                if self.stages:
                    self.stages[-1].state = 'done' if ok_ext else 'failed'
                    if ok_ext:
                        self.stages[-1].detail = self.t('prog.externalImgUpdated', os.path.basename(ext_img))
                self.stagesChanged.emit()
                pbc.clean_work_dir(work, remove_extracted_romfs=False, remove_shell_framework=False)
                if not ok_ext:
                    return False, self.t('msg.archiveFailed')
                self.log(self.t('imgGuide.externalUpdatedLog', ext_img) + '\n')
                self.needs_replace_old_img_reminder = True
                self.updated_img_path = str(ext_img)
                if export_shell:
                    return self._export_shell_after_archive(True, '')
                self._record_library_ios_completion(tid if (title_id or tid_is_hex) else None)
                return True, self._with_replace_old_img_reminder('')
            pbc.clean_work_dir(work, remove_extracted_romfs=False, remove_shell_framework=False)
            if export_shell:
                return self._export_shell_after_archive(True, self.t('msg.archiveSkipped', str(extract)))
            return True, self.t('msg.archiveSkipped', str(extract))

        self.stages.append(Stage(name=self.t('prog.archiveShort'), state='running'))
        self.stagesChanged.emit()

        ok = True
        try:
            dest_p.mkdir(parents=True, exist_ok=True)
            if is_games_layout and tid_up:
                pbc.write_title_id_marker(dest_p, tid_up)

            if versions:
                ver_dir = versions[-1][1]
                manifest_id = ''
                if work:
                    fw_root = Path(work, 'shell-framework')
                    if fw_root.is_dir():
                        for mf in sorted(fw_root.glob('DmGame*.framework/game.manifest.json')):
                            try:
                                raw_id = json.loads(mf.read_text(encoding='utf-8')).get('romfs_identity', '')
                                if isinstance(raw_id, str) and raw_id.strip():
                                    manifest_id = raw_id.strip()
                                    break
                            except (OSError, ValueError):
                                continue
                romfs_img = pbc.extracted_romfs_image(ver_dir, expected_identity=manifest_id) or (ver_dir / 'RomFS.img')
                romfs = str(ver_dir / 'RomFS')
                id_src = Path(f'{romfs_img}.id')
                id_dst = Path(f'{out_img}.id')
                if romfs_img.is_file():
                    pbc.place_image(romfs_img, out_img, unshare_hardlink=True)
                else:
                    py_exe = self.python_path
                    if not py_exe:
                        from .win import shell_export as se
                        py_exe = se._resolve_python_exe(self.python_path)
                    args = [
                        py_exe,
                        str(Path(self.engine_path, 'dm', 'tools', 'romfs_image.py')),
                        '--reuse',
                        romfs,
                        str(out_img),
                    ]
                    env = pu.child_env({'PYTHONPATH': str(Path(self.engine_path, 'dm', 'tools'))})
                    ok, _lines = self._run_cancellable_tool(args, env=env, stream_log=True)
                    if ok:
                        if id_src.is_file():
                            shutil.copy2(id_src, id_dst)
                        elif not id_dst.is_file() and (dest_p / 'romfs.img.id').is_file():
                            shutil.copy2(dest_p / 'romfs.img.id', id_dst)
                        pbc.ensure_unshared_file(out_img)
                        pbc._clean_stale_legacy_images(out_img)

            if getattr(self, '_build_cancelled', False):
                ok = False
            if ok and out_img.is_file() and msl_info is not None:
                ok = self._inject_msl_trailer(out_img, msl_info)
                if ok and (getattr(self, '_is_fast_refresh', False) or bool(ext_img) or not versions):
                    self.needs_replace_old_img_reminder = True
                    self.updated_img_path = str(out_img)
            if (
                ok
                and ext_img
                and os.path.isfile(ext_img)
                and not os.path.islink(ext_img)
                and msl_info is not None
                and (not out_img.exists() or not pbc._same_location(Path(ext_img), out_img))
            ):
                if self._inject_msl_trailer(Path(ext_img), msl_info):
                    self.needs_replace_old_img_reminder = True
                    self.updated_img_path = str(ext_img)

            aoc_dst = Path(dest, 'aoc')
            aoc_src = Path(work, 'aoc') if work else Path('')
            if ok:
                if work and aoc_src.is_dir():
                    pbc.place_aoc(aoc_src, aoc_dst)
                elif work and Path(work, 'external-dlc', 'aoc').is_dir():
                    pbc.copy_aoc_if_absent(Path(work, 'external-dlc', 'aoc'), aoc_dst)
                try:
                    from .win import shell_export as se
                    fw = se.built_framework(work)
                    if fw is not None:
                        romfs_languages.apply_to_launcher_json(fw / 'dm' / 'launcher.json', dest)
                except Exception:
                    pass
                pbc.clean_work_dir(work, remove_extracted_romfs=True, remove_shell_framework=False)
        except OSError as e:
            self.log(f'{e}\n')
            ok = False
        if self.stages:
            self.stages[-1].state = 'done' if ok else 'failed'
        self.archive_path = dest if ok else ''
        self.stagesChanged.emit()
        if ok and export_shell:
            return self._export_shell_after_archive(True, '')
        if ok:
            self._record_library_ios_completion(tid if (title_id or tid_is_hex) else None)
        if not ok and getattr(self, '_build_cancelled', False):
            return False, self.t('msg.stopped')
        return ok, self._with_replace_old_img_reminder('') if ok else self.t('msg.archiveFailed')

    def _export_shell_after_archive(self, archive_ok: bool, archive_note: str) -> tuple[bool, str]:
        if not archive_ok:
            return False, archive_note or self.t('msg.archiveFailed')
        from .win import shell_export as se

        work = getattr(self, 'effective_work_dir', '')
        fw = se.built_framework(work)
        tid = self._verified_title_id(work, se.title_id_of_framework(fw) if fw else '')
        if fw is None:
            fw = Path(work, 'shell-framework', f'DmGame{tid}.framework')

        game_name = ''
        manifest_p = fw / 'game.manifest.json'
        if manifest_p.is_file():
            try:
                data = json.loads(manifest_p.read_text(encoding='utf-8'))
                if isinstance(data, dict):
                    game_name = str(data.get('name') or '').strip()
            except Exception:
                pass
        if not game_name:
            fallback_name = (
                getattr(self, '_fast_refresh_game_name', '')
                if getattr(self, '_is_fast_refresh', False)
                else (lib.clean_game_name(self.base_path) if self.base_path else '')
            )
            game_name = (
                lib.GameFolder.profile_name(tid, self.engine_path)
                or fallback_name
                or tid
            )

        def on_stage(stage_name: str, state: str) -> None:
            for st in self.stages:
                if st.name == stage_name:
                    st.state = state
                    self.stagesChanged.emit()
                    return
            self.stages.append(Stage(name=stage_name, state=state))
            self.stagesChanged.emit()

        py = self.python_path or sys.executable
        picked = self.artwork.custom_paths.get(tid.upper())
        if getattr(self, '_defer_shell_export', False):
            if not fw.is_dir():
                folder = fw.parent.name or 'shell-framework'
                return False, self.t('shell.noFramework', game_name, folder)
            tid_norm = tid.strip().upper() if re.fullmatch(r'[0-9A-Fa-f]{16}', tid.strip()) else tid.strip()
            se.sweep_discarded(se.frameworks_mirror(self.shell_cache_path))
            shell_lib = se.ShellLibrary.load(self.shell_cache_path)
            trimmed_custom = se.normalize_custom_bundle_id(self.export_bundle_id)
            if not trimmed_custom or se.is_valid_bundle_id(trimmed_custom):
                shell_lib.export_bundle_id = trimmed_custom
            shell_lib.add(se.ShellGame(title_id=tid_norm, name=game_name, framework=str(fw)))
            se.mirror_frameworks(shell_lib, self.shell_cache_path, log=self.log)
            shell_lib.drop_missing()
            for g_item in shell_lib.games:
                if g_item.title_id == tid_norm:
                    se.place_banner(g_item.title_id, g_item.framework, banners_dir=self.artwork.banners_dir, picked=picked)
            try:
                shell_lib.save(self.shell_cache_path)
            except OSError as e:
                return False, self.t('shell.projectFailed', str(e))
            self._record_library_ios_completion(tid, name=game_name)
            pbc.clean_work_dir(work, remove_extracted_romfs=False, remove_shell_framework=False)
            exported_ids = {g.title_id.upper() for g in se.ShellLibrary.load(self.shell_cache_path).games}
            if tid.upper() in exported_ids:
                pbc.clean_built_framework_container(fw)
            return True, ''

        ok, out_ipa, msg, _notes = se.export_shell(
            root=self.shell_cache_path,
            repo=self.engine_path,
            framework=fw,
            title_id=tid,
            name=game_name,
            python_exe=py,
            banners_dir=self.artwork.banners_dir,
            picked_artwork=picked,
            custom_bundle_id=self.export_bundle_id,
            t_func=self.t,
            log=self.log,
            stage_cb=on_stage,
        )
        if ok:
            self.ipa_path = out_ipa
            self._record_library_ios_completion(tid, name=game_name)
            pbc.clean_work_dir(work, remove_extracted_romfs=False, remove_shell_framework=False)
            exported_ids = {g.title_id.upper() for g in se.ShellLibrary.load(self.shell_cache_path).games}
            if tid.upper() in exported_ids:
                pbc.clean_built_framework_container(fw)
            msg = self._with_replace_old_img_reminder(msg)
        return ok, msg

    def _export_standalone_framework(
        self,
        title_id: str | None = None,
        *,
        out_dir: str = '',
        fallback_name: str = '',
    ) -> tuple[bool, str]:
        """Atomically export `DmGame<TID>.framework` to the output folder without building a shell IPA."""
        import uuid
        from .win import shell_export as se

        work = getattr(self, 'effective_work_dir', '')
        fw = se.built_framework(work)
        tid = self._verified_title_id(work, (se.title_id_of_framework(fw) if fw else '') or (title_id or ''))
        if fw is None:
            fw = Path(work, 'shell-framework', f'DmGame{tid}.framework')
        if not fw.is_dir():
            folder = fw.parent.name or 'shell-framework'
            game_name = fallback_name or tid
            return False, self.t('shell.noFramework', game_name, folder)

        tid_up = tid.strip().upper() if re.fullmatch(r'[0-9A-Fa-f]{16}', tid.strip()) else tid.strip()
        target_out = out_dir or self.out_dir or (
            self.game_folder.folder
            if self.game_folder is not None
            else (str(Path(self.base_path).parent) if self.base_path else '')
        )
        if not target_out:
            target_out = str(Path(work).parent)
        dest = Path(lib.game_framework_path(target_out, tid_up))
        dest.parent.mkdir(parents=True, exist_ok=True)
        suffix = uuid.uuid4().hex[:8]
        tmp_dest = dest.parent / f'.{dest.name}.tmp-{suffix}'
        old_dest = dest.parent / f'.{dest.name}.old-{suffix}'

        def _remove_path(path: Path) -> None:
            if os.path.islink(path) or os.path.isfile(path):
                try:
                    os.unlink(path)
                except OSError:
                    pass
            elif os.path.lexists(path):
                shutil.rmtree(path, ignore_errors=True)

        replaced = False
        try:
            shutil.copytree(fw, tmp_dest, symlinks=True)
            picked = self.artwork.custom_paths.get(tid_up)
            se.place_banner(tid_up, str(tmp_dest), banners_dir=self.artwork.banners_dir, picked=picked)
            if os.path.lexists(dest):
                os.replace(dest, old_dest)
            os.replace(tmp_dest, dest)
            replaced = True
        except (OSError, RuntimeError, ValueError) as e:
            if os.path.lexists(old_dest):
                _remove_path(dest)
                try:
                    os.replace(old_dest, dest)
                except OSError:
                    pass
            return False, self.t('shell.exportFailed', str(e))
        finally:
            _remove_path(tmp_dest)
            if replaced:
                _remove_path(old_dest)

        self.ipa_path = str(dest)
        self._record_library_ios_completion(tid_up, name=fallback_name)
        pbc.clean_work_dir(work, remove_extracted_romfs=False, remove_shell_framework=False)
        pbc.clean_built_framework_container(fw)
        return True, self._with_replace_old_img_reminder(self.t('shell.frameworkExportDone', str(dest)))

    def _record_library_ios_completion(self, title_id: str | None = None, name: str = '') -> None:
        inputs_map: dict[str, list[str]] = {}
        if getattr(self, '_is_fast_refresh', False):
            base_arg = ''
            out_arg = getattr(self, '_fast_refresh_out_dir', '') or self.out_dir
            name_arg = name or getattr(self, '_fast_refresh_game_name', '')
        else:
            if self.base_path:
                inputs_map['base'] = [self.base_path]
            if self.update_path:
                inputs_map['update'] = [self.update_path]
            if self.dlc_paths:
                inputs_map['dlc'] = list(self.dlc_paths)
            if self.keys_path:
                inputs_map['keys'] = [self.keys_path]
            base_arg = self.base_path
            out_arg = self.out_dir
            name_arg = name
        g = self.library.record_completed_ios(
            ipa_path=self.ipa_path,
            archive_path=self.archive_path,
            base_path=base_arg,
            output_dir=out_arg,
            inputs=inputs_map,
            repo_path=self.engine_path,
            title_id=title_id,
            name=name_arg,
            shell_root=self.shell_cache_path,
        )
        if g:
            self.artwork.request_banner_async(g.title_id)
        self._emit_library_changed()

    @staticmethod
    def _title_id(nsp: str) -> int | None:
        """The title ID from a dump's file name: bracketed [0100…] or a bare 16-digit ID."""
        return inputs.title_id(Path(nsp).name)


BuildModel = Model
