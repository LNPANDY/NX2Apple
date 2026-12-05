"""Main window mirroring the Mac SwiftUI launcher (Library / Builds / Settings + Hero + Sheets)."""
from __future__ import annotations

import os
import subprocess
import sys
import threading
import weakref
from pathlib import Path

from PySide6.QtCore import QPoint, QSize, QTimer, QUrl, Qt
from PySide6.QtGui import (
    QDesktopServices,
    QDragEnterEvent,
    QDropEvent,
    QFont,
    QIcon,
    QKeySequence,
    QMouseEvent,
    QPixmap,
    QShortcut,
)
from PySide6.QtWidgets import (
    QApplication,
    QComboBox,
    QDialog,
    QFileDialog,
    QFrame,
    QHBoxLayout,
    QLabel,
    QLineEdit,
    QMainWindow,
    QMenu,
    QMessageBox,
    QPlainTextEdit,
    QProgressBar,
    QPushButton,
    QScrollArea,
    QSizePolicy,
    QStackedWidget,
    QToolButton,
    QVBoxLayout,
    QWidget,
)

from . import build_failure as bf
from . import build_queue as bq
from . import features as feat
from . import inputs
from . import library as lib
from . import platform_util as pu
from . import refresh_flow as rf
from . import seed_compression as sc
from . import style
from .amiibo_dialog import AmiiboDialog
from .app_update import APP_VERSION
from .build_notes import TEXT, TITLE, stale_reason
from .i18n import Lang
from .model import Dep, DepState, Model
from .seed_compression_dialog import SeedCompressionDialog
from .sheets import (
    CheatsDialog,
    DefenderPromptDialog,
    DeleteGameDialog,
    DriveSelectDialog,
    FreeSpaceDialog,
    OnboardingDialog,
)
from .widgets import (
    BuildLogHighlighter,
    CardGroup,
    CardPageHeading,
    CenteredColumnWidget,
    DropOverlayWidget,
    ElidedLabel,
    GameCardWidget,
    HeroBannerWidget,
    HorizontalStripViewport,
    LauncherComboBox,
    LauncherSegmented,
    LauncherSwitch,
    StatusDot,
    install_keyboard_focus_filter,
    make_divider,
    render_svg_icon,
    render_svg_pixmap,
    svg_chevron_left,
    svg_chevron_right,
    svg_gamepad,
    svg_settings,
    svg_win_close,
    svg_win_maximize,
    svg_win_minimize,
    svg_win_restore,
)


def _dot(color: str) -> QLabel:
    d = QLabel()
    d.setFixedSize(8, 8)
    d.setStyleSheet(f'background: {color}; border-radius: 4px;')
    return d


def _set_dot(d: QLabel, color: str) -> None:
    d.setStyleSheet(f'background: {color}; border-radius: 4px;')


class TopBarFrame(QFrame):
    """Custom frameless top bar using a balanced three-column QHBoxLayout so center navigation
    stays centered on wide windows and never overlaps trailing controls on narrow windows."""

    def __init__(self, parent: QWidget | None = None) -> None:
        super().__init__(parent)
        self.nav_container: QWidget | None = None
        self.search_box: QLineEdit | None = None
        self._drag_offset: QPoint | None = None

    def recenter_nav(self) -> None:
        if getattr(self, '_recentering', False):
            return
        lay = self.layout()
        if lay is not None:
            self._recentering = True
            try:
                lay.invalidate()
                lay.activate()
            finally:
                self._recentering = False

    def resizeEvent(self, event) -> None:
        super().resizeEvent(event)

    def mousePressEvent(self, event: QMouseEvent) -> None:
        if event.button() == Qt.LeftButton:
            win = self.window()
            wh = win.windowHandle() if win else None
            if wh is not None and hasattr(wh, 'startSystemMove'):
                if wh.startSystemMove():
                    event.accept()
                    return
            if win is not None and not win.isMaximized():
                self._drag_offset = event.globalPosition().toPoint() - win.frameGeometry().topLeft()
                event.accept()
                return
        super().mousePressEvent(event)

    def mouseMoveEvent(self, event: QMouseEvent) -> None:
        if self._drag_offset is not None and (event.buttons() & Qt.LeftButton):
            win = self.window()
            if win is not None and not win.isMaximized():
                win.move(event.globalPosition().toPoint() - self._drag_offset)
                event.accept()
                return
        super().mouseMoveEvent(event)

    def mouseReleaseEvent(self, event: QMouseEvent) -> None:
        self._drag_offset = None
        super().mouseReleaseEvent(event)

    def mouseDoubleClickEvent(self, event: QMouseEvent) -> None:
        if event.button() == Qt.LeftButton:
            win = self.window()
            if hasattr(win, '_toggle_maximize_window'):
                win._toggle_maximize_window()
                event.accept()
                return
        super().mouseDoubleClickEvent(event)


def _notify_win_queue_changed(win_ref: weakref.ReferenceType[MainWindow]) -> None:
    w = win_ref()
    if w is not None and not getattr(w, '_window_closed', False):
        try:
            w._on_refresh_queue_changed()
        except RuntimeError:
            pass


def _cleanup_destroyed_window(
    win_ref: weakref.ReferenceType[MainWindow],
    bridge_ref: weakref.ReferenceType[rf._MainThreadBridge],
    queue_ref: weakref.ReferenceType[rf.RefreshQueueManager],
) -> None:
    w = win_ref()
    if w is not None:
        w._window_closed = True
        w._img_probing = False
        w._assess_gen += 1
        w._img_probe_gen += 1
        w._seed_compress_scan_gen += 1
    b = bridge_ref()
    if b is not None:
        b.mark_dead()
    q = queue_ref()
    if q is not None:
        q.unbind()


class MainWindow(QMainWindow):
    def __init__(self, model: Model, *, perform_startup_checks: bool = True) -> None:
        super().__init__()
        self.m = model
        self.m.ask_folder = lambda title: QFileDialog.getExistingDirectory(
            self, title, str(Path.home())
        )
        self.m.ask_file = self._ask_metal_archive
        self.m.ask_sdk_archive = self._ask_sdk_archive
        self.setWindowTitle(f'NX2Apple v{APP_VERSION}')
        self.setWindowFlags(
            Qt.Window
            | Qt.FramelessWindowHint
            | Qt.WindowSystemMenuHint
            | Qt.WindowMinMaxButtonsHint
        )
        icon_file = Path(__file__).resolve().parent / 'assets' / 'app_icon.png'
        if icon_file.is_file():
            self.setWindowIcon(QIcon(str(icon_file)))
        self.resize(1080, 800)
        self.setMinimumSize(820, 440)
        self.setAcceptDrops(True)
        style.ensure_app_theme()
        self.setStyleSheet(style.STYLESHEET)

        self._current_page = 'library'
        self._last_main_page = 'library'
        self._failed = False
        self._library_filter = 'owned'  # 'owned' or 'built'
        self._search_query = ''
        self._drive_folder = ''
        self._drive_status: tuple[str, str, str] | None = None
        self._options_expanded = True
        self._deps_expanded = True
        self._log_expanded = False
        self._stale_shader_reason: str = ''
        self._deps_sig: tuple | None = None
        self._dep_row_widgets: dict[str, dict] = {}
        self._onboarding_checked = False
        self._onboarding_dialog: OnboardingDialog | None = None
        self._perform_startup_checks = perform_startup_checks
        self._seed_compress_checked = False
        self._seed_compress_scan_gen = 0
        self._seed_compress_scanning = False
        self._seed_compress_summary: sc.SeedScanSummary | None = None
        self._seed_compress_notice_kind: str = ''
        self._seed_compress_dialog: SeedCompressionDialog | None = None
        self._window_closed = False
        self._assess_gen = 0
        self._assess_sig: tuple | None = None
        self._assessments: dict[str, rf.GameRefreshAssessment] = {}
        self._img_probe_gen = 0
        self._img_probing = False
        self._assess_bridge = rf._MainThreadBridge(self)
        win_ref = weakref.ref(self)
        self.refresh_queue = rf.RefreshQueueManager(
            self.m,
            on_state_changed=lambda: _notify_win_queue_changed(win_ref),
        )
        bridge_ref = weakref.ref(self._assess_bridge)
        queue_ref = weakref.ref(self.refresh_queue)
        self.destroyed.connect(
            lambda *_args: _cleanup_destroyed_window(win_ref, bridge_ref, queue_ref)
        )

        root = QWidget()
        root.setObjectName('root')
        self.setCentralWidget(root)
        root_col = QVBoxLayout(root)
        root_col.setContentsMargins(0, 0, 0, 0)
        root_col.setSpacing(0)

        # 1. Top Navigation Bar (64px, frameless with built-in Min/Max/Close & centered nav)
        self.top_bar = self._build_top_bar()
        root_col.addWidget(self.top_bar)

        # 2. Engine Sync / Failure Banner + Stale Shader Banner (below top bar)
        self.engine_banner = self._build_engine_banner()
        root_col.addWidget(self.engine_banner)
        self.stale_shader_banner = self._build_stale_shader_banner()
        root_col.addWidget(self.stale_shader_banner)

        # 3. Main Scrollable Workspace
        # `self.scroll` is the ONLY QScrollArea in MainWindow (hosting Library, Builds and Settings),
        # so `w.findChild(QScrollArea)` always returns `self.scroll`, and Library scrolls cleanly at high DPI.
        self.stack = QStackedWidget()
        self.scroll = QScrollArea()
        self.scroll.setWidgetResizable(True)
        self.scroll.setHorizontalScrollBarPolicy(Qt.ScrollBarAlwaysOff)
        scroll_body = QWidget()
        self.scroll_col = QVBoxLayout(scroll_body)
        self.scroll_col.setContentsMargins(0, 0, 0, 0)
        self.scroll_col.setSpacing(0)

        self.library_page = self._build_library_page()
        self.builds_page = self._build_builds_page()
        self.settings_page = self._build_settings_page()
        self.scroll_col.addWidget(self.library_page, 1)
        self.scroll_col.addWidget(self.builds_page)
        self.scroll_col.addWidget(self.settings_page)
        self.scroll.setWidget(scroll_body)

        self.stack.addWidget(self.scroll)
        root_col.addWidget(self.stack, 1)

        # 4. Bottom Global Activity Bar
        self.activity_bar = self._build_activity_bar()
        root_col.addWidget(self.activity_bar)

        # 5. Full-window drag & drop overlay
        self.drop_overlay = DropOverlayWidget(self.m.t('drop.hint'), root)

        # Connect model signals (tracked so closeEvent breaks Python bound-method cycles cleanly)
        self._model_connections: list[tuple[object, object]] = []
        for sig_name, slot in (
            ('depsChanged', self._refresh_deps),
            ('repoChanged', self._refresh_all),
            ('stagesChanged', self._refresh_stages),
            ('runningChanged', self._refresh_running),
            ('logAppended', self._append_log),
            ('finished', self._on_finished),
            ('appUpdateFound', self._on_app_update),
            ('appRelaunching', QApplication.quit),
            ('libraryChanged', self._refresh_library),
            ('driveCopyStateChanged', self._refresh_install_card),
            ('driveCopyProgress', self._on_drive_copy_progress),
            ('driveCopyFinished', self._on_drive_copy_finished),
            ('upstreamStateChanged', self._on_upstream_state_changed),
            ('queueChanged', self._refresh_queue_card),
            ('queueBatchCompleted', self._on_queue_batch_completed),
            ('deviceStateChanged', self._refresh_install_card),
            ('deviceProgress', self._on_device_progress),
            ('deviceFinished', self._on_device_finished),
        ):
            sig = getattr(self.m, sig_name, None)
            if sig is not None:
                sig.connect(slot)
                self._model_connections.append((sig, slot))

        if self.m.log_path:
            self._append_log(self.m.t('log.at', str(self.m.log_path)) + '\n\n')

        self._setup_shortcuts()
        install_keyboard_focus_filter(self)
        self._switch_page('library')

        self._refresh_all()
        if perform_startup_checks:
            for g in self.m.library.games:
                self.m.artwork.request_banner_async(g.title_id)
            self.m.check_upstream_updates()

        self._init_timer = QTimer(self)
        self._init_timer.setSingleShot(True)
        self._init_timer.timeout.connect(self.m.check_deps)
        if perform_startup_checks:
            self._init_timer.start(50)

    # ================================================================ Top Bar & Window Controls

    def _toggle_maximize_window(self) -> None:
        if self.isMaximized():
            self.showNormal()
            self.max_win_btn.setIcon(render_svg_icon(svg_win_maximize(), 14))
        else:
            self.showMaximized()
            self.max_win_btn.setIcon(render_svg_icon(svg_win_restore(), 14))

    def _setup_shortcuts(self) -> None:
        self._shortcuts: list[QShortcut] = []
        for seq, handler in (
            (QKeySequence('Ctrl+F'), self._focus_search),
            (QKeySequence('Ctrl+1'), lambda: self._switch_page('library')),
            (QKeySequence('Ctrl+2'), lambda: self._switch_page('builds')),
            (QKeySequence('Ctrl+,'), lambda: self._switch_page('settings')),
            (QKeySequence(Qt.Key_Escape), self._handle_escape),
        ):
            sc = QShortcut(seq, self)
            sc.activated.connect(handler)
            self._shortcuts.append(sc)

    def _focus_search(self) -> None:
        if self._current_page != 'library':
            self._switch_page('library')
        self.search_input.setFocus(Qt.ShortcutFocusReason)
        self.search_input.selectAll()

    def _handle_escape(self) -> None:
        if getattr(self, '_eng_popup', None) is not None and self._eng_popup.isVisible():
            self._eng_popup.close()
            return
        if self.search_input.hasFocus() or self.search_input.text():
            self.search_input.clear()
            self.search_input.clearFocus()
            return
        if self._current_page == 'settings':
            self._switch_page(self._last_main_page or 'library')

    def _build_top_bar(self) -> TopBarFrame:
        bar = TopBarFrame()
        bar.setObjectName('topBar')
        bar.setFixedHeight(64)
        row = QHBoxLayout(bar)
        row.setContentsMargins(20, 0, 14, 0)
        row.setSpacing(12)

        # Left column: Brand (App Icon + NX2Apple), balanced against right column
        left_slot = QWidget(bar)
        left_slot.setSizePolicy(QSizePolicy.Ignored, QSizePolicy.Preferred)
        left_lay = QHBoxLayout(left_slot)
        left_lay.setContentsMargins(0, 0, 0, 0)
        left_lay.setSpacing(10)
        self.app_icon_lbl = QLabel()
        self.app_icon_lbl.setFixedSize(26, 26)
        icon_file = Path(__file__).resolve().parent / 'assets' / 'app_icon.png'
        if icon_file.is_file():
            pm = QPixmap(str(icon_file))
            if not pm.isNull():
                self.app_icon_lbl.setPixmap(
                    pm.scaled(26, 26, Qt.KeepAspectRatio, Qt.SmoothTransformation)
                )
        left_lay.addWidget(self.app_icon_lbl)
        self.title_label = QLabel('NX2Apple')
        self.title_label.setStyleSheet('font-size: 16pt; font-weight: 800; color: #ffffff;')
        self.title_label.setMinimumWidth(0)
        left_lay.addWidget(self.title_label)
        left_lay.addStretch(1)
        row.addWidget(left_slot, 1)

        # Center column: dual-pill segmented navigation (Library | Builds)
        nav_host = QWidget(bar)
        nav_host.setSizePolicy(QSizePolicy.Preferred, QSizePolicy.Preferred)
        nav_wrap = QHBoxLayout(nav_host)
        nav_wrap.setContentsMargins(0, 0, 0, 0)
        nav_wrap.setSpacing(0)
        self.nav_seg = LauncherSegmented(
            [
                ('library', self.m.t('nav.library')),
                ('builds', self.m.t('nav.builds')),
            ],
            selected='library',
        )
        self.nav_seg.changed.connect(self._switch_page)
        nav_wrap.addWidget(self.nav_seg)
        bar.nav_container = nav_host
        row.addWidget(nav_host, 0, Qt.AlignCenter)

        # Right column: flexible Search + Settings icon button + Update pill + SVG Window controls
        right_slot = QWidget(bar)
        right_slot.setSizePolicy(QSizePolicy.Ignored, QSizePolicy.Preferred)
        right_lay = QHBoxLayout(right_slot)
        right_lay.setContentsMargins(0, 0, 0, 0)
        right_lay.setSpacing(8)
        right_lay.addStretch(1)

        self.search_input = QLineEdit()
        self.search_input.setObjectName('searchField')
        self.search_input.setPlaceholderText(self.m.t('library.search'))
        self.search_input.setMinimumWidth(104)
        self.search_input.setMaximumWidth(188)
        self.search_input.setSizePolicy(QSizePolicy.Expanding, QSizePolicy.Fixed)
        self.search_input.setClearButtonEnabled(True)
        self.search_input.textChanged.connect(self._on_search_changed)
        bar.search_box = self.search_input
        right_lay.addWidget(self.search_input)

        self.settings_btn = QPushButton('')
        self.settings_btn.setObjectName('iconBtn')
        self.settings_btn.setFixedSize(34, 34)
        self.settings_btn.setIconSize(QSize(18, 18))
        self.settings_btn.setIcon(render_svg_icon(svg_settings(style.MUTED), 18))
        self.settings_btn.setToolTip(self.m.t('nav.settings'))
        self.settings_btn.setAccessibleName(self.m.t('nav.settings'))
        self.settings_btn.setCursor(Qt.PointingHandCursor)
        self.settings_btn.clicked.connect(lambda: self._switch_page('settings'))
        right_lay.addWidget(self.settings_btn)

        self.update_btn = QPushButton('')
        self.update_btn.setObjectName('creamPill')
        self.update_btn.hide()
        right_lay.addWidget(self.update_btn)

        self.lang_btn = QPushButton(self.m.lang.toggle_label)
        self.lang_btn.setFixedWidth(92)
        self.lang_btn.clicked.connect(self.m.toggle_lang)
        self.lang_btn.hide()   # Language selection lives in Settings -> App -> Language, matching the Mac SwiftUI top bar

        # Built-in Frameless Window Controls (vector SVG icons)
        win_ctrl_wrap = QHBoxLayout()
        win_ctrl_wrap.setContentsMargins(4, 0, 0, 0)
        win_ctrl_wrap.setSpacing(2)

        self.min_win_btn = QPushButton('')
        self.min_win_btn.setObjectName('winCtrlBtn')
        self.min_win_btn.setFixedSize(34, 28)
        self.min_win_btn.setIconSize(QSize(14, 14))
        self.min_win_btn.setIcon(render_svg_icon(svg_win_minimize(), 14))
        self.min_win_btn.setAccessibleName('Minimize')
        self.min_win_btn.setCursor(Qt.PointingHandCursor)
        self.min_win_btn.clicked.connect(self.showMinimized)
        win_ctrl_wrap.addWidget(self.min_win_btn)

        self.max_win_btn = QPushButton('')
        self.max_win_btn.setObjectName('winCtrlBtn')
        self.max_win_btn.setFixedSize(34, 28)
        self.max_win_btn.setIconSize(QSize(14, 14))
        self.max_win_btn.setIcon(render_svg_icon(svg_win_maximize(), 14))
        self.max_win_btn.setAccessibleName('Maximize')
        self.max_win_btn.setCursor(Qt.PointingHandCursor)
        self.max_win_btn.clicked.connect(self._toggle_maximize_window)
        win_ctrl_wrap.addWidget(self.max_win_btn)

        self.close_win_btn = QPushButton('')
        self.close_win_btn.setObjectName('winCloseBtn')
        self.close_win_btn.setFixedSize(34, 28)
        self.close_win_btn.setIconSize(QSize(14, 14))
        self.close_win_btn.setIcon(render_svg_icon(svg_win_close(), 14))
        self.close_win_btn.setAccessibleName('Close')
        self.close_win_btn.setCursor(Qt.PointingHandCursor)
        self.close_win_btn.clicked.connect(self.close)
        win_ctrl_wrap.addWidget(self.close_win_btn)

        right_lay.addLayout(win_ctrl_wrap)
        row.addWidget(right_slot, 1)

        return bar

    def _switch_page(self, page_id: str) -> None:
        self._current_page = page_id
        if page_id in ('library', 'builds'):
            self._last_main_page = page_id
        self.library_page.setVisible(page_id == 'library')
        self.builds_page.setVisible(page_id == 'builds')
        self.settings_page.setVisible(page_id == 'settings')
        self.stack.setCurrentIndex(0)
        self.scroll.verticalScrollBar().setValue(0)
        self.nav_seg.set_selected(page_id if page_id in ('library', 'builds') else '')
        is_settings = page_id == 'settings'
        target_btn_name = 'iconBtnActive' if is_settings else 'iconBtn'
        self.settings_btn.setIcon(
            render_svg_icon(svg_settings(style.ACCENT if is_settings else style.MUTED), 18)
        )
        if self.settings_btn.objectName() != target_btn_name:
            self.settings_btn.setObjectName(target_btn_name)
            st = self.settings_btn.style()
            if st is not None:
                st.unpolish(self.settings_btn)
                st.polish(self.settings_btn)
        self.search_input.setVisible(page_id == 'library')
        self.top_bar.recenter_nav()
        self._refresh_activity_bar()
        if page_id == 'library':
            self._refresh_library()

    # ================================================================ Engine Banner

    def _build_engine_banner(self) -> QFrame:
        box = QFrame()
        box.setObjectName('bannerCard')
        box.setContentsMargins(28, 8, 28, 0)
        col = QVBoxLayout(box)
        col.setContentsMargins(16, 12, 16, 12)
        col.setSpacing(6)
        self.engine_sync_label = QLabel()
        self.engine_sync_label.setWordWrap(True)
        col.addWidget(self.engine_sync_label)
        self.engine_fail_what = QLabel()
        self.engine_fail_what.setStyleSheet('font-weight: 700;')
        self.engine_fail_what.setWordWrap(True)
        col.addWidget(self.engine_fail_what)
        self.engine_fail_next = QLabel()
        self.engine_fail_next.setObjectName('muted')
        self.engine_fail_next.setWordWrap(True)
        col.addWidget(self.engine_fail_next)
        row = QHBoxLayout()
        self.engine_retry_btn = QPushButton()
        self.engine_retry_btn.clicked.connect(lambda: self.m.sync_engine())
        row.addWidget(self.engine_retry_btn)
        row.addStretch(1)
        col.addLayout(row)
        box.hide()
        return box

    def _refresh_engine_banner(self) -> None:
        f = self.m.engine_failure
        if self.m.engine_syncing:
            self.engine_sync_label.setText(self.m.t('engine.syncing'))
            self.engine_sync_label.show()
            self.engine_fail_what.hide()
            self.engine_fail_next.hide()
            self.engine_retry_btn.hide()
            self.engine_banner.show()
        elif f is not None:
            self.engine_sync_label.hide()
            self.engine_fail_what.setText(self.m.t(f.what_key))
            self.engine_fail_next.setText(self.m.t(f.next_key))
            self.engine_retry_btn.setText(self.m.t('fail.retry'))
            self.engine_fail_what.show()
            self.engine_fail_next.show()
            self.engine_retry_btn.show()
            self.engine_banner.show()
        else:
            self.engine_banner.hide()

    def _build_stale_shader_banner(self) -> QWidget:
        wrap = QWidget()
        wlay = QVBoxLayout(wrap)
        wlay.setContentsMargins(24, 8, 24, 0)
        wlay.setSpacing(0)
        box = QFrame()
        box.setObjectName('staleShaderBanner')
        lay = QHBoxLayout(box)
        lay.setContentsMargins(16, 10, 12, 10)
        lay.setSpacing(12)
        lay.addWidget(StatusDot(style.AMBER, size=8))
        col = QVBoxLayout()
        col.setSpacing(2)
        self.stale_shader_title = QLabel('')
        self.stale_shader_title.setObjectName('rowTitle')
        self.stale_shader_body = QLabel('')
        self.stale_shader_body.setObjectName('muted')
        self.stale_shader_body.setWordWrap(True)
        col.addWidget(self.stale_shader_title)
        col.addWidget(self.stale_shader_body)
        lay.addLayout(col, 1)
        self.stale_shader_dismiss_btn = QPushButton('')
        self.stale_shader_dismiss_btn.setObjectName('iconBtn')
        self.stale_shader_dismiss_btn.setFixedSize(28, 28)
        self.stale_shader_dismiss_btn.setIconSize(QSize(12, 12))
        self.stale_shader_dismiss_btn.setIcon(render_svg_icon(svg_win_close(style.MUTED), 12))
        self.stale_shader_dismiss_btn.setToolTip(self.m.t('library.dismissSkipped'))
        self.stale_shader_dismiss_btn.setAccessibleName(self.m.t('library.dismissSkipped'))
        self.stale_shader_dismiss_btn.setCursor(Qt.PointingHandCursor)
        self.stale_shader_dismiss_btn.clicked.connect(self._dismiss_stale_shader_banner)
        lay.addWidget(self.stale_shader_dismiss_btn)
        wlay.addWidget(box)
        wrap.hide()
        return wrap

    def _show_stale_shader_banner(self, reason: str) -> None:
        self._stale_shader_reason = reason
        self.stale_shader_title.setText(self.m.t(TITLE))
        self.stale_shader_body.setText(self.m.t(TEXT[reason]))
        self.stale_shader_banner.show()

    def _dismiss_stale_shader_banner(self) -> None:
        self._stale_shader_reason = ''
        self.stale_shader_banner.hide()

    # ================================================================ Page 0: Library

    def _build_library_page(self) -> QWidget:
        page = QWidget()
        lay = QVBoxLayout(page)
        lay.setContentsMargins(0, 0, 0, 0)
        lay.setSpacing(0)

        self.lib_stack = QStackedWidget()

        # 0A: Empty Library Welcome State (mirrors emptyLibrary in LauncherView+Library.swift)
        empty = QWidget()
        ecol = QVBoxLayout(empty)
        ecol.setContentsMargins(40, 60, 40, 60)
        ecol.setSpacing(14)
        ecol.addStretch(1)

        icon_badge = QFrame()
        icon_badge.setObjectName('emptyLibBadge')
        icon_badge.setFixedSize(84, 84)
        icon_badge.setStyleSheet(
            'QFrame#emptyLibBadge {'
            ' background: rgba(255, 240, 214, 0.08);'
            ' border: 1px solid rgba(255, 240, 214, 0.22);'
            ' border-radius: 42px;'
            '}'
        )
        ib_lay = QVBoxLayout(icon_badge)
        ib_lay.setContentsMargins(0, 0, 0, 0)
        self.empty_lib_icon = QLabel()
        self.empty_lib_icon.setAlignment(Qt.AlignCenter)
        self.empty_lib_icon.setStyleSheet('background: transparent; border: none;')
        self.empty_lib_icon.setPixmap(render_svg_pixmap(svg_gamepad(style.ACCENT), 42))
        ib_lay.addWidget(self.empty_lib_icon)
        ecol.addWidget(icon_badge, 0, Qt.AlignHCenter)

        self.lib_welcome_title = QLabel(self.m.t('library.welcome'))
        self.lib_welcome_title.setAlignment(Qt.AlignCenter)
        self.lib_welcome_title.setStyleSheet('font-size: 26pt; font-weight: 800; color: #ffffff;')
        ecol.addWidget(self.lib_welcome_title)

        self.lib_welcome_note = QLabel(self.m.t('library.welcomeNote'))
        self.lib_welcome_note.setObjectName('pageNote')
        self.lib_welcome_note.setAlignment(Qt.AlignCenter)
        self.lib_welcome_note.setWordWrap(True)
        ecol.addWidget(self.lib_welcome_note)
        ecol.addSpacing(10)

        btn_row = QHBoxLayout()
        btn_row.addStretch(1)
        self.lib_first_build_btn = QPushButton('+ ' + self.m.t('library.firstBuild'))
        self.lib_first_build_btn.setObjectName('primary')
        self.lib_first_build_btn.setCursor(Qt.PointingHandCursor)
        self.lib_first_build_btn.clicked.connect(lambda: self._switch_page('builds'))
        btn_row.addWidget(self.lib_first_build_btn)

        self.lib_choose_folder_btn = QPushButton(self.m.t('library.chooseFolder'))
        self.lib_choose_folder_btn.setCursor(Qt.PointingHandCursor)
        self.lib_choose_folder_btn.clicked.connect(self._pick_library_folder)
        btn_row.addWidget(self.lib_choose_folder_btn)
        btn_row.addStretch(1)
        ecol.addLayout(btn_row)
        ecol.addStretch(1)
        self.lib_stack.addWidget(empty)

        # 0B: Populated Library (Hero showcase + Collection horizontal strip)
        pop = QWidget()
        pcol = QVBoxLayout(pop)
        pcol.setContentsMargins(0, 0, 0, 0)
        pcol.setSpacing(0)

        self.hero = HeroBannerWidget()
        self.hero.primaryClicked.connect(self._on_hero_primary)
        self.hero.manageClicked.connect(self._show_manage_menu)
        self.hero.refreshClicked.connect(self._on_hero_refresh_clicked)
        self.hero.batchRefreshClicked.connect(self._on_hero_batch_refresh_clicked)
        pcol.addWidget(self.hero, 1)

        # Collection section below Hero
        coll_wrap = QWidget()
        ccol = QVBoxLayout(coll_wrap)
        ccol.setContentsMargins(36, 14, 36, 20)
        ccol.setSpacing(12)

        chead = QHBoxLayout()
        chead.setSpacing(14)
        self.coll_title_lbl = QLabel(self.m.t('library.collection'))
        self.coll_title_lbl.setStyleSheet('font-size: 18px; font-weight: 800;')
        chead.addWidget(self.coll_title_lbl)

        self.coll_filter_seg = LauncherSegmented(
            [('owned', self.m.t('filter.owned')), ('built', self.m.t('filter.built'))],
            selected='owned',
        )
        self.coll_filter_seg.changed.connect(self._on_library_filter_changed)
        chead.addWidget(self.coll_filter_seg)

        self.coll_count_lbl = QLabel('')
        self.coll_count_lbl.setObjectName('muted')
        chead.addWidget(self.coll_count_lbl)
        chead.addStretch(1)

        self.coll_batch_refresh_btn = QPushButton(self.m.t('library.refresh.batchBtnIdle'))
        self.coll_batch_refresh_btn.setObjectName('ghost')
        self.coll_batch_refresh_btn.setCursor(Qt.PointingHandCursor)
        self.coll_batch_refresh_btn.clicked.connect(self._on_hero_batch_refresh_clicked)
        self.coll_batch_refresh_btn.hide()
        chead.addWidget(self.coll_batch_refresh_btn)

        self.rescan_lib_btn = QPushButton(self.m.t('library.rescan'))
        self.rescan_lib_btn.setObjectName('ghost')
        self.rescan_lib_btn.clicked.connect(self._rescan_library)
        chead.addWidget(self.rescan_lib_btn)

        self.scroll_left_btn = QPushButton('')
        self.scroll_left_btn.setObjectName('iconBtn')
        self.scroll_left_btn.setFixedSize(32, 32)
        self.scroll_left_btn.setIconSize(QSize(14, 14))
        self.scroll_left_btn.setIcon(render_svg_icon(svg_chevron_left(), 14))
        self.scroll_left_btn.setToolTip(self.m.t('library.scrollBack'))
        self.scroll_left_btn.setAccessibleName(self.m.t('library.scrollBack'))
        self.scroll_left_btn.setCursor(Qt.PointingHandCursor)
        self.scroll_left_btn.clicked.connect(lambda: self._scroll_collection(-1))

        self.scroll_right_btn = QPushButton('')
        self.scroll_right_btn.setObjectName('iconBtn')
        self.scroll_right_btn.setFixedSize(32, 32)
        self.scroll_right_btn.setIconSize(QSize(14, 14))
        self.scroll_right_btn.setIcon(render_svg_icon(svg_chevron_right(), 14))
        self.scroll_right_btn.setToolTip(self.m.t('library.scrollForward'))
        self.scroll_right_btn.setAccessibleName(self.m.t('library.scrollForward'))
        self.scroll_right_btn.setCursor(Qt.PointingHandCursor)
        self.scroll_right_btn.clicked.connect(lambda: self._scroll_collection(1))

        chead.addWidget(self.scroll_left_btn)
        chead.addWidget(self.scroll_right_btn)
        ccol.addLayout(chead)

        self._coll_offset = 0
        self._ensure_selected_card_visible = False
        self.coll_viewport = HorizontalStripViewport(height=176)
        self.coll_viewport.overflowChanged.connect(self._sync_collection_scroll_arrows)
        self.coll_strip = self.coll_viewport.strip
        self.coll_strip_layout = self.coll_viewport.strip_layout
        ccol.addWidget(self.coll_viewport)

        pcol.addWidget(coll_wrap)
        self.lib_stack.addWidget(pop)

        lay.addWidget(self.lib_stack, 1)

        self.skipped_wrap = QWidget()
        sw_lay = QVBoxLayout(self.skipped_wrap)
        sw_lay.setContentsMargins(36, 0, 36, 14)
        sw_lay.setSpacing(0)
        self.skipped_banner = QFrame()
        self.skipped_banner.setObjectName('skippedBanner')
        self.skipped_banner.setStyleSheet(
            'QFrame#skippedBanner {'
            ' background: rgba(255, 189, 56, 0.08);'
            ' border: 1px solid rgba(255, 189, 56, 0.25);'
            ' border-radius: 12px;'
            '}'
        )
        sb_lay = QHBoxLayout(self.skipped_banner)
        sb_lay.setContentsMargins(14, 9, 14, 9)
        sb_lay.setSpacing(10)
        self.skipped_dot = _dot(style.AMBER)
        sb_lay.addWidget(self.skipped_dot)
        self.skipped_lbl = QLabel('')
        self.skipped_lbl.setWordWrap(True)
        self.skipped_lbl.setStyleSheet(f'color: {style.TEXT}; font-size: 12.5px;')
        sb_lay.addWidget(self.skipped_lbl, 1)
        self.skipped_btn = QPushButton(self.m.t('library.skippedDetails'))
        self.skipped_btn.setCursor(Qt.PointingHandCursor)
        self.skipped_btn.clicked.connect(self._show_skipped_files_dialog)
        sb_lay.addWidget(self.skipped_btn)
        self.skipped_dismiss_btn = QPushButton('')
        self.skipped_dismiss_btn.setObjectName('iconBtn')
        self.skipped_dismiss_btn.setFixedSize(28, 28)
        self.skipped_dismiss_btn.setIconSize(QSize(12, 12))
        self.skipped_dismiss_btn.setIcon(render_svg_icon(svg_win_close(style.MUTED), 12))
        self.skipped_dismiss_btn.setCursor(Qt.PointingHandCursor)
        self.skipped_dismiss_btn.setToolTip(self.m.t('library.dismissSkipped'))
        self.skipped_dismiss_btn.setAccessibleName(self.m.t('library.dismissSkipped'))
        self.skipped_dismiss_btn.clicked.connect(self._dismiss_skipped_banner)
        sb_lay.addWidget(self.skipped_dismiss_btn)
        sw_lay.addWidget(self.skipped_banner)
        self.skipped_wrap.hide()
        lay.addWidget(self.skipped_wrap)
        return page

    def _dismiss_skipped_banner(self) -> None:
        dismiss_fn = getattr(self.m.library, 'dismiss_skipped_banner', None)
        if callable(dismiss_fn):
            dismiss_fn()
        self._refresh_library()

    def _show_skipped_files_dialog(self) -> None:
        skipped = list(getattr(self.m.library, 'skipped_files', []))
        if not skipped:
            return
        lines: list[str] = []
        for item in skipped:
            if item.kind == 'orphan':
                lines.append('• ' + self.m.t('library.skippedOrphan', item.name))
            else:
                lines.append('• ' + self.m.t('library.skippedArchive', item.name))
        box = QMessageBox(
            QMessageBox.Icon.Information,
            self.m.t('library.skippedTitle'),
            '\n'.join(lines),
            parent=self,
        )
        box.exec()

    @staticmethod
    def _library_build_tier(game: lib.LibraryGame, building_title_id: str = '') -> int:
        if game.has_app:
            return 0
        if game.is_ready_for_ios:
            return 1
        if game.has_any_build or (building_title_id and game.title_id.upper() == building_title_id) or bool(game.app_path):
            return 2
        return 3

    def _filtered_games(self) -> list[lib.LibraryGame]:
        games = list(self.m.library.games)
        if self._library_filter == 'built':
            games = [g for g in games if g.has_any_build]
        if self._search_query:
            q = self._search_query.lower()
            games = [g for g in games if q in g.name.lower() or q in g.title_id.lower()]
        building_tid = (self.m.build_key or '').upper() if getattr(self.m, 'running', False) else ''
        return sorted(games, key=lambda g: self._library_build_tier(g, building_tid))

    def _refresh_library(self) -> None:
        self._refresh_defender()
        self.lib_welcome_title.setText(self.m.t('library.welcome'))
        self.lib_welcome_note.setText(self.m.t('library.welcomeNote'))
        self.lib_first_build_btn.setText('+ ' + self.m.t('library.firstBuild'))
        self.lib_choose_folder_btn.setText(self.m.t('library.chooseFolder'))
        self.coll_title_lbl.setText(self.m.t('library.collection'))
        self.coll_filter_seg.set_items(
            [('owned', self.m.t('filter.owned')), ('built', self.m.t('filter.built'))],
            selected=self._library_filter,
        )
        self.rescan_lib_btn.setText(self.m.t('library.rescan'))
        self.scroll_left_btn.setToolTip(self.m.t('library.scrollBack'))
        self.scroll_left_btn.setAccessibleName(self.m.t('library.scrollBack'))
        self.scroll_right_btn.setToolTip(self.m.t('library.scrollForward'))
        self.scroll_right_btn.setAccessibleName(self.m.t('library.scrollForward'))

        skipped = list(getattr(self.m.library, 'skipped_files', []))
        show_skipped = (
            self.m.library.shows_skipped_banner
            if hasattr(self.m.library, 'shows_skipped_banner')
            else bool(skipped)
        )
        if skipped and show_skipped:
            self.skipped_lbl.setText(self.m.t('library.skippedBanner', len(skipped)))
            self.skipped_btn.setText(self.m.t('library.skippedDetails'))
            self.skipped_dismiss_btn.setToolTip(self.m.t('library.dismissSkipped'))
            self.skipped_dismiss_btn.setAccessibleName(self.m.t('library.dismissSkipped'))
            self.skipped_wrap.show()
        else:
            self.skipped_wrap.hide()

        if not self.m.library.games:
            self.coll_batch_refresh_btn.hide()
            self.lib_stack.setCurrentIndex(0)
            return

        self.lib_stack.setCurrentIndex(1)
        filtered = self._filtered_games()
        self.coll_count_lbl.setText(self.m.t('library.gameCount', len(filtered)))

        sel = self.m.library.selected
        if sel not in filtered and filtered:
            sel = filtered[0]
            self.m.library.select(sel.title_id)

        if sel:
            is_sel_building = bool(self.m.running and self.m.build_key.upper() == sel.title_id.upper())
            if is_sel_building:
                st_text = self.m.t('library.building')
                st_color = style.AMBER
                p_label = self.m.t('library.viewBuild')
                p_en = True
            elif sel.has_app and sel.is_ready_for_ios:
                st_text = self.m.t('library.readyMacAndIOS')
                st_color = style.GREEN
                p_label = self.m.t('library.play' if not pu.IS_WIN else 'install.reveal')
                p_en = True
            elif sel.has_app:
                st_text = self.m.t('library.ready')
                st_color = style.GREEN
                p_label = self.m.t('library.play' if not pu.IS_WIN else 'install.reveal')
                p_en = True
            elif sel.is_ready_for_ios:
                st_text = self.m.t('library.readyIOS')
                st_color = style.GREEN
                p_label = self.m.t('install.reveal')
                p_en = True
            else:
                st_text = self.m.t('library.notBuilt')
                st_color = style.NEUTRAL_DOT
                p_label = self.m.t('library.setUpBuild')
                p_en = not self.m.running

            sub_parts = [sel.title_id]
            if sel.has_app:
                sub_parts.append(sel.app_path)
            elif sel.has_ipa:
                sub_parts.append(sel.ipa_path)
            elif sel.has_ios_app:
                sub_parts.append(sel.ios_app_path)
            elif sel.inputs.get('base'):
                sub_parts.append(sel.inputs['base'][0])

            badge_txt, ref_lbl, batch_lbl, ref_note, ref_en = self._compute_hero_refresh_strings(
                sel,
                is_building=is_sel_building,
            )

            art = self.m.artwork.image_path(sel.title_id, self.m.engine_path)
            self.hero.set_data(
                title_id=sel.title_id,
                title=sel.name,
                subtitle='  ·  '.join(sub_parts),
                status_text=st_text,
                status_color=st_color,
                primary_label=p_label,
                primary_enabled=p_en,
                manage_label=self.m.t('library.manage'),
                image_path=art,
                is_switch2=sel.is_switch2(self.m.engine_path),
                switch2_label=self.m.t('switch2.badge'),
                update_badge_text=badge_txt,
                refresh_label=ref_lbl,
                batch_refresh_label=batch_lbl,
                refresh_note=ref_note,
                refresh_enabled=ref_en,
                batch_refresh_enabled=True,
            )

        self._update_coll_batch_refresh_btn()
        self._schedule_refresh_assessments()

        # Rebuild horizontal strip
        while self.coll_strip_layout.count():
            it = self.coll_strip_layout.takeAt(0)
            w_old = it.widget()
            if w_old:
                w_old.hide()
                w_old.setParent(None)
                w_old.deleteLater()

        selected_card: GameCardWidget | None = None
        if not filtered:
            no_lbl = QLabel(self.m.t('library.noResults'))
            no_lbl.setObjectName('muted')
            self.coll_strip_layout.addWidget(no_lbl)
        else:
            for g in filtered:
                dot_c = style.GREEN if g.has_any_build else style.NEUTRAL_DOT
                art = self.m.artwork.image_path(g.title_id, self.m.engine_path)
                is_sel = sel is not None and g.title_id == sel.title_id
                card = GameCardWidget(
                    title_id=g.title_id,
                    title=g.name,
                    image_path=art,
                    selected=is_sel,
                    dot_color=dot_c,
                    is_switch2=g.is_switch2(self.m.engine_path),
                    switch2_label=self.m.t('switch2.badge'),
                )
                if is_sel:
                    selected_card = card
                card.clicked.connect(self._on_card_selected)
                card.doubleClicked.connect(self._on_card_double_clicked)
                card.navigateRequested.connect(self._on_card_keyboard_nav)
                self.coll_strip_layout.addWidget(card)
        self.coll_strip_layout.addStretch(1)
        self.coll_viewport.sync_strip(
            ensure_visible=selected_card if self._ensure_selected_card_visible else None
        )
        self._sync_collection_scroll_arrows(self.coll_viewport.has_overflow())
        self._ensure_selected_card_visible = False

    def _sync_collection_scroll_arrows(self, has_overflow: bool) -> None:
        self.scroll_left_btn.setVisible(bool(has_overflow))
        self.scroll_right_btn.setVisible(bool(has_overflow))

    def _on_card_keyboard_nav(self, from_title_id: str, direction: int) -> None:
        filtered = self._filtered_games()
        if not filtered:
            return
        from_key = from_title_id.upper()
        cur_idx = next(
            (i for i, g in enumerate(filtered) if g.title_id.upper() == from_key),
            None,
        )
        if cur_idx is None:
            sel = self.m.library.selected
            cur_idx = next(
                (i for i, g in enumerate(filtered) if sel is not None and g.title_id == sel.title_id),
                0,
            )
        next_idx = max(0, min(len(filtered) - 1, cur_idx + direction))
        target_tid = filtered[next_idx].title_id
        self._coll_offset = next_idx
        self._ensure_selected_card_visible = True
        self.m.library.select(target_tid)
        self._refresh_library()
        for i in range(self.coll_strip_layout.count()):
            w = self.coll_strip_layout.itemAt(i).widget()
            if isinstance(w, GameCardWidget) and w.title_id.upper() == target_tid.upper():
                w.setFocus(Qt.TabFocusReason)
                break

    def _on_card_selected(self, title_id: str) -> None:
        self._ensure_selected_card_visible = True
        self.m.library.select(title_id)
        self._refresh_library()

    def _on_card_double_clicked(self, title_id: str) -> None:
        self.m.library.select(title_id)
        g = self.m.library.selected
        if g:
            self.m.load_game_from_library(g)
            self._switch_page('builds')

    def _on_hero_primary(self) -> None:
        g = self.m.library.selected
        if not g:
            return
        if self.m.running and self.m.build_key.upper() == g.title_id.upper():
            self._switch_page('builds')
            return
        if g.has_app and not pu.IS_WIN:
            try:
                subprocess.Popen(['open', g.app_path])
            except OSError:
                pu.reveal(g.app_path)
            return
        rev = g.primary_reveal_path or (g.app_path if g.has_app else '')
        if rev:
            pu.reveal(rev)
        else:
            self.m.load_game_from_library(g)
            self._switch_page('builds')

    def _update_coll_batch_refresh_btn(self) -> None:
        if not self.m.library.games:
            self.coll_batch_refresh_btn.hide()
            return
        cnt = sum(
            1 for g in self.m.library.games
            if (a := self._assessments.get(g.title_id.upper())) is not None and not a.is_up_to_date
        )
        if cnt > 0:
            self.coll_batch_refresh_btn.setText(self.m.t('library.refresh.batchBtn', cnt))
            self.coll_batch_refresh_btn.setStyleSheet(
                'color: #ffbd38; border: 1px solid rgba(255, 189, 56, 0.45); border-radius: 9px; padding: 5px 12px; font-weight: 600;'
            )
        else:
            self.coll_batch_refresh_btn.setText(self.m.t('library.refresh.batchBtnIdle'))
            self.coll_batch_refresh_btn.setStyleSheet('')
        self.coll_batch_refresh_btn.setToolTip(self.m.t('batchRefresh.title'))
        self.coll_batch_refresh_btn.show()

    def _compute_hero_refresh_strings(
        self,
        sel: lib.LibraryGame,
        *,
        is_building: bool,
    ) -> tuple[str, str, str, str, bool]:
        sel_a = self._assessments.get(sel.title_id.upper())
        if is_building or sel_a is None or sel_a.is_up_to_date:
            return ('', '', '', '', True)

        if sel_a.state in ('specific_fast', 'specific_full'):
            badge_txt = self.m.t('library.refresh.badgeVersion', sel_a.version_label)
        else:
            badge_txt = self.m.t('library.refresh.badgeGeneral')

        has_mac = bool(sel.has_app)
        has_ios = bool(sel.is_ready_for_ios)
        if not has_mac and not has_ios:
            has_mac = True
        is_fast = (has_mac and sel_a.can_fast_mac) or (has_ios and (sel_a.can_fast_ios or sel_a.needs_img_guide_ios))
        if has_mac and has_ios:
            btn_key = 'library.refresh.singleFastBoth' if is_fast else 'library.refresh.singleRebuildBoth'
        elif has_mac:
            btn_key = 'library.refresh.singleFastMac' if is_fast else 'library.refresh.singleRebuildMac'
        else:
            btn_key = 'library.refresh.singleFastIOS' if is_fast else 'library.refresh.singleRebuildIOS'
        ver_txt = sel_a.version_label or rf.release_base_version(APP_VERSION)
        ref_lbl = f'{self.m.t(btn_key)} {ver_txt}'.strip()

        if not sel_a.has_usable_seed and sel_a.missing_original_package:
            ref_note = self.m.t('library.refresh.noteNeedRomOnce')
        elif sel_a.state == 'specific_fast':
            ref_note = self.m.t('library.refresh.noteSpecificFast', sel.name or sel.title_id, sel_a.version_label)
        elif sel_a.state == 'specific_full' or (not sel_a.can_fast_any and not sel_a.has_usable_seed):
            ref_note = self.m.t('library.refresh.noteSpecificFull')
        else:
            ref_note = self.m.t('library.refresh.noteGeneral')

        ref_en = bool(sel_a.can_fast_any or sel_a.needs_img_guide_ios or not sel_a.missing_original_package)
        return (badge_txt, ref_lbl, '', ref_note, ref_en)

    def _schedule_refresh_assessments(self) -> None:
        if self._window_closed:
            return
        built_games = [g for g in self.m.library.games if g.has_any_build]
        eng_path = self.m.engine_path
        if not built_games or not eng_path or not os.path.isdir(eng_path):
            self._assess_sig = None
            if self._assessments:
                self._assessments = {}
            return

        sig = (
            eng_path,
            self.m.shell_cache_path,
            self.m.out_dir,
            self.m.keys_path,
            tuple(
                (
                    g.title_id,
                    g.name,
                    g.app_path,
                    g.ipa_path,
                    g.archive_path,
                    g.ios_app_path,
                    g.output_dir,
                    g.built_chain_tag,
                    g.last_built_at,
                )
                for g in built_games
            ),
        )
        if sig == self._assess_sig:
            return
        self._assess_sig = sig
        self._assess_gen += 1
        gen = self._assess_gen
        bridge = self._assess_bridge
        shell_cache = self.m.shell_cache_path
        def_out = self.m.out_dir
        def_keys = self.m.keys_path
        snapshot = list(built_games)

        def worker() -> None:
            computed: dict[str, rf.GameRefreshAssessment] = {}
            for g in snapshot:
                if self._window_closed or gen != self._assess_gen or bridge.is_dead:
                    return
                try:
                    computed[g.title_id.upper()] = rf.assess_library_game(
                        g,
                        engine_path=eng_path,
                        shell_cache_path=shell_cache,
                        default_out_dir=def_out,
                        default_keys_path=def_keys,
                    )
                except Exception:
                    continue

            if self._window_closed or gen != self._assess_gen or bridge.is_dead:
                return

            def apply() -> None:
                if self._window_closed or gen != self._assess_gen or bridge.is_dead:
                    return
                try:
                    self._assessments = computed
                    sel = self.m.library.selected
                    if sel is not None:
                        is_bld = bool(self.m.running and self.m.build_key.upper() == sel.title_id.upper())
                        badge_txt, ref_lbl, batch_lbl, ref_note, ref_en = self._compute_hero_refresh_strings(
                            sel,
                            is_building=is_bld,
                        )
                        self.hero.update_badge.setText(badge_txt)
                        self.hero.update_badge.setVisible(bool(badge_txt))
                        self.hero.refresh_btn.setText(ref_lbl)
                        self.hero.refresh_btn.setEnabled(ref_en)
                        self.hero.refresh_btn.setVisible(bool(ref_lbl))
                        self.hero.batch_refresh_btn.setText(batch_lbl)
                        self.hero.batch_refresh_btn.setVisible(bool(batch_lbl))
                        self.hero.refresh_note_lbl.setText(ref_note)
                        self.hero.refresh_note_lbl.setVisible(bool(ref_note))
                    self._update_coll_batch_refresh_btn()
                except RuntimeError:
                    return

            try:
                bridge.safe_emit(apply)
            except RuntimeError:
                pass

        threading.Thread(target=worker, daemon=True).start()

    def _build_queue_items_for_game(
        self,
        game: lib.LibraryGame,
        assessment: rf.GameRefreshAssessment,
        *,
        external_img_path: str | None = None,
        force_full_ios: bool = False,
    ) -> list[rf.RefreshQueueItem]:
        out_d = rf._resolve_game_out_dir(game, self.m.out_dir)
        base_in = (game.inputs.get('base') or [''])[0]
        upd_in = (game.inputs.get('update') or [''])[0]
        dlc_in = tuple(game.inputs.get('dlc') or ())
        keys_in = (game.inputs.get('keys') or [''])[0] or self.m.keys_path

        items: list[rf.RefreshQueueItem] = []
        if game.has_app:
            can_fast_m = assessment.can_fast_mac
            if can_fast_m or not assessment.missing_original_package:
                items.append(rf.RefreshQueueItem(
                    title_id=game.title_id,
                    target='mac-app',
                    fast_refresh=can_fast_m,
                    game_name=game.name,
                    out_dir=out_d,
                    existing_app_path=game.app_path,
                    base_path=base_in,
                    update_path=upd_in,
                    dlc_paths=dlc_in,
                    keys_path=keys_in,
                ))
        if game.is_ready_for_ios:
            can_fast_i = False if force_full_ios else (assessment.can_fast_ios or bool(external_img_path))
            if can_fast_i or not assessment.missing_original_package:
                items.append(rf.RefreshQueueItem(
                    title_id=game.title_id,
                    target='ios',
                    fast_refresh=can_fast_i,
                    game_name=game.name,
                    out_dir=out_d,
                    external_img_path=external_img_path,
                    base_path=base_in,
                    update_path=upd_in,
                    dlc_paths=dlc_in,
                    keys_path=keys_in,
                ))
        return items

    def _enqueue_and_open_builds(self, items: list[rf.RefreshQueueItem]) -> None:
        if not items:
            return
        self._failed = False
        self._stale_shaders_shown = False
        self._dismiss_stale_shader_banner()
        self.footer.setText('')
        self.refresh_queue.enqueue_many(items)
        self._switch_page('builds')
        self.refresh_queue.start_if_idle()

    def _on_hero_refresh_clicked(self) -> None:
        if self.m.running:
            self._switch_page('builds')
            return
        if self._img_probing:
            return
        sel = self.m.library.selected
        if sel is None:
            return
        assessment = self._assessments.get(sel.title_id.upper())
        if assessment is None or assessment.is_up_to_date:
            return

        if sel.is_ready_for_ios and assessment.needs_img_guide_ios:
            drive_dir = self._drive_folder
            if drive_dir and os.path.isdir(drive_dir):
                self._img_probing = True
                self._img_probe_gen += 1
                gen = self._img_probe_gen
                bridge = self._assess_bridge
                self.hero.refresh_btn.setEnabled(False)
                tid = sel.title_id.upper()
                exp_id = assessment.expected_romfs_identity

                def probe_worker() -> None:
                    hit = rf.scan_drive_for_matching_img(drive_dir, tid, exp_id)
                    if self._window_closed or bridge.is_dead:
                        return

                    def apply_probe() -> None:
                        if gen == self._img_probe_gen:
                            self._img_probing = False
                        if self._window_closed or gen != self._img_probe_gen or bridge.is_dead:
                            return
                        try:
                            cur_sel = self.m.library.selected
                            if cur_sel is not None and cur_sel.title_id.upper() == tid:
                                self.hero.refresh_btn.setEnabled(True)
                            if self.m.running or cur_sel is None or cur_sel.title_id.upper() != tid:
                                return
                            if hit:
                                q_items = self._build_queue_items_for_game(cur_sel, assessment, external_img_path=hit)
                                self._enqueue_and_open_builds(q_items)
                            else:
                                self._open_missing_img_dialog(cur_sel, assessment)
                        except RuntimeError:
                            return

                    try:
                        bridge.safe_emit(apply_probe)
                    except RuntimeError:
                        pass

                threading.Thread(target=probe_worker, daemon=True).start()
                return

            self._open_missing_img_dialog(sel, assessment)
            return

        q_items = self._build_queue_items_for_game(sel, assessment)
        self._enqueue_and_open_builds(q_items)

    def _open_missing_img_dialog(
        self,
        game: lib.LibraryGame,
        assessment: rf.GameRefreshAssessment,
    ) -> None:
        dlg = rf.MissingImgGuideDialog(
            self.m,
            game,
            assessment,
            drive_folder=self._drive_folder,
            parent=self,
        )
        if dlg.exec() != QDialog.DialogCode.Accepted:
            return
        if dlg.chosen_action == 'fast_with_img' and dlg.selected_img_path:
            q_items = self._build_queue_items_for_game(
                game,
                assessment,
                external_img_path=dlg.selected_img_path,
            )
            self._enqueue_and_open_builds(q_items)
        elif dlg.chosen_action == 'full_rebuild':
            q_items = self._build_queue_items_for_game(
                game,
                assessment,
                force_full_ios=True,
            )
            self._enqueue_and_open_builds(q_items)

    def _on_hero_batch_refresh_clicked(self) -> None:
        entries: list[rf.BatchRefreshEntry] = []
        for g in self.m.library.games:
            a = self._assessments.get(g.title_id.upper())
            if a is not None and not a.is_up_to_date:
                entries.append(rf.BatchRefreshEntry(
                    game=g,
                    assessment=a,
                    out_dir=rf._resolve_game_out_dir(g, self.m.out_dir),
                ))
        dlg = rf.BatchRefreshDialog(self.m, entries, parent=self)
        if dlg.exec() != QDialog.DialogCode.Accepted:
            return
        chosen = dlg.chosen_items()
        if chosen:
            self._enqueue_and_open_builds(chosen)

    def _on_refresh_queue_changed(self) -> None:
        self._refresh_activity_bar()

    def _cancel_active_and_queued_builds(self) -> None:
        self.refresh_queue.cancel_all()
        bq_store = getattr(self.m, 'build_queue', None)
        if bq_store is not None and (
            bq_store.active or bq_store.running_entry is not None or bq_store.finalizing_shell
        ):
            bq_store.stop_queue()
        if self.m.running:
            self.m.cancel_build()

    def _show_manage_menu(self, anchor: QWidget) -> None:
        g = self.m.library.selected
        if not g:
            return
        menu = QMenu(self)

        act_build = menu.addAction(self.m.t('library.buildAgain') if g.has_any_build else self.m.t('build.startGame'))
        act_build.triggered.connect(lambda: (self.m.load_game_from_library(g), self._switch_page('builds')))

        act_cheats = menu.addAction(self.m.t('cheats.menu'))
        act_cheats.triggered.connect(lambda: self._open_library_cheats(g))

        act_amiibo = menu.addAction(self.m.t('amiibo.menuButton'))
        act_amiibo.triggered.connect(lambda: self._open_library_amiibo(g))

        act_art = menu.addAction(self.m.t('library.changeArtwork'))
        act_art.triggered.connect(lambda: self._pick_custom_artwork(g))

        if self.m.artwork.has_custom(g.title_id):
            act_reset_art = menu.addAction(self.m.t('library.resetArtwork'))
            act_reset_art.triggered.connect(lambda: (self.m.artwork.clear_custom(g.title_id), self._refresh_library()))

        target_reveal = g.primary_reveal_path or ((g.inputs.get('base') or [''])[0])
        if target_reveal and os.path.exists(target_reveal):
            act_reveal = menu.addAction(self.m.t('install.reveal'))
            act_reveal.triggered.connect(lambda: pu.reveal(target_reveal))

        act_free = menu.addAction(self.m.t('free.menu'))
        act_free.triggered.connect(lambda: FreeSpaceDialog(self.m, g, self).exec())

        menu.addSeparator()

        act_remove = menu.addAction(self.m.t('library.remove'))
        act_remove.triggered.connect(lambda: self._confirm_remove_from_library(g))

        act_delete = menu.addAction(self.m.t('delete.menu'))
        act_delete.triggered.connect(lambda: self._delete_game_dialog(g))

        menu.exec(anchor.mapToGlobal(anchor.rect().bottomLeft()))

    def _confirm_remove_from_library(self, game: lib.LibraryGame) -> None:
        box = QMessageBox(self)
        box.setIcon(QMessageBox.Icon.Question)
        box.setWindowTitle(self.m.t('library.remove'))
        box.setText(self.m.t('library.removeQuestion'))
        box.setInformativeText(self.m.t('library.removeNote'))
        remove_btn = box.addButton(self.m.t('library.remove'), QMessageBox.ButtonRole.DestructiveRole)
        cancel_btn = box.addButton(self.m.t('fail.confirm.cancel'), QMessageBox.ButtonRole.RejectRole)
        box.setDefaultButton(cancel_btn)
        box.exec()
        if box.clickedButton() is remove_btn:
            self.m.library.remove(game.title_id)
            self._refresh_library()

    def _pick_custom_artwork(self, game: lib.LibraryGame) -> None:
        f, _ = QFileDialog.getOpenFileName(
            self,
            self.m.t('library.changeArtwork'),
            '',
            'Images (*.png *.jpg *.jpeg *.webp)',
        )
        if f:
            self.m.artwork.set_custom(game.title_id, f)
            self._refresh_library()

    def _delete_game_dialog(self, game: lib.LibraryGame) -> None:
        dlg = DeleteGameDialog(self.m, game, self)
        dlg.exec()
        if dlg.confirmed:
            self._refresh_library()

    def _on_library_filter_changed(self, flt: str) -> None:
        self._library_filter = flt
        self._refresh_library()

    def _on_search_changed(self, text: str) -> None:
        self._search_query = text.strip()
        if self._current_page == 'library':
            self._refresh_library()

    def _scroll_collection(self, direction: int) -> None:
        filtered = self._filtered_games()
        if not filtered:
            return
        sel = self.m.library.selected
        cur_idx = next(
            (i for i, g in enumerate(filtered) if sel is not None and g.title_id == sel.title_id),
            self._coll_offset,
        )
        self._coll_offset = max(0, min(max(0, len(filtered) - 1), cur_idx + direction))
        self._ensure_selected_card_visible = True
        self.m.library.select(filtered[self._coll_offset].title_id)
        self._refresh_library()

    def _pick_library_folder(self) -> None:
        d = QFileDialog.getExistingDirectory(
            self,
            self.m.t('library.folderTitle'),
            self.m.library.games_folder or str(Path.home()),
        )
        if d:
            self.m.library.set_games_folder(d, repo_path=self.m.engine_path, default_keys=self.m.keys_path)
            for g in self.m.library.games:
                self.m.artwork.request_banner_async(g.title_id)
            self._refresh_all()

    def _rescan_library(self) -> None:
        if not self.m.library.games_folder:
            self._pick_library_folder()
            return
        reset_fn = getattr(self.m.library, 'reset_skipped_banner_dismissal', None)
        if callable(reset_fn):
            reset_fn()
        self.m.library.rescan_games_folder(repo_path=self.m.engine_path, default_keys=self.m.keys_path)
        for g in self.m.library.games:
            self.m.artwork.request_banner_async(g.title_id)
        self._refresh_library()

    # ================================================================ Page 1: Builds

    def _build_builds_page(self) -> QWidget:
        body = CenteredColumnWidget(
            max_width=920,
            min_h_margin=28,
            top_margin=28,
            bottom_margin=36,
            spacing=20,
        )
        self.body_col = body.body_col

        # Page heading
        self.build_heading = CardPageHeading(self.m.t('build.heading'), self.m.t('build.intro'))
        self.body_col.addWidget(self.build_heading)

        self.running_setup = QToolButton()
        self.running_setup.setCheckable(True)
        self.running_setup.setToolButtonStyle(Qt.ToolButtonTextBesideIcon)
        self.running_setup.toggled.connect(self._refresh_build_inputs)
        self.body_col.addWidget(self.running_setup, 0, Qt.AlignLeft)

        # Engine Switcher Card at the top of Builds (nxnative built-in + downloadable upstreams)
        self.engine_group = self._build_engine_switcher_card()
        self.body_col.addWidget(self.engine_group)

        # Setup Hint Card (shown when repo or required deps are not ready)
        self.setup_hint_card = self._build_setup_hint_card()
        self.body_col.addWidget(self.setup_hint_card)

        # Card 1: Game Files (FilesCard)
        self.files_group = self._build_files_card()
        self.body_col.addWidget(self.files_group)

        # Card 2: Play on / Target & BC texture option (TargetCard)
        self.target_group = self._build_target_card()
        self.body_col.addWidget(self.target_group)

        # Card 3: Install or Export / Shared App vs One-Game IPA + Drive Copy (InstallCard)
        self.install_group = self._build_install_card()
        self.body_col.addWidget(self.install_group)

        # Card 4: Action Card
        self.action_group = self._build_action_card()
        self.body_col.addWidget(self.action_group)

        # Card 4.2: Top-level BuildFailureCard (promoted out of action_group to avoid nested boxes)
        self.failure_box = self._build_failure_card()
        self.body_col.addWidget(self.failure_box)

        # Card 4.5: Build Queue Card
        self.queue_card = bq.BuildQueueCard(self.m, self.m.build_queue)
        self.queue_card.selectGamesRequested.connect(self._open_queue_select_dialog)
        self.body_col.addWidget(self.queue_card)

        # Card 5: Progress Card
        self.stages_card = self._build_stages_card()
        self.body_col.addWidget(self.stages_card)

        # Card 6: Build Log Card (at the bottom of `self.scroll` so `test_build_failure.py` geometry checks pass)
        self.log_group = self._build_log_card()
        self.body_col.addWidget(self.log_group)

        self.body_col.addStretch(1)
        return body

    @staticmethod
    def _experimental_badge_style() -> str:
        return (
            f'QLabel {{ color: {style.AMBER}; background: rgba(255, 189, 56, 36); '
            f'border: 1px solid rgba(255, 189, 56, 92); border-radius: 9px; '
            f'padding: 1px 7px; font-size: 11px; font-weight: 600; }}'
        )

    def _build_engine_switcher_card(self) -> CardGroup:
        grp = CardGroup(title=self.m.t('engine.title'))
        self._eng_last_auto_rev = getattr(self.m, 'upstream_auto_switch_revision', 0)
        self._eng_popup: QFrame | None = None
        self._eng_popup_rows: dict[str, dict[str, object]] = {}

        row = QWidget()
        lay = QHBoxLayout(row)
        lay.setContentsMargins(18, 13, 18, 13)
        lay.setSpacing(12)
        self.eng_active_dot = _dot(style.GREEN)
        lay.addWidget(self.eng_active_dot)

        col = QVBoxLayout()
        col.setSpacing(3)
        title_row = QHBoxLayout()
        title_row.setContentsMargins(0, 0, 0, 0)
        title_row.setSpacing(7)
        self.eng_active_title = QLabel(self.m.t('engine.switcherTitle'))
        self.eng_active_title.setObjectName('rowTitle')
        self.eng_experimental_badge = QLabel(self.m.t('engine.experimental'))
        self.eng_experimental_badge.setStyleSheet(self._experimental_badge_style())
        self.eng_active_badge = QLabel(self.m.t('upstream.builtinBadge'))
        self.eng_active_badge.setObjectName('engVersionBadge')
        title_row.addWidget(self.eng_active_title)
        title_row.addWidget(self.eng_experimental_badge)
        title_row.addWidget(self.eng_active_badge)
        title_row.addStretch(1)

        self.eng_active_sub = QLabel(self.m.t('engine.switcherNote'))
        self.eng_active_sub.setObjectName('muted')
        self.eng_active_sub.setWordWrap(True)

        self.eng_status_lbl = QLabel('')
        self.eng_status_lbl.setStyleSheet(f'color: {style.AMBER}; font-size: 12px;')
        self.eng_status_lbl.setWordWrap(True)
        self.eng_status_lbl.setVisible(False)
        col.addLayout(title_row)
        col.addWidget(self.eng_active_sub)
        col.addWidget(self.eng_status_lbl)
        lay.addLayout(col, 1)

        self.eng_dropdown_btn = QPushButton('nxnative  ▾')
        self.eng_dropdown_btn.setMinimumWidth(168)
        self.eng_dropdown_btn.setCursor(Qt.PointingHandCursor)
        self.eng_dropdown_btn.clicked.connect(self._toggle_engine_dropdown)
        lay.addWidget(self.eng_dropdown_btn)
        grp.add_row(row)
        return grp

    def _ensure_engine_popup(self) -> QFrame:
        from . import upstream_store
        kinds = upstream_store.available_upstreams()
        if self._eng_popup is not None and tuple(self._eng_popup_rows.keys()) == kinds:
            return self._eng_popup

        if self._eng_popup is not None:
            self._eng_popup.close()
            self._eng_popup.deleteLater()
        self._eng_popup_rows.clear()

        popup = QFrame(self, Qt.Popup | Qt.FramelessWindowHint | Qt.NoDropShadowWindowHint)
        popup.setObjectName('engineDropdownPopup')
        popup.setFixedWidth(436)
        popup.setStyleSheet(
            f'QFrame#engineDropdownPopup {{ background: {style.SURFACE}; border: 1px solid {style.BORDER}; border-radius: 12px; }}'
            f'QFrame#engPopupRow {{ background: transparent; border-radius: 8px; }}'
            f'QFrame#engPopupRow[active="true"] {{ background: {style.CARD_HOVER}; border: 1px solid {style.BORDER}; border-radius: 8px; }}'
        )
        outer = QVBoxLayout(popup)
        outer.setContentsMargins(6, 6, 6, 6)
        outer.setSpacing(0)

        scroll = QScrollArea(popup)
        scroll.setWidgetResizable(True)
        scroll.setFrameShape(QFrame.NoFrame)
        scroll.setHorizontalScrollBarPolicy(Qt.ScrollBarAlwaysOff)
        scroll.setMaximumHeight(280)

        inner = QWidget()
        inner.setStyleSheet('background: transparent;')
        inner_lay = QVBoxLayout(inner)
        inner_lay.setContentsMargins(2, 2, 2, 2)
        inner_lay.setSpacing(4)

        for kind in kinds:
            item_frame = QFrame(inner)
            item_frame.setObjectName('engPopupRow')
            rlay = QHBoxLayout(item_frame)
            rlay.setContentsMargins(12, 9, 12, 9)
            rlay.setSpacing(10)

            dot = _dot(style.NEUTRAL_DOT)
            rlay.addWidget(dot)

            tcol = QVBoxLayout()
            tcol.setSpacing(3)
            hdr = QHBoxLayout()
            hdr.setContentsMargins(0, 0, 0, 0)
            hdr.setSpacing(6)
            title_lbl = QLabel(upstream_store.upstream_display_name(kind))
            title_lbl.setObjectName('rowTitle')
            badge_lbl = QLabel()
            badge_lbl.setObjectName('engVersionBadge')
            exp_badge = QLabel(self.m.t('engine.experimental'))
            exp_badge.setStyleSheet(self._experimental_badge_style())
            exp_badge.setVisible(not upstream_store.upstream_is_builtin(kind))
            hdr.addWidget(title_lbl)
            hdr.addWidget(badge_lbl)
            hdr.addWidget(exp_badge)
            hdr.addStretch(1)
            pbar = QProgressBar()
            pbar.setFixedHeight(6)
            pbar.setTextVisible(False)
            pbar.setVisible(False)
            sub_lbl = QLabel(self.m.t(upstream_store.upstream_note_key(kind)))
            sub_lbl.setObjectName('muted')
            sub_lbl.setWordWrap(True)
            tcol.addLayout(hdr)
            tcol.addWidget(pbar)
            tcol.addWidget(sub_lbl)
            rlay.addLayout(tcol, 1)

            upd_btn = QPushButton(self.m.t('upstream.update'))
            upd_btn.setCursor(Qt.PointingHandCursor)
            upd_btn.setVisible(False)
            upd_btn.setStyleSheet(
                f'QPushButton {{ background: {style.ACCENT}; color: {style.ACCENT_INK}; '
                f'border: none; border-radius: 11px; padding: 4px 10px; font-weight: 600; font-size: 11px; }}'
                f'QPushButton:hover {{ background: {style.ACCENT_HOVER}; }}'
                f'QPushButton:disabled {{ background: {style.ACCENT_DISABLED}; color: {style.MUTED}; }}'
            )
            upd_btn.clicked.connect(lambda _=False, k=kind: self.m.download_upstream(k))
            rlay.addWidget(upd_btn)

            check_lbl = QLabel('✓')
            check_lbl.setStyleSheet(f'color: {style.GREEN}; font-weight: 700; font-size: 13px; padding-right: 2px;')
            check_lbl.setVisible(False)
            rlay.addWidget(check_lbl)

            act_btn = QPushButton()
            act_btn.setMinimumWidth(104)
            act_btn.setCursor(Qt.PointingHandCursor)
            act_btn.clicked.connect(lambda _=False, k=kind: self._on_engine_popup_action(k))
            rlay.addWidget(act_btn)

            def _row_mouse_press(ev: QMouseEvent, k: str = kind) -> None:
                if ev.button() == Qt.LeftButton:
                    st_k, _f, _d = self.m.upstream_state(k)
                    if st_k in ('builtin', 'installed') and not self.m.running:
                        if self.m.select_upstream(k) and self._eng_popup is not None:
                            self._eng_popup.close()
                QFrame.mousePressEvent(item_frame, ev)

            item_frame.mousePressEvent = _row_mouse_press  # type: ignore[method-assign]
            inner_lay.addWidget(item_frame)
            self._eng_popup_rows[kind] = {
                'frame': item_frame,
                'dot': dot,
                'title': title_lbl,
                'exp_badge': exp_badge,
                'badge': badge_lbl,
                'bar': pbar,
                'sub': sub_lbl,
                'update_btn': upd_btn,
                'check': check_lbl,
                'btn': act_btn,
            }

        scroll.setWidget(inner)
        outer.addWidget(scroll)
        install_keyboard_focus_filter(popup)
        self._eng_popup = popup
        return popup

    @staticmethod
    def _style_version_badge(label: QLabel, *, highlighted: bool, selected_tint: bool = False) -> None:
        if highlighted:
            label.setStyleSheet(
                f'background: rgba(255, 240, 214, 0.14); color: {style.ACCENT}; '
                f'border: 1px solid rgba(255, 240, 214, 0.28); border-radius: 9px; '
                f'padding: 1px 6px; font-size: 10.5px; font-weight: 600;'
            )
        else:
            fg = style.ACCENT if selected_tint else style.MUTED
            label.setStyleSheet(
                f'background: {style.BTN}; color: {fg}; border: none; '
                f'border-radius: 9px; padding: 1px 6px; font-size: 10.5px; font-weight: 600;'
            )

    def _toggle_engine_dropdown(self) -> None:
        if self.m.running:
            return
        popup = self._ensure_engine_popup()
        if popup.isVisible():
            popup.close()
            return
        self.m.check_upstream_updates()
        self._refresh_engine_popup()
        popup.adjustSize()
        content_h = sum(
            w['frame'].sizeHint().height()  # type: ignore[union-attr]
            for w in self._eng_popup_rows.values()
        ) + max(0, len(self._eng_popup_rows) - 1) * 4 + 20
        popup.setFixedHeight(min(max(content_h, 64), 280))
        btn_bl = self.eng_dropdown_btn.mapToGlobal(QPoint(self.eng_dropdown_btn.width() - popup.width(), self.eng_dropdown_btn.height() + 6))
        popup.move(btn_bl)
        popup.show()

    def _on_engine_popup_action(self, kind: str) -> None:
        state_kind, _frac, _detail = self.m.upstream_state(kind)
        if state_kind in ('builtin', 'installed'):
            if self.m.select_upstream(kind) and self._eng_popup is not None:
                self._eng_popup.close()
        elif state_kind == 'not_installed' or state_kind == 'failed':
            self.m.download_upstream(kind)
        elif state_kind in ('downloading', 'extracting'):
            self.m.cancel_upstream_download(kind)

    def _on_upstream_state_changed(self) -> None:
        cur_rev = getattr(self.m, 'upstream_auto_switch_revision', 0)
        auto_switched = cur_rev != getattr(self, '_eng_last_auto_rev', 0)
        self._eng_last_auto_rev = cur_rev
        self._refresh_engine_switcher()
        self._refresh_running()
        if auto_switched and self._eng_popup is not None and self._eng_popup.isVisible():
            self._eng_popup.close()

    def _refresh_engine_popup(self) -> None:
        if self._eng_popup is None or not self._eng_popup_rows:
            return
        from . import upstream_store
        t = self.m.t
        active_kind = getattr(self.m, 'build_upstream', 'nxnative')
        for kind, refs in self._eng_popup_rows.items():
            frame: QFrame = refs['frame']  # type: ignore[assignment]
            dot: StatusDot = refs['dot']  # type: ignore[assignment]
            title_lbl: QLabel = refs['title']  # type: ignore[assignment]
            exp_badge: QLabel = refs['exp_badge']  # type: ignore[assignment]
            badge_lbl: QLabel = refs['badge']  # type: ignore[assignment]
            pbar: QProgressBar = refs['bar']  # type: ignore[assignment]
            sub_lbl: QLabel = refs['sub']  # type: ignore[assignment]
            upd_btn: QPushButton = refs['update_btn']  # type: ignore[assignment]
            check_lbl: QLabel = refs['check']  # type: ignore[assignment]
            btn: QPushButton = refs['btn']  # type: ignore[assignment]

            disp = upstream_store.upstream_display_name(kind)
            is_builtin = upstream_store.upstream_is_builtin(kind)
            exp_badge.setText(t('engine.experimental'))
            exp_badge.setVisible(not is_builtin)
            is_active = active_kind == kind
            st_kind, frac, detail = self.m.upstream_state(kind)

            frame.setProperty('active', 'true' if is_active else 'false')
            frame.style().unpolish(frame)
            frame.style().polish(frame)

            if st_kind in ('builtin', 'installed'):
                has_upd = self.m.upstream_has_update(kind)
                badge = self.m.upstream_version_badge(kind)
                tooltip = self.m.upstream_update_tooltip(kind)
                title_lbl.setText(disp)
                badge_lbl.setText(badge)
                badge_lbl.setVisible(True)
                self._style_version_badge(badge_lbl, highlighted=has_upd, selected_tint=is_active)
                badge_lbl.setToolTip(tooltip)
                frame.setToolTip(tooltip or t('upstream.activeBadge' if is_active else 'upstream.readySwitch'))
                _set_dot(dot, style.GREEN if is_active else style.NEUTRAL_DOT)
                pbar.setVisible(False)
                sub_lbl.setText(t(upstream_store.upstream_note_key(kind)))
                if has_upd:
                    upd_btn.setText(t('upstream.update'))
                    upd_btn.setToolTip(tooltip or t('upstream.update'))
                    upd_btn.setEnabled(not self.m.running)
                    upd_btn.setVisible(True)
                    check_lbl.setVisible(is_active)
                    btn.setVisible(False)
                else:
                    upd_btn.setVisible(False)
                    check_lbl.setVisible(False)
                    btn.setVisible(True)
                    btn.setText('✓  ' + t('upstream.activeBadge') if is_active else t('upstream.switchBtn'))
                    btn.setEnabled((not is_active) and (not self.m.running))
                frame.setCursor(Qt.PointingHandCursor if (not is_active and not self.m.running) else Qt.ArrowCursor)
            elif st_kind == 'downloading':
                title_lbl.setText(disp)
                badge_lbl.setVisible(False)
                upd_btn.setVisible(False)
                check_lbl.setVisible(False)
                btn.setVisible(True)
                frame.setToolTip('')
                _set_dot(dot, style.AMBER)
                pbar.setVisible(True)
                if frac is not None:
                    pbar.setRange(0, 1000)
                    pbar.setValue(int(round(max(0.0, min(frac, 1.0)) * 1000)))
                else:
                    pbar.setRange(0, 0)
                sub_lbl.setText(t('upstream.downloadingProgress', detail) if detail else t('upstream.downloading'))
                btn.setText(t('upstream.cancel'))
                btn.setEnabled(True)
                frame.setCursor(Qt.ArrowCursor)
            elif st_kind == 'extracting':
                title_lbl.setText(disp)
                badge_lbl.setVisible(False)
                upd_btn.setVisible(False)
                check_lbl.setVisible(False)
                btn.setVisible(True)
                frame.setToolTip('')
                _set_dot(dot, style.AMBER)
                pbar.setVisible(True)
                pbar.setRange(0, 0)
                sub_lbl.setText(t('upstream.extracting'))
                btn.setText(t('upstream.cancel'))
                btn.setEnabled(True)
                frame.setCursor(Qt.ArrowCursor)
            elif st_kind == 'failed':
                title_lbl.setText(disp)
                badge_lbl.setVisible(False)
                upd_btn.setVisible(False)
                check_lbl.setVisible(False)
                btn.setVisible(True)
                frame.setToolTip('')
                _set_dot(dot, style.AMBER)
                pbar.setVisible(False)
                sub_lbl.setText(t('upstream.downloadFailed' if detail == 'download' else 'upstream.extractFailed'))
                btn.setText(t('upstream.retry'))
                btn.setEnabled(not self.m.running)
                frame.setCursor(Qt.ArrowCursor)
            else:
                title_lbl.setText(disp)
                badge_lbl.setVisible(False)
                upd_btn.setVisible(False)
                check_lbl.setVisible(False)
                btn.setVisible(True)
                frame.setToolTip('')
                _set_dot(dot, style.NEUTRAL_DOT)
                pbar.setVisible(False)
                sub_lbl.setText(t(upstream_store.upstream_note_key(kind)))
                btn.setText(t('upstream.download'))
                btn.setEnabled(not self.m.running)
                frame.setCursor(Qt.ArrowCursor)

    def _refresh_engine_switcher(self) -> None:
        from . import upstream_store
        t = self.m.t
        self.engine_group.set_title(t('engine.title'))
        active_kind = getattr(self.m, 'build_upstream', 'nxnative')
        disp = upstream_store.upstream_display_name(active_kind)
        badge = self.m.upstream_version_badge(active_kind)
        has_upd = self.m.upstream_has_update(active_kind)
        tooltip = self.m.upstream_update_tooltip(active_kind)
        self.eng_active_title.setText(t('engine.switcherTitle'))
        self.eng_experimental_badge.setText(t('engine.experimental'))
        self.eng_active_sub.setText(t('engine.switcherNote'))
        self.eng_active_badge.setText(badge)
        self._style_version_badge(self.eng_active_badge, highlighted=has_upd)
        self.eng_active_badge.setToolTip(tooltip)

        status_line = ''
        for kind in upstream_store.available_upstreams():
            st_kind, _frac, detail = self.m.upstream_state(kind)
            if st_kind == 'downloading':
                prog = t('upstream.downloadingProgress', detail) if detail else t('upstream.downloading')
                status_line = f'{upstream_store.upstream_display_name(kind)} · {prog}'
                break
            if st_kind == 'extracting':
                status_line = f"{upstream_store.upstream_display_name(kind)} · {t('upstream.extracting')}"
                break
            if st_kind == 'failed' and not status_line:
                msg = t('upstream.downloadFailed' if detail == 'download' else 'upstream.extractFailed')
                status_line = f'{upstream_store.upstream_display_name(kind)} · {msg}'

        _set_dot(self.eng_active_dot, style.AMBER if status_line else style.GREEN)
        self.eng_status_lbl.setText(status_line)
        self.eng_status_lbl.setVisible(bool(status_line))
        self.eng_dropdown_btn.setText(f'{disp}  ▾')
        self.eng_dropdown_btn.setEnabled(not self.m.running)
        if self.m.running and self._eng_popup is not None and self._eng_popup.isVisible():
            self._eng_popup.close()
        if self._eng_popup is not None:
            self._refresh_engine_popup()
            if self._eng_popup.isVisible():
                content_h = sum(
                    w['frame'].sizeHint().height()  # type: ignore[union-attr]
                    for w in self._eng_popup_rows.values()
                ) + max(0, len(self._eng_popup_rows) - 1) * 4 + 20
                self._eng_popup.setFixedHeight(min(max(content_h, 64), 280))

    def _build_setup_hint_card(self) -> CardGroup:
        grp = CardGroup(title=self.m.t('section.setup'))
        r = QWidget()
        rl = QHBoxLayout(r)
        rl.setContentsMargins(18, 13, 18, 13)
        rl.setSpacing(12)
        self.setup_hint_dot = _dot(style.AMBER)
        rl.addWidget(self.setup_hint_dot)
        col = QVBoxLayout()
        col.setSpacing(2)
        self.setup_hint_title = QLabel(self.m.t('library.setupHint'))
        self.setup_hint_title.setObjectName('rowTitle')
        self.setup_hint_sub = QLabel('')
        self.setup_hint_sub.setObjectName('muted')
        self.setup_hint_sub.setWordWrap(True)
        col.addWidget(self.setup_hint_title)
        col.addWidget(self.setup_hint_sub)
        rl.addLayout(col, 1)
        self.setup_goto_btn = QPushButton(self.m.t('nav.settings'))
        self.setup_goto_btn.setObjectName('creamOutlinePill')
        self.setup_goto_btn.setMinimumWidth(148)
        self.setup_goto_btn.clicked.connect(lambda: self._switch_page('settings'))
        rl.addWidget(self.setup_goto_btn)
        grp.add_row(r)
        return grp

    def _build_files_card(self) -> CardGroup:
        grp = CardGroup(title=self.m.t('section.files'), footer=self.m.t('msg.workdirHint'))

        # Row 1: Game folder CTA (cream outline pill so build_btn remains the sole solid primary CTA)
        r_folder = QWidget()
        rf_lay = QHBoxLayout(r_folder)
        rf_lay.setContentsMargins(18, 14, 18, 14)
        rf_lay.setSpacing(12)
        self.folder_cta_dot = _dot(style.NEUTRAL_DOT)
        rf_lay.addWidget(self.folder_cta_dot)
        fcol = QVBoxLayout()
        fcol.setSpacing(2)
        self.folder_cta_title = QLabel(self.m.t('build.folderCTA') + ' · ' + self.m.t('data.note'))
        self.folder_cta_title.setObjectName('rowTitle')
        self.folder_cta_sub = QLabel(self.m.t('build.folderNote') + ' (' + self.m.t('data.folderHint') + ')')
        self.folder_cta_sub.setObjectName('muted')
        self.folder_cta_sub.setWordWrap(True)
        fcol.addWidget(self.folder_cta_title)
        fcol.addWidget(self.folder_cta_sub)
        rf_lay.addLayout(fcol, 1)
        self.pick_folder_btn = QPushButton(self.m.t('data.pickFolder'))
        self.pick_folder_btn.setObjectName('creamOutlinePill')
        self.pick_folder_btn.setMinimumWidth(148)
        self.pick_folder_btn.clicked.connect(self._pick_game_dir)
        rf_lay.addWidget(self.pick_folder_btn)
        grp.add_row(r_folder)
        grp.add_divider()

        self.input_rows: dict[str, dict] = {}

        # Row 2 & 3: Required slots (base, keys)
        for idx, (key, title_key, req, multi) in enumerate([
            ('base', 'data.base', True, False),
            ('keys', 'data.keys', True, False),
        ]):
            if idx > 0:
                grp.add_divider()
            grp.add_row(self._make_input_slot_row(key, title_key, req, multi))

        # KeyCheck live verification row (under prod.keys)
        self.keycheck_row = QWidget()
        kc_lay = QHBoxLayout(self.keycheck_row)
        kc_lay.setContentsMargins(38, 4, 18, 10)
        kc_lay.setSpacing(8)
        self.keycheck_dot = _dot(style.GREEN)
        self.keycheck_lbl = QLabel('')
        self.keycheck_lbl.setObjectName('muted')
        self.keycheck_lbl.setWordWrap(True)
        kc_lay.addWidget(self.keycheck_dot)
        kc_lay.addWidget(self.keycheck_lbl, 1)
        self.keycheck_row.hide()
        grp.add_row(self.keycheck_row)
        grp.add_divider()

        # Row 4: Disclosure for Updates & DLC (optional)
        disc_head = QWidget()
        dh_lay = QHBoxLayout(disc_head)
        dh_lay.setContentsMargins(18, 10, 18, 10)
        self.opt_toggle_btn = QPushButton('▾  ' + self.m.t('build.options'))
        self.opt_toggle_btn.setObjectName('ghost')
        self.opt_toggle_btn.clicked.connect(self._toggle_optional_inputs)
        dh_lay.addWidget(self.opt_toggle_btn)
        dh_lay.addStretch(1)
        grp.add_row(disc_head)

        self.opt_container = QWidget()
        opt_col = QVBoxLayout(self.opt_container)
        opt_col.setContentsMargins(0, 0, 0, 0)
        opt_col.setSpacing(0)
        opt_col.addWidget(self._make_input_slot_row('update', 'data.update', False, False))
        opt_col.addWidget(self._make_input_slot_row('dlc', 'data.dlc', False, True))
        grp.add_row(self.opt_container)
        grp.add_divider()

        # Row 5: Output folder (build.saveTo)
        out_row = QWidget()
        or_lay = QHBoxLayout(out_row)
        or_lay.setContentsMargins(18, 12, 18, 12)
        or_lay.setSpacing(12)
        ocol = QVBoxLayout()
        ocol.setSpacing(2)
        self.out_title_lbl = QLabel(self.m.t('build.saveTo'))
        self.out_title_lbl.setObjectName('rowTitle')
        self.out_label = QLabel(self.m.t('build.saveDefault'))
        self.out_label.setObjectName('mono')
        ocol.addWidget(self.out_title_lbl)
        ocol.addWidget(self.out_label)
        or_lay.addLayout(ocol, 1)
        self.out_clear_btn = QPushButton(self.m.t('data.clear'))
        self.out_clear_btn.setObjectName('ghost')
        self.out_clear_btn.clicked.connect(self._clear_out_dir)
        self.out_clear_btn.hide()
        or_lay.addWidget(self.out_clear_btn)
        self.out_btn = QPushButton(self.m.t('build.outDir'))
        self.out_btn.setMinimumWidth(148)
        self.out_btn.clicked.connect(self._pick_out_dir)
        or_lay.addWidget(self.out_btn)
        grp.add_row(out_row)

        return grp

    def _make_input_slot_row(self, key: str, title_key: str, req: bool, multi: bool) -> QWidget:
        w = QWidget()
        r = QHBoxLayout(w)
        r.setContentsMargins(18, 11, 18, 11)
        r.setSpacing(12)
        dot = _dot(style.NEUTRAL_DOT)
        r.addWidget(dot)
        col = QVBoxLayout()
        col.setSpacing(2)
        title = QLabel(self.m.t(title_key))
        title.setObjectName('rowTitle')
        path = QLabel()
        path.setObjectName('mono')
        path.setWordWrap(True)
        col.addWidget(title)
        col.addWidget(path)
        r.addLayout(col, 1)

        clear = QPushButton(self.m.t('data.clear'))
        clear.setObjectName('ghost')
        clear.clicked.connect(lambda _=False, k=key: self._clear_input(k))
        r.addWidget(clear)

        choose = QPushButton(self.m.t('data.choose'))
        choose.setMinimumWidth(148)
        choose.clicked.connect(lambda _=False, k=key, m=multi: self._pick_input(k, m))
        r.addWidget(choose)

        self.input_rows[key] = {
            'dot': dot,
            'title': title,
            'title_key': title_key,
            'path': path,
            'clear': clear,
            'choose': choose,
            'req': req,
        }
        return w

    def _toggle_optional_inputs(self) -> None:
        self._options_expanded = not self._options_expanded
        self.opt_container.setVisible(self._options_expanded)
        arrow = '▾' if self._options_expanded else '▸'
        self.opt_toggle_btn.setText(f"{arrow}  {self.m.t('build.options')}")

    def _build_target_card(self) -> CardGroup:
        grp = CardGroup(title=self.m.t('section.target'))

        # Platform row
        r_plat = QWidget()
        rp_lay = QHBoxLayout(r_plat)
        rp_lay.setContentsMargins(18, 12, 18, 12)
        rp_lay.setSpacing(12)
        pcol = QVBoxLayout()
        pcol.setSpacing(2)
        self.target_title_lbl = QLabel(self.m.t('build.ios'))
        self.target_title_lbl.setObjectName('rowTitle')
        self.target_hint = QLabel(self.m.t('build.iosNote'))
        self.target_hint.setObjectName('muted')
        self.target_hint.setWordWrap(True)
        pcol.addWidget(self.target_title_lbl)
        pcol.addWidget(self.target_hint)
        rp_lay.addLayout(pcol, 1)

        self.target_btn = QPushButton()
        self.target_btn.clicked.connect(self._toggle_target)
        if pu.IS_WIN:
            self.target_btn.hide()
        rp_lay.addWidget(self.target_btn)
        grp.add_row(r_plat)
        grp.add_divider()

        # Older devices BC texture CPU decode row (opt.bc)
        r_bc = QWidget()
        rbc_lay = QHBoxLayout(r_bc)
        rbc_lay.setContentsMargins(18, 12, 18, 12)
        rbc_lay.setSpacing(12)
        bccol = QVBoxLayout()
        bccol.setSpacing(2)
        self.bc_title_lbl = QLabel(self.m.t('opt.bc'))
        self.bc_title_lbl.setObjectName('rowTitle')
        self.bc_note_lbl = QLabel(self.m.t('opt.bc.note'))
        self.bc_note_lbl.setObjectName('muted')
        self.bc_note_lbl.setWordWrap(True)
        bccol.addWidget(self.bc_title_lbl)
        bccol.addWidget(self.bc_note_lbl)
        rbc_lay.addLayout(bccol, 1)
        self.bc_switch = LauncherSwitch(self.m.bc_on_cpu)
        self.bc_switch.toggled.connect(self._on_bc_toggled)
        rbc_lay.addWidget(self.bc_switch)
        grp.add_row(r_bc)
        grp.add_divider()

        # Auto-fetch & bake cheats row (opt.autoFetchCheats) + quick Manage Cheats button
        r_cheats = QWidget()
        rch_lay = QHBoxLayout(r_cheats)
        rch_lay.setContentsMargins(18, 12, 18, 12)
        rch_lay.setSpacing(12)
        chcol = QVBoxLayout()
        chcol.setSpacing(2)
        self.auto_fetch_cheats_title_lbl = QLabel(self.m.t('opt.autoFetchCheats'))
        self.auto_fetch_cheats_title_lbl.setObjectName('rowTitle')
        self.auto_fetch_cheats_note_lbl = QLabel(self.m.t('opt.autoFetchCheats.note'))
        self.auto_fetch_cheats_note_lbl.setObjectName('muted')
        self.auto_fetch_cheats_note_lbl.setWordWrap(True)
        chcol.addWidget(self.auto_fetch_cheats_title_lbl)
        chcol.addWidget(self.auto_fetch_cheats_note_lbl)
        rch_lay.addLayout(chcol, 1)
        self.build_cheats_btn = QPushButton(self.m.t('cheats.menu'))
        self.build_cheats_btn.clicked.connect(self._open_current_build_cheats)
        rch_lay.addWidget(self.build_cheats_btn)
        self.build_amiibo_btn = QPushButton(self.m.t('amiibo.menuButton'))
        self.build_amiibo_btn.clicked.connect(self._open_current_build_amiibo)
        rch_lay.addWidget(self.build_amiibo_btn)
        self.auto_fetch_cheats_switch = LauncherSwitch(self.m.auto_fetch_cheats)
        self.auto_fetch_cheats_switch.toggled.connect(self._on_auto_fetch_cheats_toggled)
        rch_lay.addWidget(self.auto_fetch_cheats_switch)
        grp.add_row(r_cheats)

        return grp

    def _on_bc_toggled(self, checked: bool) -> None:
        self.m.bc_on_cpu = checked

    def _on_auto_fetch_cheats_toggled(self, checked: bool) -> None:
        self.m.set_auto_fetch_cheats(checked)

    def _open_library_cheats(self, g: lib.LibraryGame) -> None:
        dlg = CheatsDialog(self.m, g, self)
        dlg.exec()
        if getattr(dlg, 'fast_bake_started', False):
            self._switch_page('builds')

    def _open_library_amiibo(self, g: lib.LibraryGame) -> None:
        AmiiboDialog(self.m, g, self).exec()

    def _resolve_current_build_game(self) -> lib.LibraryGame | None:
        tid = ''
        name = ''
        work_dir = ''
        if self.m.game_folder is not None:
            tid = (self.m.game_folder.title_id or '').strip().upper()
            name = self.m.game_folder.name or tid
        elif self.m.base_path:
            tid = inputs.build_key(self.m.base_path, self.m.keys_path)
            name = Path(self.m.base_path).stem
        if not tid:
            return None
        lib_game = next((g for g in self.m.library.games if (g.title_id or '').upper() == tid), None)
        if lib_game is None:
            out_base = self.m.out_dir or (str(Path(self.m.base_path).parent) if self.m.base_path else '')
            work_dir = str(Path(out_base, f'{tid}_build')) if out_base else ''
            lib_game = lib.LibraryGame(
                title_id=tid,
                name=name or tid,
                work_dir=work_dir,
                output_dir=out_base,
            )
        return lib_game

    def _open_current_build_cheats(self) -> None:
        lib_game = self._resolve_current_build_game()
        if lib_game is not None:
            CheatsDialog(self.m, lib_game, self).exec()

    def _open_current_build_amiibo(self) -> None:
        lib_game = self._resolve_current_build_game()
        if lib_game is not None:
            AmiiboDialog(self.m, lib_game, self).exec()

    def _build_install_card(self) -> CardGroup:
        grp = CardGroup(title=self.m.t('dev.section'))

        # Row 1: What the IPA holds (Shared app vs One game, all inside)
        r_kind = QWidget()
        rk_lay = QHBoxLayout(r_kind)
        rk_lay.setContentsMargins(18, 12, 18, 12)
        rk_lay.setSpacing(12)
        kcol = QVBoxLayout()
        kcol.setSpacing(2)
        self.ipa_kind_title = QLabel(self.m.t('shell.ipaKind'))
        self.ipa_kind_title.setObjectName('rowTitle')
        self.ipa_kind_note = QLabel(self.m.t('shell.ipaSharedNote'))
        self.ipa_kind_note.setObjectName('muted')
        self.ipa_kind_note.setWordWrap(True)
        kcol.addWidget(self.ipa_kind_title)
        kcol.addWidget(self.ipa_kind_note)
        rk_lay.addLayout(kcol, 1)

        self.ipa_kind_seg = LauncherSegmented(
            [
                ('shared', self.m.t('shell.ipaShared')),
                ('oneGame', self.m.t('shell.ipaOneGame')),
                ('framework', self.m.t('shell.ipaFramework')),
            ],
            selected=self.m.ipa_kind,
        )
        self.ipa_kind_seg.changed.connect(self._on_ipa_kind_changed)
        rk_lay.addWidget(self.ipa_kind_seg)
        grp.add_row(r_kind)

        # Row 1b: Separate romfs.img option for standalone one-game IPA
        self.separate_romfs_container = QWidget()
        sep_outer = QVBoxLayout(self.separate_romfs_container)
        sep_outer.setContentsMargins(0, 0, 0, 0)
        sep_outer.setSpacing(0)
        sep_outer.addWidget(make_divider())
        r_sep = QWidget()
        rsep_lay = QHBoxLayout(r_sep)
        rsep_lay.setContentsMargins(18, 11, 18, 11)
        rsep_lay.setSpacing(12)
        scol = QVBoxLayout()
        scol.setSpacing(2)
        self.separate_romfs_title = QLabel(self.m.t('upstream.kwsSeparateRomfs'))
        self.separate_romfs_title.setObjectName('rowTitle')
        self.separate_romfs_note = QLabel(self.m.t('upstream.kwsSeparateRomfs.note'))
        self.separate_romfs_note.setObjectName('muted')
        self.separate_romfs_note.setWordWrap(True)
        scol.addWidget(self.separate_romfs_title)
        scol.addWidget(self.separate_romfs_note)
        rsep_lay.addLayout(scol, 1)
        self.separate_romfs_sw = LauncherSwitch(bool(getattr(self.m, 'separate_romfs', False)))
        self.separate_romfs_sw.toggled.connect(self._on_separate_romfs_toggled)
        rsep_lay.addWidget(self.separate_romfs_sw)
        sep_outer.addWidget(r_sep)
        grp.add_row(self.separate_romfs_container)
        grp.add_divider()

        # Step 1: Export IPA
        r_s1 = QWidget()
        rs1_lay = QHBoxLayout(r_s1)
        rs1_lay.setContentsMargins(18, 11, 18, 11)
        rs1_lay.setSpacing(10)
        s1_col = QVBoxLayout()
        self.step1_title = QLabel('①  ' + self.m.t('shell.step1Title'))
        self.step1_title.setObjectName('rowTitle')
        self.step1_sub = QLabel(self.m.t('shell.step1Sub'))
        self.step1_sub.setObjectName('muted')
        self.step1_sub.setWordWrap(True)
        s1_col.addWidget(self.step1_title)
        s1_col.addWidget(self.step1_sub)
        rs1_lay.addLayout(s1_col, 1)

        self.step1_repack_btn = QPushButton(
            self.m.export_built_label(0) if hasattr(self.m, 'export_built_label') else self.m.t('shell.exportBuilt', 0)
        )
        self.step1_repack_btn.setToolTip(self.m.t('shell.exportBuiltNote'))
        self.step1_repack_btn.clicked.connect(self._repack_built_shell_ipa)
        self.step1_repack_btn.hide()
        rs1_lay.addWidget(self.step1_repack_btn)

        self.step1_reveal_btn = QPushButton(self.m.t('shell.showInFinder'))
        self.step1_reveal_btn.clicked.connect(lambda: pu.reveal(self._effective_ipa_path()))
        self.step1_reveal_btn.hide()
        rs1_lay.addWidget(self.step1_reveal_btn)
        grp.add_row(r_s1)

        # Optional custom Bundle ID row below Step 1 (shared app mode only, #1794)
        self.bundle_id_container = QWidget()
        bid_outer = QVBoxLayout(self.bundle_id_container)
        bid_outer.setContentsMargins(42, 0, 18, 12)
        bid_outer.setSpacing(4)
        bid_row = QHBoxLayout()
        bid_row.setContentsMargins(0, 0, 0, 0)
        bid_row.setSpacing(10)
        self.bundle_id_lbl = QLabel(self.m.t('shell.bundleIDLabel'))
        self.bundle_id_lbl.setObjectName('muted')
        self.bundle_id_edit = QLineEdit()
        self.bundle_id_edit.setObjectName('mono')
        self.bundle_id_edit.setPlaceholderText('org.nxnative.shell')
        self.bundle_id_edit.setClearButtonEnabled(True)
        self.bundle_id_edit.setText(getattr(self.m, 'export_bundle_id', ''))
        self.bundle_id_edit.textChanged.connect(self._on_export_bundle_id_changed)
        bid_row.addWidget(self.bundle_id_lbl)
        bid_row.addWidget(self.bundle_id_edit, 1)
        bid_outer.addLayout(bid_row)
        self.bundle_id_note = QLabel(self.m.t('shell.bundleIDNote'))
        self.bundle_id_note.setObjectName('muted')
        self.bundle_id_note.setWordWrap(True)
        bid_outer.addWidget(self.bundle_id_note)
        grp.add_row(self.bundle_id_container)
        grp.add_divider()

        # Step 2: Install with your own tool (AltStore / SideStore)
        r_s2 = QWidget()
        rs2_lay = QHBoxLayout(r_s2)
        rs2_lay.setContentsMargins(18, 11, 18, 11)
        s2_col = QVBoxLayout()
        self.step2_title = QLabel('②  ' + self.m.t('shell.step2Title'))
        self.step2_title.setObjectName('rowTitle')
        self.step2_sub = QLabel(self.m.t('shell.step2Sub'))
        self.step2_sub.setObjectName('muted')
        self.step2_sub.setWordWrap(True)
        s2_col.addWidget(self.step2_title)
        s2_col.addWidget(self.step2_sub)
        rs2_lay.addLayout(s2_col, 1)
        grp.add_row(r_s2)

        # One-click Windows -> iPhone/iPad install & .img push (shared app mode)
        self.device_container = QWidget()
        dev_outer = QVBoxLayout(self.device_container)
        dev_outer.setContentsMargins(0, 0, 0, 0)
        dev_outer.setSpacing(0)
        dev_outer.addWidget(make_divider())

        r_dev = QWidget()
        rdev_lay = QVBoxLayout(r_dev)
        rdev_lay.setContentsMargins(18, 11, 18, 11)
        rdev_lay.setSpacing(8)

        dev_top = QHBoxLayout()
        dev_top.setSpacing(8)
        dev_col = QVBoxLayout()
        dev_col.setSpacing(2)
        self.device_title = QLabel(self.m.t('device.sectionTitle'))
        self.device_title.setObjectName('rowTitle')
        self.device_status_lbl = QLabel(self.m.t('device.none'))
        self.device_status_lbl.setObjectName('muted')
        self.device_status_lbl.setWordWrap(True)
        dev_col.addWidget(self.device_title)
        dev_col.addWidget(self.device_status_lbl)
        dev_top.addLayout(dev_col, 1)

        self.device_combo = QComboBox()
        self.device_combo.setMinimumWidth(180)
        self.device_combo.currentIndexChanged.connect(self._on_device_combo_changed)
        dev_top.addWidget(self.device_combo)

        self.device_refresh_btn = QPushButton(self.m.t('device.refresh'))
        self.device_refresh_btn.clicked.connect(self._refresh_devices_clicked)
        dev_top.addWidget(self.device_refresh_btn)
        rdev_lay.addLayout(dev_top)

        self.device_progress_bar = QProgressBar()
        self.device_progress_bar.setRange(0, 100)
        self.device_progress_bar.setValue(0)
        self.device_progress_bar.setTextVisible(False)
        self.device_progress_bar.hide()
        rdev_lay.addWidget(self.device_progress_bar)

        dev_btns = QHBoxLayout()
        dev_btns.setSpacing(8)
        self.device_plumesign_btn = QPushButton(self.m.t('device.locatePlumesign'))
        self.device_plumesign_btn.clicked.connect(self._pick_plumesign_exe)
        dev_btns.addWidget(self.device_plumesign_btn)

        self.device_account_lbl = QLabel(self.m.t('device.needLogin'))
        self.device_account_lbl.setObjectName('muted')
        self.device_account_lbl.setWordWrap(True)
        dev_btns.addWidget(self.device_account_lbl, 1)

        self.device_push_btn = QPushButton(self.m.t('device.pushImg'))
        self.device_push_btn.clicked.connect(self._device_push_clicked)
        dev_btns.addWidget(self.device_push_btn)

        self.device_install_btn = QPushButton(self.m.t('device.installApp'))
        self.device_install_btn.setObjectName('creamPill')
        self.device_install_btn.clicked.connect(self._device_install_clicked)
        dev_btns.addWidget(self.device_install_btn)
        rdev_lay.addLayout(dev_btns)
        dev_outer.addWidget(r_dev)

        dev_outer.addWidget(make_divider())
        r_auto = QWidget()
        rauto_lay = QHBoxLayout(r_auto)
        rauto_lay.setContentsMargins(18, 11, 18, 11)
        rauto_lay.setSpacing(12)
        acol = QVBoxLayout()
        acol.setSpacing(2)
        self.device_auto_title = QLabel(self.m.t('device.autoTitle'))
        self.device_auto_title.setObjectName('rowTitle')
        self.device_auto_note = QLabel(self.m.t('device.autoNote'))
        self.device_auto_note.setObjectName('muted')
        self.device_auto_note.setWordWrap(True)
        acol.addWidget(self.device_auto_title)
        acol.addWidget(self.device_auto_note)
        rauto_lay.addLayout(acol, 1)
        self.device_auto_sw = LauncherSwitch(bool(getattr(self.m, 'device_auto', False)))
        self.device_auto_sw.toggled.connect(self._on_device_auto_toggled)
        rauto_lay.addWidget(self.device_auto_sw)
        dev_outer.addWidget(r_auto)
        grp.add_row(self.device_container)

        # Step 3: Send game data to drive or folder (shown when shared app mode)
        self.step3_container = QWidget()
        s3_outer = QVBoxLayout(self.step3_container)
        s3_outer.setContentsMargins(0, 0, 0, 0)
        s3_outer.setSpacing(0)
        s3_outer.addWidget(make_divider())

        r_s3 = QWidget()
        rs3_lay = QHBoxLayout(r_s3)
        rs3_lay.setContentsMargins(18, 11, 18, 11)
        rs3_lay.setSpacing(10)
        s3_col = QVBoxLayout()
        s3_col.setSpacing(3)
        self.step3_title = QLabel('③  ' + self.m.t('shell.step3Title') + ' · ' + self.m.t('shell.whereDrive'))
        self.step3_title.setObjectName('rowTitle')
        self.drive_path_lbl = QLabel(self.m.t('shell.driveNone'))
        self.drive_path_lbl.setObjectName('mono')
        self.drive_path_lbl.setWordWrap(True)
        self.step3_sub = QLabel(self.m.t('shell.copyExternalNote'))
        self.step3_sub.setObjectName('muted')
        self.step3_sub.setWordWrap(True)
        self.drive_progress_bar = QProgressBar()
        self.drive_progress_bar.setRange(0, 100)
        self.drive_progress_bar.setValue(0)
        self.drive_progress_bar.setTextVisible(False)
        self.drive_progress_bar.hide()
        s3_col.addWidget(self.step3_title)
        s3_col.addWidget(self.drive_path_lbl)
        s3_col.addWidget(self.step3_sub)
        s3_col.addWidget(self.drive_progress_bar)
        rs3_lay.addLayout(s3_col, 1)

        self.step3_open_romfs_btn = QPushButton(self.m.t('shell.showInFinder'))
        self.step3_open_romfs_btn.clicked.connect(lambda: pu.reveal(self._effective_archive_path()))
        self.step3_open_romfs_btn.hide()
        rs3_lay.addWidget(self.step3_open_romfs_btn)

        self.drive_choose_btn = QPushButton(self.m.t('shell.driveChoose'))
        self.drive_choose_btn.clicked.connect(self._pick_drive_folder)
        rs3_lay.addWidget(self.drive_choose_btn)

        self.drive_copy_btn = QPushButton(self.m.t('shell.driveCopy'))
        self.drive_copy_btn.setObjectName('creamPill')
        self.drive_copy_btn.clicked.connect(self._copy_archive_to_drive)
        rs3_lay.addWidget(self.drive_copy_btn)

        self.drive_select_btn = QPushButton(self.m.t('shell.selectGamesButton'))
        self.drive_select_btn.setToolTip(self.m.t('shell.selectGamesDriveNote'))
        self.drive_select_btn.clicked.connect(self._select_games_for_drive)
        self.drive_select_btn.hide()
        rs3_lay.addWidget(self.drive_select_btn)
        s3_outer.addWidget(r_s3)
        grp.add_row(self.step3_container)

        return grp

    def _shell_ipa_path(self) -> str:
        """The shared app's only output, whatever mode ran last."""
        return lib.shell_ipa_path(self.m.shell_cache_path)

    def _effective_out_dir(self) -> str:
        if self.m.out_dir:
            return self.m.out_dir
        if self.m.game_folder is not None:
            return self.m.game_folder.folder
        return str(Path(self.m.base_path).parent) if self.m.base_path else ''

    def _one_game_ipa_path(self) -> str:
        return lib.one_game_ipa_path(self._effective_out_dir(), self.m.build_key)

    def _effective_ipa_path(self) -> str:
        # The two kinds write different files, so the reveal button answers for the kind that is
        # selected now: `self.m.ipa_path` alone would name the other mode's IPA after a switch.
        sel = self.m.library.selected
        return lib.reveal_ipa_path(
            ipa_kind=self.m.ipa_kind,
            shell_cache=self.m.shell_cache_path,
            out_dir=self._effective_out_dir(),
            build_key=self.m.build_key,
            last_ipa=self.m.ipa_path,
            library_ipa=sel.ipa_path if (sel and sel.has_ipa) else '',
        )

    def _effective_archive_path(self) -> str:
        eff = self.m.effective_archive_path()
        if eff and os.path.isdir(eff):
            return eff
        sel = self.m.library.selected
        if sel and sel.has_archive:
            return sel.archive_path
        return self.m.archive_path

    def _on_ipa_kind_changed(self, kind: str) -> None:
        self.m.ipa_kind = kind
        self._refresh_install_card()

    def _on_separate_romfs_toggled(self, checked: bool) -> None:
        if hasattr(self.m, 'set_separate_romfs'):
            self.m.set_separate_romfs(checked)
        else:
            self.m.separate_romfs = bool(checked)
        self._refresh_install_card()

    def _on_export_bundle_id_changed(self, text: str) -> None:
        if hasattr(self.m, 'set_export_bundle_id'):
            self.m.set_export_bundle_id(text)
        else:
            self.m.export_bundle_id = str(text or '').strip()
        self._refresh_install_card()

    def _refresh_install_card(self) -> None:
        self.install_group.set_title(self.m.t('dev.section'))
        self.ipa_kind_title.setText(self.m.t('shell.ipaKind'))
        self.ipa_kind_seg.set_items(
            [
                ('shared', self.m.t('shell.ipaShared')),
                ('oneGame', self.m.t('shell.ipaOneGame')),
                ('framework', self.m.t('shell.ipaFramework')),
            ],
            selected=self.m.ipa_kind,
        )
        one = self.m.ipa_kind == 'oneGame'
        fw = self.m.ipa_kind == 'framework'
        show_sep = one and bool(getattr(self.m, 'supports_romfs_mode', lambda: False)())
        sep_on = show_sep and bool(getattr(self.m, 'separate_romfs', False))
        self.separate_romfs_title.setText(self.m.t('upstream.kwsSeparateRomfs'))
        self.separate_romfs_note.setText(self.m.t('upstream.kwsSeparateRomfs.note'))
        if self.separate_romfs_sw.isChecked() != bool(getattr(self.m, 'separate_romfs', False)):
            self.separate_romfs_sw.blockSignals(True)
            self.separate_romfs_sw.setChecked(bool(getattr(self.m, 'separate_romfs', False)))
            self.separate_romfs_sw.blockSignals(False)
        self.separate_romfs_container.setVisible(show_sep)
        note_key = 'shell.ipaOneGameNote' if one else ('shell.ipaFrameworkNote' if fw else 'shell.ipaSharedNote')
        self.ipa_kind_note.setText(self.m.t(note_key))
        self.step1_title.setText('①  ' + self.m.t('shell.frameworkStep1Title' if fw else 'shell.step1Title'))
        s1_sub_key = (
            ('shell.oneGameSeparateSub' if sep_on else 'shell.oneGameSub')
            if one
            else ('shell.frameworkUnsignedNote' if fw else 'shell.step1Sub')
        )
        self.step1_sub.setText(self.m.t(s1_sub_key))
        ipa_p = self._effective_ipa_path()
        has_ipa = bool(ipa_p and os.path.exists(ipa_p))
        built_games = (
            self.m.built_shell_games()
            if not one and not fw and hasattr(self.m, 'built_shell_games')
            else []
        )
        built_count = len(built_games)
        has_built_shell = built_count > 0
        can_repack = (
            not one
            and not fw
            and hasattr(self.m, 'can_export_built_games')
            and bool(self.m.can_export_built_games())
        )
        self.step1_repack_btn.setText(
            self.m.export_built_label(built_count)
            if hasattr(self.m, 'export_built_label')
            else self.m.t('shell.exportBuilt', built_count)
        )
        self.step1_repack_btn.setToolTip(self.m.t('shell.exportBuiltNote'))
        self.step1_repack_btn.setVisible(has_built_shell)
        self.step1_repack_btn.setEnabled(can_repack)
        self.step1_reveal_btn.setText(self.m.t('shell.showInFinder'))
        self.step1_reveal_btn.setToolTip(self.m.t('msg.ipaAt', ipa_p) if has_ipa else '')
        self.step1_reveal_btn.setVisible(has_ipa)
        show_bid = not one and not fw
        self.bundle_id_container.setVisible(show_bid)
        self.bundle_id_lbl.setText(self.m.t('shell.bundleIDLabel'))
        stored_bid = str(getattr(self.m, 'export_bundle_id', '') or '')
        if self.bundle_id_edit.text().strip() != stored_bid:
            self.bundle_id_edit.blockSignals(True)
            self.bundle_id_edit.setText(stored_bid)
            self.bundle_id_edit.blockSignals(False)
        self.bundle_id_edit.setEnabled(not self.m.running)
        bid_invalid = (
            show_bid
            and hasattr(self.m, 'has_invalid_export_bundle_id')
            and bool(self.m.has_invalid_export_bundle_id())
        )
        if bid_invalid:
            self.bundle_id_note.setText(self.m.t('shell.invalidBundleID'))
            self.bundle_id_note.setStyleSheet(f'color: {style.DANGER};')
        else:
            self.bundle_id_note.setText(self.m.t('shell.bundleIDNote'))
            self.bundle_id_note.setStyleSheet('')
        self.step2_title.setText('②  ' + self.m.t('shell.frameworkStep2Title' if fw else 'shell.step2Title'))
        s2_sub_key = (
            ('shell.oneGameSeparateStep2Sub' if sep_on else 'shell.oneGameStep2Sub')
            if one
            else ('shell.frameworkStep2Sub' if fw else 'shell.step2Sub')
        )
        self.step2_sub.setText(self.m.t(s2_sub_key))
        self._refresh_device_section(show=not one and not fw and bool(getattr(self.m, 'device_supported', lambda: False)()))
        self.step3_title.setText('③  ' + self.m.t('shell.step3Title') + ' · ' + self.m.t('shell.whereDrive'))
        self.drive_path_lbl.setText(self._drive_folder or self.m.t('shell.driveNone'))
        self.step3_open_romfs_btn.setText(self.m.t('shell.showInFinder'))
        self.drive_choose_btn.setText(self.m.t('shell.driveChoose'))
        self.drive_select_btn.setText(self.m.t('shell.selectGamesButton'))
        self.drive_select_btn.setToolTip(self.m.t('shell.selectGamesDriveNote'))
        self.step3_container.setVisible(not one)
        arch_p = self._effective_archive_path()
        has_arch = bool(arch_p and os.path.isdir(arch_p))
        sources = (
            self.m.shared_app_data_sources()
            if hasattr(self.m, 'shared_app_data_sources')
            else []
        )
        self.step3_open_romfs_btn.setToolTip(self.m.t('msg.archiveAt', arch_p) if has_arch else '')
        self.step3_open_romfs_btn.setVisible(has_arch)

        copying = bool(getattr(self.m, 'drive_copying', False))
        cancelling = bool(getattr(self.m, 'drive_copy_cancelling', False))
        self.drive_choose_btn.setEnabled(not copying)
        self.drive_select_btn.setVisible(not copying and bool(sources))
        self.drive_select_btn.setEnabled(not copying and not self.m.running and bool(sources))
        if copying:
            self.drive_copy_btn.setText(
                self.m.t('transfer.cancelling' if cancelling else 'transfer.cancel')
            )
            btn_obj = 'danger'
            self.drive_copy_btn.setEnabled(not cancelling)
            self._update_drive_progress_widgets(
                int(getattr(self.m, 'drive_copy_done', 0) or 0),
                int(getattr(self.m, 'drive_copy_total', 0) or 0),
            )
        else:
            self.drive_copy_btn.setText(self.m.t('shell.driveCopy'))
            btn_obj = 'creamPill'
            self.drive_copy_btn.setEnabled(has_arch)
            self.drive_progress_bar.hide()
            curr_tid = (getattr(self.m, 'packed_title_id', '') or '').upper()
            if self._drive_status is not None and (
                self._drive_status[0] == curr_tid or self._drive_status[0] == '*'
            ):
                _tid, kind, info = self._drive_status
                if kind == 'done':
                    self.step3_sub.setText(
                        self.m.t('shell.driveDone', info, self.m.t('ios.ui.gameData'))
                    )
                elif kind == 'cancelled':
                    self.step3_sub.setText(self.m.t('msg.stopped'))
                else:
                    self.step3_sub.setText(self.m.t('shell.driveFailed', info))
            else:
                self.step3_sub.setText(self.m.t('shell.copyExternalNote'))
        if self.drive_copy_btn.objectName() != btn_obj:
            self.drive_copy_btn.setObjectName(btn_obj)
            self.drive_copy_btn.style().unpolish(self.drive_copy_btn)
            self.drive_copy_btn.style().polish(self.drive_copy_btn)

    def _update_drive_progress_widgets(self, done: int, total: int) -> None:
        pct = int(min(100, (done * 100) // total)) if total > 0 else 0
        game = getattr(self.m, 'drive_copy_game', '') or getattr(self.m, 'packed_title_id', '')
        label = f'{game} ({pct}%)' if game else f'{pct}%'
        self.step3_sub.setText(
            self.m.t('shell.driveProgress', label, lib.format_bytes(done), lib.format_bytes(total))
        )
        self.drive_progress_bar.setValue(pct)
        self.drive_progress_bar.show()

    def _on_drive_copy_progress(self, done: int, total: int) -> None:
        if not getattr(self.m, 'drive_copying', False):
            return
        self._update_drive_progress_widgets(int(done), int(total))

    def _on_drive_copy_finished(self, ok: bool, cancelled: bool, info: str) -> None:
        fin_tid = (
            getattr(self.m, 'drive_copy_tid', '')
            or getattr(self.m, 'packed_title_id', '')
            or ''
        ).upper()
        if ok:
            self._drive_status = (fin_tid, 'done', info)
        elif cancelled:
            self._drive_status = (fin_tid, 'cancelled', '')
        else:
            self._drive_status = (fin_tid, 'failed', info)
        self._refresh_install_card()

    def _refresh_device_section(self, *, show: bool) -> None:
        if not hasattr(self, 'device_container'):
            return
        self.device_container.setVisible(show)
        if not show:
            return
        t = self.m.t
        self.device_title.setText(t('device.sectionTitle'))
        self.device_refresh_btn.setText(t('device.refresh'))
        self.device_plumesign_btn.setText(t('device.locatePlumesign'))
        self.device_auto_title.setText(t('device.autoTitle'))
        self.device_auto_note.setText(t('device.autoNote'))

        auto_on = bool(getattr(self.m, 'device_auto', False))
        if self.device_auto_sw.isChecked() != auto_on:
            self.device_auto_sw.blockSignals(True)
            self.device_auto_sw.setChecked(auto_on)
            self.device_auto_sw.blockSignals(False)

        devs = list(getattr(self.m, 'devices', []) or [])
        cur_udid = str(getattr(self.m, 'device_udid', '') or '')
        self.device_combo.blockSignals(True)
        self.device_combo.clear()
        if devs:
            sel_idx = 0
            for idx, d in enumerate(devs):
                self.device_combo.addItem(d.label(), d.udid)
                if cur_udid and d.udid.replace('-', '').upper() == cur_udid.replace('-', '').upper():
                    sel_idx = idx
            self.device_combo.setCurrentIndex(sel_idx)
        else:
            self.device_combo.addItem(t('device.none'), '')
        self.device_combo.blockSignals(False)

        has_plume = bool(self.m.find_plumesign())
        self.device_plumesign_btn.setVisible(not has_plume)

        acct = self.m.apple_account()
        if acct:
            self.device_account_lbl.setText(t('device.accountSignedIn', acct[0]))
        else:
            self.device_account_lbl.setText(t('device.needLogin'))

        busy = bool(getattr(self.m, 'device_busy', False))
        phase = str(getattr(self.m, 'device_phase', '') or '')
        status = str(getattr(self.m, 'device_status', '') or '')
        if status:
            self.device_status_lbl.setText(status)
        elif devs:
            self.device_status_lbl.setText(t('device.ready', devs[self.device_combo.currentIndex()].label()))
        else:
            self.device_status_lbl.setText(t('device.none'))

        self.device_combo.setEnabled(not busy and bool(devs))
        self.device_refresh_btn.setEnabled(not busy)
        self.device_plumesign_btn.setEnabled(not busy)

        has_ipa = bool(self.m.shell_ipa_for_device())
        has_arch = bool(self._effective_archive_path() and os.path.isdir(self._effective_archive_path()))
        if busy:
            self.device_install_btn.setText(t('transfer.cancel'))
            self.device_install_btn.setEnabled(True)
            self.device_push_btn.setEnabled(False)
            if phase == 'push':
                done = int(getattr(self.m, 'device_done', 0) or 0)
                total = int(getattr(self.m, 'device_total', 0) or 0)
                pct = int(min(100, (done * 100) // total)) if total > 0 else 0
                self.device_progress_bar.setValue(pct)
                self.device_progress_bar.show()
            else:
                self.device_progress_bar.hide()
        else:
            self.device_install_btn.setText(t('device.installApp'))
            self.device_install_btn.setEnabled(has_ipa and has_plume)
            self.device_push_btn.setText(t('device.pushImg'))
            self.device_push_btn.setEnabled(has_arch)
            self.device_progress_bar.hide()

    def _on_device_combo_changed(self, idx: int) -> None:
        if idx < 0:
            return
        udid = str(self.device_combo.itemData(idx) or '')
        if udid:
            self.m.set_device_udid(udid)

    def _refresh_devices_clicked(self) -> None:
        self.m.refresh_devices()

    def _on_device_auto_toggled(self, checked: bool) -> None:
        self.m.set_device_auto(checked)

    def _pick_plumesign_exe(self) -> None:
        filt = 'plumesign (*.exe);;All files (*)' if pu.IS_WIN else 'plumesign (*)'
        path, _ = QFileDialog.getOpenFileName(self, self.m.t('device.locatePlumesign'), str(Path.home()), filt)
        if path:
            self.m.set_plumesign_path(path)

    def _device_install_clicked(self) -> None:
        if getattr(self.m, 'device_busy', False):
            self.m.cancel_device_job()
            return
        if not self.m.apple_account():
            self.m.device_status = self.m.t('device.needLogin')
            self._refresh_install_card()
            return
        tid = (getattr(self.m, 'packed_title_id', '') or '').strip().upper()
        self.m.start_device_deploy(install=True, title_ids=[tid] if tid else [])

    def _device_push_clicked(self) -> None:
        if getattr(self.m, 'device_busy', False):
            return
        tid = (getattr(self.m, 'packed_title_id', '') or '').strip().upper()
        self.m.start_device_deploy(install=False, title_ids=[tid] if tid else [], push_all=not tid)

    def _on_device_progress(self, done: int, total: int) -> None:
        if not getattr(self.m, 'device_busy', False):
            return
        pct = int(min(100, (int(done) * 100) // int(total))) if int(total) > 0 else 0
        self.device_progress_bar.setValue(pct)
        self.device_progress_bar.show()
        self.device_status_lbl.setText(
            self.m.t('device.progress', pct, lib.format_bytes(int(done)), lib.format_bytes(int(total)))
        )

    def _on_device_finished(self, _ok: bool, _cancelled: bool, _info: str) -> None:
        self._refresh_install_card()

    def _pick_drive_folder(self) -> None:
        if getattr(self.m, 'drive_copying', False):
            return
        d = QFileDialog.getExistingDirectory(self, self.m.t('shell.driveChoose'), self._drive_folder or str(Path.home()))
        if d:
            self._drive_folder = d
            self.m.drive_folder = d
            self._drive_status = None
            self.drive_path_lbl.setText(d)
            self._refresh_install_card()

    def _copy_archive_to_drive(self) -> None:
        if getattr(self.m, 'drive_copying', False):
            self.m.cancel_drive_copy()
            return
        arch_p = self._effective_archive_path()
        if not arch_p or not os.path.isdir(arch_p):
            return
        if not self._drive_folder:
            d = QFileDialog.getExistingDirectory(self, self.m.t('shell.driveChoose'), str(Path.home()))
            if not d:
                return
            self._drive_folder = d
            self.m.drive_folder = d
            self.drive_path_lbl.setText(d)
        self._drive_status = None
        if hasattr(self.m, 'start_drive_copy'):
            self.m.start_drive_copy(self._drive_folder, archive_dir=arch_p)
        else:
            ok, info = self.m.copy_archive_to_drive(self._drive_folder)
            self._on_drive_copy_finished(ok, False, info)

    def _repack_built_shell_ipa(self) -> None:
        if not hasattr(self.m, 'can_export_built_games') or not self.m.can_export_built_games():
            return
        stale = (
            self.m.stale_shell_frameworks()
            if hasattr(self.m, 'stale_shell_frameworks')
            else []
        )
        if stale:
            names = ', '.join(g.name or g.title_id for g in stale)
            box = QMessageBox(self)
            box.setWindowTitle(self.m.t('stale.title'))
            box.setText(self.m.t('stale.message', names))
            go_btn = box.addButton(self.m.t('stale.go'), QMessageBox.AcceptRole)
            box.addButton(self.m.t('stale.stop'), QMessageBox.RejectRole)
            box.exec()
            if box.clickedButton() is not go_btn:
                return
        self._failed = False
        self.footer.setText('')
        self.m.start_repack_shell_ipa()
        self._refresh_install_card()

    def _select_games_for_drive(self) -> None:
        if getattr(self.m, 'drive_copying', False) or self.m.running:
            return
        sources = (
            self.m.shared_app_data_sources()
            if hasattr(self.m, 'shared_app_data_sources')
            else []
        )
        if not sources:
            return
        if not self._drive_folder:
            d = QFileDialog.getExistingDirectory(self, self.m.t('shell.driveChoose'), str(Path.home()))
            if not d:
                return
            self._drive_folder = d
            self.m.drive_folder = d
            self.drive_path_lbl.setText(d)
        dlg = DriveSelectDialog(self.m, self._drive_folder, sources, parent=self)
        if dlg.exec() != DriveSelectDialog.Accepted:
            return
        chosen = dlg.chosen_items()
        if not chosen:
            return
        self._drive_status = None
        self.m.start_batch_drive_copy(self._drive_folder, chosen)

    def _build_action_card(self) -> CardGroup:
        grp = CardGroup()
        r = QWidget()
        act = QHBoxLayout(r)
        act.setContentsMargins(18, 14, 18, 14)
        act.setSpacing(12)

        self.build_btn = QPushButton(self.m.t('build.start'))
        self.build_btn.setObjectName('primary')
        self.build_btn.setMinimumWidth(190)
        self.build_btn.clicked.connect(self._build_clicked)
        act.addWidget(self.build_btn)

        self.add_queue_btn = QPushButton(self.m.t('queue.add'))
        self.add_queue_btn.setCursor(Qt.PointingHandCursor)
        self.add_queue_btn.clicked.connect(self._add_current_to_queue)
        act.addWidget(self.add_queue_btn)

        self.footer = QLabel('')
        self.footer.setObjectName('muted')
        self.footer.setWordWrap(True)
        self.footer.setTextInteractionFlags(Qt.TextSelectableByMouse)
        act.addWidget(self.footer, 1)

        self.reveal_ipa_btn = QPushButton(f"{self.m.t('shell.showInFinder')} · {self.m.t('delete.part.ipa')}")
        self.reveal_ipa_btn.clicked.connect(lambda: pu.reveal(self.m.ipa_path))
        self.reveal_ipa_btn.hide()
        act.addWidget(self.reveal_ipa_btn)

        self.reveal_arc_btn = QPushButton(f"{self.m.t('shell.showInFinder')} · {self.m.t('delete.part.archive')}")
        self.reveal_arc_btn.clicked.connect(lambda: pu.reveal(self.m.archive_path))
        self.reveal_arc_btn.hide()
        act.addWidget(self.reveal_arc_btn)

        self.reveal_app_btn = QPushButton(self.m.t('delete.part.macApp'))
        self.reveal_app_btn.clicked.connect(lambda: pu.reveal(self.m.mac_app_path))
        self.reveal_app_btn.hide()
        act.addWidget(self.reveal_app_btn)

        grp.add_row(r)
        return grp

    def _build_failure_card(self) -> QFrame:
        # Standalone top-level BuildFailureCard (shown on a known early stop)
        box = QFrame()
        box.setObjectName('failureCard')
        fcol = QVBoxLayout(box)
        fcol.setContentsMargins(18, 14, 18, 14)
        fcol.setSpacing(6)
        self.failure_title = QLabel()
        self.failure_title.setObjectName('sectionTitle')
        fcol.addWidget(self.failure_title)
        self.failure_what = QLabel()
        self.failure_what.setStyleSheet('font-weight: 700;')
        self.failure_what.setWordWrap(True)
        fcol.addWidget(self.failure_what)
        self.failure_next = QLabel()
        self.failure_next.setObjectName('muted')
        self.failure_next.setWordWrap(True)
        fcol.addWidget(self.failure_next)
        self.title_buttons = QVBoxLayout()
        self.title_buttons.setAlignment(Qt.AlignLeft)
        fcol.addLayout(self.title_buttons)
        frow = QHBoxLayout()
        frow.setSpacing(8)
        self.failure_folder_btn = QPushButton()
        self.failure_folder_btn.clicked.connect(self._open_failure_folder)
        frow.addWidget(self.failure_folder_btn)
        self.failure_fix_btn = QPushButton()
        self.failure_fix_btn.clicked.connect(self._fix_failure)
        frow.addWidget(self.failure_fix_btn)
        self.failure_anyway_btn = QPushButton()
        self.failure_anyway_btn.setObjectName('danger')
        self.failure_anyway_btn.clicked.connect(self._build_anyway)
        frow.addWidget(self.failure_anyway_btn)
        frow.addStretch(1)
        fcol.addLayout(frow)
        box.hide()
        return box

    def _build_stages_card(self) -> CardGroup:
        grp = CardGroup(title=self.m.t('prog.title'))
        wrap = QWidget()
        col = QVBoxLayout(wrap)
        self.preparing = QLabel()
        col.addWidget(self.preparing)
        self.stages_col = QVBoxLayout()
        col.addLayout(self.stages_col)
        self.stages_col.setContentsMargins(18, 12, 18, 12)
        self.stages_col.setSpacing(8)
        grp.add_row(wrap)
        grp.hide()
        return grp

    def _build_log_card(self) -> CardGroup:
        grp = CardGroup(title=self.m.t('build.log'))
        self.log_label = grp.title_label

        self.copy_log_btn = QPushButton(self.m.t('diag.copy'))
        self.copy_log_btn.setObjectName('ghost')
        self.copy_log_btn.setCursor(Qt.PointingHandCursor)
        self.copy_log_btn.clicked.connect(self._copy_log)
        grp.header_row.addWidget(self.copy_log_btn)

        self.export_log_btn = QPushButton(self.m.t('log.export'))
        self.export_log_btn.setObjectName('ghost')
        self.export_log_btn.setCursor(Qt.PointingHandCursor)
        self.export_log_btn.clicked.connect(self._export_log)
        grp.header_row.addWidget(self.export_log_btn)

        self.log_toggle_btn = QPushButton('')
        self.log_toggle_btn.setObjectName('ghost')
        self.log_toggle_btn.setCursor(Qt.PointingHandCursor)
        self.log_toggle_btn.clicked.connect(lambda: self._set_log_expanded(not self._log_expanded))
        grp.header_row.addWidget(self.log_toggle_btn)

        self.log_wrap = QWidget()
        lw = QVBoxLayout(self.log_wrap)
        lw.setContentsMargins(14, 12, 14, 14)
        self.log = QPlainTextEdit()
        self.log.setReadOnly(True)
        self.log.setMaximumBlockCount(10000)
        self.log.setPlaceholderText(self.m.t('log.placeholder'))
        self.log.setMinimumHeight(200)
        self._log_highlighter = BuildLogHighlighter(self.log.document())
        lw.addWidget(self.log)
        grp.add_row(self.log_wrap)

        self._set_log_expanded(False, grp=grp)
        return grp

    def _set_log_expanded(self, expanded: bool, *, grp: CardGroup | None = None) -> None:
        self._log_expanded = bool(expanded)
        target_grp = grp if grp is not None else getattr(self, 'log_group', None)
        if hasattr(self, 'log_wrap'):
            self.log_wrap.setVisible(self._log_expanded)
        if target_grp is not None:
            target_grp.card.setVisible(self._log_expanded)
        if hasattr(self, 'log_toggle_btn'):
            arrow = '▾' if self._log_expanded else '▸'
            key = 'dep.hide' if self._log_expanded else 'dep.show'
            self.log_toggle_btn.setText(f'{arrow}  {self.m.t(key)}')

    def _restore_copy_log_label(self) -> None:
        if getattr(self, '_window_closed', False):
            return
        try:
            self.copy_log_btn.setText(self.m.t('diag.copy'))
        except RuntimeError:
            pass

    def _copy_log(self) -> None:
        cb = QApplication.clipboard()
        if cb is not None:
            cb.setText(self.log.toPlainText())
        self.copy_log_btn.setText(self.m.t('diag.copied'))
        QTimer.singleShot(2000, self, self._restore_copy_log_label)

    def _export_log(self) -> None:
        f, _ = QFileDialog.getSaveFileName(self, self.m.t('log.export'), 'nx2apple-build.log', 'Log files (*.log *.txt)')
        if f:
            try:
                Path(f).write_text(self.log.toPlainText(), encoding='utf-8')
                self._append_log(self.m.t('log.exported', f) + '\n')
            except OSError as e:
                self._append_log(self.m.t('log.exportFail', str(e)) + '\n')

    # ================================================================ Page 2: Settings

    def _build_settings_page(self) -> QWidget:
        sbody = CenteredColumnWidget(
            max_width=920,
            min_h_margin=28,
            top_margin=28,
            bottom_margin=36,
            spacing=22,
        )
        scol = sbody.body_col

        self.settings_heading = CardPageHeading(self.m.t('settings.heading'), self.m.t('settings.note'))
        scol.addWidget(self.settings_heading)

        # 1. Library Card (section.library)
        self.settings_lib_group = CardGroup(title=self.m.t('section.library'))
        r_lib = QWidget()
        rl_lay = QHBoxLayout(r_lib)
        rl_lay.setContentsMargins(18, 13, 18, 13)
        rl_lay.setSpacing(12)
        self.lib_folder_dot = _dot(style.NEUTRAL_DOT)
        rl_lay.addWidget(self.lib_folder_dot)
        lcol = QVBoxLayout()
        lcol.setSpacing(2)
        self.lib_folder_title = QLabel(self.m.t('library.folderTitle'))
        self.lib_folder_title.setObjectName('rowTitle')
        self.lib_folder_path_lbl = QLabel(self.m.t('library.folderUnset'))
        self.lib_folder_path_lbl.setObjectName('mono')
        self.lib_folder_hint_lbl = QLabel(self.m.t('library.folderHint'))
        self.lib_folder_hint_lbl.setObjectName('muted')
        self.lib_folder_hint_lbl.setWordWrap(True)
        lcol.addWidget(self.lib_folder_title)
        lcol.addWidget(self.lib_folder_path_lbl)
        lcol.addWidget(self.lib_folder_hint_lbl)
        rl_lay.addLayout(lcol, 1)

        self.settings_rescan_btn = QPushButton(self.m.t('library.rescan'))
        self.settings_rescan_btn.clicked.connect(self._rescan_library)
        rl_lay.addWidget(self.settings_rescan_btn)

        self.settings_lib_choose_btn = QPushButton(self.m.t('library.chooseFolder'))
        self.settings_lib_choose_btn.setMinimumWidth(148)
        self.settings_lib_choose_btn.clicked.connect(self._pick_library_folder)
        rl_lay.addWidget(self.settings_lib_choose_btn)
        self.settings_lib_group.add_row(r_lib)
        scol.addWidget(self.settings_lib_group)

        # 2. Build Tools Card (section.tools: Repo + Deps + Diagnostics)
        self.tools_group = self._build_tools_card()
        scol.addWidget(self.tools_group)

        # 3. App Card (section.app: 13-Language Dropdown + Notify + Setup Wizard + Version)
        self.app_group = self._build_app_card()
        scol.addWidget(self.app_group)

        scol.addStretch(1)
        return sbody

    def _build_tools_card(self) -> CardGroup:
        grp = CardGroup(title=self.m.t('section.tools'))

        # Row 1: Project repository
        r_repo = QWidget()
        repo_col = QVBoxLayout(r_repo)
        repo_col.setContentsMargins(18, 14, 18, 14)
        repo_col.setSpacing(8)

        r1 = QHBoxLayout()
        r1.setSpacing(10)
        self.repo_dot = _dot(style.NEUTRAL_DOT)
        r1.addWidget(self.repo_dot)
        self.repo_title = QLabel(self.m.t('repo.title'))
        self.repo_title.setObjectName('rowTitle')
        r1.addWidget(self.repo_title)
        self.repo_sub = QLabel(self.m.t('repo.note'))
        self.repo_sub.setObjectName('muted')
        r1.addWidget(self.repo_sub, 1)
        self.clone_btn = QPushButton(self.m.t('repo.download'))
        self.clone_btn.setObjectName('creamPill')
        self.clone_btn.clicked.connect(lambda: self.m.clone_repo())
        r1.addWidget(self.clone_btn)
        self.repo_btn = QPushButton(self.m.t('repo.choose'))
        self.repo_btn.clicked.connect(self._pick_repo)
        r1.addWidget(self.repo_btn)
        repo_col.addLayout(r1)

        self.repo_path_label = QLabel()
        self.repo_path_label.setObjectName('mono')
        self.repo_path_label.setWordWrap(True)
        repo_col.addWidget(self.repo_path_label)

        self.repo_hint_label = QLabel()
        self.repo_hint_label.setObjectName('muted')
        self.repo_hint_label.setWordWrap(True)
        self.repo_hint_label.setOpenExternalLinks(True)
        repo_col.addWidget(self.repo_hint_label)

        r2 = QHBoxLayout()
        r2.setSpacing(8)
        self.repo_status_label = QLabel()
        self.repo_status_label.setObjectName('muted')
        r2.addWidget(self.repo_status_label, 1)
        self.check_upd_btn = QPushButton(self.m.t('repo.update'))
        self.check_upd_btn.clicked.connect(self.m.update_repo)
        r2.addWidget(self.check_upd_btn)
        repo_col.addLayout(r2)
        grp.add_row(r_repo)
        grp.add_divider()

        # Row 2: Device dependencies
        r_deps = QWidget()
        deps_col = QVBoxLayout(r_deps)
        deps_col.setContentsMargins(18, 14, 18, 14)
        deps_col.setSpacing(10)

        dh = QHBoxLayout()
        dh.setSpacing(10)
        self.deps_dot = _dot(style.NEUTRAL_DOT)
        dh.addWidget(self.deps_dot)
        self.deps_title = QLabel(self.m.t('dep.title'))
        self.deps_title.setObjectName('rowTitle')
        dh.addWidget(self.deps_title)
        self.deps_summary = QLabel(self.m.t('dep.checking'))
        self.deps_summary.setObjectName('muted')
        dh.addWidget(self.deps_summary, 1)
        self.install_all_btn = QPushButton(self.m.t('dep.installAll'))
        self.install_all_btn.setObjectName('creamPill')
        self.install_all_btn.clicked.connect(self.m.install_all_missing)
        dh.addWidget(self.install_all_btn)
        self.recheck_btn = QPushButton(self.m.t('dep.recheck'))
        self.recheck_btn.clicked.connect(self.m.check_deps)
        dh.addWidget(self.recheck_btn)
        self.deps_toggle_btn = QPushButton(self.m.t('dep.hide'))
        self.deps_toggle_btn.setObjectName('ghost')
        self.deps_toggle_btn.clicked.connect(self._toggle_deps_expanded)
        dh.addWidget(self.deps_toggle_btn)
        deps_col.addLayout(dh)

        self.deps_rows_host = QWidget()
        self.deps_rows = QVBoxLayout(self.deps_rows_host)
        self.deps_rows.setContentsMargins(0, 6, 0, 0)
        self.deps_rows.setSpacing(0)
        deps_col.addWidget(self.deps_rows_host)
        grp.add_row(r_deps)
        grp.add_divider()

        # Row 2.5: Shell Cache Folder (mirrors ShellCacheRow.swift)
        r_cache = QWidget()
        rc_lay = QHBoxLayout(r_cache)
        rc_lay.setContentsMargins(18, 12, 18, 12)
        rc_lay.setSpacing(12)
        ccol = QVBoxLayout()
        ccol.setSpacing(2)
        self.cache_title_lbl = QLabel(self.m.t('shellCache.row'))
        self.cache_title_lbl.setObjectName('rowTitle')
        self.cache_path_lbl = QLabel(self.m.shell_cache_path)
        self.cache_path_lbl.setObjectName('mono')
        self.cache_path_lbl.setWordWrap(True)
        self.cache_note_lbl = QLabel(self.m.t('shellCache.note'))
        self.cache_note_lbl.setObjectName('muted')
        self.cache_note_lbl.setWordWrap(True)
        self.cache_status_lbl = QLabel('')
        self.cache_status_lbl.setObjectName('muted')
        self.cache_status_lbl.setWordWrap(True)
        self.cache_status_lbl.hide()
        ccol.addWidget(self.cache_title_lbl)
        ccol.addWidget(self.cache_path_lbl)
        ccol.addWidget(self.cache_note_lbl)
        ccol.addWidget(self.cache_status_lbl)
        rc_lay.addLayout(ccol, 1)

        self.cache_open_btn = QPushButton(self.m.t('shellCache.open'))
        self.cache_open_btn.clicked.connect(self._open_shell_cache)
        rc_lay.addWidget(self.cache_open_btn)

        self.cache_move_btn = QPushButton(self.m.t('shellCache.move'))
        self.cache_move_btn.clicked.connect(self._move_shell_cache)
        rc_lay.addWidget(self.cache_move_btn)

        self.cache_default_btn = QPushButton(self.m.t('shellCache.useDefault'))
        self.cache_default_btn.clicked.connect(self._reset_shell_cache)
        self.cache_default_btn.setVisible(not self.m.shell_cache_is_default)
        rc_lay.addWidget(self.cache_default_btn)
        grp.add_row(r_cache)
        grp.add_divider()

        # Row 2.6: Fast Refresh Seed Compression (seedCompress.settings.*)
        r_seed = QWidget()
        rsd_lay = QHBoxLayout(r_seed)
        rsd_lay.setContentsMargins(18, 12, 18, 12)
        rsd_lay.setSpacing(12)
        self.seed_compress_dot = _dot(style.NEUTRAL_DOT)
        rsd_lay.addWidget(self.seed_compress_dot)
        sd_col = QVBoxLayout()
        sd_col.setSpacing(2)
        self.seed_compress_title_lbl = QLabel(self.m.t('seedCompress.settings.title'))
        self.seed_compress_title_lbl.setObjectName('rowTitle')
        self.seed_compress_status_lbl = QLabel(self.m.t('seedCompress.settings.statusEmpty'))
        self.seed_compress_status_lbl.setObjectName('muted')
        self.seed_compress_status_lbl.setWordWrap(True)
        self.seed_compress_notice_lbl = QLabel('')
        self.seed_compress_notice_lbl.setWordWrap(True)
        self.seed_compress_notice_lbl.hide()
        sd_col.addWidget(self.seed_compress_title_lbl)
        sd_col.addWidget(self.seed_compress_status_lbl)
        sd_col.addWidget(self.seed_compress_notice_lbl)
        rsd_lay.addLayout(sd_col, 1)

        self.seed_compress_rescan_btn = QPushButton(self.m.t('seedCompress.settings.rescanButton'))
        self.seed_compress_rescan_btn.clicked.connect(self._on_seed_compress_rescan_clicked)
        rsd_lay.addWidget(self.seed_compress_rescan_btn)

        self.seed_compress_btn = QPushButton(self.m.t('seedCompress.settings.compressButton'))
        self.seed_compress_btn.clicked.connect(self._on_seed_compress_clicked)
        rsd_lay.addWidget(self.seed_compress_btn)
        grp.add_row(r_seed)
        grp.add_divider()

        # Row 2.8: Windows Security exclusions (Windows / NSPB_SHOW_DEFENDER_ROW=1)
        self.defender_row_widget = QWidget()
        rdef_lay = QHBoxLayout(self.defender_row_widget)
        rdef_lay.setContentsMargins(18, 12, 18, 12)
        rdef_lay.setSpacing(12)
        self.defender_dot = _dot(style.AMBER)
        rdef_lay.addWidget(self.defender_dot)
        def_col = QVBoxLayout()
        def_col.setSpacing(2)
        def_head = QHBoxLayout()
        def_head.setSpacing(8)
        self.defender_title_lbl = QLabel(self.m.t('defender.title'))
        self.defender_title_lbl.setObjectName('rowTitle')
        def_head.addWidget(self.defender_title_lbl)
        self.defender_badge_lbl = QLabel('')
        def_head.addWidget(self.defender_badge_lbl)
        def_head.addStretch(1)
        def_col.addLayout(def_head)

        self.defender_summary_lbl = QLabel('')
        self.defender_summary_lbl.setObjectName('mono')
        self.defender_summary_lbl.setWordWrap(True)
        self.defender_note_lbl = QLabel(self.m.t('defender.note'))
        self.defender_note_lbl.setObjectName('muted')
        self.defender_note_lbl.setWordWrap(True)
        self.defender_status_lbl = QLabel('')
        self.defender_status_lbl.setObjectName('muted')
        self.defender_status_lbl.setWordWrap(True)
        self.defender_status_lbl.hide()
        def_col.addWidget(self.defender_summary_lbl)
        def_col.addWidget(self.defender_note_lbl)
        def_col.addWidget(self.defender_status_lbl)
        rdef_lay.addLayout(def_col, 1)

        def_btn_col = QVBoxLayout()
        def_btn_col.setSpacing(6)
        self.defender_btn = QPushButton(self.m.t('defender.addBtn'))
        self.defender_btn.setMinimumWidth(148)
        self.defender_btn.clicked.connect(self._on_defender_clicked)
        def_btn_col.addWidget(self.defender_btn)

        self.defender_remove_btn = QPushButton(self.m.t('defender.removeBtn'))
        self.defender_remove_btn.setObjectName('ghost')
        self.defender_remove_btn.setMinimumWidth(148)
        self.defender_remove_btn.hide()
        self.defender_remove_btn.clicked.connect(self._on_defender_remove_clicked)
        def_btn_col.addWidget(self.defender_remove_btn)
        rdef_lay.addLayout(def_btn_col)
        grp.add_row(self.defender_row_widget)
        self.defender_div = grp.add_divider()

        # Row 3: Copy Diagnostics (diag.title / diag.copy)
        r_diag = QWidget()
        rd_lay = QHBoxLayout(r_diag)
        rd_lay.setContentsMargins(18, 12, 18, 12)
        rd_lay.setSpacing(12)
        dcol = QVBoxLayout()
        dcol.setSpacing(2)
        self.diag_title_lbl = QLabel(self.m.t('diag.title'))
        self.diag_title_lbl.setObjectName('rowTitle')
        self.diag_note_lbl = QLabel(self.m.t('diag.note'))
        self.diag_note_lbl.setObjectName('muted')
        self.diag_note_lbl.setWordWrap(True)
        dcol.addWidget(self.diag_title_lbl)
        dcol.addWidget(self.diag_note_lbl)
        rd_lay.addLayout(dcol, 1)
        self.diag_btn = QPushButton(self.m.t('diag.copy'))
        self.diag_btn.setMinimumWidth(148)
        self.diag_btn.clicked.connect(self._copy_diagnostics)
        rd_lay.addWidget(self.diag_btn)
        grp.add_row(r_diag)

        return grp

    def _open_shell_cache(self) -> None:
        p = Path(self.m.shell_cache_path)
        try:
            p.mkdir(parents=True, exist_ok=True)
        except OSError:
            pass
        pu.reveal(str(p))

    def _move_shell_cache(self) -> None:
        d = QFileDialog.getExistingDirectory(
            self,
            self.m.t('shellCache.pickMessage'),
            str(Path(self.m.shell_cache_path).parent),
        )
        if not d:
            return
        ok, msg = self.m.move_shell_cache(d)
        self.cache_status_lbl.setText(msg)
        self.cache_status_lbl.setStyleSheet(
            f'color: {style.GREEN if ok else style.AMBER}; font-size: 12px;'
        )
        self.cache_status_lbl.show()
        self._refresh_all()

    def _reset_shell_cache(self) -> None:
        ok, msg = self.m.reset_shell_cache_default()
        self.cache_status_lbl.setText(msg)
        self.cache_status_lbl.setStyleSheet(
            f'color: {style.GREEN if ok else style.AMBER}; font-size: 12px;'
        )
        self.cache_status_lbl.show()
        self._refresh_all()

    def _seed_compress_game_names(self) -> dict[str, str]:
        return {
            g.title_id.upper(): g.name
            for g in getattr(self.m.library, 'games', [])
            if getattr(g, 'title_id', '') and getattr(g, 'name', '')
        }

    def _refresh_seed_compress_row(self) -> None:
        t = self.m.t
        self.seed_compress_title_lbl.setText(t('seedCompress.settings.title'))
        self.seed_compress_rescan_btn.setText(t('seedCompress.settings.rescanButton'))
        self.seed_compress_btn.setText(t('seedCompress.settings.compressButton'))
        summary = self._seed_compress_summary
        if summary is None:
            _set_dot(self.seed_compress_dot, style.NEUTRAL_DOT)
            self.seed_compress_status_lbl.setText(t('seedCompress.settings.statusEmpty'))
        elif summary.total_games > 0:
            _set_dot(self.seed_compress_dot, style.AMBER)
            self.seed_compress_status_lbl.setText(
                t(
                    'seedCompress.settings.statusFound',
                    summary.total_games,
                    sc.format_bytes(summary.uncompressed_bytes),
                )
            )
        elif summary.total_seed_games > 0:
            _set_dot(self.seed_compress_dot, style.GREEN)
            self.seed_compress_status_lbl.setText(t('seedCompress.settings.statusAllCompressed'))
        else:
            _set_dot(self.seed_compress_dot, style.NEUTRAL_DOT)
            self.seed_compress_status_lbl.setText(t('seedCompress.settings.statusEmpty'))

        notice_kind = getattr(self, '_seed_compress_notice_kind', '')
        if notice_kind == 'zstd_missing':
            self.seed_compress_notice_lbl.setText(t('seedCompress.settings.zstdMissing'))
            self.seed_compress_notice_lbl.setStyleSheet(f'color: {style.AMBER}; font-size: 12px;')
            self.seed_compress_notice_lbl.show()
        elif notice_kind == 'none':
            self.seed_compress_notice_lbl.setText(t('seedCompress.settings.noneNotice'))
            self.seed_compress_notice_lbl.setStyleSheet(f'color: {style.MUTED}; font-size: 12px;')
            self.seed_compress_notice_lbl.show()
        else:
            self.seed_compress_notice_lbl.hide()

        busy = bool(self.m.running or self._seed_compress_scanning)
        self.seed_compress_rescan_btn.setEnabled(not busy)
        self.seed_compress_btn.setEnabled(not busy)

    def _start_seed_compress_scan(self, *, open_after: bool, auto_prompt: bool) -> None:
        if self._window_closed:
            return
        self._seed_compress_scan_gen += 1
        gen = self._seed_compress_scan_gen
        self._seed_compress_scanning = True
        self._refresh_seed_compress_row()

        eng_path = self.m.engine_path
        py_exe = self.m.python_path or None
        names = self._seed_compress_game_names()
        bridge_ref = weakref.ref(self._assess_bridge)
        win_ref = weakref.ref(self)

        def _worker() -> None:
            summary = sc.scan_uncompressed(
                engine_path=eng_path,
                python_exe=py_exe,
                game_names=names,
            )
            b = bridge_ref()
            if b is not None:
                def _deliver() -> None:
                    w = win_ref()
                    if w is not None:
                        w._handle_seed_compress_scan_done(
                            gen,
                            summary,
                            open_after=open_after,
                            auto_prompt=auto_prompt,
                        )
                b.safe_emit(_deliver)

        threading.Thread(target=_worker, daemon=True, name='seed-zstd-scan').start()

    def _handle_seed_compress_scan_done(
        self,
        gen: int,
        summary: sc.SeedScanSummary,
        *,
        open_after: bool,
        auto_prompt: bool,
    ) -> None:
        if self._window_closed or gen != self._seed_compress_scan_gen:
            return
        self._seed_compress_scanning = False
        self._seed_compress_summary = summary

        if auto_prompt:
            if (
                summary.total_games > 0
                and summary.zstd_available
                and not self.m.running
                and not sc.is_prompt_dismissed(self.m)
                and not (self._onboarding_dialog is not None and self._onboarding_dialog.isVisible())
            ):
                self._open_seed_compression_dialog(summary, auto_prompt=True)
        elif open_after:
            if self.m.running:
                self._refresh_seed_compress_row()
                return
            if not summary.zstd_available:
                self._seed_compress_notice_kind = 'zstd_missing'
            elif summary.total_games == 0:
                self._seed_compress_notice_kind = 'none'
            else:
                self._seed_compress_notice_kind = ''
                self._open_seed_compression_dialog(summary, auto_prompt=False)
        self._refresh_seed_compress_row()

    def _open_seed_compression_dialog(self, summary: sc.SeedScanSummary, *, auto_prompt: bool) -> None:
        if self._seed_compress_dialog is not None and self._seed_compress_dialog.isVisible():
            self._seed_compress_dialog.raise_()
            self._seed_compress_dialog.activateWindow()
            return
        dlg = SeedCompressionDialog(self.m, summary, auto_prompt=auto_prompt, parent=self)
        self._seed_compress_dialog = dlg
        dlg.exec()
        self._seed_compress_dialog = None
        if dlg.did_compress and not self._window_closed:
            self._seed_compress_notice_kind = ''
            self._start_seed_compress_scan(open_after=False, auto_prompt=False)

    def _on_seed_compress_rescan_clicked(self) -> None:
        self._seed_compress_notice_kind = ''
        self._start_seed_compress_scan(open_after=False, auto_prompt=False)

    def _on_seed_compress_clicked(self) -> None:
        if self.m.running or self._seed_compress_scanning:
            return
        self._seed_compress_notice_kind = ''
        self._start_seed_compress_scan(open_after=True, auto_prompt=False)

    def _on_defender_clicked(self) -> None:
        dlg = DefenderPromptDialog(self.m, mode='manual', parent=self)
        dlg.exec()
        if dlg.choice == 'add':
            self.m.apply_defender_exclusions()

    def _on_defender_remove_clicked(self) -> None:
        dlg = DefenderPromptDialog(self.m, mode='remove', parent=self)
        dlg.exec()
        if dlg.choice == 'remove':
            self.m.remove_defender_exclusions()

    def _refresh_defender(self) -> None:
        show_def = bool(getattr(self.m, 'show_defender_ui', False))
        self.defender_row_widget.setVisible(show_def)
        div_wrap = self.defender_div.parentWidget()
        if div_wrap is not None:
            div_wrap.setVisible(show_def)
        if not show_def:
            return
        t = self.m.t
        state, folders, procs = self.m.defender_info()
        rec_fn = getattr(self.m, 'defender_recorded_info', None)
        rec_dirs, rec_procs = rec_fn() if callable(rec_fn) else ([], [])
        busy = bool(getattr(self.m, 'defender_busy', False))
        _set_dot(self.defender_dot, style.GREEN if state == 'ready' else style.AMBER)
        self.defender_title_lbl.setText(t('defender.title'))
        status_key = {
            'ready': 'defender.status.ready',
            'partial': 'defender.status.partial',
        }.get(state, 'defender.status.needed')
        self.defender_badge_lbl.setText(t(status_key))
        self.defender_badge_lbl.setStyleSheet(
            f'color: {style.GREEN if state == "ready" else style.AMBER}; font-size: 12px; font-weight: 600;'
        )
        self.defender_summary_lbl.setText(t('defender.summary', len(folders), len(procs)))
        self.defender_note_lbl.setText(t('defender.note'))
        status_msg = getattr(self.m, 'defender_status_msg', '')
        if status_msg:
            msg_ok = bool(getattr(self.m, 'defender_status_ok', False))
            self.defender_status_lbl.setText(status_msg)
            self.defender_status_lbl.setStyleSheet(
                f'color: {style.GREEN if msg_ok else style.AMBER}; font-size: 12px;'
            )
            self.defender_status_lbl.show()
        else:
            self.defender_status_lbl.hide()
        self.defender_btn.setText(
            t('defender.addingBtn')
            if busy
            else t('defender.updateBtn' if state == 'ready' else 'defender.addBtn')
        )
        self.defender_btn.setObjectName('creamPill' if (state != 'ready' and not busy) else '')
        self.defender_btn.setEnabled(not busy and not self.m.running)
        self.defender_btn.style().unpolish(self.defender_btn)
        self.defender_btn.style().polish(self.defender_btn)
        self.defender_remove_btn.setText(t('defender.removeBtn'))
        self.defender_remove_btn.setVisible(state in ('ready', 'partial') or bool(rec_dirs or rec_procs))
        self.defender_remove_btn.setEnabled(not busy and not self.m.running)

    def _restore_diag_label(self) -> None:
        if getattr(self, '_window_closed', False):
            return
        try:
            self.diag_btn.setText(self.m.t('diag.copy'))
        except RuntimeError:
            pass

    def _copy_diagnostics(self) -> None:
        report = feat.Diagnostics.format_report(
            app_version=APP_VERSION,
            repo_path=self.m.repo_path,
            deps=self.m.deps,
            last_log=self.log.toPlainText(),
        )
        cb = QApplication.clipboard()
        if cb:
            cb.setText(report)
        self.diag_btn.setText(self.m.t('diag.copied'))
        QTimer.singleShot(2000, self, self._restore_diag_label)

    def _toggle_deps_expanded(self) -> None:
        self._deps_expanded = not self._deps_expanded
        self.deps_rows_host.setVisible(self._deps_expanded)
        self.deps_toggle_btn.setText(self.m.t('dep.hide' if self._deps_expanded else 'dep.show'))

    def _build_app_card(self) -> CardGroup:
        grp = CardGroup(title=self.m.t('section.app'))

        # Row 1: Language dropdown
        r_lang = QWidget()
        rl_lay = QHBoxLayout(r_lang)
        rl_lay.setContentsMargins(18, 12, 18, 12)
        self.app_lang_lbl = QLabel(self.m.t('settings.language'))
        self.app_lang_lbl.setObjectName('rowTitle')
        rl_lay.addWidget(self.app_lang_lbl, 1)

        self.lang_combo = LauncherComboBox()
        self.lang_combo.setMinimumWidth(148)
        for lg in Lang.all():
            self.lang_combo.addItem(lg.name, lg.code)
        curr_idx = next((i for i, lg in enumerate(Lang.all()) if lg.code == self.m.lang.code), 0)
        self.lang_combo.setCurrentIndex(curr_idx)
        self.lang_combo.currentIndexChanged.connect(self._on_lang_combo_changed)
        rl_lay.addWidget(self.lang_combo)
        grp.add_row(r_lang)
        grp.add_divider()

        # Row 2: Notify when a build ends
        r_notif = QWidget()
        rn_lay = QHBoxLayout(r_notif)
        rn_lay.setContentsMargins(18, 12, 18, 12)
        ncol = QVBoxLayout()
        ncol.setSpacing(2)
        self.notif_title_lbl = QLabel(self.m.t('settings.notify'))
        self.notif_title_lbl.setObjectName('rowTitle')
        self.notif_note_lbl = QLabel(self.m.t('settings.notifyNote'))
        self.notif_note_lbl.setObjectName('muted')
        self.notif_note_lbl.setWordWrap(True)
        ncol.addWidget(self.notif_title_lbl)
        ncol.addWidget(self.notif_note_lbl)
        rn_lay.addLayout(ncol, 1)
        notif_on = self.m.settings_value('notifyOnComplete', True)
        self.notif_switch = LauncherSwitch(bool(notif_on))
        self.notif_switch.toggled.connect(lambda v: self.m.settings_set('notifyOnComplete', v))
        rn_lay.addWidget(self.notif_switch)
        grp.add_row(r_notif)
        grp.add_divider()

        # Row 3: Run setup again (OnboardingDialog)
        r_setup = QWidget()
        rs_lay = QHBoxLayout(r_setup)
        rs_lay.setContentsMargins(18, 12, 18, 12)
        scol = QVBoxLayout()
        scol.setSpacing(2)
        self.setup_row_title = QLabel(self.m.t('settings.setup'))
        self.setup_row_title.setObjectName('rowTitle')
        self.setup_row_note = QLabel(self.m.t('settings.setupNote'))
        self.setup_row_note.setObjectName('muted')
        self.setup_row_note.setWordWrap(True)
        scol.addWidget(self.setup_row_title)
        scol.addWidget(self.setup_row_note)
        rs_lay.addLayout(scol, 1)
        self.run_onboarding_btn = QPushButton(self.m.t('settings.setupBtn'))
        self.run_onboarding_btn.setMinimumWidth(148)
        self.run_onboarding_btn.clicked.connect(self._open_onboarding)
        rs_lay.addWidget(self.run_onboarding_btn)
        grp.add_row(r_setup)
        grp.add_divider()

        # Row 4: App Version
        r_ver = QWidget()
        rv_lay = QHBoxLayout(r_ver)
        rv_lay.setContentsMargins(18, 12, 18, 12)
        rv_lay.setSpacing(12)
        self.ver_dot = _dot(style.GREEN)
        rv_lay.addWidget(self.ver_dot)
        vcol = QVBoxLayout()
        vcol.setSpacing(2)
        self.ver_title_lbl = QLabel(self.m.t('app.version', APP_VERSION))
        self.ver_title_lbl.setObjectName('rowTitle')
        self.ver_status_lbl = QLabel(self.m.t('app.upToDate'))
        self.ver_status_lbl.setObjectName('muted')
        self.ver_status_lbl.setWordWrap(True)
        vcol.addWidget(self.ver_title_lbl)
        vcol.addWidget(self.ver_status_lbl)
        rv_lay.addLayout(vcol, 1)
        self.ver_action_btn = QPushButton(self.m.t('repo.update'))
        self.ver_action_btn.setMinimumWidth(148)
        self.ver_action_btn.clicked.connect(self._on_version_action_clicked)
        rv_lay.addWidget(self.ver_action_btn)
        grp.add_row(r_ver)

        return grp

    def _on_lang_combo_changed(self, idx: int) -> None:
        code = self.lang_combo.itemData(idx)
        if code and code != self.m.lang.code:
            self.m.set_lang(Lang(str(code)))

    @staticmethod
    def should_show_onboarding(model: Model) -> bool:
        """Mirror OnboardingLaunch (Mac): show on first run unless dependencies, keys and games folder are already set."""
        if os.environ.get('NSPB_ONBOARDING_FORCE') == '1':
            return True
        if model.settings_value('onboardingComplete', False):
            return False
        deps_ok = bool(model.deps) and all(d.ok for d in model.deps if d.required)
        keys_ok = bool(model.keys_path and os.path.isfile(model.keys_path))
        games_ok = bool(model.library.games_folder or model.library.games)
        if deps_ok and keys_ok and games_ok:
            model.settings_set('onboardingComplete', True)
            return False
        return True

    def _maybe_show_onboarding(self) -> None:
        if self._onboarding_checked or not self.m.deps_checked or not self.isVisible():
            return
        self._onboarding_checked = True
        if self.should_show_onboarding(self.m):
            QTimer.singleShot(0, self._open_onboarding)
        else:
            self._maybe_check_seed_compression()

    def _maybe_check_seed_compression(self) -> None:
        if (
            not self._perform_startup_checks
            or self._seed_compress_checked
            or self._window_closed
            or not self.m.deps_checked
            or self.m.running
        ):
            return
        if self._onboarding_dialog is not None and self._onboarding_dialog.isVisible():
            return
        self._seed_compress_checked = True
        self._start_seed_compress_scan(open_after=False, auto_prompt=True)

    def showEvent(self, event) -> None:
        super().showEvent(event)
        self._maybe_show_onboarding()

    def _open_onboarding(self) -> None:
        if getattr(self, '_window_closed', False):
            return
        try:
            _ = self.isVisible()
        except RuntimeError:
            return
        if self._onboarding_dialog is not None and self._onboarding_dialog.isVisible():
            self._onboarding_dialog.raise_()
            self._onboarding_dialog.activateWindow()
            return
        dlg = OnboardingDialog(self.m, self)
        self._onboarding_dialog = dlg
        dlg.finished.connect(lambda _res: self._refresh_all())
        dlg.open()

    # ================================================================ Bottom Activity Bar

    def _build_activity_bar(self) -> QFrame:
        bar = QFrame()
        bar.setObjectName('activityBar')
        bar.setFixedHeight(44)
        row = QHBoxLayout(bar)
        row.setContentsMargins(28, 0, 28, 0)
        row.setSpacing(12)

        self.act_dot = StatusDot(style.NEUTRAL_DOT, size=7)
        row.addWidget(self.act_dot)

        self.act_title = QLabel(self.m.t('library.localNote'))
        self.act_title.setStyleSheet('font-size: 12px; font-weight: 600;')
        self.act_title.setSizePolicy(QSizePolicy.Fixed, QSizePolicy.Preferred)
        row.addWidget(self.act_title)

        self.act_detail = ElidedLabel('', elide_mode=Qt.ElideMiddle)
        self.act_detail.setObjectName('muted')
        row.addWidget(self.act_detail, 1)

        self.act_progress = QProgressBar()
        self.act_progress.setRange(0, 100)
        self.act_progress.setTextVisible(False)
        self.act_progress.setFixedWidth(160)
        self.act_progress.hide()
        row.addWidget(self.act_progress)

        self.act_view_btn = QPushButton(self.m.t('library.viewBuild'))
        self.act_view_btn.setObjectName('ghost')
        self.act_view_btn.clicked.connect(lambda: self._switch_page('builds'))
        self.act_view_btn.hide()
        row.addWidget(self.act_view_btn)

        self.act_stop_btn = QPushButton(self.m.t('btn.stop'))
        self.act_stop_btn.setObjectName('danger')
        self.act_stop_btn.clicked.connect(self._cancel_active_and_queued_builds)
        self.act_stop_btn.hide()
        row.addWidget(self.act_stop_btn)

        return bar

    def _refresh_activity_bar(self) -> None:
        self.activity_bar.setVisible(not self.m.running or self._current_page != 'builds')
        if self.m.running:
            self.act_dot.set_color(style.AMBER)
            act_lbl = self.m.t('activity.ios' if self.m.target == 'ios' else 'activity.mac')
            bq_store = getattr(self.m, 'build_queue', None)
            if bq_store is not None and not bq_store.is_empty:
                cur, total = bq_store.progress_counts()
                if total > 0:
                    act_lbl = f'{act_lbl} ({cur} / {total})'
            self.act_title.setText(act_lbl)
            curr_stage = next((s for s in self.m.stages if s.state == 'running'), None)
            done_cnt = sum(1 for s in self.m.stages if s.state == 'done')
            total_cnt = max(7, len(self.m.stages))
            pct = int(min(95, (done_cnt * 100) // total_cnt))
            self.act_detail.setText(f"{curr_stage.name}: {curr_stage.detail}" if curr_stage else '')
            self.act_progress.setValue(pct)
            self.act_progress.show()
            self.act_view_btn.setText(self.m.t('library.viewBuild'))
            self.act_view_btn.setVisible(self._current_page != 'builds')
            self.act_stop_btn.setText(self.m.t('btn.stop'))
            self.act_stop_btn.show()
        else:
            has_block = bool(
                self.m.repo_ok and self.m.deps_checked and self.m.all_deps_ok and self.m.prebuild_block_reason()
            )
            self.act_dot.set_color(
                style.GREEN if self.m.can_build else (style.AMBER if has_block else style.NEUTRAL_DOT)
            )
            self.act_title.setText(self.m.t('library.localNote'))
            self.act_detail.setText(self.footer.text())
            self.act_progress.hide()
            self.act_view_btn.hide()
            self.act_stop_btn.hide()

    def _add_current_to_queue(self) -> None:
        if not hasattr(self.m, 'enqueue_current_game'):
            return
        if self.m.enqueue_current_game():
            if self.m.base_path:
                g = self.m.library.remember_inputs(
                    base_path=self.m.base_path,
                    update_path=self.m.update_path,
                    dlc_paths=self.m.dlc_paths,
                    keys_path=self.m.keys_path,
                    output_dir=self.m.out_dir,
                    repo_path=self.m.engine_path,
                )
                if g:
                    self.m.artwork.request_banner_async(g.title_id)
            self._refresh_queue_card()

    def _open_queue_select_dialog(self, discovered: list[bq.DiscoveredGame] | None = None) -> None:
        dlg = bq.QueueSelectGamesDialog(self.m, self.m.build_queue, discovered=discovered, parent=self)
        if dlg.exec() != QDialog.DialogCode.Accepted:
            return
        chosen = dlg.chosen_entries()
        if chosen:
            self.m.build_queue.enqueue(chosen)
            self._refresh_queue_card()

    def _refresh_queue_card(self) -> None:
        if hasattr(self, 'queue_card'):
            self.queue_card.refresh()
        if hasattr(self, 'add_queue_btn'):
            self.add_queue_btn.setText(self.m.t('queue.add'))
            snap = self.m.snapshot_current_queue_entry() if hasattr(self.m, 'snapshot_current_queue_entry') else None
            can_add = (
                snap is not None
                and not self.m.running
                and self.m.build_queue.can_enqueue(snap)
            )
            self.add_queue_btn.setEnabled(can_add)
        self._refresh_activity_bar()

    def _on_queue_batch_completed(self, done_c: int, fail_c: int, skip_c: int) -> None:
        self._refresh_library()
        self._refresh_install_card()
        self._refresh_queue_card()
        parts: list[str] = []
        if done_c:
            parts.append(f"{self.m.t('queue.status.done')}: {done_c}")
        if fail_c:
            parts.append(f"{self.m.t('queue.status.failed')}: {fail_c}")
        if skip_c:
            parts.append(f"{self.m.t('queue.status.skipped')}: {skip_c}")
        if parts:
            self.footer.setStyleSheet(f'color: {style.AMBER if fail_c else style.GREEN}; font-size: 12.5px;')
            self.footer.setText(f"{self.m.t('queue.title')} · " + ' · '.join(parts))
        if self.m.settings_value('notifyOnComplete', True) and not self.isActiveWindow():
            QApplication.beep()

    # ================================================================ Refresh Logic

    def _refresh_all(self) -> None:
        t = self.m.t
        self.lang_btn.setText(self.m.lang.toggle_label)

        # Sync language dropdown without re-triggering signal
        self.lang_combo.blockSignals(True)
        curr_idx = next((i for i, lg in enumerate(Lang.all()) if lg.code == self.m.lang.code), 0)
        self.lang_combo.setCurrentIndex(curr_idx)
        self.lang_combo.blockSignals(False)

        # Navigation bar texts
        self.nav_seg.set_items(
            [('library', t('nav.library')), ('builds', t('nav.builds'))],
            selected=self._current_page if self._current_page in ('library', 'builds') else '',
        )
        self.settings_btn.setToolTip(t('nav.settings'))
        self.settings_btn.setAccessibleName(t('nav.settings'))
        self.search_input.setPlaceholderText(t('library.search'))
        self.stale_shader_dismiss_btn.setToolTip(t('library.dismissSkipped'))
        self.stale_shader_dismiss_btn.setAccessibleName(t('library.dismissSkipped'))
        if self._stale_shader_reason:
            self.stale_shader_title.setText(t(TITLE))
            self.stale_shader_body.setText(t(TEXT[self._stale_shader_reason]))

        # Headings & Cards
        self.running_setup.setText(t('section.setup'))
        self.preparing.setText(t('library.preparing'))
        self._refresh_engine_switcher()
        self.files_group.set_title(t('section.files'))
        self.files_group.set_footer(t('msg.workdirHint'))
        self.folder_cta_title.setText(t('build.folderCTA') + ' · ' + t('data.note'))
        self.folder_cta_sub.setText(t('build.folderNote') + ' (' + t('data.folderHint') + ')')
        self.pick_folder_btn.setText(t('data.pickFolder'))
        arrow = '▾' if self._options_expanded else '▸'
        self.opt_toggle_btn.setText(f"{arrow}  {t('build.options').replace('&', '&&')}")
        self.out_title_lbl.setText(t('build.saveTo'))
        self.out_btn.setText(t('build.outDir'))
        self.out_clear_btn.setText(t('data.clear'))

        self.target_group.set_title(t('section.target'))
        self.bc_title_lbl.setText(t('opt.bc'))
        self.bc_note_lbl.setText(t('opt.bc.note'))
        self.auto_fetch_cheats_title_lbl.setText(t('opt.autoFetchCheats'))
        self.auto_fetch_cheats_note_lbl.setText(t('opt.autoFetchCheats.note'))
        self.build_cheats_btn.setText(t('cheats.menu'))
        self.build_amiibo_btn.setText(t('amiibo.menuButton'))

        self.stages_card.set_title(t('prog.title'))
        self.log_group.set_title(t('build.log'))
        self.copy_log_btn.setText(t('diag.copy'))
        self.export_log_btn.setText(t('log.export'))
        self._set_log_expanded(self._log_expanded)
        self.log.setPlaceholderText(t('log.placeholder'))

        # Settings page texts
        self.settings_heading.set_text(t('settings.heading'), t('settings.note'))
        self.settings_lib_group.set_title(t('section.library'))
        self.lib_folder_title.setText(t('library.folderTitle'))
        self.lib_folder_path_lbl.setText(self.m.library.games_folder or t('library.folderUnset'))
        self.lib_folder_hint_lbl.setText(t('library.folderHint'))
        _set_dot(self.lib_folder_dot, style.GREEN if self.m.library.games_folder else style.NEUTRAL_DOT)
        self.settings_rescan_btn.setText(t('library.rescan'))
        self.settings_lib_choose_btn.setText(t('library.chooseFolder'))

        self.tools_group.set_title(t('section.tools'))
        self.repo_title.setText(t('repo.title'))
        self.repo_sub.setText(t('repo.note'))
        self.clone_btn.setText(t('repo.download'))
        self.repo_btn.setText(t('repo.choose'))
        self.check_upd_btn.setText(t('repo.update'))
        self.deps_title.setText(t('dep.title'))
        self.recheck_btn.setText(t('dep.recheck'))
        self.deps_toggle_btn.setText(t('dep.hide' if self._deps_expanded else 'dep.show'))
        self.install_all_btn.setText(t('dep.installAll'))
        self.cache_title_lbl.setText(t('shellCache.row'))
        self.cache_path_lbl.setText(self.m.shell_cache_path)
        self.cache_note_lbl.setText(t('shellCache.note'))
        self.cache_open_btn.setText(t('shellCache.open'))
        self.cache_move_btn.setText(t('shellCache.move'))
        self.cache_default_btn.setText(t('shellCache.useDefault'))
        self.cache_default_btn.setVisible(not self.m.shell_cache_is_default)
        self._refresh_seed_compress_row()
        self.diag_title_lbl.setText(t('diag.title'))
        self.diag_note_lbl.setText(t('diag.note'))
        self.diag_btn.setText(t('diag.copy'))
        self.reveal_ipa_btn.setText(f"{t('shell.showInFinder')} · {t('delete.part.ipa')}")
        self.reveal_arc_btn.setText(f"{t('shell.showInFinder')} · {t('delete.part.archive')}")
        self.reveal_app_btn.setText(t('delete.part.macApp'))
        self.top_bar.recenter_nav()

        self.app_group.set_title(t('section.app'))
        self.app_lang_lbl.setText(t('settings.language'))
        self.notif_title_lbl.setText(t('settings.notify'))
        self.notif_note_lbl.setText(t('settings.notifyNote'))
        self.setup_row_title.setText(t('settings.setup'))
        self.setup_row_note.setText(t('settings.setupNote'))
        self.run_onboarding_btn.setText(t('settings.setupBtn'))
        self.ver_title_lbl.setText(t('app.version', APP_VERSION))
        self.ver_status_lbl.setText(self.m.app_update_status or t('app.upToDate'))
        if self.m.app_update is not None:
            _set_dot(self.ver_dot, style.ORANGE)
            base_label = t('app.updateBtn', self.m.app_update.tag)
            prog = self.m.app_update_progress
            if prog is not None:
                for btn in (self.update_btn, self.ver_action_btn):
                    if btn.minimumWidth() == 0:
                        btn.setText(base_label)
                        btn.setStyleSheet('')
                        btn.setMinimumWidth(btn.sizeHint().width())
                clamped = min(max(prog, 0.0), 1.0)
                pct = int(round(clamped * 100))
                btn_label = f'{pct}%'
                stop_a = min(max(clamped, 0.001), 0.998)
                stop_b = min(stop_a + 0.001, 0.999)
                grad = (
                    f'qlineargradient(x1:0, y1:0, x2:1, y2:0, '
                    f'stop:0 {style.AMBER}, stop:{stop_a:.3f} {style.AMBER}, '
                    f'stop:{stop_b:.3f} {style.TRACK}, stop:1 {style.TRACK})'
                )
                self.update_btn.setStyleSheet(
                    f'background: {grad}; color: {style.TEXT}; border: 1px solid {style.CARD_EDGE}; '
                    f'border-radius: 14px; padding: 6px 18px; min-height: 20px; font-size: 13px; font-weight: 700;'
                )
                self.ver_action_btn.setStyleSheet(
                    f'background: {grad}; color: {style.TEXT}; border: 1px solid {style.CARD_EDGE}; '
                    f'border-radius: 12px; padding: 6px 16px; min-height: 18px; font-size: 12.5px; font-weight: 600;'
                )
            else:
                btn_label = base_label
                self.update_btn.setStyleSheet('')
                self.ver_action_btn.setStyleSheet('')
                self.update_btn.setMinimumWidth(0)
                self.ver_action_btn.setMinimumWidth(148)
            self.ver_action_btn.setText(btn_label)
            self.update_btn.setText(btn_label)
            self.update_btn.setEnabled(not self.m.app_update_busy and not self.m.running)
            self.update_btn.show()
        else:
            _set_dot(self.ver_dot, style.GREEN)
            self.ver_action_btn.setStyleSheet('')
            self.ver_action_btn.setMinimumWidth(148)
            self.ver_action_btn.setText(t('repo.update'))
        self.ver_action_btn.setEnabled(not self.m.app_update_busy and not self.m.running)

        self._refresh_engine_banner()
        self._refresh_repo()
        self._refresh_deps()
        self._refresh_inputs()
        self._refresh_target()
        self._refresh_install_card()
        self._refresh_stages()
        self._refresh_running()
        self._refresh_queue_card()
        self._show_failure()
        self._refresh_library()
        self._refresh_activity_bar()

    def _refresh_repo(self) -> None:
        t = self.m.t
        ok = self.m.repo_ok
        busy = self.m.repo_busy
        _set_dot(self.repo_dot, style.GREEN if ok else style.RED)
        self.repo_path_label.setText(self.m.repo_path if ok else t('repo.notFound'))
        self.clone_btn.setVisible(not ok)
        self.clone_btn.setEnabled(not busy and not self.m.running)
        self.repo_btn.setVisible(not self.m.uses_bundled_engine)
        self.repo_btn.setEnabled(not busy and not self.m.running)
        if not ok:
            url = 'https://github.com/LNPANDY/NX2Apple'
            self.repo_hint_label.setText(
                f'{t("repo.firstHint")}<br>{t("repo.manualHint")} '
                f'<a href="{url}" style="color:{style.ACCENT};">{url}</a>{t("repo.manualHint2")}'
            )
            self.repo_hint_label.show()
        else:
            self.repo_hint_label.hide()
        is_git = self.m.repo_is_git
        self.check_upd_btn.setVisible(is_git)
        self.check_upd_btn.setEnabled(not busy and not self.m.running)
        self.repo_status_label.setText(self.m.repo_status or (t('repo.ok') if ok else ''))
        self.repo_status_label.setVisible(bool(self.m.repo_status or ok))
        self._refresh_defender()

    def _clear_dep_rows(self) -> None:
        self._deps_sig = None
        self._dep_row_widgets = {}
        while self.deps_rows.count():
            item = self.deps_rows.takeAt(0)
            w = item.widget()
            if w is not None:
                w.hide()
                w.deleteLater()

    def _refresh_deps(self) -> None:
        t = self.m.t
        if not self.m.deps_checked:
            self._clear_dep_rows()
            _set_dot(self.deps_dot, style.NEUTRAL_DOT)
            self.deps_summary.setText(t('dep.checking'))
            self.install_all_btn.hide()
            self._refresh_running()
            return
        if not self.m.deps:
            self._clear_dep_rows()
            _set_dot(self.deps_dot, style.RED)
            self.deps_summary.setText(t('dep.checkFailed'))
            self.install_all_btn.hide()
            self._refresh_running()
            return

        req_missing = sum(1 for d in self.m.deps if not d.ok and d.required)
        opt_missing = sum(1 for d in self.m.deps if not d.ok and not d.required)
        fixable = any(not d.ok and d.install for d in self.m.deps)
        any_busy = any(d.installing for d in self.m.deps) or bool(getattr(self.m, '_install_all_running', False))
        if req_missing == 0 and opt_missing == 0:
            _set_dot(self.deps_dot, style.GREEN)
            self.deps_summary.setText(t('dep.allReady'))
        elif req_missing == 0:
            _set_dot(self.deps_dot, style.GREEN)
            self.deps_summary.setText(t('dep.onlyOptional', opt_missing))
        elif opt_missing:
            _set_dot(self.deps_dot, style.AMBER)
            self.deps_summary.setText(t('dep.missingOptional', req_missing, opt_missing))
        else:
            _set_dot(self.deps_dot, style.AMBER)
            self.deps_summary.setText(t('dep.missing', req_missing))
        self.install_all_btn.setVisible(fixable)
        self.install_all_btn.setEnabled(not any_busy)

        sig = (
            str(getattr(self.m, 'lang', '')),
            tuple(
                (
                    d.id,
                    bool(d.ok or (getattr(d, 'installing', False) and getattr(d, 'install_detail', ''))),
                    bool(d.install and (not d.ok or d.id == 'ios_sdk')),
                    bool(not d.ok and d.id in ('xcode', 'vcredist')),
                    bool(d.pick_key),
                    bool(not d.ok and d.id in ('ios_sdk', 'metal')),
                    bool(not d.ok and (getattr(d, 'last_error', '') or getattr(d, 'fix_hint', ''))),
                )
                for d in self.m.deps
            ),
        )
        if sig == getattr(self, '_deps_sig', None) and getattr(self, '_dep_row_widgets', None):
            row_map = self._dep_row_widgets
            for d in self.m.deps:
                rw = row_map.get(d.id)
                if not rw:
                    continue
                color = style.GREEN if d.ok else (style.AMBER if getattr(d, 'installing', False) else
                        (style.NEUTRAL_DOT if not d.required else
                        (style.AMBER if d.state is DepState.OLD else style.RED)))
                _set_dot(rw['dot'], color)
                rw['title'].setText(t(d.title_key))
                detail = self._format_dep_detail(d)
                live_detail = getattr(d, 'install_detail', '') if getattr(d, 'installing', False) else ''
                rw['sub'].setText(live_detail or detail or t(d.hint_key))
                ib = rw.get('install_btn')
                if ib is not None:
                    live_stage = getattr(d, 'install_stage', '') if getattr(d, 'installing', False) else ''
                    ib.setText((live_stage or t('dep.installing')) if d.installing else t('dep.install'))
                    ib.setEnabled(not d.installing)
                pb = rw.get('pick_btn')
                if pb is not None:
                    label_key = 'dep.pick.metal' if d.pick_key in ('metal_dir', 'ios_sdk') else 'dep.pick'
                    pb.setText(t(label_key))
                    pb.setEnabled(not d.installing)
                err_lbl = rw.get('err')
                if err_lbl is not None:
                    msg = (d.last_error + ' — ' if d.last_error else '') + (t(d.fix_hint) if d.fix_hint else '')
                    err_lbl.setText(msg)
            self._refresh_running()
            self._maybe_show_onboarding()
            return

        self._clear_dep_rows()
        self._deps_sig = sig
        for d in self.m.deps:
            self.deps_rows.addWidget(make_divider())
            self.deps_rows.addWidget(self._make_dep_row(d))
        install_keyboard_focus_filter(self.deps_rows_host)

        self._refresh_running()
        self._maybe_show_onboarding()

    def _make_dep_row(self, d: Dep) -> QFrame:
        t = self.m.t
        f = QFrame()
        f.setStyleSheet('background: transparent; border: none;')
        outer = QVBoxLayout(f)
        outer.setContentsMargins(0, 10, 0, 10)
        outer.setSpacing(6)

        r = QHBoxLayout()
        r.setSpacing(10)
        color = style.GREEN if d.ok else (style.AMBER if getattr(d, 'installing', False) else
                (style.NEUTRAL_DOT if not d.required else
                (style.AMBER if d.state is DepState.OLD else style.RED)))
        dot_w = _dot(color)
        r.addWidget(dot_w)
        col = QVBoxLayout()
        col.setSpacing(2)
        title = QLabel(t(d.title_key))
        title.setStyleSheet('font-weight: 600;')
        detail = self._format_dep_detail(d)
        live_detail = getattr(d, 'install_detail', '') if getattr(d, 'installing', False) else ''
        sub = QLabel(live_detail or detail or t(d.hint_key))
        sub.setObjectName('mono' if (d.ok or live_detail) else 'muted')
        sub.setWordWrap(True)
        sub.setOpenExternalLinks(True)
        col.addWidget(title)
        col.addWidget(sub)
        r.addLayout(col, 1)

        install_btn = None
        if d.install and (not d.ok or d.id == 'ios_sdk'):
            live_stage = getattr(d, 'install_stage', '') if getattr(d, 'installing', False) else ''
            install_btn = QPushButton((live_stage or t('dep.installing')) if d.installing else t('dep.install'))
            install_btn.setEnabled(not d.installing)
            install_btn.clicked.connect(
                lambda _=False, dep_id=d.id, fallback=d: self.m.install_dep(
                    next((x for x in self.m.deps if x.id == dep_id), fallback)
                )
            )
            r.addWidget(install_btn)
        elif not d.ok and d.id == 'xcode':
            b = QPushButton(t('dep.openAppStore'))
            b.clicked.connect(lambda: QDesktopServices.openUrl(
                QUrl('macappstore://apps.apple.com/app/id497799835')))
            r.addWidget(b)
        elif not d.ok and d.id == 'vcredist':
            b = QPushButton(t('dep.vcredist.download'))
            b.clicked.connect(lambda: QDesktopServices.openUrl(
                QUrl('https://aka.ms/vs/17/release/vc_redist.x64.exe')))
            r.addWidget(b)
        pick_btn = None
        if d.pick_key:
            label_key = 'dep.pick.metal' if d.pick_key in ('metal_dir', 'ios_sdk') else 'dep.pick'
            pick_btn = QPushButton(t(label_key))
            pick_btn.setEnabled(not d.installing)
            pick_btn.clicked.connect(
                lambda _=False, dep_id=d.id, fallback=d: self.m.pick_dep_folder(
                    next((x for x in self.m.deps if x.id == dep_id), fallback)
                )
            )
            r.addWidget(pick_btn)
        outer.addLayout(r)

        guide_key = {'ios_sdk': 'dep.guide.iossdk', 'metal': 'dep.guide.metal'}.get(d.id)
        if not d.ok and guide_key:
            guide = QLabel(t(guide_key))
            guide.setObjectName('muted')
            guide.setWordWrap(True)
            guide.setOpenExternalLinks(True)
            guide.setContentsMargins(18, 2, 4, 0)
            outer.addWidget(guide)

        err = None
        if not d.ok and (d.last_error or d.fix_hint):
            msg = (d.last_error + ' — ' if d.last_error else '') + (t(d.fix_hint) if d.fix_hint else '')
            err = QLabel(msg)
            err.setWordWrap(True)
            err.setStyleSheet(f'color: {style.AMBER}; font-size: 11px;')
            err.setContentsMargins(18, 2, 4, 0)
            outer.addWidget(err)
        if hasattr(self, '_dep_row_widgets'):
            self._dep_row_widgets[d.id] = {
                'frame': f,
                'dot': dot_w,
                'title': title,
                'sub': sub,
                'install_btn': install_btn,
                'pick_btn': pick_btn,
                'err': err,
            }
        return f

    def _format_dep_detail(self, d: Dep) -> str:
        return self.m.format_dep_detail(d.detail)

    def _refresh_inputs(self) -> None:
        t = self.m.t
        folder = self.m.game_folder
        problem = self.m.game_folder_problem
        values = {
            'base': self.m.base_path,
            'update': self.m.update_path,
            'dlc': (t('data.files', len(self.m.dlc_paths)) +
                    ', '.join(Path(p).name for p in self.m.dlc_paths)) if self.m.dlc_paths else '',
            'keys': self.m.keys_path,
        }
        empty_label = {
            'base': t('data.notSelected'),
            'update': t('data.notSelectedOptional'),
            'dlc': t('data.notSelectedDlc'),
            'keys': t('data.notSelected'),
        }

        _set_dot(self.folder_cta_dot, style.GREEN if (folder or self.m.base_path) else style.NEUTRAL_DOT)

        for key, widgets in self.input_rows.items():
            widgets['title'].setText(t(widgets['title_key']))
            widgets['clear'].setText(t('data.clear'))
            folder_text = self.m.input_row_text(key)
            if problem and key == 'base':
                widgets['path'].setText(problem)
                widgets['path'].setObjectName('muted')
                _set_dot(widgets['dot'], style.RED)
                widgets['clear'].setVisible(True)
                widgets['choose'].setText(t('data.choose'))
                widgets['choose'].setVisible(True)
            elif folder is not None and folder_text is not None:
                has_val = key == 'base' or (key == 'update' and folder.newest_update is not None) or (key == 'dlc' and bool(folder.dlc))
                widgets['path'].setText(folder_text)
                widgets['path'].setObjectName('mono' if has_val else 'muted')
                _set_dot(widgets['dot'], style.GREEN if has_val else style.NEUTRAL_DOT)
                widgets['clear'].setVisible(key == 'base')
                widgets['choose'].setVisible(False)
            else:
                v = values[key]
                widgets['path'].setText(v if v else empty_label[key])
                widgets['path'].setObjectName('mono' if v else 'muted')
                _set_dot(widgets['dot'],
                         style.GREEN if v else (style.AMBER if widgets['req'] else style.NEUTRAL_DOT))
                widgets['clear'].setVisible(bool(v))
                widgets['choose'].setText(t('data.change') if v else t('data.choose'))
                widgets['choose'].setVisible(True)
            widgets['path'].style().unpolish(widgets['path'])
            widgets['path'].style().polish(widgets['path'])

        # Live KeyCheck status when both base and keys are selected
        if folder is None and self.m.base_path and self.m.keys_path and os.path.isfile(self.m.base_path) and os.path.isfile(self.m.keys_path):
            verdict = feat.KeyCheck.check(
                self.m.keys_path,
                self.m.base_path,
                self.m.update_path,
                self.m.dlc_paths,
            )
            if verdict.kind == 'fits':
                _set_dot(self.keycheck_dot, style.GREEN)
                self.keycheck_lbl.setText(t('keycheck.fits'))
            elif verdict.kind == 'unreadableKeys':
                _set_dot(self.keycheck_dot, style.RED)
                self.keycheck_lbl.setText(t('keycheck.unreadable'))
            elif verdict.kind == 'missingHeaderKey':
                _set_dot(self.keycheck_dot, style.RED)
                self.keycheck_lbl.setText(t('keycheck.noHeaderKey'))
            elif verdict.kind == 'wrongHeaderKey':
                _set_dot(self.keycheck_dot, style.RED)
                part_name = t('keycheck.part.' + (verdict.part or 'base'))
                self.keycheck_lbl.setText(t('keycheck.wrongHeaderKey', part_name))
            elif verdict.kind == 'missingKey':
                _set_dot(self.keycheck_dot, style.AMBER)
                part_name = t('keycheck.part.' + (verdict.part or 'base'))
                msg = t('keycheck.tooOld', part_name, verdict.key)
                if verdict.firmware:
                    msg += ' ' + t('keycheck.firmware', verdict.firmware)
                self.keycheck_lbl.setText(msg)
            else:
                _set_dot(self.keycheck_dot, style.NEUTRAL_DOT)
                self.keycheck_lbl.setText(t('keycheck.cannotCheck', verdict.reason))
            self.keycheck_row.show()
        else:
            self.keycheck_row.hide()

        self.out_label.setText(self.m.out_dir or t('build.saveDefault'))
        self.out_clear_btn.setVisible(bool(self.m.out_dir))
        self._refresh_install_card()
        self._refresh_defender()
        self._refresh_running()

    def _refresh_target(self) -> None:
        t = self.m.t
        ios = self.m.target == 'ios'
        self.target_title_lbl.setText(t('build.ios') if ios else t('build.mac'))
        self.target_btn.setText(t('target.ios' if ios else 'target.mac'))
        self.target_btn.setToolTip(t('target.tip'))
        self.target_hint.setText(t('target.hint.ios' if ios else 'target.hint.mac'))

    def _toggle_target(self) -> None:
        if self.m.running or pu.IS_WIN:
            return
        self.m.target = 'mac-app' if self.m.target == 'ios' else 'ios'
        self._refresh_target()

    def _refresh_stages(self) -> None:
        while self.stages_col.count():
            item = self.stages_col.takeAt(0)
            w_old = item.widget()
            if w_old:
                w_old.hide()
                w_old.deleteLater()
        self._refresh_progress_visibility()
        for st in self.m.stages:
            r = QHBoxLayout()
            r.setSpacing(8)
            color = {
                'done': style.GREEN,
                'running': style.AMBER,
                'failed': style.RED,
            }.get(st.state, style.NEUTRAL_DOT)
            r.addWidget(_dot(color))
            name = QLabel(st.name)
            name.setSizePolicy(QSizePolicy.Maximum, QSizePolicy.Preferred)
            if st.state == 'running':
                name.setStyleSheet('font-weight: 700;')
            elif st.state != 'done':
                name.setObjectName('muted')
            r.addWidget(name)
            detail = ElidedLabel(
                st.detail if st.state == 'running' else '',
                elide_mode=Qt.ElideMiddle,
                alignment=Qt.AlignRight | Qt.AlignVCenter,
            )
            detail.setObjectName('mono')
            r.addWidget(detail, 1)
            w = QWidget()
            w.setLayout(r)
            self.stages_col.addWidget(w)
        self._refresh_activity_bar()

    def _refresh_progress_visibility(self) -> None:
        self.stages_card.setVisible(self.m.running or bool(self.m.stages))
        self.preparing.setVisible(self.m.running and not self.m.stages)

    def _refresh_build_inputs(self) -> None:
        running = self.m.running
        expanded = not running or self.running_setup.isChecked()
        self.running_setup.setVisible(running)
        self.running_setup.setArrowType(Qt.DownArrow if expanded else Qt.RightArrow)
        self.engine_group.setVisible(expanded)
        self.engine_group.setEnabled(not running)
        self.files_group.setVisible(expanded)
        self.target_group.setVisible(expanded)
        self.files_group.setEnabled(not running)
        self.target_group.setEnabled(not running)
        self.ipa_kind_seg.setEnabled(not running)
        self.separate_romfs_sw.setEnabled(not running)
        has_build_target = bool(self.m.game_folder is not None or self.m.base_path)
        self.build_cheats_btn.setEnabled((not running) and has_build_target)
        self.build_amiibo_btn.setEnabled((not running) and has_build_target)
        if self.auto_fetch_cheats_switch.isChecked() != self.m.auto_fetch_cheats:
            self.auto_fetch_cheats_switch.blockSignals(True)
            self.auto_fetch_cheats_switch.setChecked(self.m.auto_fetch_cheats)
            self.auto_fetch_cheats_switch.blockSignals(False)
        # A previous export can still be revealed or copied to a drive.
        self.install_group.setVisible(expanded or os.path.exists(self._effective_ipa_path())
                                      or os.path.isdir(self._effective_archive_path()))
        repo_ready = self.m.repo_ok or getattr(self.m, 'uses_external_upstream_repo', False)
        setup_needed = not repo_ready or (self.m.deps_checked and not self.m.all_deps_ok)
        self.setup_hint_card.setVisible(expanded and setup_needed)
        self._refresh_engine_switcher()

    def _refresh_running(self) -> None:
        self._show_failure()
        t = self.m.t
        if self.m.running:
            self.build_btn.setText(t('build.cancel'))
            self.build_btn.setObjectName('danger')
            self.build_btn.setEnabled(True)
        else:
            self.build_btn.setText(t('build.start'))
            self.build_btn.setObjectName('primary')
            self.build_btn.setEnabled(self.m.can_build)
            if not self.m.can_build and not self._failed:
                is_prebuild_block = False
                repo_ready = self.m.repo_ok or getattr(self.m, 'uses_external_upstream_repo', False)
                if not repo_ready:
                    why = t('status.chooseRepo')
                elif not self.m.deps_checked:
                    why = t('status.checkingDeps')
                elif not self.m.all_deps_ok:
                    why = t('status.installFirst')
                elif self.m.game_folder_problem:
                    # the real reason the folder was refused, not a generic line and never "the base game and keys are missing" (#696)
                    why = self.m.game_folder_problem
                elif (block_why := self.m.prebuild_block_reason()):
                    why = block_why
                    is_prebuild_block = True
                else:
                    why = t('status.needInputs')
                self.footer.setStyleSheet(f'color: {style.AMBER}; font-size: 12.5px;' if is_prebuild_block else '')
                self.footer.setText(why)
            elif self.m.can_build and not self.m.ipa_path and not self.m.mac_app_path and self.m.failure is None and not self._failed:
                self.footer.setStyleSheet('')
                self.footer.setText('')

        if not self.m.running:
            self.running_setup.setChecked(False)
        self._refresh_build_inputs()
        self._refresh_progress_visibility()
        note = ('activity.ios' if self.m.target == 'ios' else 'activity.mac') if self.m.running else 'build.intro'
        self.build_heading.set_text(t('build.heading'), t(note))
        self.setup_hint_title.setText(t('library.setupHint'))
        self.setup_hint_sub.setText(t('status.chooseRepo') if not self.m.repo_ok else t('status.installFirst'))
        self.setup_goto_btn.setText(t('nav.settings'))

        self.build_btn.style().unpolish(self.build_btn)
        self.build_btn.style().polish(self.build_btn)
        self._refresh_seed_compress_row()
        self._refresh_queue_card()

    def _append_log(self, s: str) -> None:
        c = self.log.textCursor()
        c.movePosition(c.MoveOperation.End)
        c.insertText(s)
        self.log.setTextCursor(c)
        self.log.ensureCursorVisible()
        reason = stale_reason(s)
        if reason and not getattr(self, '_stale_shaders_shown', False):
            self._stale_shaders_shown = True
            self._show_stale_shader_banner(reason)

    def _on_finished(self, ok: bool, note: str) -> None:
        t = self.m.t
        self._failed = not ok
        if ok:
            out = self.m.mac_app_path or self.m.ipa_path
            self.footer.setText(note or (t('status.output', out) if out else t('msg.done')))
        else:
            self.footer.setText(note or t('msg.buildFailed'))
            if self._current_page != 'builds':
                self._switch_page('builds')
            self._set_log_expanded(True)
            self.body_col.activate()
            if self.builds_page.layout() is not None:
                self.builds_page.layout().activate()
            if self.scroll.widget() is not None:
                self.scroll.widget().adjustSize()
            self.scroll.ensureWidgetVisible(self.log, 0, 0)
        self._show_failure()
        self.reveal_ipa_btn.hide()
        self.reveal_arc_btn.hide()
        self.reveal_app_btn.setVisible(bool(self.m.mac_app_path) and Path(self.m.mac_app_path).exists())
        self._refresh_install_card()
        self._refresh_library()
        self._refresh_activity_bar()

        if self.m.settings_value('notifyOnComplete', True) and not self.isActiveWindow():
            QApplication.beep()

    # ================================================================ Failure Card Actions

    def _show_failure(self) -> None:
        t = self.m.t
        f = self.m.failure
        if f is None or f.kind == bf.UNKNOWN or self.m.running:
            self.failure_box.hide()
            return
        self.failure_title.setText(t('fail.section'))
        self.failure_what.setText(self.m.failure_what(f))
        titles = self.m.selectable_titles
        if f.title_ids and not titles:   # the selected inputs have changed
            self.failure_box.hide()
            return
        self.failure_next.setText(t('fail.severalGames.choose' if titles else f.next_key))
        current = [self.title_buttons.itemAt(i).widget().property('titleID') for i in range(self.title_buttons.count())]
        if tuple(current) != titles:
            while self.title_buttons.count():
                button = self.title_buttons.takeAt(0).widget()
                button.hide()
                button.deleteLater()
            for title in titles:
                button = QPushButton(title)
                button.setProperty('titleID', title)
                button.clicked.connect(lambda checked=False, tid=title: self._build_clicked(title_id=tid))
                self.title_buttons.addWidget(button)
            install_keyboard_focus_filter(self.failure_box)
        folder = self.m.failure_folder(f)
        self.failure_folder_btn.setText(t('fail.showFolder'))
        self.failure_folder_btn.setVisible(
            not titles and f.kind in (bf.NO_TITLE_ID, bf.SEVERAL_GAMES, bf.DISK_FULL, bf.CLOUD_FOLDER) and bool(folder))
        fix_key = {
            bf.KEYS: 'fail.keys.button',
            bf.CLOUD_FOLDER: 'fail.cloudFolder.button',
            bf.TRANSLATOR: 'fail.translator.button',
            bf.ZBIC: 'fail.zbic.button',
            bf.IOS_SDK: 'fail.iosSDK.button',
            bf.WIN_PREREQ: 'fail.winPrereq.button',
        }.get(f.kind)
        if fix_key and (f.kind != bf.IOS_SDK or not pu.IS_WIN):
            self.failure_fix_btn.setText(t(fix_key))
            self.failure_fix_btn.show()
        else:
            self.failure_fix_btn.hide()
        self.failure_anyway_btn.setText(t('fail.buildAnyway'))
        self.failure_anyway_btn.setVisible(bool(f.flag))
        self.failure_box.show()

    def _open_failure_folder(self) -> None:
        if self.m.failure:
            folder = self.m.failure_folder(self.m.failure)
            if folder:
                pu.reveal(folder)

    def _fix_failure(self) -> None:
        f = self.m.failure
        if f is None:
            return
        if f.kind == bf.KEYS:
            self._pick_input('keys', False)
        elif f.kind == bf.CLOUD_FOLDER:
            self._pick_out_dir()
        elif f.kind == bf.WIN_PREREQ:
            self._switch_page('settings')
        else:
            self.m.fix_failure(f)

    def _build_anyway(self) -> None:
        if not self.m.override.request(self.m.failure):
            return
        f = self.m.override.confirming
        assert f is not None
        ans = QMessageBox.question(
            self,
            self.m.t('fail.confirm.title'),
            self.m.t(f'fail.{f.kind}.risk'),
            QMessageBox.Yes | QMessageBox.Cancel,
            QMessageBox.Cancel,
        )
        if ans == QMessageBox.Yes and self.m.override.confirm():
            self._build_clicked()
        else:
            self.m.override.cancel()

    def _trigger_app_update(self, fallback_url: str = '') -> None:
        rel = self.m.app_update
        if rel is not None and pu.IS_WIN and getattr(sys, 'frozen', False):
            self.m.perform_app_update()
            return
        url = fallback_url or (rel.html_url if rel is not None else '')
        if url:
            QDesktopServices.openUrl(QUrl(url))

    def _on_version_action_clicked(self) -> None:
        if self.m.app_update is not None:
            self._trigger_app_update(self.m.app_update.html_url)
        else:
            self.m.check_app_update(silent=False)

    def _on_app_update(self, tag: str, url: str) -> None:
        self.update_btn.setText(self.m.t('app.updateBtn', tag))
        self.update_btn.setToolTip(url)
        try:
            self.update_btn.clicked.disconnect()
        except (RuntimeError, TypeError):
            pass
        self.update_btn.clicked.connect(lambda: self._trigger_app_update(url))
        self.update_btn.show()

    # ================================================================ File Pickers & Build Trigger

    def _ask_metal_archive(self, title: str) -> str:
        picked, _ = QFileDialog.getOpenFileName(
            self, title, str(Path.home() / 'Downloads'),
            'Metal Developer Tools (metal.exe metallib.exe *.zip *.exe *.msi);;All files (*)')
        if picked:
            return picked
        return QFileDialog.getExistingDirectory(self, title, str(Path.home()))

    def _ask_sdk_archive(self, title: str) -> str:
        picked, _ = QFileDialog.getOpenFileName(
            self, title, str(Path.home() / 'Downloads'),
            'iPhoneOS SDK (*.zip *.xip SDKSettings.json SDKSettings.plist);;All files (*)')
        if picked:
            return picked
        return QFileDialog.getExistingDirectory(self, title, str(Path.home()))

    def _pick_repo(self) -> None:
        d = QFileDialog.getExistingDirectory(
            self, self.m.t('repo.pickMessage'), self.m.repo_path or str(Path.home()))
        if not d:
            return
        if self.m.is_repo(d):
            self.m.repo_path = d
            self.m.sync_engine()
            self._refresh_repo()
            self._refresh_running()
        else:
            QMessageBox.warning(self, self.m.t('repo.title'), self.m.t('repo.notRepo', d))

    def _pick_game_dir(self) -> None:
        d = QFileDialog.getExistingDirectory(
            self, self.m.t('data.pickFolder'), self.m.game_dir or self.m.library.games_folder or str(Path.home()))
        if not d:
            return
        self.m.scan_game_dir(d)
        if not self.m.base_path and self.m.game_folder is None and not self.m.game_folder_problem:
            QMessageBox.information(self, self.m.t('data.title'), self.m.t('data.noBase'))
        elif self.m.base_path:
            g = self.m.library.remember_inputs(
                base_path=self.m.base_path,
                update_path=self.m.update_path,
                dlc_paths=self.m.dlc_paths,
                keys_path=self.m.keys_path,
                output_dir=self.m.out_dir,
                repo_path=self.m.engine_path,
            )
            if g:
                self.m.artwork.request_banner_async(g.title_id)

    def _pick_input(self, key: str, multi: bool) -> None:
        start = self.m.game_dir or (str(Path(self.m.base_path).parent) if self.m.base_path else str(Path.home()))
        if key == 'keys':
            f, _ = QFileDialog.getOpenFileName(
                self, self.m.t('data.keys'), start, 'Keys (prod.keys *.keys *);;All files (*)')
            if f:
                self.m.keys_path = f
        elif multi:
            fs, _ = QFileDialog.getOpenFileNames(
                self, self.m.t('data.dlc'), start, 'Switch dumps (*.nsp *.xci *.nsz *.xcz)')
            if fs:
                self.m.leave_game_folder()
                self.m.dlc_paths = fs
        else:
            title_key = 'data.base' if key == 'base' else 'data.update'
            flt = 'Switch games (*.nsp *.xci *.nsz *.xcz *.nup)' if key == 'base' else 'Switch dumps (*.nsp *.xci *.nsz *.xcz)'
            f, _ = QFileDialog.getOpenFileName(self, self.m.t(title_key), start, flt)
            if f:
                if key == 'base' and inputs.is_game_folder_candidate(f):
                    self.m.take_game_folder(f)
                    return
                self.m.leave_game_folder()
                setattr(self.m, f'{key}_path', f)
        self._refresh_inputs()

    def _clear_input(self, key: str) -> None:
        if key == 'base' and (self.m.game_folder is not None or self.m.game_folder_problem):
            self.m.leave_game_folder()
        elif key == 'dlc':
            self.m.dlc_paths = []
        else:
            setattr(self.m, f'{key}_path', '')
        self._refresh_inputs()

    def _pick_out_dir(self) -> None:
        d = QFileDialog.getExistingDirectory(
            self, self.m.t('build.outDir'), self.m.out_dir or str(Path.home()))
        if d:
            self.m.out_dir = d
            self._refresh_inputs()

    def _clear_out_dir(self) -> None:
        self.m.out_dir = ''
        self._refresh_inputs()

    def _prompt_defender_before_build(self, *, title_id: str | None = None) -> str:
        dlg = DefenderPromptDialog(self.m, title_id=title_id, parent=self)
        dlg.exec()
        return dlg.choice

    def _build_clicked(self, *, title_id: str | None = None, skip_defender_prompt: bool = False) -> None:
        if self.m.running:
            if title_id is None:
                self._cancel_active_and_queued_builds()
            return
        should_prompt_fn = getattr(self.m, 'should_prompt_defender_before_build', None)
        if not skip_defender_prompt and callable(should_prompt_fn) and should_prompt_fn(title_id=title_id):
            choice = self._prompt_defender_before_build(title_id=title_id)
            if choice == 'cancel':
                return
            if choice == 'add':
                self.footer.setText(self.m.t('defender.msg.waiting'))
                self.m.apply_defender_exclusions(
                    title_id=title_id,
                    on_done=lambda _ok, cancelled, _msg: (
                        self._build_clicked(title_id=title_id, skip_defender_prompt=True)
                        if not cancelled else None
                    ),
                )
                return
        self._failed = False
        self._stale_shaders_shown = False
        self._dismiss_stale_shader_banner()
        self.reveal_ipa_btn.hide()
        self.reveal_arc_btn.hide()
        self.reveal_app_btn.hide()
        self.footer.setText('')
        self.m.start_build(title_id=title_id)

    # ================================================================ Full-Window Drag & Drop

    def _teardown_window_bindings(self) -> None:
        self._window_closed = True
        self._img_probing = False
        self._seed_compress_scanning = False
        self._assess_gen += 1
        self._img_probe_gen += 1
        self._seed_compress_scan_gen += 1
        if hasattr(self, '_init_timer') and self._init_timer is not None:
            try:
                self._init_timer.stop()
            except RuntimeError:
                pass
        if getattr(self, '_eng_popup', None) is not None:
            try:
                self._eng_popup.close()
                self._eng_popup.deleteLater()
            except RuntimeError:
                pass
            self._eng_popup = None
            self._eng_popup_rows.clear()
        if hasattr(self, '_log_highlighter') and self._log_highlighter is not None:
            try:
                self._log_highlighter.setDocument(None)
            except RuntimeError:
                pass
            self._log_highlighter = None
        for sc in getattr(self, '_shortcuts', ()):
            try:
                sc.setEnabled(False)
                sc.activated.disconnect()
            except (RuntimeError, TypeError):
                pass
        if hasattr(self, '_shortcuts'):
            self._shortcuts.clear()
        for sig, slot in getattr(self, '_model_connections', ()):
            try:
                sig.disconnect(slot)
            except (RuntimeError, TypeError):
                pass
        if hasattr(self, '_model_connections'):
            self._model_connections.clear()
        if hasattr(self, '_assess_bridge'):
            self._assess_bridge.mark_dead()
        if hasattr(self, 'refresh_queue'):
            self.refresh_queue.unbind()
        if hasattr(self, 'm') and getattr(self.m, 'ask_folder', None) is not None:
            self.m.ask_folder = None
            self.m.ask_file = None
            self.m.ask_sdk_archive = None

    def closeEvent(self, event) -> None:
        self._teardown_window_bindings()
        super().closeEvent(event)

    def resizeEvent(self, event) -> None:
        super().resizeEvent(event)
        if hasattr(self, 'drop_overlay') and self.centralWidget():
            self.drop_overlay.setGeometry(self.centralWidget().rect())

    def mousePressEvent(self, event: QMouseEvent) -> None:
        if event.button() == Qt.LeftButton and not self.isMaximized():
            pos = event.position().toPoint()
            margin = 6
            edges = Qt.Edges()
            if pos.x() <= margin:
                edges |= Qt.LeftEdge
            elif pos.x() >= self.width() - margin:
                edges |= Qt.RightEdge
            if pos.y() <= margin:
                edges |= Qt.TopEdge
            elif pos.y() >= self.height() - margin:
                edges |= Qt.BottomEdge
            if edges:
                wh = self.windowHandle()
                if wh is not None and hasattr(wh, 'startSystemResize'):
                    if wh.startSystemResize(edges):
                        event.accept()
                        return
        super().mousePressEvent(event)

    def dragEnterEvent(self, event: QDragEnterEvent) -> None:
        if event.mimeData().hasUrls():
            event.acceptProposedAction()
            self.drop_overlay.set_hint(self.m.t('drop.hint'))
            self.drop_overlay.setGeometry(self.centralWidget().rect())
            self.drop_overlay.raise_()
            self.drop_overlay.show()

    def dragLeaveEvent(self, _event) -> None:
        self.drop_overlay.hide()

    def dropEvent(self, event: QDropEvent) -> None:
        self.drop_overlay.hide()
        urls = event.mimeData().urls()
        paths = [u.toLocalFile() for u in urls if u.isLocalFile()]
        if not paths:
            return
        event.acceptProposedAction()

        discovered = bq.discover_game_groups(
            paths,
            keys_path=self.m.keys_path,
            engine_path=self.m.engine_path,
            library=self.m.library,
        )
        if discovered.keys_path and not self.m.keys_path:
            self.m.keys_path = discovered.keys_path

        # Multi-game drop: group by Title ID and confirm batch enqueue without disrupting running builds
        if len(discovered.games) > 1:
            self._switch_page('builds')
            self._open_queue_select_dialog(discovered=discovered.games)
            self._refresh_all()
            return

        # Single-game drop while a build is running: append directly to queue without interrupting it
        if self.m.running:
            if discovered.games:
                self.m.enqueue_discovered_games(discovered.games)
                self._switch_page('builds')
                self._refresh_queue_card()
            return

        pkg_files: list[Path] = []
        for p in paths:
            if os.path.isdir(p):
                self.m.scan_game_dir(p)
                self._switch_page('builds')
                self._refresh_all()
                return
            low = os.path.basename(p).lower()
            if low == 'prod.keys' or low.endswith('.keys'):
                self.m.keys_path = p
            elif low.endswith('.nup'):
                self.m.take_game_folder(p)
            elif os.path.splitext(low)[1] in inputs.GAME_SUFFIXES:
                pkg_files.append(Path(p))

        if pkg_files:
            self.m.leave_game_folder()
            classified = inputs.classify(pkg_files, keys_path=self.m.keys_path)
            if classified.get('base'):
                self.m.base_path = str(classified['base'])
            if classified.get('update'):
                self.m.update_path = str(classified['update'])
            if classified.get('dlc'):
                self.m.dlc_paths = [str(x) for x in classified['dlc']]

        if self.m.base_path:
            g = self.m.library.remember_inputs(
                base_path=self.m.base_path,
                update_path=self.m.update_path,
                dlc_paths=self.m.dlc_paths,
                keys_path=self.m.keys_path,
                output_dir=self.m.out_dir,
                repo_path=self.m.engine_path,
            )
            if g:
                self.m.artwork.request_banner_async(g.title_id)

        self._switch_page('builds')
        self._refresh_all()
