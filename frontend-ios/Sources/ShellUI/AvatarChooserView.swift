import NextendoKit
import ImageIO
import PhotosUI
import SwiftUI

struct AvatarChooserView: View {
    @ObservedObject var p2p: P2PFriends
    @Environment(\.dismiss) private var dismiss
    @State private var photo: PhotosPickerItem?

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 12), count: 4)

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: columns, spacing: 16) {
                    ForEach(AvatarAnimals.names, id: \.self) { animal in
                        let chosen = p2p.avatar == .animal(animal)
                        Button { Task { await p2p.setAvatar(animal: animal) }; dismiss() } label: {
                            ZStack {
                                Circle().fill(Color(profileHex: p2p.me?.color) ?? ShellPalette.muted.opacity(0.35))
                                Text(AvatarAnimals.emoji(animal) ?? "").font(.system(size: 38))
                            }
                            .frame(width: 64, height: 64)
                            .padding(3)
                            .overlay(Circle().strokeBorder(chosen ? ShellPalette.cream : .clear, lineWidth: 3))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(animal)
                        .accessibilityAddTraits(chosen ? .isSelected : [])
                    }
                }
                .padding()
                PhotosPicker(selection: $photo, matching: .images) {
                    Label(ShellStrings.text("Choose a photo…"), systemImage: "photo")
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("friends.avatar.photo")
                .padding(.bottom)
            }
            .navigationTitle(ShellStrings.text("Change avatar"))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(ShellStrings.text("Done")) { dismiss() }
                }
            }
            .onChange(of: photo) { _, item in
                guard let item else { return }
                Task {
                    if let data = try? await item.loadTransferable(type: Data.self), let square = AvatarSquare.jpeg(data),
                       await p2p.setPicture(square) {
                        dismiss()
                    }
                }
            }
        }
        .tint(ShellPalette.cream)
        .preferredColorScheme(.dark)
        .presentationDetents([.medium, .large])
    }
}

enum AvatarSquare {
    static let side = 128

    static func jpeg(_ data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else { return nil }
        let edge = min(image.width, image.height)
        let crop = CGRect(x: (image.width - edge) / 2, y: (image.height - edge) / 2, width: edge, height: edge)
        guard let square = image.cropping(to: crop),
              let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(square, in: CGRect(x: 0, y: 0, width: side, height: side))
        guard let scaled = context.makeImage() else { return nil }
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, scaled, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? out as Data : nil
    }
}
