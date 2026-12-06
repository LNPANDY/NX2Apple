import CoreImage.CIFilterBuiltins
import NextendoKit
import SwiftUI

struct PlayerSetupSection: View {
    @ObservedObject var p2p: P2PFriends
    @State private var name = ""
    @State private var having = false
    @State private var phrase = ""

    var body: some View {
        Section {
            switch p2p.phase {
            case .closed, .opening:
                HStack(spacing: 12) {
                    ProgressView()
                    Text(ShellStrings.text("Starting…")).foregroundStyle(.secondary)
                }
            case .failed(let reason):
                Text(ShellStrings.text("Friends could not start: \(reason)")).foregroundStyle(.secondary)
                Button(ShellStrings.text("Try again")) { Task { await p2p.open() } }
                    .accessibilityIdentifier("friends.setup.retry")
            case .removed:
                Text(ShellStrings.text("This device was removed from your player. Forget it below to start again."))
                    .foregroundStyle(.secondary)
            case .needsSetup, .ready:
                if let linking = p2p.linking {
                    LinkingRows(p2p: p2p, linking: linking)
                } else if having {
                    haveOne
                } else {
                    start
                }
            }
            if case .friends(let reason)? = p2p.notice {
                Text(reason).font(.footnote).foregroundStyle(.secondary)
            }
        } header: {
            Text(ShellStrings.text("Your player"))
        } footer: {
            if p2p.phase == .needsSetup, !having, p2p.linking == nil {
                Text(ShellStrings.text("Friends find you by a key made on this device. Make a new player, or bring the one you already have from another device."))
            }
        }
    }

    @ViewBuilder
    private var start: some View {
        TextField(ShellStrings.text("Name (optional)"), text: $name)
            .submitLabel(.done)
            .onSubmit(create)
            .accessibilityIdentifier("friends.setup.name")
        Button(ShellStrings.text("Create my player"), action: create)
            .disabled(p2p.busy)
            .accessibilityIdentifier("friends.setup.create")
        Button(ShellStrings.text("I already have one")) { having = true }
            .accessibilityIdentifier("friends.setup.have")
    }

    @ViewBuilder
    private var haveOne: some View {
        Text(ShellStrings.text("On a device that already has your player, open Friends, then This device, and add this one with the code it shows here."))
            .foregroundStyle(.secondary)
        Button(ShellStrings.text("Link from another device")) { Task { await p2p.linkThisDevice() } }
            .disabled(p2p.busy)
            .accessibilityIdentifier("friends.setup.link")
        Text(ShellStrings.text("No other device left? Type the 24 words of your recovery key."))
            .foregroundStyle(.secondary)
        TextField(ShellStrings.text("24 words"), text: $phrase, axis: .vertical)
            .lineLimit(2...5)
            .autocorrectionDisabled()
            #if os(iOS)
            .textInputAutocapitalization(.never)
            #endif
            .accessibilityIdentifier("friends.setup.phrase")
        Button(ShellStrings.text("Recover")) { Task { await p2p.recover(phrase: phrase) } }
            .disabled(p2p.busy || phrase.split(whereSeparator: \.isWhitespace).count != 24)
            .accessibilityIdentifier("friends.setup.recover")
        Button(ShellStrings.text("Cancel")) { having = false }
            .accessibilityIdentifier("friends.setup.cancel")
    }

    private func create() { Task { await p2p.create(name: name) } }
}

struct LinkingRows: View {
    @ObservedObject var p2p: P2PFriends
    let linking: P2PFriends.Linking

    var body: some View {
        if !linking.link.isEmpty {
            VStack(spacing: 12) {
                if let qr = QRCode.image(linking.link) {
                    Image(qr, scale: 1, label: Text(ShellStrings.text("QR code of the link")))
                        .interpolation(.none)
                        .resizable()
                        .frame(width: 160, height: 160)
                        .padding(8)
                        .background(.white, in: RoundedRectangle(cornerRadius: 8))
                }
                Text(verbatim: linking.code)
                    .font(.largeTitle.monospaced().weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .textSelection(.enabled)
                Text(ShellStrings.text("Type this code on your other device, or scan it there."))
                    .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
        }
        if linking.words.isEmpty {
            HStack(spacing: 12) {
                ProgressView()
                Text(ShellStrings.text("Waiting for the other device…")).foregroundStyle(.secondary)
            }
            Button(ShellStrings.text("Cancel")) { p2p.cancelLink() }
                .accessibilityIdentifier("friends.link.cancel")
        } else {
            Text(ShellStrings.text("Do these words match the other screen?"))
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                ForEach(linking.words, id: \.self) { word in
                    Text(verbatim: word)
                        .font(.title3.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .background(.quaternary, in: Capsule())
                }
            }
            Button(ShellStrings.text("They match")) { p2p.answerLink(true) }
                .accessibilityIdentifier("friends.link.same")
            Button(ShellStrings.text("They don't match"), role: .destructive) { p2p.answerLink(false) }
                .accessibilityIdentifier("friends.link.different")
        }
    }
}

struct RecoveryPhraseSection: View {
    @ObservedObject var p2p: P2PFriends
    let phrase: String
    @State private var copied = false

    var body: some View {
        Section {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), alignment: .leading)], alignment: .leading, spacing: 8) {
                ForEach(Array(phrase.split(separator: " ").enumerated()), id: \.offset) { index, word in
                    HStack(spacing: 6) {
                        Text(verbatim: String(index + 1))
                            .font(.footnote).monospacedDigit().foregroundStyle(.secondary)
                            .frame(width: 22, alignment: .trailing)
                        Text(verbatim: String(word)).font(.body.monospaced())
                    }
                }
            }
            .textSelection(.enabled)
            Button(copied ? ShellStrings.text("Copied") : ShellStrings.text("Copy"), action: copy)
                .accessibilityIdentifier("friends.phrase.copy")
            Button(ShellStrings.text("I saved them")) { p2p.dismissRecoveryPhrase() }
                .accessibilityIdentifier("friends.phrase.done")
        } header: {
            Text(ShellStrings.text("Save your recovery key"))
        } footer: {
            Text(ShellStrings.text("These 24 words bring your player back if every device is lost. Write them down somewhere safe. They are shown only now."))
        }
    }

    private func copy() {
        #if os(iOS)
        UIPasteboard.general.string = phrase
        #endif
        copied = true
    }
}

struct DevicesSection: View {
    @ObservedObject var p2p: P2PFriends
    @State private var code = ""
    @State private var asKeeper = false
    @State private var removing: String?

    var body: some View {
        Section {
            ForEach(p2p.devices, id: \.device) { device in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: device.label)
                        Text(verbatim: detail(this: device.this, keeper: device.keeper, added: device.added))
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if p2p.keeper, !device.this {
                        Button(ShellStrings.text("Remove"), role: .destructive) { removing = device.device }
                            .buttonStyle(.borderless)
                            .accessibilityIdentifier("friends.devices.remove.\(device.device)")
                    }
                }
            }
            if let linking = p2p.linking {
                LinkingRows(p2p: p2p, linking: linking)
            } else if p2p.keeper {
                TextField("XXXX-XXXX", text: $code)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.characters)
                    #endif
                    .onSubmit(add)
                    .accessibilityIdentifier("friends.devices.code")
                Toggle(ShellStrings.text("Make it the keeper"), isOn: $asKeeper)
                    .accessibilityIdentifier("friends.devices.asKeeper")
                Button(ShellStrings.text("Add device"), action: add)
                    .disabled(code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || p2p.busy)
                    .accessibilityIdentifier("friends.devices.add")
            } else {
                Text(ShellStrings.text("Devices are added and removed on your keeper device.")).foregroundStyle(.secondary)
            }
        } header: {
            Text(ShellStrings.text("This device"))
        } footer: {
            if p2p.keeper, p2p.linking == nil {
                Text(ShellStrings.text("Add another device: open Friends there, choose I already have one, then type the code it shows."))
            }
        }
        .confirmationDialog(removeQuestion, isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible) {
            if let device = removing {
                Button(ShellStrings.text("Remove"), role: .destructive) { Task { await p2p.removeDevice(device) } }
            }
            Button(ShellStrings.text("Cancel"), role: .cancel) {}
        }
    }

    private var removeQuestion: String {
        let label = p2p.devices.first { $0.device == removing }?.label ?? ""
        return ShellStrings.text("Remove \(label) from your player?")
    }

    private func detail(this: Bool, keeper: Bool, added: UInt64) -> String {
        var parts: [String] = []
        if this { parts.append(ShellStrings.text("This device")) }
        if keeper { parts.append(ShellStrings.text("Keeper")) }
        parts.append(Date(timeIntervalSince1970: TimeInterval(added)).formatted(date: .abbreviated, time: .omitted))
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

enum QRCode {
    static func image(_ text: String) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)) else { return nil }
        return CIContext().createCGImage(output, from: output.extent)
    }
}
