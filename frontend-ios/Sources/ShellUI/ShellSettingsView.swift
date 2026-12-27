import SwiftUI

/// The rows of the shell settings, in the game settings' own model so the same controls draw them. The game ID tells
/// the library that a change belongs to the shell and not to a game.
enum ShellSettingsRows {
    static let gameID = "shell"
    static let hud = "shell.hud"
    static let showFPS = "shell.showFPS"
    static let audioMix = "shell.audioMix"
    static let touchSize = "shell.touchSize"
    static let touchStick = "shell.touchStick"
    static let targetPrefix = "shs.row."

    static func hudRow(_ store: ShellSettingsStore) -> SettingRow {
        SettingRow(id: hud, label: ShellStrings.text("Performance overlay"), note: ShellStrings.text("Used by games that have no choice of their own."),
                   kind: .toggle(on: "1", off: "0"), value: store.performanceHUD == true ? "1" : "0")
    }

    static func showFPSRow(_ store: ShellSettingsStore) -> SettingRow {
        SettingRow(id: showFPS, label: ShellStrings.text("Frame-rate counter"), note: ShellStrings.text("Used by games that have no choice of their own."),
                   kind: .toggle(on: "1", off: "0"), value: store.showFPS == true ? "1" : "0")
    }

    static func audioMixRow(_ store: ShellSettingsStore) -> SettingRow {
        SettingRow(id: audioMix, label: ShellStrings.text("Play with other audio"),
                   note: ShellStrings.text("Allow other apps to keep playing audio alongside games."),
                   kind: .toggle(on: "1", off: "0"), value: store.audioMix ? "1" : "0")
    }

    /// The shell-wide default size for touch controls. The preview above the row shows it.
    static func touchSizeRow(_ store: ShellSettingsStore) -> SettingRow {
        SettingRow(id: touchSize, label: ShellStrings.text("Size"),
                   kind: .choice([SettingOption("small", ShellStrings.text("Small")), SettingOption("medium", ShellStrings.text("Medium")),
                                  SettingOption("large", ShellStrings.text("Large"))]),
                   value: store.touchSize)
    }

    /// The shell-wide default for the left stick's place. The buttons on the right keep their base placement.
    static func touchStickRow(_ store: ShellSettingsStore) -> SettingRow {
        SettingRow(id: touchStick, label: ShellStrings.text("Left stick"),
                   kind: .choice([SettingOption("corner", ShellStrings.text("Corner")), SettingOption("higher", ShellStrings.text("Higher")),
                                  SettingOption("inward", ShellStrings.text("Inward"))]),
                   value: store.touchStick)
    }

    /// Under the preview and in the editor options: these are shell-wide defaults that game settings or configuration files can override.
    static var touchNote: String { ShellStrings.text("Games and configuration files can override these defaults.") }

    /// A change of one of the rows, from the row itself or from the list of choices.
    static func apply(_ id: String, value: String, to store: ShellSettingsStore) {
        switch id {
        case hud: store.storePerformanceHUD(value == "1")
        case showFPS: store.storeShowFPS(value == "1")
        case audioMix: store.storeAudioMix(value == "1")
        case touchSize: store.storeTouchSize(value)
        case touchStick: store.storeTouchStick(value)
        default: break
        }
    }
}

/// Native grouped settings for shell-wide defaults; per-game choices retain precedence.
struct ShellSettingsView: View {
    @Environment(\.shellNativeBars) private var nativeBars
    var store: ShellSettingsStore = .current
    var actions: ShellActions
    var players: [ShellPlayerProfile] = [ShellPlayerProfile(id: ShellPlayerProfile.defaultID, slot: 1, name: "")]
    var activePlayerSlot: Int = 1
    var sideloadCertificate: SideloadCertificateSummary? = nil
    var bundleIDMismatch: BundleIDMismatchWarning? = nil
    var switchDevices: [SwitchDeviceSummary] = []
    var nearbySwitches: [SwitchNearbySummary] = []
    var onOpenActivityLog: (() -> Void)? = nil
    var onOpenPlayers: (() -> Void)? = nil
    var onClose: () -> Void
    var onModalPresentedChange: ((Bool) -> Void)? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.shellFocus) private var focus
    /// Counts the changes in the defaults, so the rows read the store again.
    @State private var revision = 0
    @State private var pendingCertFileName: String?
    @State private var certPromptPresented = false
    @State private var certPassword = ""
    @State private var certPasswordVisible = false
    @State private var certPromptError: String?
    @State private var certImportError: String?
    @State private var certBusy = false
    @State private var confirmingClearData = false
    @State private var confirmingClearCloud = false
    @State private var confirmingRemoveCert = false
    @FocusState private var certPasswordFocused: Bool

    var body: some View {
        let _ = revision
        ScrollViewReader { proxy in
            Form {
                if !nativeBars {
                    Section {
                        LabeledContent(ShellStrings.text("Settings")) {
                            Button(ShellStrings.text("Close"), action: onClose)
                                .accessibilityIdentifier("shellSettings.close")
                                .shellTarget("shs.close", action: onClose)
                        }
                    }.id("shs.top")
                }

                if let onOpenPlayers {
                    Section {
                        Button(action: onOpenPlayers) {
                            LabeledContent {
                                HStack(spacing: 6) {
                                    Text(activePlayerName)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                    Image(systemName: "chevron.right")
                                        .font(.footnote.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                }
                            } label: {
                                Label(ShellStrings.text("Players"), systemImage: "person.2")
                                    .labelStyle(SettingsRowLabelStyle())
                            }
                        }
                        .accessibilityIdentifier("shellSettings.players")
                        .shellTarget("shs.players", action: onOpenPlayers)
                    } footer: {
                        Text(ShellStrings.text("Each player keeps separate saves and cloud sync. Games with an in-game user picker see all players together."))
                    }
                }

                if let onOpenActivityLog {
                    Section {
                        Button(action: onOpenActivityLog) {
                            LabeledContent {
                                Image(systemName: "chevron.right")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            } label: {
                                Label(ShellStrings.text("Activity log"), systemImage: "chart.bar.xaxis")
                                    .labelStyle(SettingsRowLabelStyle())
                            }
                        }
                        .accessibilityIdentifier("shellSettings.activityLog")
                        .shellTarget("shs.activityLog", action: onOpenActivityLog)
                    } footer: {
                        Text(ShellStrings.text("See play time, sessions and active days across your games."))
                    }
                }

                if let mismatch = bundleIDMismatch {
                    Section {
                        HStack(alignment: .top, spacing: 12) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(ShellPalette.attention)
                                .padding(.top, 2)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(ShellStrings.text("Signing App ID mismatch"))
                                    .shellText(14, .bold, relativeTo: .subheadline)
                                    .foregroundStyle(ShellPalette.attention)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .accessibilityIdentifier("shellSettings.bundleIDMismatch.title")
                                Text(ShellStrings.text("Signed for \(mismatch.profileAppID), but this app uses \(mismatch.bundleID). iOS will block folder pickers for Game data and Cloud saves until you re-export the IPA with a matching Bundle ID."))
                                    .shellText(13, .regular, relativeTo: .footnote)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .accessibilityIdentifier("shellSettings.bundleIDMismatch.body")
                            }
                        }
                        .padding(.vertical, 2)
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("shellSettings.bundleIDMismatch")
                    }
                }

                Section {
                    Button(action: actions.onPickShellData) {
                        LabeledContent {
                            Text(store.dataFolderName ?? ShellStrings.text("Choose folder…"))
                                .lineLimit(1).truncationMode(.middle)
                        } label: {
                            Label(ShellStrings.text("Game data"), systemImage: "folder")
                                .labelStyle(SettingsRowLabelStyle())
                        }
                    }
                    .accessibilityIdentifier("shellSettings.data")
                    .shellTarget("shs.data", action: actions.onPickShellData)
                    if store.dataFolderName != nil {
                        Button(ShellStrings.text("Remove"), role: .destructive) {
                            confirmingClearData = true
                        }
                        .accessibilityIdentifier("shellSettings.data.remove")
                        .shellTarget("shs.data.remove") { confirmingClearData = true }
                    }
                } footer: {
                    Text(ShellStrings.text("Games look for their data here. Keep one romfs.img per game in any folder inside. Each game is found by the image itself, so the folder names do not matter. Each game can also have a folder of its own."))
                }

                Section {
                    Button(action: actions.onPickShellCloud) {
                        LabeledContent {
                            Text(store.cloudSavesFolderName ?? ShellStrings.text("Choose folder…"))
                                .lineLimit(1).truncationMode(.middle)
                        } label: {
                            Label(ShellStrings.text(store.cloudSavesFolderName == nil ? "Enable Cloud saves" : "Cloud saves to"), systemImage: "icloud")
                                .labelStyle(SettingsRowLabelStyle())
                        }
                    }
                    .accessibilityIdentifier("shellSettings.cloud")
                    .shellTarget("shs.cloud", action: actions.onPickShellCloud)
                    if store.cloudSavesFolderName != nil {
                        Button(ShellStrings.text("Turn off"), role: .destructive) {
                            confirmingClearCloud = true
                        }
                        .accessibilityIdentifier("shellSettings.cloud.off")
                        .accessibilityLabel(ShellStrings.text("Turn off cloud saves"))
                        .shellTarget("shs.cloud.off") { confirmingClearCloud = true }
                    }
                } footer: {
                    Text(ShellStrings.text("Games without a folder of their own save here. Choose the same iCloud Drive folder you use on your computer."))
                }

                if actions.supportsSwitchSync || !switchDevices.isEmpty || !nearbySwitches.isEmpty {
                    Section {
                        NavigationLink {
                            ShellSwitchSettingsDetailView(
                                store: store,
                                devices: switchDevices,
                                nearbySwitches: nearbySwitches,
                                actions: actions
                            )
                        } label: {
                            LabeledContent {
                                Text(switchDevicesSummaryText)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            } label: {
                                Label(ShellStrings.text("Nintendo Switch"), systemImage: "gamecontroller")
                                    .labelStyle(SettingsRowLabelStyle())
                            }
                        }
                        .accessibilityIdentifier("shellSettings.switch")
                    }
                }

                TouchControlsSection(
                    store: store,
                    cardAccessibilityPrefix: "shellSettings.touchCard",
                    cardTargetPrefix: "shs.touchCard",
                    arrangeAccessibilityID: "shellSettings.arrange",
                    arrangeTargetID: "shs.arrange"
                )

                if actions.supportsSideloadCertificate || sideloadCertificate != nil {
                    sideloadCertificateSection
                }

                Section {
                    Toggle(isOn: Binding(get: { store.audioMix }, set: { on in
                        store.storeAudioMix(on)
                        revision += 1
                    })) {
                        Label(ShellStrings.text("Play with other audio"), systemImage: "speaker.wave.2")
                            .labelStyle(SettingsRowLabelStyle())
                    }
                    .toggleStyle(NativeCreamToggleStyle())
                    .accessibilityIdentifier("setting.shell.audioMix")
                    .shellTarget("shs.row.\(ShellSettingsRows.audioMix)") {
                        store.storeAudioMix(!store.audioMix)
                        revision += 1
                    }
                } header: {
                    Text(ShellStrings.text("Sound"))
                } footer: {
                    Text(ShellStrings.text("Allow other apps to keep playing audio alongside games."))
                }

                Section {
                    Toggle(isOn: Binding(get: { store.performanceHUD == true }, set: { store.storePerformanceHUD($0); revision += 1 })) {
                        Label(ShellStrings.text("Performance overlay"), systemImage: "speedometer")
                                .labelStyle(SettingsRowLabelStyle())
                    }
                    .toggleStyle(NativeCreamToggleStyle())
                    .accessibilityIdentifier("setting.shell.hud")
                    .shellTarget("shs.row.\(ShellSettingsRows.hud)") {
                        store.storePerformanceHUD(store.performanceHUD != true)
                        revision += 1
                    }
                    Toggle(isOn: Binding(get: { store.showFPS == true }, set: { store.storeShowFPS($0); revision += 1 })) {
                        Label(ShellStrings.text("Frame-rate counter"), systemImage: "number")
                            .labelStyle(SettingsRowLabelStyle())
                    }
                    .toggleStyle(NativeCreamToggleStyle())
                    .accessibilityIdentifier("setting.shell.showFPS")
                    .shellTarget("shs.row.\(ShellSettingsRows.showFPS)") {
                        store.storeShowFPS(store.showFPS != true)
                        revision += 1
                    }
                    Picker(selection: Binding(get: { store.menuButton }, set: { store.storeMenuButton($0); revision += 1 })) {
                        Text(ShellStrings.text("Dim")).tag("dim")
                        Text(ShellStrings.text("Fade")).tag("fade")
                        Text(ShellStrings.text("Off")).tag("off")
                    } label: {
                        Label(ShellStrings.text("Menu button"), systemImage: "ellipsis.circle")
                            .labelStyle(SettingsRowLabelStyle())
                    }
                    .accessibilityIdentifier("setting.shell.menuButton")

                    Toggle(isOn: Binding(get: { store.viewportCustom }, set: { store.storeViewportCustom($0); revision += 1 })) {
                        Label(ShellStrings.text("Custom viewport"), systemImage: "aspectratio")
                            .labelStyle(SettingsRowLabelStyle())
                    }
                    .toggleStyle(NativeCreamToggleStyle())
                    .accessibilityIdentifier("setting.shell.viewportCustom")
                    .shellTarget("shs.row.viewportCustom") {
                        store.storeViewportCustom(!store.viewportCustom)
                        revision += 1
                    }

                    if store.viewportCustom {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(ShellStrings.text("Picture size"))
                                Spacer()
                                Text("\(Int((store.viewportScale * 100).rounded()))%")
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                            Slider(
                                value: Binding(get: { store.viewportScale }, set: { store.storeViewportScale($0); revision += 1 }),
                                in: 0.60...1.00,
                                step: 0.05
                            )
                            .accessibilityIdentifier("setting.shell.viewportScale")
                        }
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(ShellStrings.text("Horizontal position"))
                                Spacer()
                                Text(String(format: "%+.2f", store.viewportX))
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                            Slider(
                                value: Binding(get: { store.viewportX }, set: { store.storeViewportX($0); revision += 1 }),
                                in: -1.00...1.00,
                                step: 0.25
                            )
                            .accessibilityIdentifier("setting.shell.viewportX")
                        }
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(ShellStrings.text("Vertical position"))
                                Spacer()
                                Text(String(format: "%+.2f", store.viewportY))
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                            Slider(
                                value: Binding(get: { store.viewportY }, set: { store.storeViewportY($0); revision += 1 }),
                                in: -1.00...1.00,
                                step: 0.25
                            )
                            .accessibilityIdentifier("setting.shell.viewportY")
                        }
                    }
                } header: {
                    Text(ShellStrings.text("Interface"))
                } footer: {
                    Text(ShellStrings.text("Used by games that have no choice of their own."))
                }
            }
            .formStyle(.grouped)
            .labelStyle(SettingsRowLabelStyle())
            .scrollContentBackground(.hidden)
            .background(ShellPalette.background)
            .onChange(of: focus.id) { _, id in
                guard let id, id.hasPrefix("shs.") else { return }
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                    proxy.scrollTo(id == "shs.close" ? "shs.top" : id, anchor: id == "shs.close" ? .top : .center)
                }
            }
        }
        .tint(ShellPalette.cream)
        .preferredColorScheme(.dark)
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in revision += 1 }
        .onChange(of: certPromptPresented || certImportError != nil || confirmingClearData || confirmingClearCloud || confirmingRemoveCert) { _, presented in
            onModalPresentedChange?(presented)
        }
        .onDisappear {
            onModalPresentedChange?(false)
        }
        .sheet(isPresented: $certPromptPresented, onDismiss: handleCertificateSheetDismiss) {
            certificatePasswordSheet
        }
        .confirmationDialog(
            ShellStrings.text("Remove game data folder?"),
            isPresented: $confirmingClearData,
            titleVisibility: .visible
        ) {
            Button(ShellStrings.text("Remove"), role: .destructive) {
                actions.onClearShellData()
            }
            .accessibilityIdentifier("shellSettings.data.removeConfirm")
            Button(ShellStrings.text("Cancel"), role: .cancel) { }
        } message: {
            Text(ShellStrings.text("Games using this shared folder will no longer find their data until you choose a folder again. Your files on disk are not deleted."))
        }
        .confirmationDialog(
            ShellStrings.text("Turn off cloud saves?"),
            isPresented: $confirmingClearCloud,
            titleVisibility: .visible
        ) {
            Button(ShellStrings.text("Turn off"), role: .destructive) {
                actions.onClearShellCloud()
            }
            .accessibilityIdentifier("shellSettings.cloud.offConfirm")
            Button(ShellStrings.text("Cancel"), role: .cancel) { }
        } message: {
            Text(ShellStrings.text("Games without a folder of their own will stop syncing saves with iCloud Drive. Existing save files are kept."))
        }
        .confirmationDialog(
            ShellStrings.text("Remove signing certificate?"),
            isPresented: $confirmingRemoveCert,
            titleVisibility: .visible
        ) {
            Button(ShellStrings.text("Remove certificate"), role: .destructive) {
                actions.onRemoveSideloadCertificate?()
            }
            .accessibilityIdentifier("shellSettings.sideloadCert.removeConfirm")
            Button(ShellStrings.text("Cancel"), role: .cancel) { }
        } message: {
            Text(ShellStrings.text("Unsigned game frameworks will not be signed automatically on launch until you import another .p12 certificate."))
        }
        .alert(
            Text(verbatim: ShellStrings.text("Certificate import failed")),
            isPresented: Binding(
                get: { certImportError != nil },
                set: { if !$0 { certImportError = nil } }
            )
        ) {
            Button(ShellStrings.text("Close")) { certImportError = nil }
        } message: {
            Text(verbatim: certImportError ?? "")
        }
    }

    private var certificatePasswordSheet: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 8) {
                        Group {
                            if certPasswordVisible {
                                TextField(ShellStrings.text("Certificate password"), text: $certPassword)
                                    #if os(iOS)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                    #endif
                            } else {
                                SecureField(ShellStrings.text("Certificate password"), text: $certPassword)
                                    #if os(iOS)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                    #endif
                            }
                        }
                        .focused($certPasswordFocused)
                        .submitLabel(.done)
                        .onSubmit { confirmCertificatePassword() }
                        .disabled(certBusy)
                        .accessibilityIdentifier("shellSettings.sideloadCert.passwordField")

                        Button {
                            let wasFocused = certPasswordFocused
                            certPasswordVisible.toggle()
                            if wasFocused {
                                Task { @MainActor in
                                    certPasswordFocused = true
                                }
                            }
                        } label: {
                            Image(systemName: certPasswordVisible ? "eye.slash" : "eye")
                                .foregroundStyle(.white.opacity(0.75))
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(certBusy)
                        .accessibilityLabel(ShellStrings.text(certPasswordVisible ? "Hide password" : "Show password"))
                        .accessibilityIdentifier("shellSettings.sideloadCert.passwordToggle")
                    }
                } header: {
                    if let fileName = pendingCertFileName {
                        Text(verbatim: ShellStrings.text("Enter the password for \(fileName). Leave it blank if the certificate has no password."))
                            .textCase(nil)
                    }
                } footer: {
                    if let certPromptError, !certPromptError.isEmpty {
                        Text(verbatim: certPromptError)
                            .foregroundStyle(.red)
                            .accessibilityIdentifier("shellSettings.sideloadCert.passwordError")
                    }
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .background(ShellPalette.background)
            .navigationTitle(Text(verbatim: ShellStrings.text("Enter certificate password")))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(ShellStrings.text("Cancel"), role: .cancel) {
                        cancelCertificatePasswordPrompt()
                    }
                    .disabled(certBusy)
                    .accessibilityIdentifier("shellSettings.sideloadCert.passwordCancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        confirmCertificatePassword()
                    } label: {
                        if certBusy {
                            ProgressView()
                                .tint(ShellPalette.cream)
                        } else {
                            Text(ShellStrings.text("Import"))
                        }
                    }
                    .disabled(certBusy)
                    .accessibilityIdentifier("shellSettings.sideloadCert.passwordConfirm")
                }
            }
        }
        .tint(ShellPalette.cream)
        .preferredColorScheme(.dark)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(ShellPalette.background)
        .interactiveDismissDisabled(certBusy)
        .onAppear {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(150))
                if certPromptPresented {
                    certPasswordFocused = true
                }
                try? await Task.sleep(for: .milliseconds(250))
                if certPromptPresented && !certPasswordFocused {
                    certPasswordFocused = true
                }
            }
        }
    }

    @ViewBuilder
    private var sideloadCertificateSection: some View {
        Section {
            if let cert = sideloadCertificate {
                LabeledContent {
                    Text(cert.commonName.isEmpty ? cert.fingerprintHex.prefix(16).uppercased() : cert.commonName)
                        .lineLimit(2)
                        .multilineTextAlignment(.trailing)
                } label: {
                    Label(ShellStrings.text("Certificate"), systemImage: "checkmark.seal")
                        .labelStyle(SettingsRowLabelStyle())
                }
                .accessibilityIdentifier("shellSettings.sideloadCert.name")

                if !cert.teamID.isEmpty {
                    LabeledContent(ShellStrings.text("Signing team"), value: cert.teamID)
                        .accessibilityIdentifier("shellSettings.sideloadCert.team")
                }

                if let expiresAt = cert.expiresAt {
                    LabeledContent {
                        HStack(spacing: 6) {
                            Text(Self.formatCertificateDate(expiresAt))
                                .foregroundStyle(cert.isExpired ? .red : .secondary)
                            if cert.isExpired {
                                Text(ShellStrings.text("Expired"))
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.red)
                            }
                        }
                    } label: {
                        Text(ShellStrings.text("Valid until"))
                    }
                    .accessibilityIdentifier("shellSettings.sideloadCert.expiry")
                }

                if actions.supportsSideloadCertificate {
                    Button(action: startCertificateImport) {
                        Label(ShellStrings.text("Replace certificate"), systemImage: "arrow.triangle.2.circlepath")
                            .labelStyle(SettingsRowLabelStyle())
                    }
                    .disabled(certBusy)
                    .accessibilityIdentifier("shellSettings.sideloadCert.replace")
                    .shellTarget("shs.sideloadCert.replace", action: startCertificateImport)
                }

                if actions.onRemoveSideloadCertificate != nil {
                    Button(ShellStrings.text("Remove certificate"), role: .destructive) {
                        confirmingRemoveCert = true
                    }
                    .disabled(certBusy)
                    .accessibilityIdentifier("shellSettings.sideloadCert.remove")
                    .shellTarget("shs.sideloadCert.remove") { confirmingRemoveCert = true }
                }
            } else {
                LabeledContent {
                    Text(ShellStrings.text("Not configured"))
                        .foregroundStyle(.secondary)
                } label: {
                    Label(ShellStrings.text("Certificate status"), systemImage: "signature")
                        .labelStyle(SettingsRowLabelStyle())
                }
                .accessibilityIdentifier("shellSettings.sideloadCert.status")

                if actions.supportsSideloadCertificate {
                    Button(action: startCertificateImport) {
                        Label(ShellStrings.text("Import .p12 certificate"), systemImage: "doc.badge.plus")
                            .labelStyle(SettingsRowLabelStyle())
                    }
                    .disabled(certBusy)
                    .accessibilityIdentifier("shellSettings.sideloadCert.import")
                    .shellTarget("shs.sideloadCert.import", action: startCertificateImport)
                }
            }
        } header: {
            Text(ShellStrings.text("Sideload signing certificate"))
        } footer: {
            Text(ShellStrings.text("When NX2Apple is installed through SideStore, AltStore, or another sideload tool with a development profile, import the same .p12 certificate used to sign the app here so game frameworks in Frameworks are signed with the matching certificate on launch. Distribution or mismatched certificates cannot load from Frameworks and require reinstalling from your computer. Installs directly from Xcode on a Mac do not need this."))
        }
    }

    private func startCertificateImport() {
        guard !certBusy, let pickFile = actions.onPickSideloadCertificateFile else { return }
        certBusy = true
        Task {
            let outcome = await pickFile()
            certBusy = false
            switch outcome {
            case .picked(let fileName):
                certPassword = ""
                certPasswordVisible = false
                certPromptError = nil
                pendingCertFileName = fileName
                certPromptPresented = true
            case .cancelled:
                break
            case .failed(let message):
                certImportError = message
            }
        }
    }

    private func confirmCertificatePassword() {
        guard !certBusy, let confirm = actions.onConfirmSideloadCertificatePassword else {
            cancelCertificatePasswordPrompt()
            return
        }
        let password = certPassword
        certPromptError = nil
        certBusy = true
        Task {
            let failure = await confirm(password)
            certBusy = false
            if let failure, !failure.isEmpty {
                certPromptError = failure
                certPasswordFocused = true
            } else {
                certPassword = ""
                certPasswordVisible = false
                pendingCertFileName = nil
                certPromptError = nil
                certPromptPresented = false
            }
        }
    }

    private func handleCertificateSheetDismiss() {
        certPasswordFocused = false
        if pendingCertFileName != nil {
            cancelCertificatePasswordPrompt()
        }
    }

    private func cancelCertificatePasswordPrompt() {
        certPasswordFocused = false
        certPassword = ""
        certPasswordVisible = false
        certPromptError = nil
        pendingCertFileName = nil
        certPromptPresented = false
        actions.onCancelSideloadCertificateImport?()
    }

    private var switchDevicesSummaryText: String {
        if switchDevices.isEmpty {
            return ShellStrings.text("Not paired")
        }
        let onlineCount = switchDevices.filter(\.isOnline).count
        if onlineCount > 0 {
            let onlineText = String(onlineCount)
            return ShellStrings.text("\(onlineText) online")
        }
        let totalText = String(switchDevices.count)
        return ShellStrings.text("\(totalText) paired")
    }

    private var activePlayerName: String {
        let current = players.first(where: { $0.slot == activePlayerSlot }) ?? players.first
        guard let current, !current.name.isEmpty else { return ShellStrings.text("Player 1") }
        return current.name
    }

    private static func formatCertificateDate(_ date: Date) -> String {
        let locale: Locale
        if let code = ShellStrings.captureBundle?.bundleURL.deletingPathExtension().lastPathComponent, !code.isEmpty {
            locale = Locale(identifier: code)
        } else {
            locale = .autoupdatingCurrent
        }
        return date.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, locale: locale))
    }
}

struct SettingsRowLabelStyle: LabelStyle {
    @ScaledMetric(relativeTo: .body) private var iconSize = 30

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 12) {
            configuration.icon
                .font(.body.weight(.semibold))
                .foregroundStyle(.black)
                .frame(width: iconSize, height: iconSize)
                .background(ShellPalette.cream, in: RoundedRectangle(cornerRadius: iconSize * 0.23))
                .accessibilityHidden(true)
            configuration.title
                .foregroundStyle(.primary)
        }
    }
}
