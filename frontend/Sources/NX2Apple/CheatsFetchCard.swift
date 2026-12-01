import SwiftUI
import NXCore
import NXModel
import NXLauncher

/// Online cheat database status card displaying `.cheats-fetch.json` receipt metadata (last checked time,
/// matched sources, entry count, preserved user file, other available builds, CheatSlips probes/errors, not found, or offline).
struct CheatsFetchCard: View {
    @EnvironmentObject var loc: Localizer
    let receipt: CheatFetchReceipt?
    let hasBuildID: Bool
    var buildID: String? = nil
    let fetching: Bool
    var hasCheatSlipsToken: Bool = false
    var onlineLookupOverride: CheatOnlineLookupStatus? = nil
    var hasOnlineCandidate: Bool = false
    var onViewOnlineCandidate: (() -> Void)? = nil
    var onOpenCheatSlips: ((URL) -> Void)? = nil
    var onConfigureCheatSlips: (() -> Void)? = nil

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    private var csStatus: CheatSlipsStatus {
        receipt?.cheatSlipsStatusKind ?? .none
    }

    private var csCount: Int {
        receipt?.cheatSlipsCount ?? 0
    }

    private var csURL: URL {
        receipt?.safeCheatSlipsURL ?? CheatSlipsClient.fallbackWebURL
    }

    private var otherAvailableBuildCount: Int {
        receipt?.otherAvailableBuildCount ?? 0
    }

    private var showsCheatSlipsAvailable: Bool {
        !fetching && receipt?.statusKind != .fetched && csStatus == .availableNeedsToken && csCount > 0
    }

    private var showsCheatSlipsTokenInvalid: Bool {
        !fetching && receipt?.statusKind != .fetched && csStatus == .tokenInvalid
    }

    private var showsCheatSlipsRateLimited: Bool {
        !fetching && receipt?.statusKind != .fetched && csStatus == .rateLimited
    }

    private var showsInlineCheatSlipsSuggestion: Bool {
        guard !fetching, !hasCheatSlipsToken else { return false }
        guard !showsCheatSlipsAvailable, !showsCheatSlipsTokenInvalid, !showsCheatSlipsRateLimited else { return false }
        switch receipt?.statusKind {
        case .notFound, .offline:
            return true
        case .preservedUser:
            return onlineLookupOverride == .notFound || onlineLookupOverride == .offline
        case .fetched, .none:
            return false
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.xs) {
            HStack(alignment: .center, spacing: DS.Space.s) {
                Image(systemName: iconName)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(iconColor)
                    .frame(width: 24)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: DS.Space.xs) {
                        Text(statusTitle)
                            .font(DS.Font.bodyStrong)
                            .foregroundStyle(DS.Color.textPrimary)
                            .lineLimit(1)
                        if let sourcesText, !sourcesText.isEmpty {
                            Text(sourcesText)
                                .font(DS.Font.footnote)
                                .foregroundStyle(DS.Color.textSecondary)
                                .padding(.horizontal, DS.Space.xs)
                                .padding(.vertical, 2)
                                .background(DS.Color.surface, in: RoundedRectangle(cornerRadius: DS.Radius.chip))
                                .overlay(RoundedRectangle(cornerRadius: DS.Radius.chip).strokeBorder(DS.Color.separator, lineWidth: 1))
                                .lineLimit(1)
                        }
                    }
                    Text(detailLine)
                        .font(DS.Font.callout)
                        .foregroundStyle(DS.Color.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: DS.Space.xs)

                if fetching {
                    ProgressView().controlSize(.small)
                } else {
                    VStack(alignment: .trailing, spacing: DS.Space.xxs) {
                        if let timeText {
                            Text(timeText)
                                .font(DS.Font.footnote)
                                .foregroundStyle(DS.Color.textSecondary)
                                .lineLimit(1)
                        }
                        if hasOnlineCandidate, let onViewOnlineCandidate {
                            Button(loc.t("cheats.fetch.viewCandidate"), action: onViewOnlineCandidate)
                                .buttonStyle(LauncherSecondaryButtonStyle())
                                .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                }
            }

            if !fetching && (showsCheatSlipsAvailable || showsCheatSlipsTokenInvalid || showsCheatSlipsRateLimited) {
                DSFlowRow(spacing: DS.Space.xs) {
                    if showsCheatSlipsAvailable || showsCheatSlipsRateLimited, let onOpenCheatSlips {
                        Button(loc.t("cheats.fetch.openCheatSlips")) {
                            onOpenCheatSlips(csURL)
                        }
                        .buttonStyle(LauncherSecondaryButtonStyle())
                        .fixedSize(horizontal: true, vertical: false)
                    }
                    if showsCheatSlipsAvailable || showsCheatSlipsTokenInvalid, let onConfigureCheatSlips {
                        Button(loc.t("cheats.fetch.configureCheatSlips"), action: onConfigureCheatSlips)
                            .buttonStyle(LauncherSecondaryButtonStyle())
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
                .padding(.leading, 24 + DS.Space.s)
            } else if showsInlineCheatSlipsSuggestion {
                HStack(alignment: .center, spacing: DS.Space.s) {
                    Text(loc.t("cheats.fetch.suggestCheatSlipsInline"))
                        .font(DS.Font.footnote)
                        .foregroundStyle(DS.Color.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: DS.Space.xs)
                    if let onConfigureCheatSlips {
                        Button(loc.t("cheats.fetch.configureNow"), action: onConfigureCheatSlips)
                            .buttonStyle(LauncherSecondaryButtonStyle())
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
                .padding(.leading, 24 + DS.Space.s)
            }
        }
        .padding(.horizontal, DS.Space.m)
        .padding(.vertical, DS.Space.s)
        .background(DS.Color.surfaceRaised, in: RoundedRectangle(cornerRadius: DS.Radius.card))
        .overlay(
            RoundedRectangle(cornerRadius: DS.Radius.card)
                .strokeBorder(borderColor, lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
    }

    private var iconName: String {
        if fetching { return "arrow.down.circle" }
        if showsCheatSlipsAvailable { return "key.icloud.fill" }
        if showsCheatSlipsTokenInvalid { return "key.slash" }
        if showsCheatSlipsRateLimited { return "hourglass.circle" }
        switch receipt?.statusKind {
        case .fetched: return "checkmark.icloud.fill"
        case .preservedUser: return "lock.doc.fill"
        case .notFound: return "magnifyingglass.circle"
        case .offline: return "wifi.slash"
        case .none: return "icloud.and.arrow.down"
        }
    }

    private var iconColor: Color {
        if fetching { return DS.Color.symbolAccent }
        if showsCheatSlipsAvailable { return DS.Color.symbolAccent }
        if showsCheatSlipsTokenInvalid || showsCheatSlipsRateLimited { return DS.Color.statusWarning }
        switch receipt?.statusKind {
        case .fetched: return DS.Color.statusReady
        case .preservedUser: return DS.Color.symbolAccent
        case .notFound: return DS.Color.textSecondary
        case .offline: return DS.Color.statusWarning
        case .none: return DS.Color.symbolDefault
        }
    }

    private var borderColor: Color {
        if !fetching && (receipt?.statusKind == .offline || showsCheatSlipsTokenInvalid || showsCheatSlipsRateLimited) {
            return DS.Color.statusWarning.opacity(0.35)
        }
        if showsCheatSlipsAvailable {
            return DS.Color.accent.opacity(0.35)
        }
        return DS.Color.separator
    }

    private var statusTitle: String {
        if fetching { return loc.t("cheats.fetch.fetching") }
        if showsCheatSlipsAvailable {
            return String(format: loc.t("cheats.fetch.cheatSlipsAvailableTitle"), csCount)
        }
        if showsCheatSlipsTokenInvalid || showsCheatSlipsRateLimited {
            return loc.t("cheats.cheatslips.title")
        }
        switch receipt?.statusKind {
        case .fetched:
            return String(format: loc.t("cheats.fetch.statusFetched"), receipt?.entryCount ?? 0)
        case .preservedUser:
            return loc.t("cheats.fetch.statusPreserved")
        case .notFound:
            return loc.t("cheats.fetch.statusNotFound")
        case .offline:
            return loc.t("cheats.fetch.statusOffline")
        case .none:
            return loc.t("cheats.fetch.statusIdle")
        }
    }

    private var sourcesText: String? {
        guard let sources = receipt?.sources, !sources.isEmpty else { return nil }
        return sources.joined(separator: " + ")
    }

    private var detailLine: String {
        if fetching { return loc.t("cheats.fetch.fetchingDetail") }
        if showsCheatSlipsAvailable {
            return loc.t("cheats.fetch.cheatSlipsAvailableDetail")
        }
        if showsCheatSlipsTokenInvalid {
            return loc.t("cheats.fetch.cheatSlipsTokenInvalid")
        }
        if showsCheatSlipsRateLimited {
            return loc.t("cheats.fetch.cheatSlipsRateLimited")
        }
        switch receipt?.statusKind {
        case .fetched:
            if let sources = sourcesText {
                return String(format: loc.t("cheats.fetch.detailFetched"), sources)
            }
            return loc.t("cheats.fetch.detailFetchedNoSource")
        case .preservedUser:
            switch onlineLookupOverride {
            case .notFound:
                if otherAvailableBuildCount > 0 {
                    return String(format: loc.t("cheats.fetch.detailNotFoundOtherBuilds"), otherAvailableBuildCount)
                }
                return loc.t("cheats.fetch.preservedNotFound")
            case .offline:
                return loc.t("cheats.fetch.preservedOffline")
            case .found, .none:
                let nameFromReceipt = receipt?.fileName.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let resolvedName = !nameFromReceipt.isEmpty
                    ? nameFromReceipt
                    : (buildID.flatMap { CheatFetcher.normalizedHex16($0, allow32: true) }.map { "\($0).txt" } ?? "")
                if !resolvedName.isEmpty {
                    return String(format: loc.t("cheats.fetch.detailPreserved"), resolvedName)
                }
                return loc.t("cheats.fetch.detailPreservedGeneric")
            }
        case .notFound:
            if otherAvailableBuildCount > 0 {
                return String(format: loc.t("cheats.fetch.detailNotFoundOtherBuilds"), otherAvailableBuildCount)
            }
            return loc.t("cheats.fetch.detailNotFound")
        case .offline:
            return loc.t("cheats.fetch.detailOffline")
        case .none:
            return hasBuildID ? loc.t("cheats.fetch.detailIdle") : loc.t("cheats.fetch.detailNoBuild")
        }
    }

    private var timeText: String? {
        guard let date = receipt?.fetchedDate else { return nil }
        return String(format: loc.t("cheats.fetch.checkedAt"), Self.dateFormatter.string(from: date))
    }
}
