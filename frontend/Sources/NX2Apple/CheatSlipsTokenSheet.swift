import AppKit
import SwiftUI
import NXCore
import NXModel
import NXLauncher

/// Dark Glass modal sheet for configuring a CheatSlips v1 API token (stored in macOS Keychain via `CheatSlipsTokenStore`).
/// Supports pasting an existing API token, one-time email + password login to obtain a token (credentials are never saved),
/// and clearing the stored token.
struct CheatSlipsTokenSheet: View {
    @EnvironmentObject var loc: Localizer
    @EnvironmentObject private var focus: PadFocus
    @Environment(\.dismiss) private var dismiss

    let tokenStore: CheatSlipsTokenStore
    var transport: CheatFetchTransport = URLSessionCheatFetchTransport()
    var dismissOnSave: Bool = false
    var onChanged: (() -> Void)? = nil
    var onTokenSaved: (() -> Void)? = nil

    @State private var isConfigured = false
    @State private var tokenInput = ""
    @State private var email = ""
    @State private var password = ""
    @State private var loggingIn = false
    @State private var loadGeneration: UInt64 = 0
    @State private var loginGeneration: UInt64 = 0
    @State private var feedback: (text: String, ok: Bool)?

    var body: some View {
        DSSheet(
            width: DS.Control.sheetWidth,
            title: loc.t("cheats.cheatslips.title"),
            message: loc.t("cheats.cheatslips.subtitle")
        ) {
            statusBanner
            tokenCard
            loginCard
            if let feedback {
                HStack(alignment: .firstTextBaseline, spacing: DS.Space.xs) {
                    Image(systemName: feedback.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(feedback.ok ? DS.Color.statusSuccess : DS.Color.statusWarning)
                        .accessibilityHidden(true)
                    Text(feedback.text)
                        .font(DS.Font.callout)
                        .foregroundStyle(DS.Color.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            }
        } leading: {
            Button(loc.t("cheats.cheatslips.registerLink")) {
                openRegisterPage()
            }
            .buttonStyle(DSTextButtonStyle())
            .fixedSize(horizontal: true, vertical: false)
        } buttons: {
            DSSheetPrimaryButton(loc.t("launch.done"), takesReturn: false) { dismiss() }
                .disabled(loggingIn)
                .padTarget("cheatsSlips.done", scope: "cheatsSlips", focusColor: DS.Color.accentOn, enabled: !loggingIn) {
                    if !loggingIn { dismiss() }
                }
        }
        .padScope("cheatsSlips", focus)
        .onAppear {
            loadTokenState()
        }
        .onDisappear {
            loadGeneration &+= 1
            loginGeneration &+= 1
            password = ""
        }
    }

    private var statusBanner: some View {
        HStack(spacing: DS.Space.s) {
            Image(systemName: isConfigured ? "checkmark.circle.fill" : "key.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(isConfigured ? DS.Color.statusReady : DS.Color.symbolDefault)
                .frame(width: 20)
                .accessibilityHidden(true)
            Text(loc.t(isConfigured ? "cheats.cheatslips.statusConfigured" : "cheats.cheatslips.statusNotConfigured"))
                .font(DS.Font.bodyStrong)
                .foregroundStyle(DS.Color.textPrimary)
            Spacer(minLength: DS.Space.xs)
            if isConfigured {
                Button(loc.t("cheats.cheatslips.clearTokenBtn")) {
                    clearToken()
                }
                .buttonStyle(LauncherSecondaryButtonStyle())
                .disabled(loggingIn)
                .fixedSize(horizontal: true, vertical: false)
            }
        }
        .padding(.horizontal, DS.Space.m)
        .padding(.vertical, DS.Space.s)
        .background(DS.Color.surfaceRaised, in: RoundedRectangle(cornerRadius: DS.Radius.card))
        .overlay(
            RoundedRectangle(cornerRadius: DS.Radius.card)
                .strokeBorder(isConfigured ? DS.Color.statusReady.opacity(0.35) : DS.Color.separator, lineWidth: 1)
        )
    }

    private var tokenCard: some View {
        VStack(alignment: .leading, spacing: DS.Space.xs) {
            Text(loc.t("cheats.cheatslips.tokenLabel"))
                .font(DS.Font.bodyStrong)
                .foregroundStyle(DS.Color.textPrimary)
            HStack(spacing: DS.Space.xs) {
                SecureField(loc.t("cheats.cheatslips.tokenPlaceholder"), text: $tokenInput)
                    .textFieldStyle(.plain)
                    .font(DS.Font.mono)
                    .foregroundStyle(DS.Color.textPrimary)
                    .padding(.horizontal, DS.Space.s)
                    .padding(.vertical, DS.Space.xs)
                    .background(DS.Color.background, in: RoundedRectangle(cornerRadius: DS.Radius.chip))
                    .overlay(
                        RoundedRectangle(cornerRadius: DS.Radius.chip)
                            .strokeBorder(DS.Color.separator, lineWidth: 1)
                    )
                    .disabled(loggingIn)
                Button(loc.t("cheats.cheatslips.saveTokenBtn")) {
                    savePastedToken()
                }
                .buttonStyle(LauncherSecondaryButtonStyle())
                .disabled(loggingIn)
                .fixedSize(horizontal: true, vertical: false)
            }
        }
        .padding(DS.Space.m)
        .background(DS.Color.surfaceRaised, in: RoundedRectangle(cornerRadius: DS.Radius.card))
        .overlay(
            RoundedRectangle(cornerRadius: DS.Radius.card)
                .strokeBorder(DS.Color.separator, lineWidth: 1)
        )
    }

    private var loginCard: some View {
        VStack(alignment: .leading, spacing: DS.Space.xs) {
            Text(loc.t("cheats.cheatslips.loginSection"))
                .font(DS.Font.bodyStrong)
                .foregroundStyle(DS.Color.textPrimary)
            TextField(loc.t("cheats.cheatslips.emailPlaceholder"), text: $email)
                .textFieldStyle(.plain)
                .font(DS.Font.body)
                .foregroundStyle(DS.Color.textPrimary)
                .padding(.horizontal, DS.Space.s)
                .padding(.vertical, DS.Space.xs)
                .background(DS.Color.background, in: RoundedRectangle(cornerRadius: DS.Radius.chip))
                .overlay(
                    RoundedRectangle(cornerRadius: DS.Radius.chip)
                        .strokeBorder(DS.Color.separator, lineWidth: 1)
                )
                .disabled(loggingIn)
            SecureField(loc.t("cheats.cheatslips.passwordPlaceholder"), text: $password)
                .textFieldStyle(.plain)
                .font(DS.Font.body)
                .foregroundStyle(DS.Color.textPrimary)
                .padding(.horizontal, DS.Space.s)
                .padding(.vertical, DS.Space.xs)
                .background(DS.Color.background, in: RoundedRectangle(cornerRadius: DS.Radius.chip))
                .overlay(
                    RoundedRectangle(cornerRadius: DS.Radius.chip)
                        .strokeBorder(DS.Color.separator, lineWidth: 1)
                )
                .disabled(loggingIn)
            HStack(spacing: DS.Space.s) {
                Button(loc.t("cheats.cheatslips.fetchTokenBtn")) {
                    loginForToken()
                }
                .buttonStyle(LauncherSecondaryButtonStyle())
                .disabled(loggingIn)
                .fixedSize(horizontal: true, vertical: false)
                if loggingIn {
                    ProgressView().controlSize(.small)
                }
                Spacer(minLength: 0)
            }
            .padding(.top, DS.Space.xxs)
        }
        .padding(DS.Space.m)
        .background(DS.Color.surfaceRaised, in: RoundedRectangle(cornerRadius: DS.Radius.card))
        .overlay(
            RoundedRectangle(cornerRadius: DS.Radius.card)
                .strokeBorder(DS.Color.separator, lineWidth: 1)
        )
    }

    /// Persists a non-empty CheatSlips API token, then fires `onChanged` and `onTokenSaved`.
    static func persistToken(
        _ raw: String,
        to store: CheatSlipsTokenStore,
        onChanged: (() -> Void)? = nil,
        onTokenSaved: (() -> Void)? = nil
    ) throws {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw CheatSlipsTokenStoreError.emptyToken
        }
        try store.saveToken(trimmed)
        onChanged?()
        onTokenSaved?()
    }

    /// Removes the stored CheatSlips API token and fires `onChanged` only (never `onTokenSaved`).
    static func removeToken(
        from store: CheatSlipsTokenStore,
        onChanged: (() -> Void)? = nil
    ) throws {
        try store.clearToken()
        onChanged?()
    }

    private func loadTokenState() {
        loadGeneration &+= 1
        let gen = loadGeneration
        let store = tokenStore
        Task.detached(priority: .userInitiated) {
            let configured = store.hasToken
            await MainActor.run {
                guard loadGeneration == gen else { return }
                isConfigured = configured
            }
        }
    }

    private func savePastedToken() {
        let trimmed = tokenInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            feedback = (loc.t("cheats.cheatslips.emptyError"), false)
            return
        }
        do {
            try Self.persistToken(trimmed, to: tokenStore, onChanged: onChanged, onTokenSaved: onTokenSaved)
            tokenInput = ""
            isConfigured = true
            feedback = (loc.t("cheats.cheatslips.saved"), true)
            if dismissOnSave { dismiss() }
        } catch {
            feedback = (String(format: loc.t("cheats.cheatslips.loginFailed"), error.localizedDescription), false)
        }
    }

    private func clearToken() {
        do {
            try Self.removeToken(from: tokenStore, onChanged: onChanged)
            tokenInput = ""
            isConfigured = false
            feedback = (loc.t("cheats.cheatslips.cleared"), true)
        } catch {
            feedback = (String(format: loc.t("cheats.cheatslips.loginFailed"), error.localizedDescription), false)
        }
    }

    private func loginForToken() {
        let trimmedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        let currentPassword = password
        guard !trimmedEmail.isEmpty, !currentPassword.isEmpty else {
            feedback = (loc.t("cheats.cheatslips.emptyError"), false)
            return
        }
        loginGeneration &+= 1
        let gen = loginGeneration
        let activeTransport = transport
        let store = tokenStore
        loggingIn = true
        feedback = nil
        Task.detached(priority: .userInitiated) {
            let outcome: Result<String, Error>
            do {
                let token = try await CheatSlipsClient.loginForToken(
                    email: trimmedEmail,
                    password: currentPassword,
                    transport: activeTransport
                )
                outcome = .success(token)
            } catch {
                outcome = .failure(error)
            }
            await MainActor.run {
                guard loginGeneration == gen else { return }
                loggingIn = false
                switch outcome {
                case .success(let token):
                    do {
                        try Self.persistToken(token, to: store, onChanged: onChanged, onTokenSaved: onTokenSaved)
                        email = ""
                        password = ""
                        tokenInput = ""
                        isConfigured = true
                        feedback = (loc.t("cheats.cheatslips.saved"), true)
                        if dismissOnSave { dismiss() }
                    } catch {
                        password = ""
                        feedback = (String(format: loc.t("cheats.cheatslips.loginFailed"), error.localizedDescription), false)
                    }
                case .failure(let error):
                    password = ""
                    feedback = (String(format: loc.t("cheats.cheatslips.loginFailed"), error.localizedDescription), false)
                }
            }
        }
    }

    private func openRegisterPage() {
        let url = CheatSlipsClient.registerWebURL
        guard CheatSlipsClient.isAllowedWebURL(url) else { return }
        NSWorkspace.shared.open(url)
    }
}
