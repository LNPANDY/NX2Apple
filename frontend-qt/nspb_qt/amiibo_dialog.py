"""Amiibo library manager dialog mirroring the Mac Swift Amiibo sheet (Dark Glass)."""
from __future__ import annotations

from pathlib import Path
import threading
from typing import TYPE_CHECKING

from PySide6.QtCore import Qt, Signal
from PySide6.QtWidgets import (
    QCheckBox,
    QDialog,
    QFileDialog,
    QHBoxLayout,
    QLabel,
    QLineEdit,
    QPushButton,
    QScrollArea,
    QVBoxLayout,
    QWidget,
)

from . import amiibo as amiibo_mod
from . import library as lib
from . import platform_util as pu
from . import style
from .widgets import CardGroup, LauncherSegmented, install_keyboard_focus_filter

if TYPE_CHECKING:
    from .model import Model

_FILTER_COMPATIBLE = 'compatible'
_FILTER_ALL = 'all'
_FILTER_LOCAL = 'local'
_MAX_RENDERED_ROWS = 150


class AmiiboDialog(QDialog):
    """Per-game Amiibo catalog browser, NTAG215 generator, local `.bin` manager, and iPhone pusher."""

    _catalogLoaded = Signal(int, object, str)  # (generation, AmiiboCatalog | None, error_text)
    _pushDone = Signal(int, object)  # (generation, AmiiboSyncResult)

    def __init__(
        self,
        model: 'Model',
        game: lib.LibraryGame,
        parent: QWidget | None = None,
        *,
        amiibo_dir: Path | str | None = None,
        cache_dir: Path | str | None = None,
        auto_load: bool = True,
    ) -> None:
        super().__init__(parent)
        self.m = model
        self.game = game
        self._closed = False
        self._load_gen = 0
        self._push_gen = 0
        self._loading = False
        self._pushing = False

        self._title_id = amiibo_mod.normalize_title_id(game.title_id)
        if amiibo_dir is not None:
            self.folder = Path(amiibo_dir)
        elif self._title_id:
            self.folder = amiibo_mod.game_amiibo_dir(self._title_id)
        else:
            self.folder = lib.default_state_dir() / 'games' / 'unknown' / 'amiibo'
        self._cache_dir = Path(cache_dir) if cache_dir is not None else None

        self._catalog: amiibo_mod.AmiiboCatalog | None = None
        self._compatible_entries: list[amiibo_mod.AmiiboEntry] = []
        self._all_entries: list[amiibo_mod.AmiiboEntry] = []
        self._entry_by_id: dict[str, amiibo_mod.AmiiboEntry] = {}
        self._local_files: list[amiibo_mod.LocalAmiiboFile] = []
        self._local_by_id: dict[str, amiibo_mod.LocalAmiiboFile] = {}
        self._selected_ids: set[str] = set()
        self._filter_mode = _FILTER_COMPATIBLE
        self._search_text = ''

        self.setWindowTitle(f"{self.m.t('amiibo.title')} · {game.name}")
        self.setMinimumSize(720, 620)
        style.ensure_app_theme()
        self.setStyleSheet(style.STYLESHEET)

        self._catalogLoaded.connect(self._on_catalog_loaded)
        self._pushDone.connect(self._on_push_done)

        lay = QVBoxLayout(self)
        lay.setContentsMargins(24, 22, 24, 20)
        lay.setSpacing(12)

        # Header row
        head = QHBoxLayout()
        head_col = QVBoxLayout()
        head_col.setSpacing(2)
        title_lbl = QLabel(f"{self.m.t('amiibo.title')} · {game.name}")
        title_lbl.setStyleSheet('font-size: 20px; font-weight: 800;')
        head_col.addWidget(title_lbl)

        sub_lbl = QLabel(self.m.t('amiibo.subtitle'))
        sub_lbl.setObjectName('muted')
        sub_lbl.setWordWrap(True)
        head_col.addWidget(sub_lbl)
        head.addLayout(head_col, 1)

        self.refresh_btn = QPushButton(self.m.t('amiibo.refresh'))
        self.refresh_btn.clicked.connect(lambda _=False: self.load_catalog_async(force_refresh=True))
        head.addWidget(self.refresh_btn)

        self.import_btn = QPushButton(self.m.t('amiibo.importBin'))
        self.import_btn.clicked.connect(self._import_bins)
        head.addWidget(self.import_btn)

        self.open_folder_btn = QPushButton(self.m.t('amiibo.openFolder'))
        self.open_folder_btn.clicked.connect(self._open_folder)
        head.addWidget(self.open_folder_btn)
        lay.addLayout(head)

        # Summary & filter bar card
        ctrl_card = CardGroup()
        stats_row = QWidget()
        srl = QHBoxLayout(stats_row)
        srl.setContentsMargins(16, 10, 16, 10)
        srl.setSpacing(12)

        self.compat_count_lbl = QLabel(self.m.t('amiibo.compatibleCount', 0))
        self.compat_count_lbl.setObjectName('rowTitle')
        srl.addWidget(self.compat_count_lbl)

        self.local_count_lbl = QLabel(self.m.t('amiibo.localCount', 0))
        self.local_count_lbl.setStyleSheet(f'color: {style.GREEN}; font-weight: 700;')
        srl.addWidget(self.local_count_lbl)
        srl.addStretch(1)

        self.filter_seg = LauncherSegmented(
            [
                (_FILTER_COMPATIBLE, self.m.t('amiibo.filterCompatible')),
                (_FILTER_ALL, self.m.t('amiibo.filterAll')),
                (_FILTER_LOCAL, self.m.t('amiibo.filterLocal')),
            ],
            selected=_FILTER_COMPATIBLE,
        )
        self.filter_seg.changed.connect(self._on_filter_changed)
        srl.addWidget(self.filter_seg)
        ctrl_card.add_row(stats_row)
        ctrl_card.add_divider()

        search_row = QWidget()
        qrl = QHBoxLayout(search_row)
        qrl.setContentsMargins(16, 10, 16, 10)
        qrl.setSpacing(10)
        self.search_edit = QLineEdit()
        self.search_edit.setObjectName('searchField')
        self.search_edit.setClearButtonEnabled(True)
        self.search_edit.setPlaceholderText(self.m.t('amiibo.searchPlaceholder'))
        self.search_edit.textChanged.connect(self._on_search_changed)
        qrl.addWidget(self.search_edit, 1)

        self.select_all_btn = QPushButton(self.m.t('amiibo.selectAllCompatible'))
        self.select_all_btn.clicked.connect(self._select_all_compatible)
        qrl.addWidget(self.select_all_btn)
        ctrl_card.add_row(search_row)
        lay.addWidget(ctrl_card)

        # Inline status feedback line
        self.status_lbl = QLabel('')
        self.status_lbl.setObjectName('muted')
        self.status_lbl.setWordWrap(True)
        lay.addWidget(self.status_lbl)

        # Scrollable list area
        self.scroll = QScrollArea()
        self.scroll.setWidgetResizable(True)
        self.list_host = QWidget()
        self.list_layout = QVBoxLayout(self.list_host)
        self.list_layout.setContentsMargins(0, 0, 0, 0)
        self.list_layout.setSpacing(8)
        self.scroll.setWidget(self.list_host)
        lay.addWidget(self.scroll, 1)

        # Footer action bar
        foot = QHBoxLayout()
        foot.setSpacing(10)

        self.generate_btn = QPushButton(self.m.t('amiibo.generateSelected'))
        self.generate_btn.setObjectName('primary')
        self.generate_btn.clicked.connect(self._generate_selected)
        foot.addWidget(self.generate_btn)

        self.push_btn = QPushButton(self.m.t('amiibo.pushToPhone'))
        self.push_btn.clicked.connect(self._push_to_phone)
        foot.addWidget(self.push_btn)

        foot.addStretch(1)

        done_btn = QPushButton(self.m.t('amiibo.done'))
        done_btn.setObjectName('creamPill')
        done_btn.clicked.connect(self.accept)
        foot.addWidget(done_btn)
        lay.addLayout(foot)

        self._reload_local()
        self._render_list()
        install_keyboard_focus_filter(self)

        if auto_load:
            self.load_catalog_async(force_refresh=False)

    # ------------------------------------------------------------------
    # Lifecycle guards (prevent callbacks after window closes)
    # ------------------------------------------------------------------

    def done(self, r: int) -> None:  # type: ignore[override]
        self._closed = True
        self._load_gen += 1
        self._push_gen += 1
        super().done(r)

    def closeEvent(self, event) -> None:  # type: ignore[override]
        self._closed = True
        self._load_gen += 1
        self._push_gen += 1
        super().closeEvent(event)

    # ------------------------------------------------------------------
    # Catalog loading (background thread)
    # ------------------------------------------------------------------

    def load_catalog_async(self, *, force_refresh: bool = False) -> None:
        if self._closed:
            return
        self._load_gen += 1
        gen = self._load_gen
        self._loading = True
        self.refresh_btn.setEnabled(False)
        self.status_lbl.setStyleSheet('')
        self.status_lbl.setText(self.m.t('amiibo.loading'))
        cache_dir = self._cache_dir

        def worker() -> None:
            cat: amiibo_mod.AmiiboCatalog | None = None
            err = ''
            try:
                cat = amiibo_mod.load_catalog(cache_dir=cache_dir, force_refresh=force_refresh)
            except Exception as exc:  # noqa: BLE001
                err = str(exc)
            if self._closed:
                return
            try:
                self._catalogLoaded.emit(gen, cat, err)
            except RuntimeError:
                pass

        threading.Thread(target=worker, daemon=True, name='amiibo-catalog-load').start()

    def _on_catalog_loaded(self, gen: int, catalog_obj: object, err: str) -> None:
        if self._closed or gen != self._load_gen:
            return
        self._loading = False
        self.refresh_btn.setEnabled(True)
        if not isinstance(catalog_obj, amiibo_mod.AmiiboCatalog):
            self.status_lbl.setStyleSheet(f'color: {style.DANGER};')
            self.status_lbl.setText(self.m.t('amiibo.loadFailed', err or 'Unknown error'))
            self._render_list()
            return

        self._catalog = catalog_obj
        self._compatible_entries = catalog_obj.compatible_for(self._title_id) if self._title_id else []
        self._all_entries = catalog_obj.all_entries_for(self._title_id)
        self._entry_by_id = {e.id_hex: e for e in self._all_entries}
        self.status_lbl.setStyleSheet('')
        self.status_lbl.setText('')
        self._update_counters()
        self._render_list()

    # ------------------------------------------------------------------
    # Local `.bin` inventory & filtering
    # ------------------------------------------------------------------

    def _reload_local(self) -> None:
        self._local_files = amiibo_mod.list_local_amiibo(self.folder)
        self._local_by_id = {f.id_hex: f for f in self._local_files}
        self._update_counters()

    def _update_counters(self) -> None:
        self.compat_count_lbl.setText(self.m.t('amiibo.compatibleCount', len(self._compatible_entries)))
        self.local_count_lbl.setText(self.m.t('amiibo.localCount', len(self._local_files)))
        sel_count = len(self._selected_ids)
        base_gen_label = self.m.t('amiibo.generateSelected')
        self.generate_btn.setText(f'{base_gen_label} ({sel_count})' if sel_count > 0 else base_gen_label)
        self.generate_btn.setEnabled(sel_count > 0 and not self._pushing)
        self.select_all_btn.setEnabled(bool(self._compatible_entries) and not self._loading)
        self.push_btn.setEnabled(bool(self._local_files) and bool(self._title_id) and not self._pushing)

    def _on_filter_changed(self, key: str) -> None:
        self._filter_mode = key
        self._render_list()

    def _on_search_changed(self, text: str) -> None:
        self._search_text = (text or '').strip().lower()
        self._render_list()

    def _matches_search(self, entry: amiibo_mod.AmiiboEntry) -> bool:
        q = self._search_text
        if not q:
            return True
        hay = ' '.join((
            entry.name,
            entry.character,
            entry.amiibo_series,
            entry.game_series,
            entry.amiibo_type,
            entry.usage,
            entry.id_hex,
        )).lower()
        return q in hay

    def _clear_list(self) -> None:
        while self.list_layout.count():
            it = self.list_layout.takeAt(0)
            w = it.widget()
            if w is not None:
                w.deleteLater()

    def _render_list(self) -> None:
        self._clear_list()
        if self._filter_mode == _FILTER_LOCAL:
            self._render_local_rows()
        else:
            self._render_catalog_rows()
        self.list_layout.addStretch(1)
        self._update_counters()

    def _render_empty_card(self, message: str) -> None:
        card = CardGroup()
        row = QWidget()
        rl = QHBoxLayout(row)
        rl.setContentsMargins(18, 20, 18, 20)
        lbl = QLabel(message)
        lbl.setObjectName('muted')
        lbl.setWordWrap(True)
        rl.addWidget(lbl)
        card.add_row(row)
        self.list_layout.addWidget(card)

    def _render_catalog_rows(self) -> None:
        source = self._compatible_entries if self._filter_mode == _FILTER_COMPATIBLE else self._all_entries
        if not source:
            if self._loading:
                self._render_empty_card(self.m.t('amiibo.loading'))
            else:
                self._render_empty_card(self.m.t('amiibo.emptyCompatible'))
            return

        matched = [e for e in source if self._matches_search(e)]
        if not matched:
            self._render_empty_card(self.m.t('amiibo.emptyCompatible'))
            return

        card = CardGroup()
        for idx, entry in enumerate(matched[:_MAX_RENDERED_ROWS]):
            if idx > 0:
                card.add_divider()
            row = QWidget()
            rl = QHBoxLayout(row)
            rl.setContentsMargins(14, 10, 14, 10)
            rl.setSpacing(12)

            cb = QCheckBox()
            cb.setChecked(entry.id_hex in self._selected_ids)
            cb.toggled.connect(lambda checked, aid=entry.id_hex: self._on_entry_toggled(aid, checked))
            rl.addWidget(cb)

            col = QVBoxLayout()
            col.setSpacing(2)
            top = QHBoxLayout()
            top.setSpacing(8)
            name_lbl = QLabel(entry.name)
            name_lbl.setObjectName('rowTitle')
            top.addWidget(name_lbl)

            meta_parts = [p for p in (entry.amiibo_series or entry.game_series, entry.amiibo_type) if p]
            if meta_parts:
                meta_lbl = QLabel(' · '.join(meta_parts))
                meta_lbl.setObjectName('muted')
                top.addWidget(meta_lbl)
            top.addStretch(1)
            col.addLayout(top)

            if entry.usage:
                usage_lbl = QLabel(f"{self.m.t('amiibo.usage')}: {entry.usage}")
                usage_lbl.setObjectName('muted')
                usage_lbl.setWordWrap(True)
                col.addWidget(usage_lbl)

            rl.addLayout(col, 1)

            if entry.id_hex in self._local_by_id:
                badge = QLabel(self.m.t('amiibo.readyBadge'))
                badge.setStyleSheet(
                    f'color: {style.GREEN}; font-weight: 700; font-size: 9pt; '
                    f'padding: 2px 8px; border: 1px solid {style.GREEN}; border-radius: {style.RADIUS_CHIP}px;'
                )
                rl.addWidget(badge)

            card.add_row(row)

        self.list_layout.addWidget(card)

    def _render_local_rows(self) -> None:
        q = self._search_text
        items = [
            f for f in self._local_files
            if not q or q in f.filename.lower() or q in f.id_hex.lower()
            or (f.id_hex in self._entry_by_id and self._matches_search(self._entry_by_id[f.id_hex]))
        ]
        if not items:
            self._render_empty_card(self.m.t('amiibo.emptyLocal'))
            return

        card = CardGroup()
        for idx, item in enumerate(items):
            if idx > 0:
                card.add_divider()
            row = QWidget()
            rl = QHBoxLayout(row)
            rl.setContentsMargins(16, 10, 16, 10)
            rl.setSpacing(12)

            col = QVBoxLayout()
            col.setSpacing(2)
            cat_entry = self._entry_by_id.get(item.id_hex)
            display_name = cat_entry.name if cat_entry is not None else item.filename
            name_lbl = QLabel(display_name)
            name_lbl.setObjectName('rowTitle')
            col.addWidget(name_lbl)

            detail_lbl = QLabel(f'{item.filename} · {item.size} B · {item.id_hex}')
            detail_lbl.setObjectName('mono')
            col.addWidget(detail_lbl)

            if cat_entry is not None and cat_entry.usage:
                usage_lbl = QLabel(f"{self.m.t('amiibo.usage')}: {cat_entry.usage}")
                usage_lbl.setObjectName('muted')
                usage_lbl.setWordWrap(True)
                col.addWidget(usage_lbl)

            rl.addLayout(col, 1)

            badge = QLabel(self.m.t('amiibo.readyBadge'))
            badge.setStyleSheet(
                f'color: {style.GREEN}; font-weight: 700; font-size: 9pt; '
                f'padding: 2px 8px; border: 1px solid {style.GREEN}; border-radius: {style.RADIUS_CHIP}px;'
            )
            rl.addWidget(badge)

            rm_btn = QPushButton(self.m.t('amiibo.remove'))
            rm_btn.clicked.connect(lambda _=False, fname=item.filename: self._remove_local_file(fname))
            rl.addWidget(rm_btn)

            card.add_row(row)

        self.list_layout.addWidget(card)

    # ------------------------------------------------------------------
    # Actions
    # ------------------------------------------------------------------

    def _on_entry_toggled(self, id_hex: str, checked: bool) -> None:
        if checked:
            self._selected_ids.add(id_hex)
        else:
            self._selected_ids.discard(id_hex)
        self._update_counters()

    def _select_all_compatible(self) -> None:
        if not self._compatible_entries or self._pushing:
            return
        try:
            written = amiibo_mod.generate_amiibo_to_dir(self._compatible_entries, self.folder)
        except Exception as exc:  # noqa: BLE001
            self.status_lbl.setStyleSheet(f'color: {style.DANGER};')
            self.status_lbl.setText(self.m.t('amiibo.loadFailed', str(exc)))
            return
        self._selected_ids.clear()
        self._reload_local()
        self._render_list()
        self.status_lbl.setStyleSheet(f'color: {style.GREEN};')
        self.status_lbl.setText(self.m.t('amiibo.generatedDone', len(written)))

    def _generate_selected(self) -> None:
        if not self._selected_ids:
            return
        targets = [self._entry_by_id[aid] for aid in sorted(self._selected_ids) if aid in self._entry_by_id]
        if not targets:
            return
        try:
            written = amiibo_mod.generate_amiibo_to_dir(targets, self.folder)
        except Exception as exc:  # noqa: BLE001
            self.status_lbl.setStyleSheet(f'color: {style.DANGER};')
            self.status_lbl.setText(self.m.t('amiibo.loadFailed', str(exc)))
            return
        self._selected_ids.clear()
        self._reload_local()
        self._render_list()
        self.status_lbl.setStyleSheet(f'color: {style.GREEN};')
        self.status_lbl.setText(self.m.t('amiibo.generatedDone', len(written)))

    def _import_bins(self) -> None:
        paths, _ = QFileDialog.getOpenFileNames(
            self,
            self.m.t('amiibo.importBin'),
            '',
            'Amiibo (*.bin)',
        )
        if not paths:
            return
        imported, errors = amiibo_mod.import_amiibo_bins(paths, self.folder)
        self._reload_local()
        self._render_list()
        if imported:
            self.status_lbl.setStyleSheet(f'color: {style.GREEN};')
            self.status_lbl.setText(self.m.t('amiibo.importedDone', len(imported)))
        elif errors:
            self.status_lbl.setStyleSheet(f'color: {style.DANGER};')
            self.status_lbl.setText(self.m.t('amiibo.loadFailed', errors[0][1]))

    def _remove_local_file(self, filename: str) -> None:
        try:
            amiibo_mod.remove_local_amiibo(self.folder, filename)
        except ValueError:
            return
        self._reload_local()
        self._render_list()

    def _open_folder(self) -> None:
        self.folder.mkdir(parents=True, exist_ok=True)
        pu.open_folder(str(self.folder))

    def _push_to_phone(self) -> None:
        if self._closed or self._pushing or not self._title_id:
            return
        self._push_gen += 1
        gen = self._push_gen
        self._pushing = True
        self.push_btn.setEnabled(False)
        self.generate_btn.setEnabled(False)
        self.status_lbl.setStyleSheet('')
        self.status_lbl.setText(self.m.t('amiibo.pushing'))
        tid = self._title_id
        folder = self.folder
        prefer_shared = getattr(self.m, 'ipa_kind', 'shared') != 'oneGame'
        extra_bundle_ids: list[str] = []
        custom_bid = str(getattr(self.m, 'export_bundle_id', '') or '').strip()
        if custom_bid:
            extra_bundle_ids.append(custom_bid)
        shell_cache = str(getattr(self.m, 'shell_cache_path', '') or '').strip()
        if shell_cache:
            try:
                from .win import shell_export as se

                slib = se.ShellLibrary.load(shell_cache)
                for cand in (slib.export_bundle_id, slib.bundle_id):
                    c = str(cand or '').strip()
                    if c and c not in extra_bundle_ids:
                        extra_bundle_ids.append(c)
            except Exception:
                pass

        def worker() -> None:
            try:
                res = amiibo_mod.sync_amiibo_to_device(
                    tid,
                    folder,
                    prefer_shared=prefer_shared,
                    extra_shell_bundle_ids=extra_bundle_ids,
                )
            except Exception as exc:  # noqa: BLE001
                res = amiibo_mod.AmiiboSyncResult(ok=False, error=str(exc))
            if self._closed:
                return
            try:
                self._pushDone.emit(gen, res)
            except RuntimeError:
                pass

        threading.Thread(target=worker, daemon=True, name='amiibo-phone-push').start()

    def _on_push_done(self, gen: int, res_obj: object) -> None:
        if self._closed or gen != self._push_gen:
            return
        self._pushing = False
        self._update_counters()
        if not isinstance(res_obj, amiibo_mod.AmiiboSyncResult):
            self.status_lbl.setStyleSheet(f'color: {style.DANGER};')
            self.status_lbl.setText(self.m.t('amiibo.pushFailed', 'Unknown error'))
            return
        if res_obj.ok:
            self.status_lbl.setStyleSheet(f'color: {style.GREEN};')
            self.status_lbl.setText(self.m.t('amiibo.pushedDone', res_obj.pushed_count))
        elif res_obj.no_device:
            self.status_lbl.setStyleSheet(f'color: {style.AMBER};')
            self.status_lbl.setText(self.m.t('amiibo.pushNoDevice'))
        else:
            self.status_lbl.setStyleSheet(f'color: {style.DANGER};')
            self.status_lbl.setText(self.m.t('amiibo.pushFailed', res_obj.error or 'Unknown error'))
