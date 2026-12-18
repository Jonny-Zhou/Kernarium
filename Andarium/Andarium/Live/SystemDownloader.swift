// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import CryptoKit
import Foundation

/// The slim build carries no system image: the first launch downloads it
/// from the fork's release (the slimmed system image, see
/// android/lineage-24/tools/slim-image.py) into Application Support,
/// verifies it, and the next launch boots from there.
enum SystemDownload {
    /// Where the image files are published, one flat asset per file.
    static let baseURL = URL(
        string: "https://github.com/Jonny-Zhou/Kernarium/releases/download/andarium-lite-2")!

    /// The small files, fetched first: the release asset and where it lands
    /// in the system folder.
    static let smallFiles: [(asset: String, path: String)] = [
        ("release-manifest.json", SystemFolder.manifest),
        ("kernel-command-line.txt", SystemFolder.commandLine),
        ("partition-layout.json", SystemFolder.layout),
    ]

    /// The system disk's asset, the one large download.
    static let systemDiskAsset = "system.img"

    /// The root files' assets, fetched when the manifest carries root: the
    /// patched ramdisk and the Magisk app.
    static let rootBootAsset = "init_boot-magisk.img"
    static let rootApkAsset = "magisk.apk"

    /// The downloaded system folder, `Application Support/andarium-system`.
    static var downloadedFolder: URL? {
        guard let support = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return nil }
        return support.appendingPathComponent(SystemFolder.name, isDirectory: true)
    }

    /// The system folder this launch boots from: the downloaded one where
    /// its disk is there, else the bundle's where its disk is there, else
    /// none — the slim build before its first download.
    static func resolveSystemFolder() -> URL? {
        let manager = FileManager.default
        if let downloaded = downloadedFolder,
            manager.fileExists(
                atPath: downloaded.appendingPathComponent(SystemFolder.systemDisk).path)
        {
            return downloaded
        }
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent(SystemFolder.name),
            manager.fileExists(
                atPath: bundled.appendingPathComponent(SystemFolder.systemDisk).path)
        {
            return bundled
        }
        return nil
    }

    /// Whether `folder` is the downloaded one.
    static func isDownloaded(_ folder: URL) -> Bool {
        downloadedFolder?.standardizedFileURL == folder.standardizedFileURL
    }

    /// Removes a downloaded folder that did not verify, so the next
    /// download starts clean.
    static func discardDownloaded() {
        guard let folder = downloadedFolder else { return }
        try? FileManager.default.removeItem(at: folder)
    }

    enum DownloadError: LocalizedError {
        case http(Int, String)
        case checksumMismatch

        var errorDescription: String? {
            switch self {
            case .http(let code, let file):
                String(localized: "Downloading \(file) failed (HTTP \(code))")
            case .checksumMismatch:
                String(localized: "The system image did not pass verification. Please try again.")
            }
        }
    }

    /// Downloads the whole image into the downloaded folder and verifies
    /// it: the layout's declared size (in `SystemFolder.release`) and the
    /// manifest's SHA-256 of the system disk. `progress` reports 0 to 1,
    /// weighted by the system disk, which is nearly all of it.
    static func download(progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        guard let folder = downloadedFolder else { throw DownloadError.http(-1, "directory") }
        let manager = FileManager.default
        for part in ["guest", "boot", "root"] {
            try manager.createDirectory(
                at: folder.appendingPathComponent(part, isDirectory: true),
                withIntermediateDirectories: true)
        }
        for file in smallFiles {
            try await fetch(asset: file.asset, to: folder.appendingPathComponent(file.path))
        }
        progress(0.02)
        // Root rides along where the manifest carries it; a partial root
        // is no root, and the release still boots without it.
        if let root = RootRelease(
            manifest: try Data(contentsOf: folder.appendingPathComponent(SystemFolder.manifest)))
        {
            try await fetch(
                asset: rootBootAsset, to: folder.appendingPathComponent(RootRelease.bootImage))
            try await fetch(asset: rootApkAsset, to: folder.appendingPathComponent(root.apkPath))
        }
        let reporter = ProgressReporter { fraction in progress(0.02 + 0.96 * fraction) }
        try await fetch(
            asset: systemDiskAsset, to: folder.appendingPathComponent(SystemFolder.systemDisk),
            reporter: reporter)
        progress(0.99)
        let release = try SystemFolder.release(in: folder)
        let digest = try sha256(of: folder.appendingPathComponent(SystemFolder.systemDisk))
        guard digest == release.identity.systemDiskSHA256.lowercased() else {
            throw DownloadError.checksumMismatch
        }
        progress(1)
        return folder
    }

    private static func fetch(
        asset: String, to destination: URL, reporter: ProgressReporter? = nil
    ) async throws {
        let url = baseURL.appendingPathComponent(asset)
        let (temp, response) = try await URLSession.shared.download(from: url, delegate: reporter)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw DownloadError.http((response as? HTTPURLResponse)?.statusCode ?? -1, asset)
        }
        let manager = FileManager.default
        try? manager.removeItem(at: destination)
        try manager.moveItem(at: temp, to: destination)
    }

    private static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 1 << 20) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Reports a download task's written fraction.
    final class ProgressReporter: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        private let onProgress: @Sendable (Double) -> Void

        init(onProgress: @escaping @Sendable (Double) -> Void) {
            self.onProgress = onProgress
        }

        func urlSession(
            _ session: URLSession, downloadTask: URLSessionDownloadTask,
            didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
            totalBytesExpectedToWrite: Int64
        ) {
            guard totalBytesExpectedToWrite > 0 else { return }
            onProgress(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
        }

        func urlSession(
            _ session: URLSession, downloadTask: URLSessionDownloadTask,
            didFinishDownloadingTo location: URL
        ) {}
    }
}
