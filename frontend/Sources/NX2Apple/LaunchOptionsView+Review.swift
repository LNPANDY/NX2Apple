import AppKit
import SwiftUI
import NXCore
import NXLauncher
import NXModel

extension LaunchOptionsView {
    func refreshChoices() {
        guard let game, game.isReady else { return }
        initial = LaunchSelection(game: game, rows: settings ?? [], personal: .load(library.defaults))
    }

    func apply(close: Bool) {
        guard !saving, !preparing else { return }
        if draft.pending {
            guard let initial, let game, game.isReady,
                  draft.apply(to: library, initial: initial, rows: settings ?? []) else {
                message = "launch.review.saveFailed"
                return
            }
            draft = LaunchDraft()
            refreshChoices()
        }
        if close { dismiss() } else { showReview() }
    }

    private func snapshot() -> LaunchReview? {
        guard let game else { return nil }
        let rows = settings ?? []
        let selection = LaunchSelection(game: game, rows: rows, personal: .load(library.defaults))
        return LaunchReview(selection: draft.applying(to: selection, rows: rows), rows: rows, library: library,
                            controls: globalControls, sticks: sticks, loc: loc, saves: saveSettings,
                            player: players.active.effectiveSlot, recording: draft.recording)
    }

    func showReview() {
        guard !saving, !preparing else { return }
        input.stop()
        message = nil
        outcome = nil
        copied = false
        recorded = nil
        review = snapshot()
        focus.focused = "review.primary"
    }

    private func edit() {
        guard !preparing else { return }
        input.stop()
        review = nil
        outcome = nil
        message = nil
        if !draft.pending { refreshChoices() }
        focus.focused = "opt.review"
    }

    @ViewBuilder func graphicsPresets(_ rows: [LaunchSetting]) -> some View {
        let presets = LaunchDraft.Preset.allCases.filter { $0.supported(rows) }
        VStack(alignment: .leading, spacing: DS.Space.s) {
            if !presets.isEmpty {
                HStack {
                    heading(loc.t("launch.review.presets"))
                    Spacer()
                    ForEach(presets, id: \.rawValue) { preset in
                        Button(loc.t(preset == .handheld ? "launch.review.handheld" : "launch.review.docked")) { stage(preset, rows) }
                            .buttonStyle(DSSecondaryButtonStyle())
                            .padTarget("preset." + preset.rawValue, scope: "launch") { stage(preset, rows) }
                    }
                }
                detail(loc.t("launch.review.quality"))
            }
            detail(loc.t("launch.review.window"))
        }
    }

    private func stage(_ preset: LaunchDraft.Preset, _ rows: [LaunchSetting]) {
        guard let initial else { return }
        draft.stage(preset, rows: rows, from: initial)
        showReview()
    }

    func reviewPage(_ plan: LaunchReview, game: LibraryGame) -> some View {
        let rows = settings ?? []
        let ready = outcome?.settled == true
        return DSScrollingSheet(width: LauncherSheet.width, height: maxHeight,
                                title: loc.t(ready ? "launch.review.ready" : "launch.review.title"),
                                message: game.displayName(loc.lang), scrollTarget: focus.focused) {
            if let message { Text(loc.t(message)).foregroundStyle(DS.Color.statusWarning) }
            if draft.pending { changes(rows) }
            preparation(plan)
            effectiveRows(rows, plan)
        } leading: {
            Button(loc.t(copied ? "launch.review.copied" : "launch.review.copy")) { copy(plan) }
                .buttonStyle(DSSecondaryButtonStyle())
                .padTarget("review.copy", scope: "launch") { copy(plan) }
        } buttons: {
            Button(loc.t("launch.review.edit")) { edit() }
                .buttonStyle(DSSecondaryButtonStyle()).keyboardShortcut(.cancelAction).disabled(preparing)
                .padTarget("launch.cancel", scope: "launch") { edit() }
            if draft.pending {
                DSSheetPrimaryButton(loc.t("launch.review.apply")) { apply(close: false) }
                    .padTarget("review.primary", scope: "launch") { apply(close: false) }
            } else if ready {
                DSSheetPrimaryButton(loc.t("launch.review.continue"), takesReturn: false) { input.click() }
                    .padTarget("review.continue", scope: "launch") { input.click() }
            } else if plan.prewarm != nil && playPrepared != nil {
                DSSheetPrimaryButton(loc.t("launch.review.prepare")) { prepare(plan) }
                    .disabled(preparing)
                    .padTarget("review.primary", scope: "launch", enabled: !preparing) { prepare(plan) }
            }
        }
        .task(id: plan.prewarm) {
            let counts = await Task.detached(priority: .utility) { plan.prewarm?.recorded() }.value
            if !Task.isCancelled { recorded = counts }
        }
    }

    private func detail(_ text: String) -> some View {
        Text(text).font(DS.Font.callout).foregroundStyle(DS.Color.textSecondary).fixedSize(horizontal: false, vertical: true)
    }

    private func display(_ value: String, _ row: LaunchSetting) -> String {
        if row.env == "DM_FULLSCREEN" {
            return loc.t(value == "0" || value.isEmpty ? "launch.display.window" : "launch.display.fullscreen")
        }
        if let pair = row.options?.first(where: { $0.first == value }), pair.count > 1 { return pair[1] }
        if row.kind == "toggle", row.accepts(value) { return loc.t(value == row.onValue ? "launch.review.on" : "launch.review.off") }
        if let n = Double(value), n.isFinite {
            return row.env == "DM_RENDER_SCALE" ? n.formatted(.percent) : n.formatted()
        }
        return loc.t("launch.review.custom")
    }

    @ViewBuilder private func changes(_ rows: [LaunchSetting]) -> some View {
        if let initial {
            VStack(alignment: .leading, spacing: DS.Space.s) {
                heading(loc.t("launch.review.changes"))
                ForEach(rows) { row in
                    if let next = draft.edits[row.env] {
                        HStack {
                            Text(row.label)
                            Spacer()
                            Text(display(initial.value(row), row) + " → " + display(next, row)).font(DS.Font.bodyStrong)
                        }
                    }
                }
                if let mods = draft.mods {
                    ForEach(Array(Set(mods).symmetricDifference(initial.game.mods)).sorted(), id: \.self) { name in
                        Text(name + " → " + loc.t(mods.contains(name) ? "launch.review.on" : "launch.review.off"))
                    }
                }
                if let recording = draft.recording {
                    Text(loc.t("launch.frameTimesRecord") + " → " + loc.t(recording ? "launch.review.on" : "launch.review.off"))
                }
                if draft.useForNew { Text(loc.t("launch.useForNewHelp")) }
                detail(loc.t("launch.review.recheck"))
            }
        }
    }

    private func preparation(_ plan: LaunchReview) -> some View {
        card {
            VStack(alignment: .leading, spacing: DS.Space.s) {
                if showProgress {
                    HStack { ProgressView().controlSize(.small); Text(loc.t("launch.review.checking")) }
                } else if let outcome {
                    Text(loc.t(outcome.settled ? "launch.review.press" : "launch.review.incomplete")).font(DS.Font.headline)
                    Text(outcome.detail(loc.t))
                } else {
                    Text(loc.t("launch.review.preparation")).font(DS.Font.headline)
                    detail(loc.t(plan.prewarm == nil ? "launch.review.unsupported" : "launch.review.download"))
                }
                detail(plan.identity(loc.t))
                if plan.prewarm != nil {
                    detail(plan.coverage(recorded, t: loc.t))
                    detail(loc.t("launch.review.limit"))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(DS.Space.m)
        }
    }

    @ViewBuilder private func effectiveRows(_ rows: [LaunchSetting], _ plan: LaunchReview) -> some View {
        let env = plan.resolution.environment
        let values = plan.resolution.values
        let displayID = env["DM_SCREEN"].flatMap(UInt32.init)
        let screen = NSScreen.screens.first { GameStart.displayID(of: $0) == displayID }
        VStack(alignment: .leading, spacing: DS.Space.s) {
            heading(loc.t("launch.review.columns"))
            if let screen {
                let saved = library.defaults.string(forKey: GameDisplay.defaultsKey) ?? ""
                let pinned = !saved.isEmpty && GameDisplay.uuid(of: screen) == saved
                detail(String(format: loc.t("launch.review.display"), pinned ? screen.localizedName : loc.t("settings.display.launcher")))
            }
            if let scale = rows.first(where: { $0.env == "DM_RENDER_SCALE" }),
               let raw = values[scale.env]?.effective, scale.accepts(raw), let n = Double(raw),
               let size = scale.pixels(scale: n, docked: values["DM_OPMODE"]?.effective != "0") {
                detail(String(format: loc.t("launch.review.pixels"), size))
            }
            if rows.isEmpty { detail(loc.t("launch.none")) }
            card {
                ForEach(rows) { row in
                    if let value = values[row.env], row.isShown(in: rows, value: { values[$0.env]?.effective ?? $0.def }) {
                        HStack {
                            Text(row.label)
                            Spacer()
                            Text(display(value.selected, row) + " → " + display(value.effective, row))
                                .font(DS.Font.bodyStrong)
                            detail(loc.t(value.source.key)).frame(width: 144, alignment: .trailing)
                        }
                        .padding(.horizontal, DS.Space.m).padding(.vertical, DS.Space.s)
                        .accessibilityElement(children: .combine)
                        if row.id != rows.last?.id { divider }
                    }
                }
            }
        }
    }

    private func copy(_ plan: LaunchReview) {
        let text = plan.report(recorded: recorded, outcome: outcome, t: loc.t)
        NSPasteboard.general.clearContents()
        copied = NSPasteboard.general.setString(text, forType: .string)
    }

    private func validate(_ plan: LaunchReview) -> Bool {
        guard !saving, !m.running, !SaveTransfer.runningOnMac(titleID: plan.titleID) else {
            message = "launch.review.busy"
            return false
        }
        guard plan.matches(snapshot()) else {
            showReview()
            message = "launch.review.changed"
            return false
        }
        return true
    }

    private func prepare(_ plan: LaunchReview) {
        guard !preparing, !draft.pending, let list = plan.prewarm, validate(plan) else { return }
        let id = UUID()
        preparationID = id
        outcome = nil
        message = nil
        copied = false
        input.start(pad: gamepad, primaryFocused: { focus.focused == "review.continue" }) { continueLaunch(plan) }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 300_000_000)
            if preparationID == id { showProgress = true }
        }
        Task { @MainActor in
            let result = await Task.detached(priority: .userInitiated) { list.update() }.value
            guard preparationID == id else { return }
            preparationID = nil
            showProgress = false
            guard validate(plan) else { input.stop(); return }
            outcome = result
            if result.settled { focus.focused = "review.continue"; input.ready() }
            else { input.stop() }
        }
    }

    private func continueLaunch(_ plan: LaunchReview) {
        guard let game, outcome?.settled == true, !draft.pending, validate(plan), let playPrepared else {
            outcome = nil
            return
        }
        dismiss()
        DispatchQueue.main.async { playPrepared(game, plan) }
    }
}
