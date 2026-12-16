import SwiftUI

private struct ShellOpenPlayersKey: EnvironmentKey {
    nonisolated(unsafe) static let defaultValue: (() -> Void)? = nil
}

extension EnvironmentValues {
    /// Opens the local players manager screen.
    var shellOpenPlayers: (() -> Void)? {
        get { self[ShellOpenPlayersKey.self] }
        set { self[ShellOpenPlayersKey.self] = newValue }
    }
}

/// Native player management screen (reference: Mac `PlayersCard`), supporting up to 8 Switch local user slots:
/// switch active player, add new player (with 32-byte UTF-8 validation), rename, and remove non-default players
/// while keeping their on-device saves intact.
struct ShellPlayersView: View {
    let players: [ShellPlayerProfile]
    let activeSlot: Int
    var onSelect: (Int) -> Void
    var onCreate: (String) -> Bool
    var onRename: (Int, String) -> Bool
    var onRemove: (Int) -> Void
    var onModalPresentedChange: ((Bool) -> Void)? = nil

    @State private var showingAdd = false
    @State private var renamingProfile: ShellPlayerProfile?
    @State private var removingProfile: ShellPlayerProfile?
    @State private var draftName = ""
    @State private var errorMessage: String?
    @Environment(\.shellFocus) private var focus
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isFull: Bool { players.count >= ShellPlayerValidation.maxUsers }
    private var defaultPlayerLabel: String { ShellStrings.text("Player 1") }

    private func displayName(for profile: ShellPlayerProfile) -> String {
        profile.name.isEmpty ? defaultPlayerLabel : profile.name
    }

    private func canSubmitName(_ raw: String, excludingSlot: Int?) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard ShellPlayerValidation.isValidNickname(trimmed) else { return false }
        return !players.contains {
            $0.slot != excludingSlot && displayName(for: $0).caseInsensitiveCompare(trimmed) == .orderedSame
        }
    }

    var body: some View {
        ScrollViewReader { proxy in
            Form {
                Section {
                    ForEach(players) { profile in
                        playerRow(profile)
                    }
                } header: {
                    Text(ShellStrings.text("Players"))
                } footer: {
                    Text(ShellStrings.text("Each player keeps separate saves and cloud sync. Games with an in-game user picker see all players together."))
                }

                Section {
                    Button {
                        draftName = ""
                        errorMessage = nil
                        showingAdd = true
                    } label: {
                        Label(ShellStrings.text("New player…"), systemImage: "person.badge.plus")
                            .labelStyle(SettingsRowLabelStyle())
                    }
                    .disabled(isFull)
                    .accessibilityIdentifier("players.add")
                    .shellTarget("ply.add", enabled: !isFull) {
                        if !isFull {
                            draftName = ""
                            errorMessage = nil
                            showingAdd = true
                        }
                    }
                } footer: {
                    if isFull {
                        Text(ShellStrings.text("Up to 8 players are supported."))
                    } else {
                        Text(ShellStrings.text("Names can be up to 32 UTF-8 bytes without control characters."))
                    }
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .background(ShellPalette.background)
            .accessibilityIdentifier("players.page")
            .onChange(of: focus.id) { _, id in
                guard focus.visible, let id, id.hasPrefix("ply.") else { return }
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) {
                    proxy.scrollTo(id, anchor: .center)
                }
            }
        }
        .tint(ShellPalette.cream)
        .preferredColorScheme(.dark)
        .onChange(of: showingAdd || renamingProfile != nil || removingProfile != nil) { _, presented in
            onModalPresentedChange?(presented)
        }
        .onDisappear { onModalPresentedChange?(false) }
        .alert(ShellStrings.text("New player"), isPresented: $showingAdd) {
            TextField(ShellStrings.text("Name"), text: $draftName)
            Button(ShellStrings.text("Save")) {
                if !onCreate(draftName) {
                    errorMessage = ShellStrings.text("Enter a unique name up to 32 UTF-8 bytes without control characters.")
                }
            }
            .disabled(!canSubmitName(draftName, excludingSlot: nil))
            Button(ShellStrings.text("Cancel"), role: .cancel) {}
        } message: {
            Text(ShellStrings.text("A new player starts each game with their own save and cloud sync."))
        }
        .alert(
            ShellStrings.text("Rename player"),
            isPresented: Binding(get: { renamingProfile != nil }, set: { if !$0 { renamingProfile = nil } })
        ) {
            TextField(ShellStrings.text("Name"), text: $draftName)
            Button(ShellStrings.text("Save")) {
                if let target = renamingProfile, !onRename(target.slot, draftName) {
                    errorMessage = ShellStrings.text("Enter a unique name up to 32 UTF-8 bytes without control characters.")
                }
                renamingProfile = nil
            }
            .disabled(!canSubmitName(draftName, excludingSlot: renamingProfile?.slot))
            Button(ShellStrings.text("Cancel"), role: .cancel) { renamingProfile = nil }
        } message: {
            Text(ShellStrings.text("Names can be up to 32 UTF-8 bytes without control characters."))
        }
        .confirmationDialog(
            ShellStrings.text("Remove player?"),
            isPresented: Binding(get: { removingProfile != nil }, set: { if !$0 { removingProfile = nil } }),
            titleVisibility: .visible
        ) {
            if let target = removingProfile {
                Button(ShellStrings.text("Remove player"), role: .destructive) {
                    onRemove(target.slot)
                    removingProfile = nil
                }
                .accessibilityIdentifier("players.remove.confirm")
            }
            Button(ShellStrings.text("Cancel"), role: .cancel) { removingProfile = nil }
        } message: {
            Text(ShellStrings.text("Their saves stay on this device and are not deleted."))
        }
        .alert(
            ShellStrings.text("Players"),
            isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })
        ) {
            Button(ShellStrings.text("Done")) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private func playerRow(_ profile: ShellPlayerProfile) -> some View {
        let isActive = profile.slot == activeSlot
        let title = displayName(for: profile)
        return HStack(spacing: 12) {
            Button { onSelect(profile.slot) } label: {
                HStack(spacing: 12) {
                    Image(systemName: isActive ? "checkmark.circle.fill" : "person.crop.circle")
                        .font(.title3)
                        .foregroundStyle(isActive ? ShellPalette.cream : .secondary)
                        .frame(width: 28)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text(isActive ? ShellStrings.text("Playing now") : ShellStrings.text("Player \(profile.slot)"))
                            .font(.footnote)
                            .foregroundStyle(isActive ? ShellPalette.cream : .secondary)
                    }
                    Spacer(minLength: 8)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("players.select.\(profile.slot)")
            .shellTarget("ply.select.\(profile.slot)", radius: 12) { onSelect(profile.slot) }

            Button {
                draftName = profile.name.isEmpty ? defaultPlayerLabel : profile.name
                errorMessage = nil
                renamingProfile = profile
            } label: {
                Image(systemName: "pencil")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 34, height: 34)
                    .background(.white.opacity(0.07), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(ShellStrings.text("Rename player"))
            .accessibilityIdentifier("players.rename.\(profile.slot)")
            .shellTarget("ply.rename.\(profile.slot)", radius: 17) {
                draftName = profile.name.isEmpty ? defaultPlayerLabel : profile.name
                errorMessage = nil
                renamingProfile = profile
            }

            if !profile.isDefault {
                Button(role: .destructive) {
                    removingProfile = profile
                } label: {
                    Image(systemName: "trash")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.red)
                        .frame(width: 34, height: 34)
                        .background(.white.opacity(0.07), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(ShellStrings.text("Remove player"))
                .accessibilityIdentifier("players.remove.\(profile.slot)")
                .shellTarget("ply.remove.\(profile.slot)", radius: 17) {
                    removingProfile = profile
                }
            }
        }
        .id("ply.select.\(profile.slot)")
    }
}
