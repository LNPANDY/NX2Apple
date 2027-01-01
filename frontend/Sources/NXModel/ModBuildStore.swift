import Combine
import Foundation
import NXCore

/// One build at a time in Launch options. Reading the recipe and consenting to it are separate actions.
@MainActor package final class ModBuildStore: ObservableObject {
    package struct Request: Identifiable {
        package let recipe: ModRecipe
        let game: ModGame
        package let id = UUID()
    }

    @Published package private(set) var request: Request?
    @Published package private(set) var active: String?
    @Published package private(set) var failure: (name: String, message: String)?
    private var task: Task<Void, Never>?
    package init() {}

    @discardableResult
    package func prepare(_ folder: URL, game: ModGame, log: BuildLog, loc: Localizer) -> Task<Void, Never>? {
        guard active == nil, request == nil else { return nil }
        let name = folder.lastPathComponent
        failure = nil
        active = name
        task = Task {
            defer { active = nil; task = nil }
            do {
                let recipe = try await Task.detached { try ModRecipe(folder: folder) }.value
                try Task.checkCancellation()
                request = Request(recipe: recipe, game: game)
            } catch { report(error, name: name, log: log, loc: loc) }
        }
        return task
    }

    @discardableResult
    package func confirm(_ id: UUID, builder: ModBuilding, python: String, log: BuildLog, loc: Localizer) -> Task<Void, Never>? {
        guard let request, request.id == id, active == nil else { return nil }
        self.request = nil
        let name = request.recipe.folder.lastPathComponent
        active = name
        task = Task {
            defer { active = nil; task = nil }
            do {
                try await builder.build(request.recipe, game: request.game, python: python)
                log.append("\n\(name) — \(loc.t("launch.modBuilt"))\n")
            } catch { report(error, name: name, log: log, loc: loc) }
        }
        return task
    }

    package func cancel() {
        request = nil
        task?.cancel()
    }

    private func report(_ error: Error, name: String, log: BuildLog, loc: Localizer) {
        let message: String
        switch error {
        case is CancellationError: message = loc.t("launch.modCancelled")
        case ModBuildError.recipe: message = loc.t("launch.modRecipeError")
        case ModBuildError.script: message = loc.t("launch.modScriptError")
        case ModBuildError.changed: message = loc.t("launch.modChanged")
        case ModBuildError.image: message = loc.t("launch.modImageError")
        case ModBuildError.missing(let path): message = String(format: loc.t("launch.modMissing"), path)
        case ModBuildError.python: message = loc.t("launch.modPythonError")
        case ModBuildError.failed(let status, let line):
            message = String(format: loc.t("launch.modFailed"), status, line)
        case ModBuildError.output: message = loc.t("launch.modOutputError")
        case ModBuildError.publish: message = loc.t("launch.modPublishError")
        default: message = error.localizedDescription
        }
        log.append("\n\(name) — \(message)\n")
        if !(error is CancellationError) { failure = (name, message) }
    }
}
