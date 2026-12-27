import Darwin
import Foundation

/// iCloud can expose either a hidden placeholder or a visible file with no local data.
/// Treat failures to inspect an existing file as errors, never as permission to create it.
enum CloudFileAccess {
    enum CloudFileState { case absent, available, downloading }

    static func ubiquitousDownloadStatus(at file: URL) throws -> URLUbiquitousItemDownloadingStatus? {
        // Use fresh resource values on each poll because URL caches provider metadata.
        try URL(fileURLWithPath: file.path).resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey])
            .ubiquitousItemDownloadingStatus
    }

    static func cloudFileState(
        at file: URL,
        fileManager fm: FileManager,
        downloadStatus: (URL) throws -> URLUbiquitousItemDownloadingStatus?
    ) throws -> CloudFileState {
        var metadata = stat()
        if stat(file.path, &metadata) == 0 {
            if metadata.st_flags & UInt32(SF_DATALESS) != 0 { return .downloading }
            if let status = try downloadStatus(file), status != .current { return .downloading }
            return .available
        }
        guard errno == ENOENT else { throw CocoaError(.fileReadUnknown) }
        let placeholder = DMSyncArchive.iCloudPlaceholderURL(for: file)
        return fm.fileExists(atPath: placeholder.path) ? .downloading : .absent
    }

    static func requestDownload(at file: URL, fileManager fm: FileManager) {
        try? fm.startDownloadingUbiquitousItem(at: file)
        let placeholder = DMSyncArchive.iCloudPlaceholderURL(for: file)
        if fm.fileExists(atPath: placeholder.path) {
            try? fm.startDownloadingUbiquitousItem(at: placeholder)
        }
    }

    static func state(at file: URL, fileManager: FileManager) throws -> CloudFileState {
        try cloudFileState(at: file, fileManager: fileManager, downloadStatus: ubiquitousDownloadStatus)
    }
}
