import Foundation

/// Retries a deferred manifest download when the provider does not send another filesystem event.
@MainActor
public final class SwitchDeviceManifestRetry {
    private let delays: [Duration]
    private var folders: [URL] = []
    private var nextAttempt = 0
    private var task: Task<Void, Never>?

    public convenience init() {
        self.init(delays: [.seconds(2), .seconds(4), .seconds(8), .seconds(15)])
    }

    init(delays: [Duration]) {
        self.delays = delays
    }

    deinit {
        task?.cancel()
    }

    public func updateFolders(_ urls: [URL]) {
        let scope = urls.map(\.standardizedFileURL)
        guard scope != folders else { return }
        reset()
        folders = scope
    }

    public func reset() {
        task?.cancel()
        task = nil
        nextAttempt = 0
    }

    public func schedule(_ retry: @escaping @MainActor () async -> Void) {
        guard task == nil, nextAttempt < delays.count else { return }
        let delay = delays[nextAttempt]
        nextAttempt += 1
        task = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.task = nil
            await retry()
        }
    }
}
