import AppKit
import Foundation
import NXCore
import NXModel

/// Decision describing which active CheatSlips guidance alert (if any) should follow a failed online fetch.
enum CheatFetchFailurePrompt: Equatable {
    case cheatSlipsFound(count: Int, webURL: URL?)
    case suggestCheatSlips
    case tokenInvalid
}

extension CheatsView {
    func openSafeCheatSlipsURL(_ url: URL) {
        guard CheatSlipsClient.isAllowedWebURL(url) else { return }
        NSWorkspace.shared.open(url)
    }

    func openCheatSlipsConfig(autoFetchOnSave: Bool) {
        autoFetchAfterTokenSave = autoFetchOnSave
        pendingAutoFetchOnSheetDismiss = false
        showingCheatSlipsSheet = true
    }

    func acceptFailurePromptConfigure() {
        fetchFailurePrompt = nil
        guard let targetID = game?.id else { return }
        let gen = actionGeneration
        DispatchQueue.main.async {
            guard actionGeneration == gen, self.game?.id == targetID, !busy, !fetchingOnline else { return }
            openCheatSlipsConfig(autoFetchOnSave: true)
        }
    }

    func acceptFailurePromptOpen(_ url: URL) {
        fetchFailurePrompt = nil
        openSafeCheatSlipsURL(url)
    }

    static func failurePrompt(
        for outcome: CheatFetchResult,
        showingPreview: Bool,
        hasConfiguredToken: Bool
    ) -> CheatFetchFailurePrompt? {
        guard !outcome.wroteFile, !showingPreview else { return nil }
        if outcome.cheatSlipsStatus == .availableNeedsToken, outcome.cheatSlipsCount > 0 {
            return .cheatSlipsFound(count: outcome.cheatSlipsCount, webURL: outcome.receipt.safeCheatSlipsURL)
        }
        if outcome.cheatSlipsStatus == .tokenInvalid {
            return .tokenInvalid
        }
        guard !hasConfiguredToken else { return nil }
        switch outcome.receipt.statusKind {
        case .notFound, .offline:
            return .suggestCheatSlips
        case .preservedUser:
            if outcome.onlineLookupStatus == .notFound || outcome.onlineLookupStatus == .offline {
                return .suggestCheatSlips
            }
            return nil
        case .fetched, .none:
            return nil
        }
    }

    func failurePromptMessage(_ prompt: CheatFetchFailurePrompt) -> String {
        switch prompt {
        case .cheatSlipsFound(let count, _):
            return String(format: loc.t("cheats.fetch.failedAlertCheatSlipsFound"), count)
        case .suggestCheatSlips:
            return loc.t("cheats.fetch.failedAlertSuggestCheatSlips")
        case .tokenInvalid:
            return loc.t("cheats.fetch.failedAlertTokenInvalid")
        }
    }

    func fetchOnlineCheats() {
        guard canFetchOnline, let cheatFiles, let game, let bid = buildID else { return }
        actionGeneration &+= 1
        let gen = actionGeneration
        let targetID = game.id
        let titleID = game.titleID
        let folder = cheatFiles.folder
        let transport = cheatFetchTransport
        let tokenStore = cheatSlipsTokenStore
        let rxEnd = fixupsMetadata.mainRxEnd
        let trampolines = trampolinesMetadata
        fetchingOnline = true
        fetchFailurePrompt = nil
        result = nil
        Task.detached(priority: .userInitiated) {
            let outcome = await CheatFetcher.fetch(
                titleID: titleID,
                buildID: bid,
                into: folder,
                transport: transport,
                cheatSlipsTokenStore: tokenStore
            )
            let tokenConfigured = tokenStore.hasToken
            let preview: CheatOnlinePreview? = {
                guard !outcome.wroteFile,
                      outcome.receipt.statusKind == .preservedUser,
                      let onlineText = outcome.onlineText else {
                    return nil
                }
                return CheatOnlinePreview.build(
                    titleID: titleID,
                    buildID: bid,
                    folder: folder,
                    onlineText: onlineText,
                    sources: outcome.onlineSources,
                    entryCount: outcome.onlineEntryCount,
                    rxEnd: rxEnd,
                    trampolines: trampolines
                )
            }()
            await MainActor.run {
                guard actionGeneration == gen, self.game?.id == targetID else { return }
                fetchingOnline = false
                hasCheatSlipsToken = tokenConfigured
                fetchReceipt = outcome.receipt
                refresh()
                if outcome.wroteFile {
                    cachedOnlineCandidate = nil
                    onlineLookupOverride = nil
                    result = (String(format: loc.t("cheats.fetch.done"), outcome.receipt.entryCount), true)
                    return
                }
                switch outcome.receipt.statusKind {
                case .preservedUser:
                    if let preview {
                        cachedOnlineCandidate = preview
                        onlineLookupOverride = nil
                        activePreview = preview
                    } else if outcome.cheatSlipsStatus == .availableNeedsToken, outcome.cheatSlipsCount > 0 {
                        cachedOnlineCandidate = nil
                        onlineLookupOverride = .notFound
                        result = (String(format: loc.t("cheats.fetch.cheatSlipsAvailableTitle"), outcome.cheatSlipsCount), false)
                    } else if outcome.cheatSlipsStatus == .tokenInvalid {
                        cachedOnlineCandidate = nil
                        onlineLookupOverride = .notFound
                        result = (loc.t("cheats.fetch.cheatSlipsTokenInvalid"), false)
                    } else if outcome.cheatSlipsStatus == .rateLimited {
                        cachedOnlineCandidate = nil
                        onlineLookupOverride = .notFound
                        result = (loc.t("cheats.fetch.cheatSlipsRateLimited"), false)
                    } else if outcome.onlineLookupStatus == .notFound {
                        cachedOnlineCandidate = nil
                        onlineLookupOverride = .notFound
                        result = (loc.t("cheats.fetch.preservedNotFound"), false)
                    } else if outcome.onlineLookupStatus == .offline {
                        cachedOnlineCandidate = nil
                        onlineLookupOverride = .offline
                        result = (loc.t("cheats.fetch.preservedOffline"), false)
                    } else {
                        result = (loc.t("cheats.fetch.statusPreserved"), true)
                    }
                case .fetched:
                    cachedOnlineCandidate = nil
                    onlineLookupOverride = nil
                    result = (String(format: loc.t("cheats.fetch.done"), outcome.receipt.entryCount), true)
                case .notFound:
                    cachedOnlineCandidate = nil
                    onlineLookupOverride = nil
                    if outcome.cheatSlipsStatus == .availableNeedsToken, outcome.cheatSlipsCount > 0 {
                        result = (String(format: loc.t("cheats.fetch.cheatSlipsAvailableTitle"), outcome.cheatSlipsCount), false)
                    } else if outcome.cheatSlipsStatus == .tokenInvalid {
                        result = (loc.t("cheats.fetch.cheatSlipsTokenInvalid"), false)
                    } else if outcome.cheatSlipsStatus == .rateLimited {
                        result = (loc.t("cheats.fetch.cheatSlipsRateLimited"), false)
                    } else if outcome.otherAvailableBuildCount > 0 {
                        result = (String(format: loc.t("cheats.fetch.detailNotFoundOtherBuilds"), outcome.otherAvailableBuildCount), false)
                    } else {
                        result = (loc.t("cheats.fetch.statusNotFound"), false)
                    }
                case .offline, .none:
                    cachedOnlineCandidate = nil
                    onlineLookupOverride = nil
                    if outcome.cheatSlipsStatus == .availableNeedsToken, outcome.cheatSlipsCount > 0 {
                        result = (String(format: loc.t("cheats.fetch.cheatSlipsAvailableTitle"), outcome.cheatSlipsCount), false)
                    } else if outcome.cheatSlipsStatus == .tokenInvalid {
                        result = (loc.t("cheats.fetch.cheatSlipsTokenInvalid"), false)
                    } else if outcome.cheatSlipsStatus == .rateLimited {
                        result = (loc.t("cheats.fetch.cheatSlipsRateLimited"), false)
                    } else {
                        result = (loc.t("cheats.fetch.statusOffline"), false)
                    }
                }
                fetchFailurePrompt = Self.failurePrompt(
                    for: outcome,
                    showingPreview: preview != nil,
                    hasConfiguredToken: tokenConfigured
                )
            }
        }
    }

    func applyOnlinePreview(_ preview: CheatOnlinePreview, mergeOnly: Bool) {
        guard let cheatFiles, let game else { return }
        actionGeneration &+= 1
        let gen = actionGeneration
        let targetID = game.id
        let folder = cheatFiles.folder
        activePreview = nil
        busy = true
        result = nil
        Task.detached(priority: .userInitiated) {
            let outcomeResult: Result<CheatWriteOutcome, Error> = Result {
                if mergeOnly {
                    try CheatFetcher.mergeMissingEntries(
                        localText: preview.localText,
                        onlineText: preview.onlineText,
                        into: folder,
                        buildID: preview.buildID,
                        titleID: preview.titleID,
                        sources: preview.sources
                    )
                } else {
                    try CheatFetcher.replaceWithOnline(
                        onlineText: preview.onlineText,
                        into: folder,
                        buildID: preview.buildID,
                        titleID: preview.titleID,
                        sources: preview.sources
                    )
                }
            }
            await MainActor.run {
                guard actionGeneration == gen, self.game?.id == targetID else { return }
                busy = false
                switch outcomeResult {
                case .success(let written):
                    cachedOnlineCandidate = nil
                    onlineLookupOverride = nil
                    fetchReceipt = written.receipt
                    refresh()
                    let key = mergeOnly ? "cheats.fetch.mergedDone" : "cheats.fetch.replacedDone"
                    let count = mergeOnly ? written.addedCount : written.totalEntryCount
                    result = (String(format: loc.t(key), count, written.backupFileName), true)
                case .failure(let error):
                    result = (String(format: loc.t("cheats.writeFailed"), error.localizedDescription), false)
                }
            }
        }
    }
}
