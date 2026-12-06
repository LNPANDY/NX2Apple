import SwiftUI
import AppKit
import CoreImage.CIFilterBuiltins
import NXCore
import NXLauncher
import NXModel
import NextendoKit

struct PlayerSetupCard: View {
    @ObservedObject var p2p: P2PFriends
    @EnvironmentObject private var loc: Localizer
    @State private var name = ""
    @State private var having = false
    @State private var phrase = ""

    var body: some View {
        CardGroup(loc.t("friends.setup.title"), footnote: footnote) {
            VStack(alignment: .leading, spacing: DS.Space.m) {
                switch p2p.phase {
                case .closed, .opening:
                    HStack(spacing: DS.Space.s) {
                        ProgressView().controlSize(.small)
                        Text(loc.t("friends.setup.opening")).font(DS.Font.callout).foregroundStyle(DS.Color.textSecondary)
                    }
                case .failed(let reason):
                    DSRowMessageView(.warning(String(format: loc.t("friends.setup.failed"), reason)))
                    Button(loc.t("friends.setup.retry")) { Task { await p2p.open() } }
                        .padTarget("friends.setup.retry", scope: "main") { Task { await p2p.open() } }
                case .removed:
                    DSRowMessageView(.warning(loc.t("friends.removed")))
                    Button(loc.t("nextendo.friends.forget")) { Task { await p2p.forget() } }
                        .padTarget("friends.setup.forget", scope: "main") { Task { await p2p.forget() } }
                case .needsSetup, .ready:
                    if let linking = p2p.linking {
                        LinkingPanel(p2p: p2p, linking: linking)
                    } else if having {
                        haveOne
                    } else {
                        start
                    }
                }
                if let notice = p2p.notice, case .friends(let reason) = notice {
                    DSRowMessageView(.warning(reason))
                }
            }
            .padding(.horizontal, DS.Space.m).padding(.vertical, DS.Space.m)
        }
        .buttonStyle(LauncherSecondaryButtonStyle())
    }

    private var footnote: String { p2p.phase == .needsSetup && !having && p2p.linking == nil ? loc.t("friends.setup.note") : "" }

    private var start: some View {
        VStack(alignment: .leading, spacing: DS.Space.m) {
            HStack(spacing: DS.Space.s) {
                TextField(loc.t("friends.setup.namePlaceholder"), text: $name).textFieldStyle(.roundedBorder).frame(maxWidth: 260)
                    .onSubmit(create)
                    .accessibilityLabel(loc.t("nextendo.friends.name"))
                Button(action: create) { LauncherHeroActionLabel(title: loc.t("friends.setup.create"), symbol: "person.crop.circle.badge.plus") }
                    .buttonStyle(LauncherActionButtonStyle())
                    .disabled(p2p.busy)
                    .padTarget("friends.setup.create", scope: "main", activate: create)
            }
            Button(loc.t("friends.setup.have")) { having = true }
                .padTarget("friends.setup.have", scope: "main") { having = true }
        }
    }

    private var haveOne: some View {
        VStack(alignment: .leading, spacing: DS.Space.m) {
            Text(loc.t("friends.setup.linkNote")).font(DS.Font.callout).foregroundStyle(DS.Color.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Button(loc.t("friends.setup.link")) { Task { await p2p.linkThisDevice() } }
                .disabled(p2p.busy)
                .padTarget("friends.setup.link", scope: "main") { Task { await p2p.linkThisDevice() } }
            CardDivider()
            Text(loc.t("friends.setup.recoverNote")).font(DS.Font.callout).foregroundStyle(DS.Color.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            TextEditor(text: $phrase).font(DS.Font.body).frame(height: 64).scrollContentBackground(.hidden)
                .padding(DS.Space.xs).background(DS.Color.surface, in: RoundedRectangle(cornerRadius: 8))
                .accessibilityLabel(loc.t("friends.setup.recover"))
            HStack(spacing: DS.Space.s) {
                Button(loc.t("friends.link.cancel")) { having = false }
                Spacer(minLength: DS.Space.s)
                Button(loc.t("friends.setup.recover")) { Task { await p2p.recover(phrase: phrase) } }
                    .disabled(p2p.busy || phrase.split(whereSeparator: \.isWhitespace).count != 24)
                    .padTarget("friends.setup.recover", scope: "main") { Task { await p2p.recover(phrase: phrase) } }
            }
        }
    }

    private func create() { Task { await p2p.create(name: name) } }
}

struct LinkingPanel: View {
    @ObservedObject var p2p: P2PFriends
    let linking: P2PFriends.Linking
    @EnvironmentObject private var loc: Localizer

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.m) {
            if !linking.link.isEmpty {
                HStack(alignment: .top, spacing: DS.Space.l) {
                    if let qr = QRImage.make(linking.link) {
                        Image(nsImage: qr).interpolation(.none).resizable().frame(width: 132, height: 132)
                            .padding(DS.Space.xs).background(.white, in: RoundedRectangle(cornerRadius: 8))
                            .accessibilityLabel(loc.t("friends.link.qr"))
                    }
                    VStack(alignment: .leading, spacing: DS.Space.xs) {
                        Text(loc.t("friends.link.code")).font(DS.Font.callout).foregroundStyle(DS.Color.textSecondary)
                        Text(linking.code).font(.system(size: 28, weight: .semibold, design: .monospaced)).textSelection(.enabled)
                        Text(loc.t("friends.link.codeNote")).font(DS.Font.callout).foregroundStyle(DS.Color.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            if linking.words.isEmpty {
                HStack(spacing: DS.Space.s) {
                    ProgressView().controlSize(.small)
                    Text(loc.t("friends.link.waiting")).font(DS.Font.callout).foregroundStyle(DS.Color.textSecondary)
                    Spacer(minLength: DS.Space.s)
                    Button(loc.t("friends.link.cancel")) { p2p.cancelLink() }
                }
            } else {
                Text(loc.t("friends.link.words")).font(DS.Font.body).foregroundStyle(DS.Color.textPrimary)
                HStack(spacing: DS.Space.s) {
                    ForEach(linking.words, id: \.self) { word in
                        Text(word).font(.system(size: 18, weight: .semibold, design: .rounded))
                            .padding(.horizontal, DS.Space.s).padding(.vertical, DS.Space.xs)
                            .background(DS.Color.surface, in: Capsule())
                    }
                }
                DSSheetConfirmButtons(cancelTitle: loc.t("friends.link.different"), confirmTitle: loc.t("friends.link.same"),
                                      scope: "friends.link", cancel: { p2p.answerLink(false) }, confirm: { p2p.answerLink(true) })
            }
        }
    }
}

struct RecoveryPhraseCard: View {
    @ObservedObject var p2p: P2PFriends
    let phrase: String
    @EnvironmentObject private var loc: Localizer

    var body: some View {
        CardGroup(loc.t("friends.phrase.title"), footnote: loc.t("friends.phrase.note")) {
            VStack(alignment: .leading, spacing: DS.Space.m) {
                let words = phrase.split(separator: " ").map(String.init)
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .leading), count: 4), alignment: .leading, spacing: DS.Space.xs) {
                    ForEach(Array(words.enumerated()), id: \.offset) { index, word in
                        HStack(spacing: DS.Space.xs) {
                            Text("\(index + 1)").font(DS.Font.callout).monospacedDigit().foregroundStyle(DS.Color.textTertiary).frame(width: 22, alignment: .trailing)
                            Text(word).font(.system(size: 14, weight: .medium, design: .monospaced))
                        }
                    }
                }
                .textSelection(.enabled)
                HStack {
                    Button(loc.t("friends.phrase.copy")) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(phrase, forType: .string)
                    }
                    Spacer(minLength: DS.Space.s)
                    Button(loc.t("friends.phrase.done")) { p2p.dismissRecoveryPhrase() }
                        .padTarget("friends.phrase.done", scope: "main") { p2p.dismissRecoveryPhrase() }
                }
            }
            .padding(.horizontal, DS.Space.m).padding(.vertical, DS.Space.m)
        }
        .buttonStyle(LauncherSecondaryButtonStyle())
    }
}

struct ThisDeviceCard: View {
    @ObservedObject var p2p: P2PFriends
    @EnvironmentObject private var loc: Localizer
    @State private var code = ""
    @State private var asKeeper = false
    @State private var forgetting = false
    @State private var removing: String?

    var body: some View {
        CardGroup(loc.t("nextendo.friends.identity"), footnote: loc.t("nextendo.friends.relayNote")) {
            ForEach(Array(p2p.devices.enumerated()), id: \.element.device) { index, device in
                if index > 0 { CardDivider() }
                CardRow(device.label, detail: detail(device)) {
                    if p2p.keeper, !device.this {
                        if removing == device.device {
                            Button(loc.t("friends.link.cancel")) { removing = nil }
                            Button(loc.t("friends.devices.remove")) { removing = nil; Task { await p2p.removeDevice(device.device) } }
                        } else {
                            Button(loc.t("friends.devices.remove")) { removing = device.device }
                        }
                    }
                }
            }
            CardDivider()
            if let linking = p2p.linking {
                LinkingPanel(p2p: p2p, linking: linking).padding(.horizontal, DS.Space.m).padding(.vertical, DS.Space.s)
            } else if p2p.keeper {
                VStack(alignment: .leading, spacing: DS.Space.s) {
                    Text(loc.t("friends.devices.addNote")).font(DS.Font.callout).foregroundStyle(DS.Color.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: DS.Space.s) {
                        TextField("XXXX-XXXX", text: $code).textFieldStyle(.roundedBorder).frame(maxWidth: 180).onSubmit(add)
                            .accessibilityLabel(loc.t("friends.link.code"))
                        Toggle(loc.t("friends.devices.asKeeper"), isOn: $asKeeper).toggleStyle(.checkbox)
                        Spacer(minLength: DS.Space.s)
                        Button(loc.t("friends.devices.add"), action: add)
                            .disabled(code.trimmingCharacters(in: .whitespaces).isEmpty || p2p.busy)
                            .padTarget("friends.devices.add", scope: "main", activate: add)
                    }
                }
                .padding(.horizontal, DS.Space.m).padding(.vertical, DS.Space.s)
            } else {
                CardRow(loc.t("friends.devices.keeperOnly")) { EmptyView() }
            }
            CardDivider()
            VStack(alignment: .leading, spacing: DS.Space.s) {
                if forgetting {
                    DSRowMessageView(.warning(loc.t("nextendo.friends.forgetAsk")))
                    DSSheetConfirmButtons(cancelTitle: loc.t("nextendo.friends.cancel"), confirmTitle: loc.t("nextendo.friends.forget"),
                                          role: .destructive, scope: "friends.forget", cancel: { forgetting = false },
                                          confirm: { forgetting = false; Task { await p2p.forget() } })
                } else {
                    HStack {
                        Spacer(minLength: DS.Space.s)
                        Button(loc.t("nextendo.friends.forget")) { forgetting = true }
                            .padTarget("friends.forget", scope: "main") { forgetting = true }
                    }
                }
            }
            .padding(.horizontal, DS.Space.m).padding(.vertical, DS.Space.s)
        }
        .buttonStyle(LauncherSecondaryButtonStyle())
    }

    private func detail(_ device: OnlineDevice) -> String {
        var parts: [String] = []
        if device.this { parts.append(loc.t("friends.devices.this")) }
        if device.keeper { parts.append(loc.t("friends.devices.keeper")) }
        let locale = Locale(identifier: loc.lang.locales.first ?? loc.lang.code)
        parts.append(Date(timeIntervalSince1970: TimeInterval(device.added)).formatted(Date.FormatStyle(date: .abbreviated, time: .omitted).locale(locale)))
        return parts.joined(separator: " · ")
    }

    private func add() {
        let typed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !typed.isEmpty else { return }
        Task {
            await p2p.addDevice(code: typed, asKeeper: asKeeper)
            code = ""
        }
    }
}

enum QRImage {
    static func make(_ text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)) else { return nil }
        let rep = NSCIImageRep(ciImage: output)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
    }
}
