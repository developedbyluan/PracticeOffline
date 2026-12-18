import AVFoundation
import Foundation
import Observation

/// One shadowing recording saved on the phone.
struct ShadowRecording: Identifiable, Hashable, Sendable {
    let url: URL
    /// When it was recorded, read from the file name.
    let date: Date
    /// bytes
    let size: Int64
    var id: URL { url }
}

/// The shadowing recordings, kept on this phone only (never uploaded), one folder per
/// lesson: Documents/recordings/<mediaId>/<yyyyMMdd-HHmmss>.mov.
@MainActor @Observable
final class ShadowRecordings {
    static let shared = ShadowRecordings()

    /// Bumped on every change, so views showing a list or a count read it again.
    private(set) var version = 0

    private nonisolated static let root = URL.documentsDirectory.appending(path: "recordings", directoryHint: .isDirectory)

    private init() {}

    private nonisolated static func folder(mediaId: Int) -> URL {
        root.appending(path: "\(mediaId)", directoryHint: .isDirectory)
    }

    private nonisolated static func nameFormatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter
    }

    /// Where a new recording for this lesson goes. Creates the folder.
    func newFileURL(mediaId: Int) throws -> URL {
        let folder = Self.folder(mediaId: mediaId)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appending(path: Self.nameFormatter().string(from: .now) + ".mov")
    }

    /// This lesson's recordings, newest first. Reading `version` makes a view update on changes.
    func list(mediaId: Int) -> [ShadowRecording] {
        _ = version
        let formatter = Self.nameFormatter()
        let files = (try? FileManager.default.contentsOfDirectory(
            at: Self.folder(mediaId: mediaId), includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return files
            .filter { $0.pathExtension == "mov" }
            .compactMap { url in
                guard let date = formatter.date(from: url.deletingPathExtension().lastPathComponent) else { return nil }
                let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap { $0 } ?? 0
                return ShadowRecording(url: url, date: date, size: Int64(size))
            }
            .sorted { $0.date > $1.date }
    }

    func count(mediaId: Int) -> Int { list(mediaId: mediaId).count }

    /// A new recording finished saving.
    func added() { version += 1 }

    func delete(_ recording: ShadowRecording) {
        try? FileManager.default.removeItem(at: recording.url)
        version += 1
    }

    /// Every recording on the phone (used when the account is deleted).
    func deleteAll() {
        try? FileManager.default.removeItem(at: Self.root)
        version += 1
    }

    /// seconds
    @concurrent
    nonisolated static func duration(of url: URL) async -> Double {
        guard let time = try? await AVURLAsset(url: url).load(.duration) else { return 0 }
        return time.seconds.isFinite ? time.seconds : 0
    }
}
