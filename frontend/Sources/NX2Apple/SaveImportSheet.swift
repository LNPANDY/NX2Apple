import SwiftUI
import NXCore
import NXModel
import NXLauncher

/// Preview and confirmation sheet for a save import: shows optional backup snapshot picker, source summary,
/// format tag, target folder, file list preview, Title ID mismatch guard with override, and replace/merge strategy.
struct SaveImportSheet: View {
    let gameName: String
    let plan: SaveImportPlan
    let target: String
    let cancel: () -> Void
    let confirm: (SaveImportPlan, SaveImportMode, Bool) -> Void

    @EnvironmentObject var loc: Localizer
    @EnvironmentObject private var pad: PadFocus
    @State private var activePlan: SaveImportPlan
    @State private var mode: SaveImportMode
    @State private var allowMismatch = false

    init(
        gameName: String,
        plan: SaveImportPlan,
        target: String,
        cancel: @escaping () -> Void,
        confirm: @escaping (SaveImportPlan, SaveImportMode, Bool) -> Void
    ) {
        self.gameName = gameName
        self.plan = plan
        self.target = target
        self.cancel = cancel
        self.confirm = confirm
        self._activePlan = State(initialValue: plan)
        self._mode = State(initialValue: plan.recommendedMode)
    }

    private static let maxPreviewRows = 6

    private var kindBadge: String {
        switch activePlan.kind {
        case .jksvZip(let tid), .jksvFolder(let tid):
            if let tid { return String(format: loc.t("savesloc.kind.jksvTid"), tid) }
            return loc.t("savesloc.kind.jksv")
        case .checkpointFolder(let tid):
            if let tid { return String(format: loc.t("savesloc.kind.checkpointTid"), tid) }
            return loc.t("savesloc.kind.checkpoint")
        case .zip:
            return loc.t("savesloc.kind.zip")
        case .slotFolder:
            return loc.t("savesloc.kind.slot")
        case .archiveFolders, .folder:
            return loc.t("savesloc.kind.folder")
        case .files(let slot):
            return slot != nil ? loc.t("savesloc.kind.slot") : loc.t("savesloc.kind.files")
        }
    }

    private var contentsSummary: String {
        let formattedSize = ByteCountFormatter.string(
            fromByteCount: Int64(min(activePlan.totalBytes, UInt64(Int64.max))),
            countStyle: .file
        )
        return String(format: loc.t("savesloc.importStats"), activePlan.fileCount, formattedSize)
    }

    private var noteText: String {
        if !activePlan.hasExistingTargetSave {
            return loc.t("savesloc.importFreshNote")
        }
        return mode == .merge ? loc.t("savesloc.importMergeNote") : loc.t("savesloc.importReplaceNote")
    }

    private func selectSnapshot(_ id: String) {
        let next = activePlan.selectingSnapshot(id)
        activePlan = next
        mode = next.recommendedMode
        allowMismatch = false
    }

    var body: some View {
        let hasMismatch = activePlan.titleIDMismatch != nil
        let destructive = (activePlan.hasExistingTargetSave && mode == .replace) || hasMismatch
        let canConfirm = !hasMismatch || allowMismatch
        DSSheet(width: 540, title: loc.t("savesloc.importTitle"), message: gameName) {
            DSSection("") {
                if activePlan.snapshots.count > 1 {
                    DSRow(loc.t("savesloc.snapshot")) {
                        LauncherDropdown(
                            options: activePlan.snapshots.map { ($0.id, $0.label) },
                            selection: activePlan.selectedSnapshotID ?? activePlan.snapshots[0].id,
                            label: loc.t("savesloc.snapshot"),
                            style: .button
                        ) { picked in
                            selectSnapshot(picked)
                        }
                        .padTarget("saveimport.snapshot", scope: "saveimport") {
                            let ids = activePlan.snapshots.map(\.id)
                            guard !ids.isEmpty else { return }
                            let current = activePlan.selectedSnapshotID ?? ids[0]
                            let nextIdx = ((ids.firstIndex(of: current) ?? 0) + 1) % ids.count
                            selectSnapshot(ids[nextIdx])
                        }
                    }
                    DSRowDivider()
                }
                DSRow(loc.t("savesloc.source"), detail: SaveLocationText.shown(activePlan.sourceSummary), help: activePlan.sourceSummary) {
                    DSTag(kindBadge)
                }
                DSRowDivider()
                DSRow(loc.t("savesloc.target"), detail: SaveLocationText.shown(target), help: target) {}
                DSRowDivider()
                VStack(alignment: .leading, spacing: DS.Space.xs) {
                    DSRow(loc.t("savesloc.contents"), detail: contentsSummary) {}
                    if !activePlan.entries.isEmpty {
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(activePlan.entries.prefix(Self.maxPreviewRows)) { entry in
                                Text(entry.displayPath)
                                    .font(DS.Font.mono)
                                    .foregroundStyle(DS.Color.textTertiary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            if activePlan.entries.count > Self.maxPreviewRows {
                                Text(String(format: loc.t("savesloc.moreFiles"), activePlan.entries.count - Self.maxPreviewRows))
                                    .font(DS.Font.footnote)
                                    .foregroundStyle(DS.Color.textTertiary)
                            }
                        }
                        .padding(.horizontal, DS.Space.m)
                        .padding(.bottom, DS.Space.s)
                    }
                }
            }
            if let mismatch = activePlan.titleIDMismatch {
                DSSection("") {
                    DSRow(
                        loc.t("savesloc.mismatchOverride"),
                        message: .warning(String(format: loc.t("savesloc.mismatchWarning"), mismatch.found, mismatch.expected))
                    ) {
                        Toggle(loc.t("savesloc.mismatchOverride"), isOn: $allowMismatch)
                            .labelsHidden()
                            .toggleStyle(LauncherSwitchStyle())
                            .padTarget("saveimport.override", scope: "saveimport") {
                                allowMismatch.toggle()
                            }
                    }
                }
            }
            if activePlan.hasExistingTargetSave {
                DSSection("") {
                    DSRow(loc.t("savesloc.modeTitle")) {
                        LauncherSegmented(
                            options: [
                                (SaveImportMode.replace.rawValue, loc.t("savesloc.mode.replace")),
                                (SaveImportMode.merge.rawValue, loc.t("savesloc.mode.merge")),
                            ],
                            selection: mode.rawValue,
                            size: 12.5,
                            semibold: true
                        ) { raw in
                            mode = SaveImportMode(rawValue: raw) ?? .replace
                        }
                        .fixedSize()
                        .padTarget("saveimport.mode", scope: "saveimport", activate: {
                            mode = (mode == .replace) ? .merge : .replace
                        })
                    }
                }
            }
            Text(noteText)
                .font(DS.Font.callout)
                .foregroundStyle(DS.Color.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        } buttons: {
            DSSheetConfirmButtons(
                cancelTitle: loc.t("saves.cancel"),
                confirmTitle: loc.t(activePlan.hasExistingTargetSave && mode == .merge ? "savesloc.mergeButton" : "savesloc.importButton"),
                role: destructive ? .destructive : .primary,
                confirmTakesReturn: false,
                enabled: canConfirm,
                scope: "saveimport",
                cancel: cancel,
                confirm: {
                    confirm(activePlan, activePlan.hasExistingTargetSave ? mode : .replace, allowMismatch)
                }
            )
        }
        .padScope("saveimport", pad)
    }
}
