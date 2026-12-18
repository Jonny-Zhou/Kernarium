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
                + (flavor == .full ? "andarium-lite-1" : "andarium-lite-3"))!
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
        case stalled

        var errorDescription: String? {
            switch self {
            case .http(let code, let file):
                String(localized: "Downloading \(file) failed (HTTP \(code))")
            case .checksumMismatch:
                String(localized: "The system image did not pass verification. Please try again.")
            case .stalled:
                String(localized: "The download stalled. Check your connection and try again.")
            }
        }
    }

    /// What a download reports while it runs: how far, how fast, how much
    /// longer, and a note where the person should see one (a resume, a
    /// fallback to a direct download, verification).
    struct DownloadProgress: Sendable {
        var fraction: Double
        var bytesDone: Int64
        var bytesTotal: Int64
        var bytesPerSecond: Double
        var etaSeconds: Double? = nil
        var note: String? = nil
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
        progress: @escaping @Sendable (DownloadProgress) -> Void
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
        progress(DownloadProgress(fraction: 0.02, bytesDone: 0, bytesTotal: 0, bytesPerSecond: 0))
        // Root rides along where the manifest carries it; a partial root
        // is no root, and the release still boots without it.
        if let root = RootRelease(
            manifest: try Data(contentsOf: folder.appendingPathComponent(SystemFolder.manifest)))
        {
            try await fetchLarge(
                asset: rootBootAsset, flavor: flavor,
                to: folder.appendingPathComponent(RootRelease.bootImage))
            try await fetchLarge(
                asset: rootApkAsset, flavor: flavor,
                to: folder.appendingPathComponent(root.apkPath))
        }
        try await fetchLarge(
            asset: systemDiskAsset, flavor: flavor,
            to: folder.appendingPathComponent(SystemFolder.systemDisk)
        ) { engine in
            progress(
                DownloadProgress(
                    fraction: 0.02 + 0.96 * engine.fraction,
                    bytesDone: engine.bytesDone, bytesTotal: engine.bytesTotal,
                    bytesPerSecond: engine.bytesPerSecond, etaSeconds: engine.etaSeconds,
                    note: engine.note))
        }
        progress(
            DownloadProgress(
                fraction: 0.99, bytesDone: 0, bytesTotal: 0, bytesPerSecond: 0,
                note: String(localized: "Verifying the system image…")))
        let release = try SystemFolder.release(in: folder)
        let digest = try sha256(of: folder.appendingPathComponent(SystemFolder.systemDisk))
        guard digest == release.identity.systemDiskSHA256.lowercased() else {
            throw DownloadError.checksumMismatch
        }
        try flavor.rawValue.write(
            to: folder.appendingPathComponent(flavorMarker), atomically: true, encoding: .utf8)
        chosenFlavor = flavor
        progress(DownloadProgress(fraction: 1, bytesDone: 0, bytesTotal: 0, bytesPerSecond: 0))
        return folder
    }

    private static func fetch(
        asset: String, flavor: SystemFlavor, to destination: URL
    ) async throws {
        let url = baseURL(for: flavor).appendingPathComponent(asset)
        let (temp, response) = try await URLSession.shared.download(from: url)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw DownloadError.http((response as? HTTPURLResponse)?.statusCode ?? -1, asset)
        }
        let manager = FileManager.default
        try? manager.removeItem(at: destination)
        try manager.moveItem(at: temp, to: destination)
    }

    /// A large asset through the ranged engine: many connections, each
    /// fetching 1 MB pieces into a partial file beside the destination,
    /// resumable across launches through a piece map. A server that
    /// refuses ranges, or a ranged run that receives nothing, falls back
    /// to one direct download and says so in the progress note.
    private static func fetchLarge(
        asset: String, flavor: SystemFlavor, to destination: URL,
        progress: (@Sendable (DownloadProgress) -> Void)? = nil
    ) async throws {
        let url = baseURL(for: flavor).appendingPathComponent(asset)
        let engine = RangedDownloader(asset: asset)
        do {
            try await engine.download(url: url, to: destination, progress: progress)
        } catch is CancellationError {
            throw CancellationError()
        } catch RangedDownloader.Failure.rangesUnsupported {
            progress?(
                DownloadProgress(
                    fraction: 0, bytesDone: 0, bytesTotal: 0, bytesPerSecond: 0,
                    note: String(
                        localized: "Segmented download stalled; switched to a direct download.")))
            try await engine.downloadDirect(url: url, to: destination, progress: progress)
        }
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

    /// Many connections fetching 1 MB pieces of one file into a partial
    /// file, each piece written at its offset. Connections ramp from 4
    /// toward 32 while throughput keeps rising, a piece that goes quiet
    /// for 5 seconds is retried on another connection, and the piece map
    /// beside the partial file makes an interrupted run resume where it
    /// stopped. The sessions are a pool, so pieces ride separate TCP
    /// connections instead of multiplexing onto one.
    final class RangedDownloader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        enum Failure: Error {
            case rangesUnsupported
        }

        private let asset: String
        private let chunkSize: Int64 = 1 << 20
        private let maxWorkers = 32

        private let lock = NSLock()
        private var total: Int64 = 0
        private var done: [Bool] = []
        private var claimed: Set<Int> = []
        private var inFlight: [Int: Flight] = [:]
        private var attempts: [Int: Int] = [:]
        private var bytesDone: Int64 = 0
        private var targetWorkers = 4
        private var activeWorkers = 0
        private var failure: Error?
        private var startedAt = Date()
        private var lastByteAt = Date()
        private var speedEMA: Double = 0
        private var lastSpeedSample = (at: Date(), bytes: Int64(0))
        private var windowBaseline: Double = 0
        private var windowStart = Date()
        private var windowBytes: Int64 = 0
        private var mapDirty = false
        private var lastMapSave = Date()
        private var resumed = false
        private var initialBytes: Int64 = 0
        private var finished = false

        private var sessions: [URLSession] = []
        private var sessionCursor = 0
        private var fileHandle: FileHandle?
        private var partialURL: URL?
        private var mapURL: URL?
        private var progressHandler: (@Sendable (DownloadProgress) -> Void)?

        private struct Flight {
            var task: URLSessionDataTask
            var buffer: Data
            var expected: Int64
            var lastByteAt: Date
            var continuation: CheckedContinuation<Data, Error>
        }

        private struct PieceMap: Codable {
            var total: Int64
            var chunkSize: Int64
            var done: [Bool]
        }

        init(asset: String) {
            self.asset = asset
            super.init()
        }

        // MARK: Entry points

        func download(
            url: URL, to destination: URL,
            progress: (@Sendable (DownloadProgress) -> Void)?
        ) async throws {
            progressHandler = progress
            let total = try await probe(url: url)
            try prepare(destination: destination, total: total)
            defer { teardown() }
            if resumed {
                emit(note: String(localized: "Resuming the earlier download."))
            }
            try await run(url: url)
            try finish(destination: destination)
        }

        /// One direct download, the fallback where ranges fail: still
        /// watched, so a silent stall fails visibly instead of hanging.
        func downloadDirect(
            url: URL, to destination: URL,
            progress: (@Sendable (DownloadProgress) -> Void)?
        ) async throws {
            progressHandler = progress
            let delegate = DirectDelegate { [weak self] written, expected in
                guard let self, expected > 0 else { return }
                let speed = self.sampleSpeed(bytes: written)
                progress?(
                    DownloadProgress(
                        fraction: Double(written) / Double(expected),
                        bytesDone: written, bytesTotal: expected,
                        bytesPerSecond: speed,
                        etaSeconds: speed > 0 ? Double(expected - written) / speed : nil,
                        note: String(
                            localized: "Segmented download stalled; switched to a direct download.")))
            }
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 30
            let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
            defer { session.invalidateAndCancel() }
            let task = session.downloadTask(with: url)
            lock.lock()
            startedAt = Date()
            lastByteAt = Date()
            lastSpeedSample = (Date(), 0)
            speedEMA = 0
            lock.unlock()
            let watchdog = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    guard let self else { return }
                    self.lock.lock()
                    let quiet = Date().timeIntervalSince(self.lastByteAt)
                    self.lock.unlock()
                    if quiet > 15 {
                        task.cancel()
                        return
                    }
                }
            }
            defer { watchdog.cancel() }
            let (temp, response) = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    delegate.continuation = continuation
                    task.resume()
                }
            } onCancel: {
                task.cancel()
            }
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                throw DownloadError.http((response as? HTTPURLResponse)?.statusCode ?? -1, asset)
            }
            let manager = FileManager.default
            try? manager.removeItem(at: destination)
            try manager.moveItem(at: temp, to: destination)
        }

        // MARK: Probe and setup

        /// A one-byte range request: its 206 and Content-Range say whether
        /// ranges work and how large the file is. A 200 means the server
        /// ignored the range, which the caller falls back from.
        private func probe(url: URL) async throws -> Int64 {
            var request = URLRequest(url: url)
            request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
            request.timeoutInterval = 30
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 30
            let session = URLSession(configuration: config)
            defer { session.invalidateAndCancel() }
            let (_, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw DownloadError.http(-1, asset)
            }
            if http.statusCode == 200 { throw Failure.rangesUnsupported }
            guard http.statusCode == 206,
                let range = http.value(forHTTPHeaderField: "Content-Range"),
                let totalText = range.split(separator: "/").last,
                let total = Int64(totalText), total > 0
            else {
                throw DownloadError.http(http.statusCode, asset)
            }
            return total
        }

        private func prepare(destination: URL, total: Int64) throws {
            let manager = FileManager.default
            let partial = destination.appendingPathExtension("partial")
            let map = destination.appendingPathExtension("partial.json")
            partialURL = partial
            mapURL = map
            self.total = total
            let count = Int((total + chunkSize - 1) / chunkSize)
            done = [Bool](repeating: false, count: count)
            let partialSize = (try? manager.attributesOfItem(atPath: partial.path))?[.size] as? NSNumber
            if let data = try? Data(contentsOf: map),
                let saved = try? JSONDecoder().decode(PieceMap.self, from: data),
                saved.total == total, saved.chunkSize == chunkSize, saved.done.count == count,
                partialSize?.int64Value == total
            {
                done = saved.done
                resumed = done.contains(true)
            } else {
                try? manager.removeItem(at: partial)
                manager.createFile(atPath: partial.path, contents: nil)
                let handle = try FileHandle(forWritingTo: partial)
                try handle.truncate(atOffset: UInt64(total))
                try handle.close()
            }
            bytesDone = done.enumerated().reduce(Int64(0)) { sum, entry in
                entry.element ? sum + chunkLength(entry.offset) : sum
            }
            fileHandle = try FileHandle(forWritingTo: partial)
            sessions = (0..<8).map { _ in makeSession() }
            startedAt = Date()
            lastByteAt = Date()
            windowStart = Date()
            windowBytes = bytesDone
            initialBytes = bytesDone
            lastSpeedSample = (Date(), bytesDone)
            lastMapSave = Date()
        }

        private func teardown() {
            if !finished { saveMap() }
            lock.lock()
            let flights = inFlight
            inFlight = [:]
            lock.unlock()
            for flight in flights.values { flight.task.cancel() }
            for session in sessions { session.invalidateAndCancel() }
            sessions = []
            try? fileHandle?.close()
            fileHandle = nil
        }

        private func finish(destination: URL) throws {
            try? fileHandle?.synchronize()
            try? fileHandle?.close()
            fileHandle = nil
            guard let partial = partialURL, let map = mapURL else { return }
            let manager = FileManager.default
            try? manager.removeItem(at: destination)
            try manager.moveItem(at: partial, to: destination)
            try? manager.removeItem(at: map)
            finished = true
        }

        // MARK: The run

        private func run(url: URL) async throws {
            let coordinator = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    guard let self else { return }
                    self.tick()
                }
            }
            defer { coordinator.cancel() }
            await withTaskGroup(of: Void.self) { group in
                for _ in 0..<maxWorkers {
                    group.addTask { [weak self] in
                        await self?.worker(url: url)
                    }
                }
            }
            lock.lock()
            let failure = self.failure
            let complete = done.allSatisfy { $0 }
            lock.unlock()
            if Task.isCancelled { throw CancellationError() }
            if let failure { throw failure }
            guard complete else { throw DownloadError.stalled }
        }

        private func worker(url: URL) async {
            while !Task.isCancelled {
                lock.lock()
                if failure != nil {
                    lock.unlock()
                    return
                }
                if done.allSatisfy({ $0 }) {
                    lock.unlock()
                    return
                }
                guard activeWorkers < targetWorkers, let chunk = claimChunkLocked() else {
                    lock.unlock()
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    continue
                }
                activeWorkers += 1
                lock.unlock()
                await fetchChunk(chunk, url: url)
                lock.lock()
                activeWorkers -= 1
                lock.unlock()
            }
        }

        /// The next piece nobody holds, marked claimed at once so two
        /// workers never fetch the same piece.
        private func claimChunkLocked() -> Int? {
            for index in done.indices where !done[index] && !claimed.contains(index) {
                claimed.insert(index)
                return index
            }
            return nil
        }

        private func fetchChunk(_ chunk: Int, url: URL) async {
            let start = Int64(chunk) * chunkSize
            let length = chunkLength(chunk)
            var request = URLRequest(url: url)
            request.setValue("bytes=\(start)-\(start + length - 1)", forHTTPHeaderField: "Range")
            request.timeoutInterval = 30
            lock.lock()
            let session = sessions[sessionCursor % sessions.count]
            sessionCursor += 1
            lock.unlock()
            do {
                let data = try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { continuation in
                        let task = session.dataTask(with: request)
                        self.lock.lock()
                        self.inFlight[chunk] = Flight(
                            task: task, buffer: Data(), expected: length,
                            lastByteAt: Date(), continuation: continuation)
                        self.lock.unlock()
                        task.resume()
                    }
                } onCancel: { [weak self] in
                    guard let self else { return }
                    self.lock.lock()
                    let task = self.inFlight[chunk]?.task
                    self.lock.unlock()
                    task?.cancel()
                }
                writeChunk(data, at: start)
                lock.lock()
                done[chunk] = true
                claimed.remove(chunk)
                bytesDone += length
                mapDirty = true
                lock.unlock()
                emit()
            } catch {
                lock.lock()
                claimed.remove(chunk)
                lock.unlock()
                if Task.isCancelled { return }
                lock.lock()
                if case Failure.rangesUnsupported = error {
                    if failure == nil { failure = error }
                    lock.unlock()
                    return
                }
                let attempt = (attempts[chunk] ?? 0) + 1
                attempts[chunk] = attempt
                if attempt > 5, failure == nil {
                    failure = (error as? DownloadError) ?? DownloadError.stalled
                }
                lock.unlock()
                if attempt <= 5 {
                    let backoff = [2.0, 4, 8, 16, 16][attempt - 1]
                    try? await Task.sleep(nanoseconds: UInt64(backoff * 1_000_000_000))
                }
            }
        }

        private func writeChunk(_ data: Data, at offset: Int64) {
            lock.lock()
            defer { lock.unlock() }
            guard let fileHandle else { return }
            try? fileHandle.seek(toOffset: UInt64(offset))
            try? fileHandle.write(contentsOf: data)
        }

        /// Twice a second: ramp the connection count on the 2-second
        /// throughput windows, cancel pieces gone quiet, persist the map,
        /// and report progress. A ranged run that has received nothing
        /// 10 seconds in gives up to the direct fallback.
        private func tick() {
            lock.lock()
            let now = Date()
            let received = bytesDone + inFlight.values.reduce(Int64(0)) { $0 + Int64($1.buffer.count) }
            let speed = sampleSpeedLocked(bytes: received, now: now)
            if now.timeIntervalSince(windowStart) >= 2 {
                let window = now.timeIntervalSince(windowStart)
                let throughput = Double(received - windowBytes) / window
                if windowBaseline == 0 {
                    windowBaseline = throughput
                } else if throughput > windowBaseline * 1.05, targetWorkers < maxWorkers {
                    targetWorkers = min(maxWorkers, targetWorkers * 2)
                    windowBaseline = throughput
                } else if throughput < windowBaseline * 0.5, targetWorkers > 4 {
                    targetWorkers = max(4, targetWorkers / 2)
                    windowBaseline = throughput
                }
                windowStart = now
                windowBytes = received
            }
            for (chunk, flight) in inFlight where now.timeIntervalSince(flight.lastByteAt) > 5 {
                _ = chunk
                flight.task.cancel()
            }
            if received == initialBytes, now.timeIntervalSince(startedAt) > 10, failure == nil {
                failure = Failure.rangesUnsupported
                for flight in inFlight.values { flight.task.cancel() }
            }
            if mapDirty, now.timeIntervalSince(lastMapSave) >= 3 {
                saveMapLocked()
                lastMapSave = now
            }
            lock.unlock()
            emit(speed: speed)
        }

        private func sampleSpeed(bytes: Int64) -> Double {
            lock.lock()
            defer { lock.unlock() }
            lastByteAt = Date()
            return sampleSpeedLocked(bytes: bytes, now: Date())
        }

        private func sampleSpeedLocked(bytes: Int64, now: Date) -> Double {
            let elapsed = now.timeIntervalSince(lastSpeedSample.at)
            guard elapsed >= 0.4 else { return speedEMA }
            let instant = Double(bytes - lastSpeedSample.bytes) / elapsed
            speedEMA = speedEMA == 0 ? instant : speedEMA * 0.6 + instant * 0.4
            lastSpeedSample = (now, bytes)
            return speedEMA
        }

        private func emit(note: String? = nil, speed: Double? = nil) {
            lock.lock()
            let received = bytesDone + inFlight.values.reduce(Int64(0)) { $0 + Int64($1.buffer.count) }
            let currentSpeed = speed ?? speedEMA
            let total = self.total
            lock.unlock()
            guard total > 0 else { return }
            progressHandler?(
                DownloadProgress(
                    fraction: Double(received) / Double(total),
                    bytesDone: received, bytesTotal: total,
                    bytesPerSecond: currentSpeed,
                    etaSeconds: currentSpeed > 0 ? Double(total - received) / currentSpeed : nil,
                    note: note))
        }

        private func saveMap() {
            lock.lock()
            saveMapLocked()
            lock.unlock()
        }

        private func saveMapLocked() {
            guard let mapURL else { return }
            let map = PieceMap(total: total, chunkSize: chunkSize, done: done)
            if let data = try? JSONEncoder().encode(map) {
                try? data.write(to: mapURL, options: .atomic)
            }
            try? fileHandle?.synchronize()
            mapDirty = false
        }

        private func chunkLength(_ chunk: Int) -> Int64 {
            min(chunkSize, total - Int64(chunk) * chunkSize)
        }

        private func makeSession() -> URLSession {
            let config = URLSessionConfiguration.ephemeral
            config.httpMaximumConnectionsPerHost = 4
            config.timeoutIntervalForRequest = 30
            config.waitsForConnectivity = false
            return URLSession(configuration: config, delegate: self, delegateQueue: nil)
        }

        // MARK: URLSessionDataDelegate

        func urlSession(
            _ session: URLSession, dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            guard let http = response as? HTTPURLResponse else {
                completionHandler(.cancel)
                return
            }
            if http.statusCode != 206 {
                lock.lock()
                let chunk = inFlight.first { $0.value.task === dataTask }?.key
                if let chunk, let flight = inFlight.removeValue(forKey: chunk) {
                    flight.continuation.resume(
                        throwing: http.statusCode == 200
                            ? Failure.rangesUnsupported
                            : DownloadError.http(http.statusCode, asset))
                }
                lock.unlock()
                completionHandler(.cancel)
                return
            }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            lock.lock()
            if let chunk = inFlight.first(where: { $0.value.task === dataTask })?.key {
                inFlight[chunk]?.buffer.append(data)
                inFlight[chunk]?.lastByteAt = Date()
                lastByteAt = Date()
            }
            lock.unlock()
        }

        func urlSession(
            _ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?
        ) {
            lock.lock()
            guard let chunk = inFlight.first(where: { $0.value.task === task })?.key,
                let flight = inFlight.removeValue(forKey: chunk)
            else {
                lock.unlock()
                return
            }
            lock.unlock()
            if let error {
                flight.continuation.resume(throwing: error)
            } else if Int64(flight.buffer.count) == flight.expected {
                flight.continuation.resume(returning: flight.buffer)
            } else {
                flight.continuation.resume(throwing: DownloadError.stalled)
            }
        }

        /// The direct fallback's progress and completion.
        final class DirectDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
            var continuation: CheckedContinuation<(URL, URLResponse), Error>?
            private let onProgress: @Sendable (Int64, Int64) -> Void

            init(onProgress: @escaping @Sendable (Int64, Int64) -> Void) {
                self.onProgress = onProgress
            }

            func urlSession(
                _ session: URLSession, downloadTask: URLSessionDownloadTask,
                didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                totalBytesExpectedToWrite: Int64
            ) {
                onProgress(totalBytesWritten, totalBytesExpectedToWrite)
            }

            func urlSession(
                _ session: URLSession, downloadTask: URLSessionDownloadTask,
                didFinishDownloadingTo location: URL
            ) {
                let kept = FileManager.default.temporaryDirectory
                    .appendingPathComponent(UUID().uuidString)
                try? FileManager.default.moveItem(at: location, to: kept)
                if let response = downloadTask.response {
                    continuation?.resume(returning: (kept, response))
                } else {
                    continuation?.resume(throwing: DownloadError.stalled)
                }
                continuation = nil
            }

            func urlSession(
                _ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?
            ) {
                if let error {
                    continuation?.resume(throwing: error)
                    continuation = nil
                }
            }
        }
    }
}
