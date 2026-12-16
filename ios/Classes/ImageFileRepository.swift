import Foundation

/// Mirrors `ImageFileRepository` on Android: session files live under
/// `caches/camera_session/{pending,confirmed}`.
final class ImageFileRepository {
    private let rootDir: URL
    private let pendingDir: URL
    private let confirmedDir: URL

    init() {
        let caches = FileManager.default.urls(
            for: .cachesDirectory,
            in: .userDomainMask,
        ).first!
        rootDir = caches.appendingPathComponent("camera_session", isDirectory: true)
        pendingDir = rootDir.appendingPathComponent("pending", isDirectory: true)
        confirmedDir = rootDir.appendingPathComponent("confirmed", isDirectory: true)
    }

    func prepareCaptureSession() {
        try? FileManager.default.removeItem(at: pendingDir)
        try? FileManager.default.createDirectory(
            at: pendingDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(
            at: confirmedDir, withIntermediateDirectories: true)
    }

    func savePending(captureId: String, bytes: Data) throws -> URL {
        try FileManager.default.createDirectory(
            at: pendingDir, withIntermediateDirectories: true)
        let file = pendingDir.appendingPathComponent("\(captureId).jpg")
        try bytes.write(to: file)
        return file
    }

    func confirmCapture(captureId: String, pendingFile: URL) throws -> URL {
        try FileManager.default.createDirectory(
            at: confirmedDir, withIntermediateDirectories: true)
        let confirmedFile = confirmedDir.appendingPathComponent("\(captureId).jpg")
        try? FileManager.default.removeItem(at: confirmedFile)
        try FileManager.default.moveItem(at: pendingFile, to: confirmedFile)
        return confirmedFile
    }

    func discard(_ file: URL) {
        try? FileManager.default.removeItem(at: file)
    }

    func discardAll(_ files: [URL]) {
        files.forEach(discard)
    }

    func clearAllSessionImages() {
        try? FileManager.default.removeItem(at: rootDir)
    }
}
