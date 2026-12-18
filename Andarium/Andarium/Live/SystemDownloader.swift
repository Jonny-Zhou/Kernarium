// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import CryptoKit
import Foundation

/// The slim build carries no system image: the first launch downloads it
/// from the fork's release into Application Support, verifies it, and the
/// next launch boots from there. A fresh install chooses the full upstream
/// image or the slim one (`SystemFlavor`); an install that already has a
/// guest or an image keeps the full system it had and is never asked.
enum SystemDownload {
    /// Where a flavor's image files are published, one flat asset per file.
    /// The full image is the upstream release's own files, as the first
    /// slim release carried them; the slim image is the second release's.
    static func baseURL(for flavor: SystemFlavor) -> URL {
        URL(
            string: "https://github.com/Jonny-Zhou/Kernarium/releases/download/"
                + (flavor == .full ? "andarium-lite-1" : "andarium-lite-2"))!
    }

    /// The flavor the person chose, kept across launches; the marker file
    /// in the downloaded folder is the record the boot reads.
    static let flavorKey = "andarium.systemFlavor"
    static let flavorMarker = ".flavor"

    static var chosenFlavor: SystemFlavor? {
        get { UserDefaults.standard.string(forKey: flavorKey).flatMap(SystemFlavor.init(rawValue:)) }
        set { UserDefaults.standard.set(newValue?.rawValue, forKey: flavorKey) }
    }

    /// The flavor of the system this launch boots from: the downloaded
    /// folder's marker, else its manifest's release (the slim build's
    /// release id carries the slim suffix), else the bundle's, which is
    /// the full upstream system.
    static func installedFlavor() -> SystemFlavor? {
        let manager = FileManager.default
        if let downloaded = downloadedFolder,
            manager.fileExists(
                atPath: downloaded.appendingPathComponent(SystemFolder.systemDisk).path)
        {
            if let marker = try? String(
                contentsOf: downloaded.appendingPathComponent(flavorMarker), encoding: .utf8),
                let flavor = SystemFlavor(rawValue: marker.trimmingCharacters(in: .whitespacesAndNewlines))
            {
                return flavor
            }
            if let release = try? SystemFolder.release(in: downloaded) {
                return release.identity.releaseID.hasSuffix("-slim2") ? .slim : .full
            }
            return .full
        }
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent(SystemFolder.name),
            manager.fileExists(
                atPath: bundled.appendingPathComponent(SystemFolder.systemDisk).path)
        {
            return .full
        }
        return nil
    }

    /// Whether this install already has a guest or an image, so the first
    /// launch must not ask for a flavor: a downloaded or bundled system
    /// disk, or the guest's own files (its data disk or instance record)
    /// in `Library/Guest`. An overwrite of the full upstream build keeps
    /// the guest's files while its bundled image goes with the old bundle,
    /// which is the case this catches.
    static func hasExistingInstall() -> Bool {
        let manager = FileManager.default
        if resolveSystemFolder() != nil { return true }
        let locations = GuestLocations(directory: AppEntry.guestDirectory())
        // The first release kept system and data in one image (`guest.img`).
        let legacy = ["guest.img", "guest.img.partial"].map {
            locations.directory.appendingPathComponent($0)
        }
        return manager.fileExists(atPath: locations.data.path)
            || manager.fileExists(atPath: locations.instance.path)
            || legacy.contains { manager.fileExists(atPath: $0.path) }
    }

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

    /// The staging folder a flavor switch downloads into, beside the
    /// downloaded folder: the switch lands at the next launch
    /// (`applyPendingSwap`), never under a running guest.
    static var stagingFolder: URL? {
        downloadedFolder?.deletingLastPathComponent()
            .appendingPathComponent(SystemFolder.name + "-staging", isDirectory: true)
    }

    /// Whether a verified flavor switch waits for the next launch.
    static var swapPending: Bool {
        guard let staging = stagingFolder else { return false }
        return FileManager.default.fileExists(
            atPath: staging.appendingPathComponent(flavorMarker).path)
    }

    /// Lands a pending flavor switch before the system folder is resolved:
    /// a staging folder whose marker and disk are there replaces the
    /// downloaded folder; an incomplete staging (a download a kill cut
    /// short) is discarded. The guest's data disk lives elsewhere and is
    /// not touched.
    static func applyPendingSwap() {
        let manager = FileManager.default
        guard let staging = stagingFolder, let downloaded = downloadedFolder else { return }
        guard manager.fileExists(atPath: staging.path) else { return }
        let complete = manager.fileExists(
            atPath: staging.appendingPathComponent(flavorMarker).path)
            && manager.fileExists(
                atPath: staging.appendingPathComponent(SystemFolder.systemDisk).path)
        guard complete else {
            try? manager.removeItem(at: staging)
            return
        }
        let retired = downloaded.deletingLastPathComponent()
            .appendingPathComponent(SystemFolder.name + "-retired", isDirectory: true)
        try? manager.removeItem(at: retired)
        if manager.fileExists(atPath: downloaded.path) {
            guard (try? manager.moveItem(at: downloaded, to: retired)) != nil else { return }
        }
        guard (try? manager.moveItem(at: staging, to: downloaded)) != nil else {
            try? manager.moveItem(at: retired, to: downloaded)
            return
        }
        try? manager.removeItem(at: retired)
    }

    /// Downloads a flavor's whole image into `folder` and verifies it:
    /// the layout's declared size (in `SystemFolder.release`) and the
    /// manifest's SHA-256 of the system disk. The flavor marker is written
    /// last, so its presence means the folder verified. `progress` reports
    /// 0 to 1, weighted by the system disk, which is nearly all of it.
    static func download(
        flavor: SystemFlavor, into folder: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        let manager = FileManager.default
        for part in ["guest", "boot", "root"] {
            try manager.createDirectory(
                at: folder.appendingPathComponent(part, isDirectory: true),
                withIntermediateDirectories: true)
        }
        try? manager.removeItem(at: folder.appendingPathComponent(flavorMarker))
        for file in smallFiles {
            try await fetch(
                asset: file.asset, flavor: flavor,
                to: folder.appendingPathComponent(file.path))
        }
        progress(0.02)
        // Root rides along where the manifest carries it; a partial root
        // is no root, and the release still boots without it.
        if let root = RootRelease(
            manifest: try Data(contentsOf: folder.appendingPathComponent(SystemFolder.manifest)))
        {
            try await fetch(
                asset: rootBootAsset, flavor: flavor,
                to: folder.appendingPathComponent(RootRelease.bootImage))
            try await fetch(
                asset: rootApkAsset, flavor: flavor,
                to: folder.appendingPathComponent(root.apkPath))
        }
        let reporter = ProgressReporter { fraction in progress(0.02 + 0.96 * fraction) }
        try await fetch(
            asset: systemDiskAsset, flavor: flavor,
            to: folder.appendingPathComponent(SystemFolder.systemDisk),
            reporter: reporter)
        progress(0.99)
        let release = try SystemFolder.release(in: folder)
        let digest = try sha256(of: folder.appendingPathComponent(SystemFolder.systemDisk))
        guard digest == release.identity.systemDiskSHA256.lowercased() else {
            throw DownloadError.checksumMismatch
        }
        try flavor.rawValue.write(
            to: folder.appendingPathComponent(flavorMarker), atomically: true, encoding: .utf8)
        chosenFlavor = flavor
        progress(1)
        return folder
    }

    private static func fetch(
        asset: String, flavor: SystemFlavor, to destination: URL,
        reporter: ProgressReporter? = nil
    ) async throws {
        let url = baseURL(for: flavor).appendingPathComponent(asset)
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
