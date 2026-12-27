"""Modal dialogs (FreeSpace, DeleteGame, Cheats, Onboarding) mirroring the Mac SwiftUI sheets."""
from __future__ import annotations

import os
import shutil
import threading
from pathlib import Path
from typing import TYPE_CHECKING

from PySide6.QtCore import Qt, QUrl, Signal
from PySide6.QtGui import QDesktopServices
try:
    import shiboken6 as _shiboken6
except ImportError:  # pragma: no cover
    _shiboken6 = None  # type: ignore[assignment]


def _is_qt_valid(obj: object) -> bool:
    if _shiboken6 is None:
        return True
    try:
        return bool(_shiboken6.isValid(obj))
    except Exception:
        return False
from PySide6.QtWidgets import (
    QApplication,
    QCheckBox,
    QDialog,
    QFileDialog,
    QFrame,
    QHBoxLayout,
    QLabel,
    QLineEdit,
    QMessageBox,
    QPlainTextEdit,
    QProgressBar,
    QPushButton,
    QScrollArea,
    QVBoxLayout,
    QWidget,
)

from . import cheats as cheats_mod
from . import cheatslips
from . import features as feat
from . import library as lib
from . import platform_util as pu
from . import style
from .widgets import CardGroup, LauncherSegmented, LauncherSwitch, StatusDot, install_keyboard_focus_filter

if TYPE_CHECKING:
    from .model import Model


class FreeSpaceDialog(QDialog):
    """Build-folder cleanup dialog mirroring FreeSpaceSheet in FreeSpace.swift."""

    def __init__(self, model: 'Model', game: lib.LibraryGame, parent: QWidget | None = None) -> None:
        super().__init__(parent)
        self.m = model
        self.game = game
        self.setWindowTitle(f"{self.m.t('free.title')} — {game.name}")
        self.setMinimumSize(580, 460)
        style.ensure_app_theme()
        self.setStyleSheet(style.STYLESHEET)

        folder = lib.BuildFolder.location(game) or (game.work_dir or '')
        self.report = lib.BuildFolder.inspect(folder, game.title_id)
        self.selected_parts: set[str] = {
            it.part for it in self.report.items if it.part in ('extracted', 'oldShaders', 'xcode', 'caches')
        }
        self._switches: dict[str, LauncherSwitch] = {}

        lay = QVBoxLayout(self)
        lay.setContentsMargins(24, 22, 24, 20)
        lay.setSpacing(14)

        title = QLabel(f"{self.m.t('free.title')} · {game.name}")
        title.setStyleSheet('font-size: 20px; font-weight: 800;')
        lay.addWidget(title)

        note = QLabel(self.m.t('free.note'))
        note.setObjectName('muted')
        note.setWordWrap(True)
        lay.addWidget(note)

        if not self.report.items:
            empty_card = CardGroup()
            r = QWidget()
            rl = QHBoxLayout(r)
            rl.setContentsMargins(18, 18, 18, 18)
            lbl = QLabel(self.m.t('free.empty'))
            lbl.setObjectName('muted')
            rl.addWidget(lbl)
            empty_card.add_row(r)
            lay.addWidget(empty_card)
        else:
            group = CardGroup()
            for idx, item in enumerate(self.report.items):
                if idx > 0:
                    group.add_divider()
                row = QWidget()
                rl = QHBoxLayout(row)
                rl.setContentsMargins(18, 12, 18, 12)
                rl.setSpacing(12)

                sw = LauncherSwitch(checked=(item.part in self.selected_parts))
                sw.toggled.connect(lambda checked, p=item.part: self._on_toggle(p, checked))
                self._switches[item.part] = sw
                rl.addWidget(sw)

                col = QVBoxLayout()
                col.setSpacing(2)
                p_title = QLabel(self.m.t('free.part.' + item.part))
                p_title.setObjectName('rowTitle')
                p_cost = QLabel(self.m.t('free.cost.' + item.part))
                p_cost.setObjectName('muted')
                p_cost.setWordWrap(True)
                col.addWidget(p_title)
                col.addWidget(p_cost)
                rl.addLayout(col, 1)

                sz_lbl = QLabel(lib.format_bytes(item.bytes))
                sz_lbl.setObjectName('mono')
                rl.addWidget(sz_lbl)
                group.add_row(row)

            if self.report.kept_bytes > 0:
                group.add_divider()
                krow = QWidget()
                krl = QHBoxLayout(krow)
                krl.setContentsMargins(18, 12, 18, 12)
                kcol = QVBoxLayout()
                kcol.setSpacing(2)
                kt = QLabel(self.m.t('free.kept'))
                kt.setObjectName('rowTitle')
                kn = QLabel(self.m.t('free.keptNote'))
                kn.setObjectName('muted')
                kcol.addWidget(kt)
                kcol.addWidget(kn)
                krl.addLayout(kcol, 1)
                ksz = QLabel(lib.format_bytes(self.report.kept_bytes))
                ksz.setObjectName('mono')
                krl.addWidget(ksz)
                group.add_row(krow)

            lay.addWidget(group)

        lay.addStretch(1)

        foot = QHBoxLayout()
        self.sel_label = QLabel('')
        self.sel_label.setObjectName('muted')
        foot.addWidget(self.sel_label)
        foot.addStretch(1)

        self.remove_btn = QPushButton(self.m.t('free.remove'))
        self.remove_btn.setObjectName('danger')
        self.remove_btn.clicked.connect(self._do_remove)
        if not self.report.items:
            self.remove_btn.hide()
        foot.addWidget(self.remove_btn)

        done_btn = QPushButton(self.m.t('free.done'))
        done_btn.setObjectName('creamPill')
        done_btn.clicked.connect(self.accept)
        foot.addWidget(done_btn)
        lay.addLayout(foot)

        self._update_summary()
        install_keyboard_focus_filter(self)

    def _on_toggle(self, part: str, checked: bool) -> None:
        if checked:
            self.selected_parts.add(part)
        else:
            self.selected_parts.discard(part)
        self._update_summary()

    def _selected_bytes(self) -> int:
        parts = set(self.selected_parts)
        if 'shaders' in parts:
            parts.discard('oldShaders')
        return sum(it.bytes for it in self.report.items if it.part in parts)

    def _update_summary(self) -> None:
        b = self._selected_bytes()
        self.sel_label.setText(self.m.t('free.selected', lib.format_bytes(b)))
        self.remove_btn.setEnabled(b > 0 and not self.m.running)

    def _do_remove(self) -> None:
        b = self._selected_bytes()
        if b <= 0:
            return
        ans = QMessageBox.question(
            self,
            self.m.t('free.confirm', lib.format_bytes(b)),
            self.m.t('free.confirmNote'),
            QMessageBox.Yes | QMessageBox.No,
            QMessageBox.No,
        )
        if ans != QMessageBox.Yes:
            return
        freed, failed = lib.BuildFolder.remove(self.report, self.selected_parts)
        if failed:
            self.sel_label.setText(self.m.t('free.failed', ', '.join(os.path.basename(p) for p in failed)))
        else:
            self.sel_label.setText(self.m.t('free.freed', lib.format_bytes(freed)))
        self.remove_btn.setEnabled(False)


class DeleteGameDialog(QDialog):
    """Game deletion dialog mirroring DeleteGameSheet.swift."""

    def __init__(self, model: 'Model', game: lib.LibraryGame, parent: QWidget | None = None) -> None:
        super().__init__(parent)
        self.m = model
        self.game = game
        self.confirmed = False
        self.setWindowTitle(self.m.t('delete.question', game.name))
        self.setMinimumSize(520, 380)
        style.ensure_app_theme()
        self.setStyleSheet(style.STYLESHEET)

        self.plan = lib.GameDeletionPlan.plan(game, measure=True, shell_root=self.m.shell_cache_path)
        self.delete_saves = False

        lay = QVBoxLayout(self)
        lay.setContentsMargins(24, 22, 24, 20)
        lay.setSpacing(14)

        title = QLabel(self.m.t('delete.question', game.name))
        title.setStyleSheet('font-size: 20px; font-weight: 800;')
        lay.addWidget(title)

        note = QLabel(self.m.t('delete.note') + ' ' + self.m.t('delete.sources'))
        note.setObjectName('muted')
        note.setWordWrap(True)
        lay.addWidget(note)

        part_labels = {
            'macApp': self.m.t('delete.part.macApp'),
            'ipa': self.m.t('delete.part.ipa'),
            'iosApp': self.m.t('delete.part.iosApp'),
            'archive': self.m.t('delete.part.archive'),
            'shellFramework': self.m.t('delete.part.shellFramework'),
            'buildFolder': self.m.t('delete.part.buildFolder'),
            'log': self.m.t('delete.part.log'),
        }

        group = CardGroup()
        if not self.plan.items:
            r = QWidget()
            rl = QHBoxLayout(r)
            rl.setContentsMargins(18, 14, 18, 14)
            lbl = QLabel(self.m.t('delete.nothing'))
            lbl.setObjectName('muted')
            lbl.setWordWrap(True)
            rl.addWidget(lbl)
            group.add_row(r)
        else:
            for idx, it in enumerate(self.plan.items):
                if idx > 0:
                    group.add_divider()
                r = QWidget()
                rl = QHBoxLayout(r)
                rl.setContentsMargins(18, 12, 18, 12)
                t_lbl = QLabel(part_labels.get(it.kind, it.kind))
                t_lbl.setObjectName('rowTitle')
                if it.kind == 'shellFramework':
                    title_col = QVBoxLayout()
                    title_col.addWidget(t_lbl)
                    detail = QLabel(self.m.t('delete.part.shellFrameworkNote'))
                    detail.setObjectName('muted')
                    detail.setWordWrap(True)
                    title_col.addWidget(detail)
                    rl.addLayout(title_col, 1)
                else:
                    rl.addWidget(t_lbl, 1)
                s_lbl = QLabel(lib.format_bytes(it.bytes))
                s_lbl.setObjectName('mono')
                rl.addWidget(s_lbl)
                group.add_row(r)
        lay.addWidget(group)

        if self.plan.saves:
            sgroup = CardGroup()
            sr = QWidget()
            srl = QHBoxLayout(sr)
            srl.setContentsMargins(18, 12, 18, 12)
            scol = QVBoxLayout()
            st = QLabel(self.m.t('delete.saves'))
            st.setObjectName('rowTitle')
            self.save_note_lbl = QLabel(self.m.t('delete.savesOff'))
            self.save_note_lbl.setObjectName('muted')
            scol.addWidget(st)
            scol.addWidget(self.save_note_lbl)
            srl.addLayout(scol, 1)
            ssz = QLabel(lib.format_bytes(self.plan.saves.bytes))
            ssz.setObjectName('mono')
            srl.addWidget(ssz)
            sw = LauncherSwitch(False)
            sw.toggled.connect(self._on_saves_toggled)
            srl.addWidget(sw)
            sgroup.add_row(sr)
            lay.addWidget(sgroup)

        lay.addStretch(1)

        foot = QHBoxLayout()
        foot.addStretch(1)
        cancel_btn = QPushButton(self.m.t('fail.confirm.cancel'))
        cancel_btn.clicked.connect(self.reject)
        foot.addWidget(cancel_btn)

        self.confirm_btn = QPushButton(self.m.t('delete.confirm'))
        self.confirm_btn.setObjectName('danger')
        self.confirm_btn.setEnabled(not self.m.running)
        self.confirm_btn.clicked.connect(self._do_delete)
        foot.addWidget(self.confirm_btn)
        lay.addLayout(foot)
        install_keyboard_focus_filter(self)

    def _on_saves_toggled(self, checked: bool) -> None:
        self.delete_saves = checked
        if hasattr(self, 'save_note_lbl'):
            self.save_note_lbl.setText(self.m.t('delete.savesOn' if checked else 'delete.savesOff'))
        self.confirm_btn.setText(self.m.t('delete.confirmSaves' if checked else 'delete.confirm'))

    def _do_delete(self) -> None:
        failed = self.plan.run(delete_saves=self.delete_saves)
        if failed:
            QMessageBox.warning(self, self.m.t('library.error'), self.m.t('delete.failed', '\n'.join(failed)))
        self.m.library.remove(self.game.title_id)
        self.m._emit_library_changed()
        self.confirmed = True
        self.accept()


class CheatsPreviewDialog(QDialog):
    """Compare online community cheats against a preserved local file (merge / replace / keep)."""

    def __init__(
        self,
        model: 'Model',
        candidate: cheats_mod.CheatOnlineCandidate,
        local_count: int,
        parent: QWidget | None = None,
    ) -> None:
        super().__init__(parent)
        self.m = model
        self.candidate = candidate
        self.chosen_action = 'keep'  # 'keep' | 'merge' | 'replace'
        self.setWindowTitle(self.m.t('cheats.preview.title'))
        self.setMinimumSize(640, 520)
        style.ensure_app_theme()
        self.setStyleSheet(style.STYLESHEET)

        lay = QVBoxLayout(self)
        lay.setContentsMargins(24, 22, 24, 20)
        lay.setSpacing(12)

        title = QLabel(self.m.t('cheats.preview.title'))
        title.setStyleSheet('font-size: 19px; font-weight: 800;')
        lay.addWidget(title)

        sub = QLabel(self.m.t('cheats.preview.subtitle', candidate.build_id))
        sub.setObjectName('muted')
        sub.setWordWrap(True)
        lay.addWidget(sub)

        summary_parts = [
            self.m.t('cheats.preview.countsSummary', local_count, len(candidate.entries)),
            self.m.t('cheats.preview.badgeAdded', len(candidate.added_names)),
            self.m.t('cheats.preview.badgeSameName', len(candidate.same_names)),
            self.m.t('cheats.preview.badgeLocalOnly', len(candidate.local_only_names)),
        ]
        summary_lbl = QLabel(' · '.join(summary_parts))
        summary_lbl.setObjectName('muted')
        summary_lbl.setWordWrap(True)
        lay.addWidget(summary_lbl)

        if candidate.sources:
            src_lbl = QLabel(self.m.t('cheats.preview.sources', ', '.join(candidate.sources)))
            src_lbl.setObjectName('muted')
            src_lbl.setWordWrap(True)
            lay.addWidget(src_lbl)

        self.mode_seg = LauncherSegmented(
            [
                ('list', self.m.t('cheats.preview.modeList')),
                ('raw', self.m.t('cheats.preview.modeRaw')),
            ],
            selected='list',
        )
        self.mode_seg.changed.connect(self._on_mode_changed)
        lay.addWidget(self.mode_seg)

        self.list_scroll = QScrollArea()
        self.list_scroll.setWidgetResizable(True)
        list_host = QWidget()
        list_lay = QVBoxLayout(list_host)
        list_lay.setContentsMargins(0, 0, 0, 0)
        list_lay.setSpacing(6)
        added_set = set(candidate.added_names)
        same_set = set(candidate.same_names)
        if not candidate.entries:
            empty_lbl = QLabel(self.m.t('cheats.preview.emptyList'))
            empty_lbl.setObjectName('muted')
            list_lay.addWidget(empty_lbl)
        else:
            grp = CardGroup()
            for idx, it in enumerate(candidate.entries):
                if idx > 0:
                    grp.add_divider()
                row = QWidget()
                rl = QHBoxLayout(row)
                rl.setContentsMargins(14, 8, 14, 8)
                nm = QLabel(it.name)
                nm.setObjectName('rowTitle')
                rl.addWidget(nm, 1)
                tags: list[str] = []
                if it.is_master:
                    tags.append(self.m.t('cheats.preview.tagMaster'))
                if it.name in added_set:
                    tags.append(self.m.t('cheats.preview.tagAdded'))
                elif it.name in same_set:
                    tags.append(self.m.t('cheats.preview.tagSameName'))
                if tags:
                    tl = QLabel(' · '.join(tags))
                    tl.setObjectName('muted')
                    rl.addWidget(tl)
                grp.add_row(row)
            list_lay.addWidget(grp)
        list_lay.addStretch(1)
        self.list_scroll.setWidget(list_host)
        lay.addWidget(self.list_scroll, 1)

        self.raw_view = QPlainTextEdit()
        self.raw_view.setReadOnly(True)
        self.raw_view.setPlainText(candidate.raw_text)
        self.raw_view.hide()
        lay.addWidget(self.raw_view, 1)

        bak_hint = QLabel(self.m.t('cheats.preview.backupHint', f'{candidate.build_id}.txt'))
        bak_hint.setObjectName('muted')
        bak_hint.setWordWrap(True)
        lay.addWidget(bak_hint)

        foot = QHBoxLayout()
        keep_btn = QPushButton(self.m.t('cheats.preview.keepLocal'))
        keep_btn.clicked.connect(lambda: self._finish('keep'))
        foot.addWidget(keep_btn)
        foot.addStretch(1)
        if candidate.added_names:
            merge_btn = QPushButton(self.m.t('cheats.preview.mergeAdded', len(candidate.added_names)))
            merge_btn.setObjectName('primary')
            merge_btn.clicked.connect(lambda: self._finish('merge'))
            foot.addWidget(merge_btn)
        replace_btn = QPushButton(self.m.t('cheats.preview.replaceOnline'))
        replace_btn.clicked.connect(lambda: self._finish('replace'))
        foot.addWidget(replace_btn)
        lay.addLayout(foot)
        install_keyboard_focus_filter(self)

    def _on_mode_changed(self, mode: str) -> None:
        is_raw = mode == 'raw'
        self.list_scroll.setVisible(not is_raw)
        self.raw_view.setVisible(is_raw)

    def _finish(self, action: str) -> None:
        self.chosen_action = action
        self.accept()


class CheatSlipsTokenDialog(QDialog):
    """Lightweight Dark Glass dialog to configure, fetch once via login, or clear the CheatSlips API token."""

    _loginDone = Signal(int, str, str)  # (generation, token_or_empty, error_message_or_empty)

    def __init__(
        self,
        model: 'Model',
        parent: QWidget | None = None,
        *,
        dismiss_on_save: bool = False,
    ) -> None:
        super().__init__(parent)
        self.m = model
        self._dismiss_on_save = dismiss_on_save
        self._login_gen = 0
        self._logging_in = False
        self._closed = False
        self.token_changed = False
        self.token_saved = False

        self.setWindowTitle(self.m.t('cheats.cheatslips.title'))
        self.setMinimumSize(500, 400)
        style.ensure_app_theme()
        self.setStyleSheet(style.STYLESHEET)

        self._loginDone.connect(self._on_login_done)

        lay = QVBoxLayout(self)
        lay.setContentsMargins(24, 22, 24, 20)
        lay.setSpacing(12)

        title = QLabel(self.m.t('cheats.cheatslips.title'))
        title.setStyleSheet('font-size: 18px; font-weight: 800;')
        lay.addWidget(title)

        sub = QLabel(self.m.t('cheats.cheatslips.subtitle'))
        sub.setObjectName('muted')
        sub.setWordWrap(True)
        lay.addWidget(sub)

        # Status & direct token input card
        token_card = CardGroup()
        status_row = QWidget()
        srl = QHBoxLayout(status_row)
        srl.setContentsMargins(16, 10, 16, 10)
        self.status_dot = StatusDot()
        srl.addWidget(self.status_dot)
        self.config_status_lbl = QLabel('')
        self.config_status_lbl.setObjectName('rowTitle')
        srl.addWidget(self.config_status_lbl, 1)
        self.clear_btn = QPushButton(self.m.t('cheats.cheatslips.clearTokenBtn'))
        self.clear_btn.clicked.connect(self._on_clear_token)
        srl.addWidget(self.clear_btn)
        token_card.add_row(status_row)
        token_card.add_divider()

        tok_row = QWidget()
        trl = QVBoxLayout(tok_row)
        trl.setContentsMargins(16, 10, 16, 12)
        trl.setSpacing(8)
        tok_lbl = QLabel(self.m.t('cheats.cheatslips.tokenLabel'))
        tok_lbl.setObjectName('rowTitle')
        trl.addWidget(tok_lbl)
        tok_input_row = QHBoxLayout()
        tok_input_row.setSpacing(8)
        self.token_edit = QLineEdit()
        self.token_edit.setEchoMode(QLineEdit.Password)
        self.token_edit.setPlaceholderText(self.m.t('cheats.cheatslips.tokenPlaceholder'))
        tok_input_row.addWidget(self.token_edit, 1)
        self.save_btn = QPushButton(self.m.t('cheats.cheatslips.saveTokenBtn'))
        self.save_btn.setObjectName('primary')
        self.save_btn.clicked.connect(self._on_save_token)
        tok_input_row.addWidget(self.save_btn)
        trl.addLayout(tok_input_row)
        token_card.add_row(tok_row)
        lay.addWidget(token_card)

        # One-time email + password login card (password is never stored)
        login_card = CardGroup()
        login_row = QWidget()
        lrl = QVBoxLayout(login_row)
        lrl.setContentsMargins(16, 12, 16, 12)
        lrl.setSpacing(8)
        login_title = QLabel(self.m.t('cheats.cheatslips.loginSection'))
        login_title.setObjectName('rowTitle')
        lrl.addWidget(login_title)

        self.email_edit = QLineEdit()
        self.email_edit.setPlaceholderText(self.m.t('cheats.cheatslips.emailPlaceholder'))
        lrl.addWidget(self.email_edit)

        self.password_edit = QLineEdit()
        self.password_edit.setEchoMode(QLineEdit.Password)
        self.password_edit.setPlaceholderText(self.m.t('cheats.cheatslips.passwordPlaceholder'))
        lrl.addWidget(self.password_edit)

        login_btn_row = QHBoxLayout()
        login_btn_row.addStretch(1)
        self.fetch_token_btn = QPushButton(self.m.t('cheats.cheatslips.fetchTokenBtn'))
        self.fetch_token_btn.clicked.connect(self._on_fetch_token)
        login_btn_row.addWidget(self.fetch_token_btn)
        lrl.addLayout(login_btn_row)
        login_card.add_row(login_row)
        lay.addWidget(login_card)

        self.feedback_lbl = QLabel('')
        self.feedback_lbl.setObjectName('muted')
        self.feedback_lbl.setWordWrap(True)
        lay.addWidget(self.feedback_lbl)

        lay.addStretch(1)

        foot = QHBoxLayout()
        reg_btn = QPushButton(self.m.t('cheats.cheatslips.registerLink'))
        reg_btn.clicked.connect(self._open_register)
        foot.addWidget(reg_btn)
        foot.addStretch(1)
        self.done_btn = QPushButton(self.m.t('free.done'))
        self.done_btn.setObjectName('creamPill')
        self.done_btn.clicked.connect(self.accept)
        foot.addWidget(self.done_btn)
        lay.addLayout(foot)

        self._refresh_status()
        install_keyboard_focus_filter(self)

    def _mark_closed(self) -> None:
        self._closed = True
        self._login_gen += 1
        try:
            self.password_edit.clear()
        except RuntimeError:
            pass

    def done(self, r: int) -> None:  # type: ignore[override]
        self._mark_closed()
        super().done(r)

    def closeEvent(self, event) -> None:  # type: ignore[override]
        self._mark_closed()
        super().closeEvent(event)

    def _refresh_status(self) -> None:
        configured = cheatslips.has_token()
        self.status_dot.set_color(style.GREEN if configured else style.NEUTRAL_DOT)
        self.config_status_lbl.setText(
            self.m.t('cheats.cheatslips.statusConfigured' if configured else 'cheats.cheatslips.statusNotConfigured')
        )
        busy = self._logging_in
        self.clear_btn.setEnabled(configured and not busy)
        self.save_btn.setEnabled(not busy)
        self.fetch_token_btn.setEnabled(not busy)
        self.token_edit.setEnabled(not busy)
        self.email_edit.setEnabled(not busy)
        self.password_edit.setEnabled(not busy)
        self.done_btn.setEnabled(not busy)

    def _on_save_token(self) -> None:
        tok = self.token_edit.text().strip()
        if not tok:
            self.feedback_lbl.setStyleSheet(f'color: {style.AMBER};')
            self.feedback_lbl.setText(self.m.t('cheats.cheatslips.emptyError'))
            return
        try:
            cheatslips.save_token(tok)
        except Exception as exc:
            self.feedback_lbl.setStyleSheet(f'color: {style.RED};')
            self.feedback_lbl.setText(self.m.t('cheats.cheatslips.loginFailed', str(exc)))
            return
        self.token_edit.clear()
        self.token_changed = True
        self.token_saved = True
        self.feedback_lbl.setStyleSheet(f'color: {style.GREEN};')
        self.feedback_lbl.setText(self.m.t('cheats.cheatslips.saved'))
        self._refresh_status()
        if self._dismiss_on_save:
            self.accept()

    def _on_clear_token(self) -> None:
        cheatslips.clear_token()
        self.token_edit.clear()
        self.token_changed = True
        self.token_saved = False
        self.feedback_lbl.setStyleSheet('')
        self.feedback_lbl.setObjectName('muted')
        self.feedback_lbl.setText(self.m.t('cheats.cheatslips.cleared'))
        self._refresh_status()

    def _on_fetch_token(self) -> None:
        if self._logging_in:
            return
        email = self.email_edit.text().strip()
        password = self.password_edit.text()
        if not email or not password:
            self.feedback_lbl.setStyleSheet(f'color: {style.AMBER};')
            self.feedback_lbl.setText(self.m.t('cheats.cheatslips.emptyError'))
            return
        self._logging_in = True
        self._login_gen += 1
        gen = self._login_gen
        self.feedback_lbl.setStyleSheet('')
        self.feedback_lbl.setText('')
        self._refresh_status()

        def worker() -> None:
            try:
                tok = cheatslips.login_for_token(email, password)
                if not self._closed and _is_qt_valid(self):
                    try:
                        self._loginDone.emit(gen, tok, '')
                    except RuntimeError:
                        pass
            except Exception as exc:
                if not self._closed and _is_qt_valid(self):
                    try:
                        self._loginDone.emit(gen, '', str(exc))
                    except RuntimeError:
                        pass

        threading.Thread(target=worker, daemon=True).start()

    def _on_login_done(self, gen: int, token: str, err: str) -> None:
        if self._closed or gen != self._login_gen or not _is_qt_valid(self):
            return
        self._logging_in = False
        self.password_edit.clear()
        if err or not token:
            self.feedback_lbl.setStyleSheet(f'color: {style.RED};')
            self.feedback_lbl.setText(self.m.t('cheats.cheatslips.loginFailed', err or 'Unknown error'))
            self._refresh_status()
            return
        try:
            cheatslips.save_token(token)
        except Exception as exc:
            self.feedback_lbl.setStyleSheet(f'color: {style.RED};')
            self.feedback_lbl.setText(self.m.t('cheats.cheatslips.loginFailed', str(exc)))
            self._refresh_status()
            return
        self.token_edit.clear()
        self.token_changed = True
        self.token_saved = True
        self.feedback_lbl.setStyleSheet(f'color: {style.GREEN};')
        self.feedback_lbl.setText(self.m.t('cheats.cheatslips.saved'))
        self._refresh_status()
        if self._dismiss_on_save:
            self.accept()

    def _open_register(self) -> None:
        url = cheatslips.CHEATSLIPS_REGISTER_URL
        if cheatslips.is_safe_cheatslips_url(url):
            QDesktopServices.openUrl(QUrl(url))


class CheatsDialog(QDialog):
    """Atmosphere cheat manager dialog mirroring CheatsView.swift with fetch, safety badges, selective bake, and fast bake."""

    _fetchDone = Signal(int, object)  # (generation, CheatFetchOutcome)

    def __init__(self, model: 'Model', game: lib.LibraryGame, parent: QWidget | None = None) -> None:
        super().__init__(parent)
        self.m = model
        self.game = game
        self._fetch_gen = 0
        self._fetching = False
        self._closed = False
        self._online_candidate: cheats_mod.CheatOnlineCandidate | None = None
        self._cheatslips_url: str = ''
        self._show_other_files = False
        self._cfg_btn_emphasized = False
        self.fast_bake_started = False

        self.setWindowTitle(f"{self.m.t('cheats.title')} · {game.name}")
        self.setMinimumSize(680, 600)
        style.ensure_app_theme()
        self.setStyleSheet(style.STYLESHEET)

        self.folder = feat.CheatFiles.cheats_dir(
            game.title_id,
            work_dir=game.work_dir,
            archive_dir=game.archive_path if game.has_archive else None,
        )
        fw_path = str(Path(game.work_dir, 'shell-framework', f'DmGame{game.title_id.upper()}.framework')) if game.work_dir else None
        self.fixups_meta = feat.CheatFiles.read_fixups_metadata(
            work_dir=game.work_dir,
            ipa_path=game.ipa_path if game.has_ipa else None,
            title_id=game.title_id,
            framework_path=fw_path,
        )
        self.trampolines = feat.CheatFiles.read_trampolines_metadata(
            work_dir=game.work_dir,
            ipa_path=game.ipa_path if game.has_ipa else None,
            title_id=game.title_id,
            framework_path=fw_path,
        )
        self.build_id = self.fixups_meta.build_id or (self.trampolines.build_id if self.trampolines else None)
        self.main_rx_end = self.fixups_meta.main_rx_end or (self.trampolines.main_rx_end if self.trampolines else None)

        self._fetchDone.connect(self._on_fetch_done)

        lay = QVBoxLayout(self)
        lay.setContentsMargins(24, 22, 24, 20)
        lay.setSpacing(12)

        head = QHBoxLayout()
        title = QLabel(f"{self.m.t('cheats.title')} · {game.name}")
        title.setStyleSheet('font-size: 20px; font-weight: 800;')
        head.addWidget(title)
        head.addStretch(1)

        self.fetch_btn = QPushButton(self.m.t('cheats.fetchOnline'))
        self.fetch_btn.clicked.connect(self._start_online_fetch)
        head.addWidget(self.fetch_btn)

        import_btn = QPushButton(self.m.t('cheats.import'))
        import_btn.clicked.connect(self._import_cheats)
        head.addWidget(import_btn)

        open_btn = QPushButton(self.m.t('cheats.showFolder'))
        open_btn.clicked.connect(self._open_folder)
        head.addWidget(open_btn)
        lay.addLayout(head)

        ios_note = QLabel(self.m.t('cheats.iosNote'))
        ios_note.setObjectName('muted')
        ios_note.setWordWrap(True)
        lay.addWidget(ios_note)

        # Fuse banner (shown if 30s anti-crash guard tripped)
        self.fuse_card = CardGroup()
        fuse_row = QWidget()
        fl = QHBoxLayout(fuse_row)
        fl.setContentsMargins(16, 10, 16, 10)
        fcol = QVBoxLayout()
        self.fuse_title = QLabel(self.m.t('cheats.fuseTrippedTitle'))
        self.fuse_title.setStyleSheet(f'color: {style.AMBER}; font-weight: 700;')
        self.fuse_msg = QLabel('')
        self.fuse_msg.setObjectName('muted')
        self.fuse_msg.setWordWrap(True)
        fcol.addWidget(self.fuse_title)
        fcol.addWidget(self.fuse_msg)
        fl.addLayout(fcol, 1)
        fuse_dismiss = QPushButton(self.m.t('cheats.fuseDismiss'))
        fuse_dismiss.clicked.connect(self._dismiss_fuse)
        fl.addWidget(fuse_dismiss)
        self.fuse_card.add_row(fuse_row)
        self.fuse_card.hide()
        lay.addWidget(self.fuse_card)

        # Master switch, Build ID, Online status & Selective Bake mode card
        top_group = CardGroup()
        mrow = QWidget()
        mrl = QHBoxLayout(mrow)
        mrl.setContentsMargins(18, 10, 18, 10)
        mcol = QVBoxLayout()
        mt = QLabel(self.m.t('cheats.master'))
        mt.setObjectName('rowTitle')
        mn = QLabel(self.m.t('cheats.note'))
        mn.setObjectName('muted')
        mcol.addWidget(mt)
        mcol.addWidget(mn)
        mrl.addLayout(mcol, 1)
        self.master_sw = LauncherSwitch(True)
        self.master_sw.toggled.connect(self._on_master_toggled)
        mrl.addWidget(self.master_sw)
        top_group.add_row(mrow)
        top_group.add_divider()

        brow = QWidget()
        brl = QHBoxLayout(brow)
        brl.setContentsMargins(18, 10, 18, 10)
        bt = QLabel(self.m.t('cheats.buildLabel'))
        bt.setObjectName('rowTitle')
        brl.addWidget(bt, 1)
        bval = QLabel(self.build_id or self.m.t('cheats.buildUnknown'))
        bval.setObjectName('mono')
        brl.addWidget(bval)
        top_group.add_row(brow)
        top_group.add_divider()

        # Online database status row
        frow = QWidget()
        frl = QHBoxLayout(frow)
        frl.setContentsMargins(18, 10, 18, 10)
        fscol = QVBoxLayout()
        self.fetch_title_lbl = QLabel(self.m.t('cheats.fetch.statusIdle'))
        self.fetch_title_lbl.setObjectName('rowTitle')
        self.fetch_detail_lbl = QLabel('')
        self.fetch_detail_lbl.setObjectName('muted')
        self.fetch_detail_lbl.setWordWrap(True)
        fscol.addWidget(self.fetch_title_lbl)
        fscol.addWidget(self.fetch_detail_lbl)
        frl.addLayout(fscol, 1)
        self.compare_btn = QPushButton(self.m.t('cheats.fetch.viewCandidate'))
        self.compare_btn.clicked.connect(self._open_online_preview)
        self.compare_btn.hide()
        frl.addWidget(self.compare_btn)

        self.open_cheatslips_btn = QPushButton(self.m.t('cheats.fetch.openCheatSlips'))
        self.open_cheatslips_btn.clicked.connect(self._open_cheatslips_page)
        self.open_cheatslips_btn.hide()
        frl.addWidget(self.open_cheatslips_btn)

        self.cheatslips_cfg_btn = QPushButton(self.m.t('cheats.fetch.configureCheatSlips'))
        self.cheatslips_cfg_btn.clicked.connect(
            lambda _checked=False: self._open_cheatslips_config(auto_refetch=self._cfg_btn_emphasized)
        )
        frl.addWidget(self.cheatslips_cfg_btn)
        top_group.add_row(frow)

        # Selective bake mode row
        self.bake_mode_divider = top_group.add_divider()
        self.bake_mode_row = QWidget()
        bml = QHBoxLayout(self.bake_mode_row)
        bml.setContentsMargins(18, 10, 18, 10)
        bmcol = QVBoxLayout()
        bm_title = QLabel(self.m.t('cheats.bakeMode.title'))
        bm_title.setObjectName('rowTitle')
        bm_note = QLabel(self.m.t('cheats.bakeMode.note'))
        bm_note.setObjectName('muted')
        bm_note.setWordWrap(True)
        bmcol.addWidget(bm_title)
        bmcol.addWidget(bm_note)
        bml.addLayout(bmcol, 1)
        self.bake_mode_seg = LauncherSegmented(
            [
                (cheats_mod.BAKE_MODE_ALL, self.m.t('cheats.bakeMode.all')),
                (cheats_mod.BAKE_MODE_SELECTED, self.m.t('cheats.bakeMode.selected')),
            ],
            selected=cheats_mod.BAKE_MODE_ALL,
        )
        self.bake_mode_seg.changed.connect(self._on_bake_mode_changed)
        bml.addWidget(self.bake_mode_seg)
        top_group.add_row(self.bake_mode_row)
        lay.addWidget(top_group)

        # Overview card
        self.overview_lbl = QLabel('')
        self.overview_lbl.setObjectName('muted')
        self.overview_lbl.setWordWrap(True)
        lay.addWidget(self.overview_lbl)

        self.status_lbl = QLabel('')
        self.status_lbl.setObjectName('muted')
        self.status_lbl.setWordWrap(True)
        lay.addWidget(self.status_lbl)

        self.scroll = QScrollArea()
        self.scroll.setWidgetResizable(True)
        self.list_host = QWidget()
        self.list_layout = QVBoxLayout(self.list_host)
        self.list_layout.setContentsMargins(0, 0, 0, 0)
        self.list_layout.setSpacing(12)
        self.scroll.setWidget(self.list_host)
        lay.addWidget(self.scroll, 1)

        # Windows-specific transfer guidance matching current ipa_kind
        self.win_hint_lbl = QLabel(self._win_transfer_hint())
        self.win_hint_lbl.setObjectName('muted')
        self.win_hint_lbl.setWordWrap(True)
        lay.addWidget(self.win_hint_lbl)

        foot = QHBoxLayout()
        self.fast_bake_btn = QPushButton(self.m.t('cheats.fastBake'))
        self.fast_bake_btn.setObjectName('primary')
        self.fast_bake_btn.clicked.connect(self._run_fast_bake)
        foot.addWidget(self.fast_bake_btn)

        self.fast_bake_reason = QLabel('')
        self.fast_bake_reason.setObjectName('muted')
        self.fast_bake_reason.setWordWrap(True)
        foot.addWidget(self.fast_bake_reason, 1)

        done_btn = QPushButton(self.m.t('free.done'))
        done_btn.setObjectName('creamPill')
        done_btn.clicked.connect(self.accept)
        foot.addWidget(done_btn)
        lay.addLayout(foot)

        self._reload()
        install_keyboard_focus_filter(self)

    def done(self, r: int) -> None:  # type: ignore[override]
        self._closed = True
        self._fetch_gen += 1
        super().done(r)

    def closeEvent(self, event) -> None:  # type: ignore[override]
        self._closed = True
        self._fetch_gen += 1
        super().closeEvent(event)

    def _win_transfer_hint(self) -> str:
        kind = getattr(self.m, 'ipa_kind', 'shared')
        key = {
            'framework': 'cheats.fastBakeWinHint.framework',
            'oneGame': 'cheats.fastBakeWinHint.oneGame',
        }.get(kind, 'cheats.fastBakeWinHint.shared')
        return self.m.t(key)

    def _set_cfg_btn_emphasis(self, emphasize: bool) -> None:
        self._cfg_btn_emphasized = emphasize
        self.cheatslips_cfg_btn.setText(
            self.m.t('cheats.fetch.configureNow' if emphasize else 'cheats.fetch.configureCheatSlips')
        )
        want_name = 'primary' if emphasize else ''
        if self.cheatslips_cfg_btn.objectName() != want_name:
            self.cheatslips_cfg_btn.setObjectName(want_name)
            st = self.cheatslips_cfg_btn.style()
            if st is not None:
                st.unpolish(self.cheatslips_cfg_btn)
                st.polish(self.cheatslips_cfg_btn)

    def _refresh_fetch_card(self) -> None:
        can_fetch = (not self._fetching) and bool(cheats_mod.normalize_hex16(self.game.title_id) and self.build_id)
        self.fetch_btn.setEnabled(can_fetch)
        self._cheatslips_url = ''
        self.open_cheatslips_btn.hide()
        self._set_cfg_btn_emphasis(False)
        if self._fetching:
            self.fetch_title_lbl.setText(self.m.t('cheats.fetch.fetching'))
            self.fetch_detail_lbl.setText(self.m.t('cheats.fetch.fetchingDetail'))
            self.compare_btn.hide()
            return
        if not self.build_id:
            self.fetch_title_lbl.setText(self.m.t('cheats.fetch.statusIdle'))
            self.fetch_detail_lbl.setText(self.m.t('cheats.fetch.detailNoBuild'))
            self.compare_btn.hide()
            return
        rec = feat.CheatFiles.load_fetch_receipt(self.folder, self.build_id)
        if rec is None:
            self.fetch_title_lbl.setText(self.m.t('cheats.fetch.statusIdle'))
            self.fetch_detail_lbl.setText(self.m.t('cheats.fetch.detailIdle'))
            self.compare_btn.hide()
            return
        has_tok = cheatslips.has_token()
        if rec.status == 'found':
            self.fetch_title_lbl.setText(self.m.t('cheats.fetch.statusFetched', rec.entry_count))
            if rec.sources:
                self.fetch_detail_lbl.setText(self.m.t('cheats.fetch.detailFetched', ', '.join(rec.sources)))
            else:
                self.fetch_detail_lbl.setText(self.m.t('cheats.fetch.detailFetchedNoSource'))
        elif rec.status == 'preserved':
            self.fetch_title_lbl.setText(self.m.t('cheats.fetch.statusPreserved'))
            self.fetch_detail_lbl.setText(self.m.t('cheats.fetch.detailPreserved', f'{self.build_id}.txt'))
        elif rec.cheatslips_status == 'available_needs_token' and rec.cheatslips_count > 0:
            self.fetch_title_lbl.setText(self.m.t('cheats.fetch.cheatSlipsAvailableTitle', rec.cheatslips_count))
            self.fetch_detail_lbl.setText(self.m.t('cheats.fetch.cheatSlipsAvailableDetail'))
            self._set_cfg_btn_emphasis(True)
            if cheatslips.is_safe_cheatslips_url(rec.cheatslips_url):
                self._cheatslips_url = rec.cheatslips_url
                self.open_cheatslips_btn.show()
        elif rec.cheatslips_status == 'token_invalid':
            self.fetch_title_lbl.setText(
                self.m.t('cheats.fetch.statusNetworkError' if rec.status == 'network_error' else 'cheats.fetch.statusNotFound')
            )
            self.fetch_detail_lbl.setText(self.m.t('cheats.fetch.cheatSlipsTokenInvalid'))
            self._set_cfg_btn_emphasis(True)
        elif rec.cheatslips_status == 'rate_limited':
            self.fetch_title_lbl.setText(
                self.m.t('cheats.fetch.statusNetworkError' if rec.status == 'network_error' else 'cheats.fetch.statusNotFound')
            )
            self.fetch_detail_lbl.setText(self.m.t('cheats.fetch.cheatSlipsRateLimited'))
            if cheatslips.is_safe_cheatslips_url(rec.cheatslips_url):
                self._cheatslips_url = rec.cheatslips_url
                self.open_cheatslips_btn.show()
        elif rec.status == 'not_found':
            self.fetch_title_lbl.setText(self.m.t('cheats.fetch.statusNotFound'))
            if rec.other_available_build_count > 0:
                detail = self.m.t('cheats.fetch.detailNotFoundOtherBuilds', rec.other_available_build_count)
            else:
                detail = self.m.t('cheats.fetch.detailNotFound')
            if not has_tok:
                detail = f"{detail}\n{self.m.t('cheats.fetch.suggestCheatSlipsInline')}"
                self._set_cfg_btn_emphasis(True)
            self.fetch_detail_lbl.setText(detail)
        elif rec.status == 'network_error':
            self.fetch_title_lbl.setText(self.m.t('cheats.fetch.statusNetworkError'))
            detail = self.m.t('cheats.fetch.detailNetworkError')
            if not has_tok:
                detail = f"{detail}\n{self.m.t('cheats.fetch.suggestCheatSlipsInline')}"
                self._set_cfg_btn_emphasis(True)
            self.fetch_detail_lbl.setText(detail)
        elif rec.status == 'offline':
            self.fetch_title_lbl.setText(self.m.t('cheats.fetch.statusOffline'))
            detail = self.m.t('cheats.fetch.detailOffline')
            if not has_tok:
                detail = f"{detail}\n{self.m.t('cheats.fetch.suggestCheatSlipsInline')}"
                self._set_cfg_btn_emphasis(True)
            self.fetch_detail_lbl.setText(detail)
        else:
            self.fetch_title_lbl.setText(self.m.t('cheats.fetch.statusIdle'))
            self.fetch_detail_lbl.setText(self.m.t('cheats.fetch.detailIdle'))
        self.compare_btn.setVisible(
            self._online_candidate is not None and self._online_candidate.build_id == self.build_id
        )

    def _reload(self) -> None:
        while self.list_layout.count():
            it = self.list_layout.takeAt(0)
            if it.widget():
                it.widget().deleteLater()

        tripped = feat.CheatFiles.load_tripped_receipt(self.folder)
        if tripped is not None:
            if tripped.items:
                self.fuse_msg.setText(self.m.t('cheats.fuseTrippedItems', ', '.join(tripped.items)))
            else:
                self.fuse_msg.setText(self.m.t('cheats.fuseTrippedMaster'))
            self.fuse_card.show()
        else:
            self.fuse_card.hide()

        self._refresh_fetch_card()
        master_on, raw_files = feat.CheatFiles.load_folder(self.folder, self.game.title_id)
        files = cheats_mod.sort_cheat_build_files(raw_files, self.build_id)
        self.master_sw.blockSignals(True)
        self.master_sw.setChecked(master_on)
        self.master_sw.blockSignals(False)

        curr_file = next(
            (bf for bf in files if self.build_id is None or bf.build_id.upper() == self.build_id.upper()),
            None,
        )
        sel = (
            feat.CheatFiles.load_bake_selection(self.folder, curr_file.build_id)
            if curr_file is not None
            else cheats_mod.CheatBakeSelection()
        )
        self._bake_selection = sel
        self.bake_mode_seg.set_selected(sel.mode)
        self.bake_mode_row.setVisible(curr_file is not None)
        if self.bake_mode_divider is not None:
            self.bake_mode_divider.setVisible(curr_file is not None)

        if not files:
            self.overview_lbl.setText('')
            self._update_fast_bake_controls(curr_file=None, summary=cheats_mod.CheatCapabilitySummary())
            empty = CardGroup()
            r = QWidget()
            rl = QHBoxLayout(r)
            rl.setContentsMargins(18, 18, 18, 18)
            lbl = QLabel(self.m.t('cheats.empty'))
            lbl.setObjectName('muted')
            lbl.setWordWrap(True)
            rl.addWidget(lbl)
            empty.add_row(r)
            self.list_layout.addWidget(empty)
            self.list_layout.addStretch(1)
            return

        active_summary = cheats_mod.CheatCapabilitySummary()
        selected_set = set(sel.selected_names)

        def _render_build_group(bf: cheats_mod.CheatBuildFile, is_curr: bool) -> None:
            nonlocal active_summary
            badge = self.m.t('cheats.thisBuild') if is_curr else self.m.t('cheats.otherBuild')
            grp = CardGroup(title=f'{bf.build_id} · {badge}')
            analyses = [
                cheats_mod.analyze_cheat_entry(
                    ch,
                    main_rx_end=self.main_rx_end,
                    trampolines=self.trampolines if is_curr else None,
                )
                for ch in bf.cheats
            ]
            if is_curr:
                active_summary = cheats_mod.CheatCapabilitySummary.from_analyses(analyses)

            for idx, an in enumerate(analyses):
                ch = an.item
                if idx > 0:
                    grp.add_divider()
                row = QWidget()
                rl = QHBoxLayout(row)
                rl.setContentsMargins(18, 10, 18, 10)
                rl.setSpacing(10)

                if is_curr and sel.mode == cheats_mod.BAKE_MODE_SELECTED and ch.is_valid and not ch.is_master and an.capability not in (cheats_mod.CAP_UNSAFE_CODE, cheats_mod.CAP_UNBAKED_CODE):
                    cb = QCheckBox()
                    cb.setChecked(ch.name in selected_set)
                    cb.toggled.connect(
                        lambda checked, b=bf.build_id, cname=ch.name: self._on_bake_item_toggled(b, cname, checked)
                    )
                    rl.addWidget(cb)

                col = QVBoxLayout()
                t_lbl = QLabel(ch.name)
                t_lbl.setObjectName('rowTitle')
                col.addWidget(t_lbl)

                sub_parts: list[str] = []
                sub_color = ''
                if an.capability == cheats_mod.CAP_MALFORMED:
                    sub_parts.append(self.m.t('cheats.broken'))
                    sub_color = style.RED
                elif an.capability == cheats_mod.CAP_UNSAFE_CODE:
                    sub_parts.append(self.m.t('cheats.cap.unsafeCode'))
                    if an.unsafe_detail:
                        sub_parts.append(self.m.t('cheats.unsafeDetail', an.unsafe_detail))
                    sub_color = style.RED
                elif an.capability == cheats_mod.CAP_UNBAKED_CODE:
                    sub_parts.append(self.m.t('cheats.cap.unbakedCode'))
                    if an.unsafe_detail:
                        sub_parts.append(self.m.t('cheats.unsafeDetail', an.unsafe_detail))
                    sub_color = style.AMBER
                elif an.capability == cheats_mod.CAP_CODE_BAKED:
                    sub_parts.append(self.m.t('cheats.cap.codeBaked'))
                    sub_color = style.GREEN
                elif an.capability == cheats_mod.CAP_CODE_NEEDS_BAKE:
                    sub_parts.append(self.m.t('cheats.cap.codeNeedsBake'))
                    sub_color = style.AMBER
                elif an.capability == cheats_mod.CAP_FIXED_HEAP:
                    sub_parts.append(self.m.t('cheats.fixedAddressBadge'))
                    sub_color = style.AMBER
                else:
                    sub_parts.append(self.m.t('cheats.cap.dataReady'))

                if ch.is_master and ch.is_valid:
                    sub_parts.append(self.m.t('cheats.alwaysOn'))
                elif ch.runs_once and an.capability == cheats_mod.CAP_DATA_READY:
                    sub_parts.append(self.m.t('cheats.once'))

                if sub_parts:
                    sub = QLabel(' · '.join(sub_parts))
                    if sub_color:
                        sub.setStyleSheet(f'color: {sub_color}; font-size: 11.5px;')
                    else:
                        sub.setObjectName('muted')
                    sub.setWordWrap(True)
                    col.addWidget(sub)
                rl.addLayout(col, 1)

                if ch.is_valid and not ch.is_master and is_curr and an.capability not in (cheats_mod.CAP_UNSAFE_CODE, cheats_mod.CAP_UNBAKED_CODE):
                    sw = LauncherSwitch(ch.name in bf.enabled)
                    sw.toggled.connect(
                        lambda checked, b=bf.build_id, cname=ch.name: feat.CheatFiles.set_cheat_enabled(
                            self.folder, b, cname, checked
                        )
                    )
                    rl.addWidget(sw)
                grp.add_row(row)
            self.list_layout.addWidget(grp)

        if self.build_id is None:
            curr_files = list(files)
            other_files: list[cheats_mod.CheatBuildFile] = []
        else:
            target_bid = self.build_id.upper()
            curr_files = [bf for bf in files if bf.build_id.upper() == target_bid]
            other_files = [bf for bf in files if bf.build_id.upper() != target_bid]

        for bf in curr_files:
            _render_build_group(bf, is_curr=True)

        if other_files:
            if curr_files:
                toggle_host = QWidget()
                thl = QHBoxLayout(toggle_host)
                thl.setContentsMargins(0, 4, 0, 0)
                arrow = '▾' if self._show_other_files else '▸'
                toggle_btn = QPushButton(f"{arrow} {self.m.t('cheats.otherFilesToggle', len(other_files))}")
                toggle_btn.clicked.connect(self._toggle_other_files)
                thl.addWidget(toggle_btn)
                thl.addStretch(1)
                self.list_layout.addWidget(toggle_host)
                if self._show_other_files:
                    for bf in other_files:
                        _render_build_group(bf, is_curr=False)
            else:
                for bf in other_files:
                    _render_build_group(bf, is_curr=False)
        self.list_layout.addStretch(1)

        stat_parts: list[str] = []
        if active_summary.data_ready:
            stat_parts.append(self.m.t('cheats.stat.dataReady', active_summary.data_ready))
        if active_summary.code_baked:
            stat_parts.append(self.m.t('cheats.stat.codeBaked', active_summary.code_baked))
        if active_summary.code_needs_bake:
            stat_parts.append(self.m.t('cheats.stat.codeNeedsBake', active_summary.code_needs_bake))
        if active_summary.fixed_heap:
            stat_parts.append(self.m.t('cheats.stat.fixedHeap', active_summary.fixed_heap))
        if active_summary.unsafe_code:
            stat_parts.append(self.m.t('cheats.stat.unsafeCode', active_summary.unsafe_code))
        if active_summary.unbaked_code:
            stat_parts.append(self.m.t('cheats.stat.unbakedCode', active_summary.unbaked_code))
        if active_summary.code_needs_bake > 0:
            hint = self.m.t('cheats.overview.needsBakeHint', active_summary.code_needs_bake)
        elif active_summary.unsafe_code > 0:
            hint = self.m.t('cheats.overview.unsafeCodeHint', active_summary.unsafe_code)
        elif active_summary.unbaked_code > 0:
            hint = self.m.t('cheats.overview.unbakedCodeHint', active_summary.unbaked_code)
        elif active_summary.code_baked > 0:
            hint = self.m.t('cheats.overview.allBakedHint')
        elif active_summary.data_ready > 0:
            hint = self.m.t('cheats.overview.allDataHint')
        else:
            hint = ''
        self.overview_lbl.setText(' · '.join(stat_parts) + (f'\n{hint}' if hint else ''))
        self._update_fast_bake_controls(curr_file=curr_file, summary=active_summary)

    def _update_fast_bake_controls(
        self,
        *,
        curr_file: cheats_mod.CheatBuildFile | None,
        summary: cheats_mod.CheatCapabilitySummary,
    ) -> None:
        can_run, why = self.m.can_fast_bake_cheats(
            self.game.title_id,
            work_dir=self.game.work_dir,
            out_dir=self.game.output_dir or self.m.out_dir,
        )
        has_bakeable = curr_file is not None and (
            summary.code_needs_bake > 0
            or summary.code_baked > 0
            or (self._bake_selection.mode == cheats_mod.BAKE_MODE_SELECTED and bool(self._bake_selection.selected_names))
        )
        enabled = bool(can_run and has_bakeable and not self._fetching)
        self.fast_bake_btn.setEnabled(enabled)
        self.fast_bake_reason.setText('' if enabled else (why if not can_run else ''))

    def _on_master_toggled(self, checked: bool) -> None:
        feat.CheatFiles.set_master(self.folder, self.game.title_id, checked)

    def _on_bake_mode_changed(self, mode: str) -> None:
        if not self.build_id:
            return
        cur_names = list(self._bake_selection.selected_names)
        if mode == cheats_mod.BAKE_MODE_SELECTED and not cur_names:
            # Pre-seed selection with currently enabled cheats so the user starts from a sensible set.
            _, files = feat.CheatFiles.load_folder(self.folder, self.game.title_id)
            curr = next((bf for bf in files if bf.build_id.upper() == self.build_id.upper()), None)
            if curr is not None:
                cur_names = [ch.name for ch in curr.cheats if ch.is_valid and not ch.is_master and ch.name in curr.enabled]
        feat.CheatFiles.save_bake_selection(self.folder, self.build_id, mode, cur_names)
        self._reload()

    def _on_bake_item_toggled(self, build_id: str, cheat_name: str, checked: bool) -> None:
        sel = feat.CheatFiles.load_bake_selection(self.folder, build_id)
        names = list(sel.selected_names)
        if checked and cheat_name not in names:
            names.append(cheat_name)
        elif not checked and cheat_name in names:
            names = [n for n in names if n != cheat_name]
        feat.CheatFiles.save_bake_selection(self.folder, build_id, sel.mode, names)
        self._bake_selection = feat.CheatFiles.load_bake_selection(self.folder, build_id)

    def _dismiss_fuse(self) -> None:
        feat.CheatFiles.clear_tripped_receipt(self.folder)
        self.fuse_card.hide()

    def _start_online_fetch(self) -> None:
        if self._fetching or not self.build_id:
            return
        self._fetching = True
        self._fetch_gen += 1
        gen = self._fetch_gen
        tid = self.game.title_id
        bid = self.build_id
        folder = self.folder
        self._refresh_fetch_card()

        def worker() -> None:
            outcome = cheats_mod.fetch_online_cheats(tid, bid, folder)
            if not self._closed and _is_qt_valid(self):
                try:
                    self._fetchDone.emit(gen, outcome)
                except RuntimeError:
                    pass

        threading.Thread(target=worker, daemon=True).start()

    def _toggle_other_files(self) -> None:
        self._show_other_files = not self._show_other_files
        self._reload()

    def _fetch_online(self) -> None:
        self._start_online_fetch()

    def _on_fetch_done(self, gen: int, outcome: object) -> None:
        if self._closed or gen != self._fetch_gen or not _is_qt_valid(self):
            return
        self._fetching = False
        if isinstance(outcome, cheats_mod.CheatFetchOutcome):
            self._online_candidate = outcome.candidate
            if outcome.status == 'found':
                self.status_lbl.setText(self.m.t('cheats.fetch.done', outcome.entry_count))
            elif outcome.status == 'preserved':
                self.status_lbl.setText(self.m.t('cheats.fetch.detailPreserved', f'{self.build_id}.txt'))
            elif outcome.cheatslips_status == 'available_needs_token':
                self.status_lbl.setText(self.m.t('cheats.fetch.cheatSlipsAvailableDetail'))
            elif outcome.cheatslips_status == 'token_invalid':
                self.status_lbl.setText(self.m.t('cheats.fetch.cheatSlipsTokenInvalid'))
            elif outcome.cheatslips_status == 'rate_limited':
                self.status_lbl.setText(self.m.t('cheats.fetch.cheatSlipsRateLimited'))
            elif outcome.status == 'not_found':
                if outcome.other_available_build_count > 0:
                    self.status_lbl.setText(
                        self.m.t('cheats.fetch.detailNotFoundOtherBuilds', outcome.other_available_build_count)
                    )
                else:
                    self.status_lbl.setText(self.m.t('cheats.fetch.detailNotFound'))
            elif outcome.status == 'network_error':
                self.status_lbl.setText(self.m.t('cheats.fetch.detailNetworkError'))
            elif outcome.status == 'offline':
                self.status_lbl.setText(self.m.t('cheats.fetch.detailOffline'))
        self._reload()
        if isinstance(outcome, cheats_mod.CheatFetchOutcome) and not self._closed and _is_qt_valid(self):
            guidance = cheats_mod.decide_cheatslips_guidance(outcome, has_token=cheatslips.has_token())
            if guidance is not None:
                self._show_cheatslips_guidance_alert(guidance, outcome)

    def _show_cheatslips_guidance_alert(self, guidance: str, outcome: cheats_mod.CheatFetchOutcome) -> None:
        if self._closed or not _is_qt_valid(self):
            return
        box = QMessageBox(self)
        box.setWindowTitle(self.m.t('cheats.fetch.failedAlertTitle'))
        box.setIcon(QMessageBox.Warning if guidance == 'token_invalid' else QMessageBox.Information)
        if guidance == 'available_needs_token':
            body = self.m.t('cheats.fetch.failedAlertCheatSlipsFound', outcome.cheatslips_count)
        elif guidance == 'token_invalid':
            body = self.m.t('cheats.fetch.failedAlertTokenInvalid')
        else:
            body = self.m.t('cheats.fetch.failedAlertSuggestCheatSlips')
        box.setText(body)

        configure_btn = box.addButton(self.m.t('cheats.fetch.configureNow'), QMessageBox.AcceptRole)
        open_page_btn = None
        safe_url = outcome.cheatslips_url if cheatslips.is_safe_cheatslips_url(outcome.cheatslips_url) else ''
        if safe_url:
            open_page_btn = box.addButton(self.m.t('cheats.fetch.openCheatSlips'), QMessageBox.ActionRole)
        later_btn = box.addButton(self.m.t('cheats.fetch.later'), QMessageBox.RejectRole)
        box.setDefaultButton(configure_btn)
        box.setEscapeButton(later_btn)

        box.exec()
        if self._closed or not _is_qt_valid(self):
            return
        clicked = box.clickedButton()
        if clicked is configure_btn:
            self._open_cheatslips_config(auto_refetch=True)
        elif open_page_btn is not None and clicked is open_page_btn and safe_url:
            QDesktopServices.openUrl(QUrl(safe_url))

    def _open_cheatslips_page(self) -> None:
        if cheatslips.is_safe_cheatslips_url(self._cheatslips_url):
            QDesktopServices.openUrl(QUrl(self._cheatslips_url))

    def _open_cheatslips_config(self, *, auto_refetch: bool = False) -> None:
        dlg = CheatSlipsTokenDialog(self.m, self, dismiss_on_save=auto_refetch)
        dlg.exec()
        if self._closed or not _is_qt_valid(self):
            return
        if dlg.token_changed:
            self._refresh_fetch_card()
        if auto_refetch and dlg.token_saved and cheatslips.has_token():
            self._fetch_online()

    def _open_online_preview(self) -> None:
        cand = self._online_candidate
        if cand is None:
            return
        _, files = feat.CheatFiles.load_folder(self.folder, self.game.title_id)
        curr = next((bf for bf in files if bf.build_id.upper() == cand.build_id.upper()), None)
        local_cnt = len(curr.cheats) if curr is not None else 0
        dlg = CheatsPreviewDialog(self.m, cand, local_cnt, self)
        if dlg.exec() == QDialog.Accepted and dlg.chosen_action in ('merge', 'replace'):
            cnt, bak = cheats_mod.apply_online_candidate(self.folder, cand, mode=dlg.chosen_action)
            if dlg.chosen_action == 'merge':
                self.status_lbl.setText(self.m.t('cheats.fetch.mergedDone', cnt, bak))
            else:
                self.status_lbl.setText(self.m.t('cheats.fetch.replacedDone', cnt, bak))
            self._online_candidate = None
            self._reload()

    def _run_fast_bake(self) -> None:
        if not self.build_id:
            return
        cheat_file: str | None = None
        sel = feat.CheatFiles.load_bake_selection(self.folder, self.build_id)
        if sel.mode == cheats_mod.BAKE_MODE_SELECTED:
            src_txt = Path(self.folder) / f'{self.build_id}.txt'
            stage_dir = Path(self.game.work_dir, '_selected_cheats') if self.game.work_dir else Path(self.folder, '.selected')
            stage_file = stage_dir / f'{self.build_id}.txt'
            written = feat.CheatFiles.write_filtered_cheat_file(src_txt, stage_file, sel.selected_names)
            if written <= 0:
                self.status_lbl.setText(self.m.t('cheats.nothingFound'))
                return
            cheat_file = str(stage_file)
        ok, why = self.m.start_fast_bake_cheats(
            self.game.title_id,
            cheat_dir=self.folder,
            cheat_file=cheat_file,
            work_dir=self.game.work_dir,
            out_dir=self.game.output_dir or self.m.out_dir,
            game_name=self.game.name,
        )
        if ok:
            self.fast_bake_started = True
            self.accept()
        elif why:
            self.status_lbl.setText(why)

    def _import_cheats(self) -> None:
        files, _ = QFileDialog.getOpenFileNames(
            self,
            self.m.t('cheats.pickMessage'),
            '',
            'Cheat files (*.txt *.zip);;All files (*)',
        )
        if not files:
            return
        cnt, rejected = feat.CheatFiles.import_paths(files, self.folder, self.game.title_id)
        if cnt > 0:
            self.status_lbl.setText(self.m.t('cheats.imported', cnt))
        elif rejected:
            self.status_lbl.setText(self.m.t('cheats.notNamed', ', '.join(rejected)))
        else:
            self.status_lbl.setText(self.m.t('cheats.nothingFound'))
        self._reload()
        install_keyboard_focus_filter(self)

    def _open_folder(self) -> None:
        os.makedirs(self.folder, exist_ok=True)
        pu.reveal(self.folder)


class OnboardingDialog(QDialog):
    """First-run setup assistant mirroring OnboardingView.swift."""

    def __init__(self, model: 'Model', parent: QWidget | None = None) -> None:
        super().__init__(parent)
        self.m = model
        self.step = 0
        self._step1_sig: tuple | None = None
        self._step1_widgets: dict = {}
        self.setWindowTitle(self.m.t('onboarding.welcome.title'))
        self.setMinimumSize(640, 480)
        self.resize(640, 560)
        style.ensure_app_theme()
        self.setStyleSheet(style.STYLESHEET)

        lay = QVBoxLayout(self)
        lay.setContentsMargins(32, 28, 32, 24)
        lay.setSpacing(16)

        top_row = QHBoxLayout()
        self.step_badge = QLabel('')
        self.step_badge.setObjectName('muted')
        top_row.addWidget(self.step_badge)
        top_row.addStretch(1)
        self.task_pill = QLabel('')
        self.task_pill.setStyleSheet(
            f'color: {style.ACCENT}; background: rgba(255, 240, 214, 0.10); '
            'border: 1px solid rgba(255, 240, 214, 0.22); border-radius: 10px; '
            'padding: 3px 10px; font-size: 11.5px; font-weight: 600;'
        )
        self.task_pill.hide()
        top_row.addWidget(self.task_pill)
        lay.addLayout(top_row)

        self.head_title = QLabel('')
        self.head_title.setStyleSheet('font-size: 28px; font-weight: 800;')
        self.head_title.setWordWrap(True)
        lay.addWidget(self.head_title)

        note_row = QHBoxLayout()
        self.head_note = QLabel('')
        self.head_note.setObjectName('pageNote')
        self.head_note.setWordWrap(True)
        note_row.addWidget(self.head_note, 1)
        self.overall_pct_lbl = QLabel('')
        self.overall_pct_lbl.setObjectName('mono')
        self.overall_pct_lbl.setStyleSheet(f'color: {style.ACCENT}; font-size: 12px; font-weight: 700;')
        self.overall_pct_lbl.hide()
        note_row.addWidget(self.overall_pct_lbl)
        lay.addLayout(note_row)

        self.body_scroll = QScrollArea()
        self.body_scroll.setWidgetResizable(True)
        self.body_scroll.setFrameShape(QFrame.Shape.NoFrame)
        self.body_scroll.setHorizontalScrollBarPolicy(Qt.ScrollBarPolicy.ScrollBarAlwaysOff)
        self.body_host = QWidget()
        self.body_layout = QVBoxLayout(self.body_host)
        self.body_layout.setContentsMargins(0, 8, 0, 8)
        self.body_layout.setSpacing(12)
        self.body_scroll.setWidget(self.body_host)
        lay.addWidget(self.body_scroll, 1)

        foot = QHBoxLayout()
        self.later_btn = QPushButton(self.m.t('onboarding.later'))
        self.later_btn.setObjectName('ghost')
        self.later_btn.clicked.connect(self._on_later)
        foot.addWidget(self.later_btn)
        foot.addStretch(1)

        self.back_btn = QPushButton(self.m.t('onboarding.back'))
        self.back_btn.clicked.connect(self._prev_step)
        foot.addWidget(self.back_btn)

        self.next_btn = QPushButton(self.m.t('onboarding.continue'))
        self.next_btn.setObjectName('creamPill')
        self.next_btn.clicked.connect(self._next_step)
        foot.addWidget(self.next_btn)
        lay.addLayout(foot)

        self.m.depsChanged.connect(self._render_step)
        self.m.repoChanged.connect(self._render_step)
        self._render_step()

    def done(self, result: int) -> None:
        try:
            self.m.depsChanged.disconnect(self._render_step)
        except (RuntimeError, TypeError):
            pass
        try:
            self.m.repoChanged.disconnect(self._render_step)
        except (RuntimeError, TypeError):
            pass
        super().done(result)

    def _on_later(self) -> None:
        self.m.settings_set('onboardingComplete', True)
        self.reject()

    def _clear_body(self) -> None:
        self._step1_sig = None
        self._step1_widgets = {}
        while self.body_layout.count():
            it = self.body_layout.takeAt(0)
            w = it.widget()
            if w is not None:
                w.hide()
                w.deleteLater()

    def _step1_row_meta(self, d, llvm_dep, any_busy: bool) -> tuple[str, str, str, str, str, int | None]:
        """Compute (dot_color, status_text, status_color, detail_text, detail_color, pct) for step 2."""
        if d.ok:
            return (style.GREEN, self.m.t('onboarding.ready'), style.GREEN, '', '', None)
        if getattr(d, 'installing', False):
            stage = getattr(d, 'install_stage', '') or self.m.t('dep.installing')
            detail = getattr(d, 'install_detail', '')
            pct_raw = getattr(d, 'install_pct', None)
            pct = max(0, min(100, int(pct_raw))) if pct_raw is not None else 0
            return (style.AMBER, stage, style.ACCENT, detail, style.MUTED, pct)
        if d.id == 'lld' and llvm_dep is not None and not llvm_dep.ok:
            if getattr(llvm_dep, 'installing', False):
                return (style.AMBER, self.m.t('onboarding.progress.waitingLlvm'), style.MUTED, '', '', None)
            if getattr(llvm_dep, 'queue_index', 0) > 0 or any_busy:
                return (style.NEUTRAL_DOT, self.m.t('onboarding.progress.withLlvm'), style.MUTED, '', '', None)
        q_idx = int(getattr(d, 'queue_index', 0) or 0)
        if q_idx > 0:
            return (style.NEUTRAL_DOT, self.m.t('onboarding.progress.queuePos', q_idx), style.MUTED, '', '', None)
        dot = style.AMBER if not d.required else style.RED
        err = getattr(d, 'last_error', '')
        fix = getattr(d, 'fix_hint', '')
        detail = (err + (' — ' + self.m.t(fix) if fix else '')) if err else ''
        return (dot, self.m.t('onboarding.failed'), '', detail, style.AMBER if detail else '', None)

    def _render_step(self) -> None:
        self.step_badge.setText(self.m.t('onboarding.stepCount', self.step + 1, 4))
        self.back_btn.setVisible(self.step > 0)
        any_busy = (
            any(getattr(d, 'installing', False) for d in self.m.deps)
            or bool(getattr(self.m, '_install_all_running', False))
        )
        if self.step != 1:
            self.task_pill.hide()
            self.overall_pct_lbl.hide()
            self.next_btn.setEnabled(True)
            self.back_btn.setEnabled(True)

        if self.step == 0:
            self._clear_body()
            self.head_title.setText(self.m.t('onboarding.welcome.title'))
            self.head_note.setText(self.m.t('onboarding.welcome.note'))
            self.next_btn.setText(self.m.t('onboarding.start'))

            grp = CardGroup()
            free_gb = int(shutil.disk_usage(Path.home()).free // (1024 ** 3))
            r1 = QWidget()
            rl1 = QHBoxLayout(r1)
            rl1.setContentsMargins(18, 14, 18, 14)
            rl1.addWidget(StatusDot(style.GREEN if free_gb >= 15 else style.AMBER))
            c1 = QVBoxLayout()
            t1 = QLabel(self.m.t('onboarding.require.disk'))
            t1.setObjectName('rowTitle')
            n1 = QLabel(self.m.t('onboarding.require.diskNote', free_gb, 15))
            n1.setObjectName('muted')
            c1.addWidget(t1)
            c1.addWidget(n1)
            rl1.addLayout(c1, 1)
            grp.add_row(r1)
            grp.add_divider()

            r2 = QWidget()
            rl2 = QHBoxLayout(r2)
            rl2.setContentsMargins(18, 14, 18, 14)
            rl2.addWidget(StatusDot(style.GREEN))
            c2 = QVBoxLayout()
            t2 = QLabel(self.m.t('onboarding.require.files'))
            t2.setObjectName('rowTitle')
            n2 = QLabel(self.m.t('onboarding.require.filesNote'))
            n2.setObjectName('muted')
            c2.addWidget(t2)
            c2.addWidget(n2)
            rl2.addLayout(c2, 1)
            grp.add_row(r2)
            self.body_layout.addWidget(grp)

        elif self.step == 1:
            self.head_title.setText(self.m.t('onboarding.background.title'))
            self.head_note.setText(self.m.t('dep.title'))
            self.next_btn.setText(self.m.t('onboarding.continue'))
            self.next_btn.setEnabled(not any_busy)
            self.back_btn.setEnabled(not any_busy)

            active_dep = next((x for x in self.m.deps if getattr(x, 'installing', False)), None)
            if getattr(self.m, '_install_all_running', False) and getattr(self.m, 'install_all_total', 0) > 0:
                curr_step = max(1, int(self.m.install_all_step or 1))
                total_tasks = max(curr_step, int(self.m.install_all_total or 1))
                overall_pct = max(0, min(100, int(getattr(self.m, 'install_all_pct', 0) or 0)))
            elif any_busy:
                curr_step = 1
                total_tasks = 1
                overall_pct = max(0, min(100, int(getattr(active_dep, 'install_pct', 0) or 0)))
            else:
                curr_step = total_tasks = overall_pct = 0

            if any_busy:
                self.task_pill.setText(self.m.t('onboarding.progress.taskBadge', curr_step, total_tasks))
                self.task_pill.show()
                self.overall_pct_lbl.setText(self.m.t('onboarding.progress.overallPct', overall_pct))
                self.overall_pct_lbl.show()
            else:
                self.task_pill.hide()
                self.overall_pct_lbl.hide()

            visible_deps = list(self.m.deps)

            llvm_dep = next((x for x in self.m.deps if x.id == 'llvm'), None)
            metas = [self._step1_row_meta(d, llvm_dep, any_busy) for d in visible_deps]
            show_ibtn = any_busy or any(not d.ok and d.install for d in self.m.deps)
            if any_busy:
                active_stage = (
                    (getattr(active_dep, 'install_stage', '') if active_dep else '')
                    or self.m.t('dep.installing')
                )
                ibtn_text = self.m.t('onboarding.progress.installingBtn', curr_step, total_tasks, active_stage)
            else:
                ibtn_text = self.m.t('dep.installAll')

            sig = (
                1,
                any_busy,
                show_ibtn,
                tuple(
                    (d.id, m[0], bool(m[3]), m[5] is not None)
                    for d, m in zip(visible_deps, metas)
                ),
            )
            if sig == self._step1_sig and self._step1_widgets:
                row_map = self._step1_widgets.get('rows', {})
                for d, meta in zip(visible_deps, metas):
                    w = row_map.get(d.id)
                    if not w:
                        continue
                    _dot, st_text, st_color, dt_text, dt_color, pct_val = meta
                    w['status'].setText(st_text)
                    w['status'].setStyleSheet(
                        f'color: {st_color}; font-size: 12px; font-weight: 600;' if st_color else ''
                    )
                    if w.get('detail') is not None and dt_text:
                        w['detail'].setText(dt_text)
                        w['detail'].setStyleSheet(f'color: {dt_color}; font-size: 11.5px;' if dt_color else '')
                    if w.get('bar') is not None and pct_val is not None:
                        w['bar'].setValue(pct_val)
                ibtn_w = self._step1_widgets.get('ibtn')
                if ibtn_w is not None:
                    ibtn_w.setText(ibtn_text)
                    ibtn_w.setEnabled(not any_busy)
                return

            self._clear_body()
            self._step1_sig = sig
            row_widgets: dict = {}

            grp = CardGroup()
            for idx, (d, meta) in enumerate(zip(visible_deps, metas)):
                if idx > 0:
                    grp.add_divider()
                dot_color, st_text, st_color, dt_text, dt_color, pct_val = meta
                r = QWidget()
                v = QVBoxLayout(r)
                v.setContentsMargins(18, 10, 18, 10)
                v.setSpacing(6)

                rl = QHBoxLayout()
                rl.setSpacing(10)
                dot_w = StatusDot(dot_color)
                rl.addWidget(dot_w)
                tl = QLabel(self.m.t(d.title_key))
                tl.setObjectName('rowTitle')
                rl.addWidget(tl, 1)
                st = QLabel(st_text)
                st.setObjectName('muted')
                if st_color:
                    st.setStyleSheet(f'color: {st_color}; font-size: 12px; font-weight: 600;')
                rl.addWidget(st)
                v.addLayout(rl)

                dl = None
                if dt_text:
                    dl_wrap = QHBoxLayout()
                    dl_wrap.setContentsMargins(18, 0, 0, 2)
                    dl = QLabel(dt_text)
                    dl.setObjectName('mono')
                    dl.setWordWrap(True)
                    if dt_color:
                        dl.setStyleSheet(f'color: {dt_color}; font-size: 11.5px;')
                    dl_wrap.addWidget(dl)
                    v.addLayout(dl_wrap)

                bar = None
                if pct_val is not None:
                    bar_wrap = QHBoxLayout()
                    bar_wrap.setContentsMargins(18, 2, 0, 2)
                    bar = QProgressBar()
                    bar.setRange(0, 100)
                    bar.setValue(pct_val)
                    bar.setTextVisible(False)
                    bar_wrap.addWidget(bar)
                    v.addLayout(bar_wrap)

                row_widgets[d.id] = {'dot': dot_w, 'title': tl, 'status': st, 'detail': dl, 'bar': bar}
                grp.add_row(r)
            self.body_layout.addWidget(grp)

            ibtn = None
            if show_ibtn:
                ibtn = QPushButton(ibtn_text)
                ibtn.setEnabled(not any_busy)
                ibtn.clicked.connect(self.m.install_all_missing)
                self.body_layout.addWidget(ibtn)

            self._step1_widgets = {'rows': row_widgets, 'ibtn': ibtn}

        elif self.step == 2:
            self._clear_body()
            self.head_title.setText(self.m.t('onboarding.keys.title'))
            self.head_note.setText(self.m.t('onboarding.keys.note'))
            self.next_btn.setText(self.m.t('onboarding.continue'))

            grp = CardGroup(footer=self.m.t('onboarding.keys.privacy'))
            r = QWidget()
            rl = QHBoxLayout(r)
            rl.setContentsMargins(18, 14, 18, 14)
            parsed = feat.KeyCheck.load_keys(self.m.keys_path) if self.m.keys_path else None
            valid = bool(parsed and len(parsed.get('header_key', '')) == 64)
            rl.addWidget(StatusDot(style.GREEN if valid else style.NEUTRAL_DOT))
            col = QVBoxLayout()
            kt = QLabel(self.m.t('onboarding.keys.valid') if valid else (self.m.t('onboarding.keys.invalid') if self.m.keys_path else self.m.t('onboarding.keys.empty')))
            kt.setObjectName('rowTitle')
            kn = QLabel(self.m.keys_path or self.m.t('data.notSelected'))
            kn.setObjectName('mono')
            col.addWidget(kt)
            col.addWidget(kn)
            rl.addLayout(col, 1)
            pick_btn = QPushButton(self.m.t('onboarding.choose'))
            pick_btn.clicked.connect(self._pick_keys)
            rl.addWidget(pick_btn)
            grp.add_row(r)
            self.body_layout.addWidget(grp)

        elif self.step == 3:
            self._clear_body()
            self.head_title.setText(self.m.t('onboarding.games.title'))
            self.head_note.setText(self.m.t('onboarding.games.note'))
            self.next_btn.setText(self.m.t('onboarding.openLibrary'))

            grp = CardGroup()
            r = QWidget()
            rl = QHBoxLayout(r)
            rl.setContentsMargins(18, 14, 18, 14)
            folder = self.m.library.games_folder
            rl.addWidget(StatusDot(style.GREEN if folder else style.NEUTRAL_DOT))
            col = QVBoxLayout()
            gt = QLabel(self.m.t('onboarding.games.count', len(self.m.library.games)) if folder else self.m.t('library.folderTitle'))
            gt.setObjectName('rowTitle')
            gn = QLabel(folder or self.m.t('library.folderUnset'))
            gn.setObjectName('mono')
            col.addWidget(gt)
            col.addWidget(gn)
            rl.addLayout(col, 1)
            pick_btn = QPushButton(self.m.t('onboarding.choose'))
            pick_btn.clicked.connect(self._pick_games_folder)
            rl.addWidget(pick_btn)
            grp.add_row(r)
            self.body_layout.addWidget(grp)

        self.body_layout.addStretch(1)
        focus_fn = globals().get('install_keyboard_focus_filter')
        if callable(focus_fn):
            focus_fn(self)
        self._fit_dialog_height()

    def _fit_dialog_height(self) -> None:
        if self.body_host.isVisible():
            for i in range(self.body_layout.count()):
                w = self.body_layout.itemAt(i).widget()
                if w is not None:
                    w.show()
        self.body_layout.activate()
        scr = self.screen() or QApplication.primaryScreen()
        max_h = int(scr.availableGeometry().height() * 0.9) if scr is not None else 720
        avail_w = max(self.body_host.width(), self.width() - 64, 520)
        body_h = self.body_host.heightForWidth(avail_w)
        if body_h <= 0:
            body_h = self.body_host.sizeHint().height()
        chrome_h = self.height() - self.body_scroll.height()
        if chrome_h < 180:
            chrome_h = 220
        target_h = min(max_h, max(self.height(), chrome_h + body_h + 8))
        if target_h > self.height() and target_h >= self.minimumHeight():
            self.resize(self.width(), target_h)
        elif self.height() > max_h and max_h >= self.minimumHeight():
            self.resize(self.width(), max_h)

    def _pick_keys(self) -> None:
        f, _ = QFileDialog.getOpenFileName(self, self.m.t('data.keys'), '', 'Keys (prod.keys *.keys *);;All files (*)')
        if f:
            self.m.keys_path = f
            self.m.repoChanged.emit()
            self._render_step()

    def _pick_games_folder(self) -> None:
        d = QFileDialog.getExistingDirectory(self, self.m.t('library.folderTitle'), self.m.library.games_folder or str(Path.home()))
        if d:
            self.m.library.set_games_folder(d, repo_path=self.m.engine_path, default_keys=self.m.keys_path)
            for g in self.m.library.games:
                self.m.artwork.request_banner_async(g.title_id)
            self.m._emit_library_changed()
            self._render_step()

    def _prev_step(self) -> None:
        if self.step > 0:
            self.step -= 1
            self._render_step()

    def _next_step(self) -> None:
        if self.step < 3:
            self.step += 1
            self._render_step()
        else:
            self.m.settings_set('onboardingComplete', True)
            self.accept()


class DefenderPromptDialog(QDialog):
    """Confirmation dialog showing the exact folders, toolchain binaries, and security note before UAC."""

    def __init__(
        self,
        model: 'Model',
        *,
        title_id: str | None = None,
        mode: str = 'build',
        parent: QWidget | None = None,
    ) -> None:
        super().__init__(parent)
        self.m = model
        self.title_id = title_id
        self.mode = mode
        self.choice = 'cancel'
        is_remove = mode == 'remove'
        title_key = 'defender.removePrompt.title' if is_remove else 'defender.prompt.title'
        body_key = 'defender.removePrompt.body' if is_remove else 'defender.prompt.body'
        self.setWindowTitle(self.m.t(title_key))
        self.setMinimumSize(620, 440)
        style.ensure_app_theme()
        self.setStyleSheet(style.STYLESHEET)

        if is_remove:
            rec_fn = getattr(self.m, 'defender_recorded_info', None)
            if callable(rec_fn):
                folders, procs = rec_fn()
            else:
                folders, procs = [], []
            if not folders and not procs:
                _state, folders, procs = self.m.defender_info(title_id=title_id)
        else:
            _state, folders, procs = self.m.defender_info(title_id=title_id)
        self.folders = list(folders)
        self.procs = list(procs)

        lay = QVBoxLayout(self)
        lay.setContentsMargins(28, 24, 28, 22)
        lay.setSpacing(14)

        title = QLabel(self.m.t(title_key))
        title.setStyleSheet('font-size: 22px; font-weight: 800;')
        title.setWordWrap(True)
        lay.addWidget(title)

        body = QLabel(self.m.t(body_key))
        body.setObjectName('muted')
        body.setWordWrap(True)
        lay.addWidget(body)

        grp = CardGroup()
        r_dirs = QWidget()
        v_dirs = QVBoxLayout(r_dirs)
        v_dirs.setContentsMargins(18, 12, 18, 12)
        v_dirs.setSpacing(4)
        fh = QLabel(self.m.t('defender.prompt.foldersHeader'))
        fh.setObjectName('rowTitle')
        v_dirs.addWidget(fh)
        dir_scroll = QScrollArea()
        dir_scroll.setWidgetResizable(True)
        dir_scroll.setFrameShape(QFrame.NoFrame)
        dir_scroll.setStyleSheet('background: transparent; border: none;')
        dir_scroll.setMaximumHeight(110)
        dir_host = QWidget()
        dir_host.setStyleSheet('background: transparent;')
        dir_host_lay = QVBoxLayout(dir_host)
        dir_host_lay.setContentsMargins(0, 0, 4, 0)
        dir_host_lay.setSpacing(2)
        self.folder_list_lbl = QLabel('\n'.join(f'• {f}' for f in self.folders))
        self.folder_list_lbl.setObjectName('mono')
        self.folder_list_lbl.setWordWrap(True)
        dir_host_lay.addWidget(self.folder_list_lbl)
        dir_scroll.setWidget(dir_host)
        v_dirs.addWidget(dir_scroll)
        grp.add_row(r_dirs)
        grp.add_divider()

        r_procs = QWidget()
        v_procs = QVBoxLayout(r_procs)
        v_procs.setContentsMargins(18, 12, 18, 12)
        v_procs.setSpacing(4)
        ph = QLabel(self.m.t('defender.prompt.procsHeader'))
        ph.setObjectName('rowTitle')
        v_procs.addWidget(ph)
        proc_scroll = QScrollArea()
        proc_scroll.setWidgetResizable(True)
        proc_scroll.setFrameShape(QFrame.NoFrame)
        proc_scroll.setStyleSheet('background: transparent; border: none;')
        proc_scroll.setMaximumHeight(110)
        proc_host = QWidget()
        proc_host.setStyleSheet('background: transparent;')
        proc_host_lay = QVBoxLayout(proc_host)
        proc_host_lay.setContentsMargins(0, 0, 4, 0)
        proc_host_lay.setSpacing(2)
        self.proc_list_lbl = QLabel('\n'.join(f'• {p}' for p in self.procs))
        self.proc_list_lbl.setObjectName('mono')
        self.proc_list_lbl.setWordWrap(True)
        proc_host_lay.addWidget(self.proc_list_lbl)
        proc_scroll.setWidget(proc_host)
        v_procs.addWidget(proc_scroll)
        grp.add_row(r_procs)
        grp.add_divider()

        r_sec = QWidget()
        v_sec = QVBoxLayout(r_sec)
        v_sec.setContentsMargins(18, 10, 18, 10)
        v_sec.setSpacing(2)
        self.security_note_lbl = QLabel(self.m.t('defender.prompt.securityNote'))
        self.security_note_lbl.setObjectName('muted')
        self.security_note_lbl.setWordWrap(True)
        v_sec.addWidget(self.security_note_lbl)
        grp.add_row(r_sec)
        lay.addWidget(grp)

        dont_ask_row = QHBoxLayout()
        dont_ask_row.setContentsMargins(2, 2, 2, 0)
        dont_ask_row.setSpacing(10)
        self.dont_ask_switch = LauncherSwitch(False)
        dont_ask_row.addWidget(self.dont_ask_switch)
        self.dont_ask_lbl = QLabel(self.m.t('defender.prompt.dontAskAgain'))
        self.dont_ask_lbl.setObjectName('muted')
        self.dont_ask_lbl.setWordWrap(True)
        dont_ask_row.addWidget(self.dont_ask_lbl, 1)
        if mode in ('manual', 'remove'):
            self.dont_ask_switch.hide()
            self.dont_ask_lbl.hide()
        lay.addLayout(dont_ask_row)

        lay.addStretch(1)

        foot = QHBoxLayout()
        foot.setSpacing(10)
        foot.addStretch(1)

        skip_label = self.m.t('fail.confirm.cancel' if mode in ('manual', 'remove') else 'defender.prompt.skipOnce')
        self.skip_btn = QPushButton(skip_label.replace('&', '&&'))
        self.skip_btn.clicked.connect(self._on_cancel if mode in ('manual', 'remove') else self._on_skip)
        foot.addWidget(self.skip_btn)

        if is_remove:
            add_label = self.m.t('defender.removePrompt.confirm')
        elif mode == 'manual':
            add_label = self.m.t('defender.prompt.confirmApply')
        else:
            add_label = self.m.t('defender.prompt.addAndBuild')
        self.add_btn = QPushButton(add_label.replace('&', '&&'))
        self.add_btn.setObjectName('danger' if is_remove else 'creamPill')
        self.add_btn.clicked.connect(self._on_remove if is_remove else self._on_add)
        foot.addWidget(self.add_btn)
        lay.addLayout(foot)

        lay.activate()
        hint_h = max(480, self.sizeHint().height() + 12)
        self.resize(680, hint_h)
        install_keyboard_focus_filter(self)

    def _save_dont_ask(self) -> None:
        if self.mode == 'build' and self.dont_ask_switch.isChecked():
            self.m.settings_set('defenderPromptDismissed', True)

    def _on_cancel(self) -> None:
        self.choice = 'cancel'
        self.reject()

    def _on_skip(self) -> None:
        self._save_dont_ask()
        self.choice = 'skip'
        self.accept()

    def _on_add(self) -> None:
        self._save_dont_ask()
        self.choice = 'add'
        self.accept()

    def _on_remove(self) -> None:
        self.choice = 'remove'
        self.accept()


class DriveSelectDialog(QDialog):
    """Multi-game checklist dialog for copying packed game data to an external drive (#1080)."""

    def __init__(
        self,
        model: 'Model',
        dest_root: str,
        sources: list[tuple[str, str, str, int]],
        parent: QWidget | None = None,
    ) -> None:
        super().__init__(parent)
        self.m = model
        self.dest_root = dest_root
        self.sources = list(sources)
        self.selected_ids: set[str] = {tid.upper() for tid, _name, _arch, _sz in self.sources}
        self._switches: dict[str, LauncherSwitch] = {}

        self.setWindowTitle(self.m.t('shell.selectGamesTitle'))
        self.setMinimumSize(620, 440)
        style.ensure_app_theme()
        self.setStyleSheet(style.STYLESHEET)

        lay = QVBoxLayout(self)
        lay.setContentsMargins(26, 24, 26, 20)
        lay.setSpacing(14)

        head = QHBoxLayout()
        head_col = QVBoxLayout()
        head_col.setSpacing(4)
        title = QLabel(self.m.t('shell.selectGamesTitle'))
        title.setStyleSheet('font-size: 22px; font-weight: 800;')
        note = QLabel(self.m.t('shell.selectGamesDriveNote'))
        note.setObjectName('muted')
        note.setWordWrap(True)
        head_col.addWidget(title)
        head_col.addWidget(note)
        head.addLayout(head_col, 1)

        self.toggle_all_btn = QPushButton('')
        self.toggle_all_btn.clicked.connect(self._on_toggle_all)
        head.addWidget(self.toggle_all_btn)
        lay.addLayout(head)

        scroll = QScrollArea()
        scroll.setWidgetResizable(True)
        scroll.setFrameShape(QFrame.NoFrame)
        body = QWidget()
        body_lay = QVBoxLayout(body)
        body_lay.setContentsMargins(0, 0, 0, 0)
        body_lay.setSpacing(0)

        group = CardGroup()
        for idx, (tid, name, _arch, total_bytes) in enumerate(self.sources):
            if idx > 0:
                group.add_divider()
            row = QWidget()
            rl = QHBoxLayout(row)
            rl.setContentsMargins(18, 12, 18, 12)
            rl.setSpacing(12)

            sw = LauncherSwitch(checked=True)
            sw.toggled.connect(lambda checked, key=tid.upper(): self._on_item_toggled(key, checked))
            self._switches[tid.upper()] = sw
            rl.addWidget(sw)

            col = QVBoxLayout()
            col.setSpacing(2)
            g_lbl = QLabel(name)
            g_lbl.setObjectName('rowTitle')
            tid_lbl = QLabel(tid.upper())
            tid_lbl.setObjectName('mono')
            col.addWidget(g_lbl)
            col.addWidget(tid_lbl)
            rl.addLayout(col, 1)

            sz_lbl = QLabel(lib.format_bytes(total_bytes))
            sz_lbl.setObjectName('muted')
            rl.addWidget(sz_lbl)
            group.add_row(row)

        body_lay.addWidget(group)
        body_lay.addStretch(1)
        scroll.setWidget(body)
        lay.addWidget(scroll, 1)

        self.space_lbl = QLabel('')
        self.space_lbl.setWordWrap(True)
        lay.addWidget(self.space_lbl)

        foot = QHBoxLayout()
        foot.addStretch(1)
        self.cancel_btn = QPushButton(self.m.t('saves.cancel'))
        self.cancel_btn.clicked.connect(self.reject)
        foot.addWidget(self.cancel_btn)

        self.confirm_btn = QPushButton(self.m.t('shell.copySelectedConfirm'))
        self.confirm_btn.setObjectName('creamPill')
        self.confirm_btn.clicked.connect(self.accept)
        foot.addWidget(self.confirm_btn)
        lay.addLayout(foot)

        self._refresh_state()
        install_keyboard_focus_filter(self)

    def chosen_items(self) -> list[tuple[str, str]]:
        return [
            (tid.upper(), arch)
            for tid, _name, arch, _sz in self.sources
            if tid.upper() in self.selected_ids
        ]

    def _on_item_toggled(self, tid: str, checked: bool) -> None:
        if checked:
            self.selected_ids.add(tid)
        else:
            self.selected_ids.discard(tid)
        self._refresh_state()

    def _on_toggle_all(self) -> None:
        select_all = len(self.selected_ids) < len(self.sources)
        self.selected_ids = (
            {tid.upper() for tid, _n, _a, _s in self.sources} if select_all else set()
        )
        for tid, sw in self._switches.items():
            sw.blockSignals(True)
            sw.setChecked(tid in self.selected_ids)
            sw.blockSignals(False)
            sw.update()
        self._refresh_state()

    def _refresh_state(self) -> None:
        all_on = bool(self.sources) and len(self.selected_ids) == len(self.sources)
        self.toggle_all_btn.setText(
            self.m.t('shell.clearSelection' if all_on else 'shell.selectAll')
        )
        chosen = self.chosen_items()
        if not chosen:
            self.space_lbl.setText('')
            self.confirm_btn.setEnabled(False)
            return
        needed, err = lib.DriveCopy.preflight_batch_copy(
            chosen,
            self.dest_root,
            shell_root=self.m.shell_cache_path,
            t_func=self.m.t,
        )
        if err is not None:
            self.space_lbl.setStyleSheet(f'color: {style.DANGER}; font-size: 9.5pt;')
            self.space_lbl.setText(err)
            self.confirm_btn.setEnabled(False)
            return
        free = lib.DriveCopy.free_space(self.dest_root)
        fs_name = lib.DriveCopy.filesystem_type(self.dest_root).upper() or 'DISK'
        self.space_lbl.setStyleSheet('')
        self.space_lbl.setObjectName('muted')
        self.space_lbl.style().unpolish(self.space_lbl)
        self.space_lbl.style().polish(self.space_lbl)
        self.space_lbl.setText(
            self.m.t(
                'shell.driveNote',
                lib.format_bytes(needed),
                lib.format_bytes(free),
                fs_name,
                self.m.t('ios.ui.gameData'),
            )
        )
        self.confirm_btn.setEnabled(True)
