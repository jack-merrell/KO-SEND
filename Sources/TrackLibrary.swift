import Foundation
import ImageIO
import Observation
import UniformTypeIdentifiers

struct LibraryFolder: Codable, Identifiable, Sendable {
    let id: UUID
    var name: String
    var path: String
    var bookmark: Data
    var available: Bool

    var displayName: String {
        SampleFiles.isLibraryFolder(URL(fileURLWithPath: path, isDirectory: true)) ? "Clips" : name
    }
}

struct LibraryLocation: Codable, Hashable, Sendable {
    let folderID: UUID
    let relativePath: String
}

struct LibraryTrack: Codable, Identifiable, Sendable {
    let id: UUID
    var path: String
    var locations: [LibraryLocation]
    var revision: FileRevision
    var available: Bool

    var filename: String {
        let url = URL(fileURLWithPath: path)
        return SampleFiles.contains(url) ? SampleFiles.title(for: url) : url.deletingPathExtension().lastPathComponent
    }
}

struct FileRevision: Codable, Hashable, Sendable {
    let bytes: Int
    let modified: Date

    var key: String { "\(bytes):\(modified.timeIntervalSinceReferenceDate)" }

    init(_ values: URLResourceValues) throws {
        guard let bytes = values.fileSize, let modified = values.contentModificationDate else {
            throw LibraryError.unavailable
        }
        self.bytes = bytes
        self.modified = modified
    }
}

struct LibraryAnalysis: Codable, Sendable {
    static let version = 1

    var title: String?
    var artist: String?
    var artwork: Data?
    var duration: Double?
    var bpm: Int?
    var beatGrid: BeatGrid?
    var failure: String?

    var metadata: TrackMetadata {
        let image = artwork.flatMap { data in
            CGImageSourceCreateWithData(data as CFData, nil)
                .flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
        }
        return TrackMetadata(title: title, artist: artist, artwork: image)
    }

    static func analyze(_ track: LocalTrack) async throws -> (LibraryAnalysis, [Float]) {
        let metadata = await track.readMetadata()
        try Task.checkCancellation()
        let tempo = try track.analyzeTempo()
        let peaks = try track.waveform()
        let analysis = LibraryAnalysis(
            title: metadata?.title, artist: metadata?.artist, artwork: metadata?.artwork.flatMap(thumbnailData),
            duration: track.duration, bpm: tempo?.bpm, beatGrid: tempo?.beatGrid
        )
        return (analysis, peaks)
    }

    private static func thumbnailData(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}

struct LibraryRow: Identifiable, Sendable {
    var track: LibraryTrack
    var analysis: LibraryAnalysis?
    var id: UUID { track.id }
    var title: String { analysis?.title ?? track.filename }

    func titlePrecedes(_ other: LibraryRow) -> Bool {
        let order = title.localizedStandardCompare(other.title)
        if order != .orderedSame { return order == .orderedAscending }
        return track.path < other.track.path
    }
}

struct LibraryDeckTrack: Sendable {
    let id: UUID
    let track: LocalTrack
    let analysis: LibraryAnalysis
    let peaks: [Float]
}

enum LibraryError: LocalizedError {
    case unavailable, folderAccess, folderAlreadyLinked, invalidTrack, changed, catalog(String)

    var errorDescription: String? {
        switch self {
        case .unavailable: "The original file is unavailable. Check its location in Files."
        case .folderAccess: "Choose an accessible folder under On My iPhone in Files."
        case .folderAlreadyLinked: "This folder is already linked. Choose the folder that contains the missing tracks."
        case .invalidTrack: "K.O.—SEND couldn’t read this audio file."
        case .changed: "The file changed. The library will refresh it before it can be loaded."
        case .catalog(let message): "Couldn’t open the local track library. \(message)"
        }
    }
}

// Keep this lease for as long as a deck or decoder needs its original file.
final class LibraryFolderAccess: @unchecked Sendable {
    let url: URL
    private let scoped: Bool

    init(_ url: URL) throws {
        let started = url.startAccessingSecurityScopedResource()
        guard started || url.standardizedFileURL.path.hasPrefix(NSHomeDirectory() + "/") else {
            throw LibraryError.folderAccess
        }
        self.url = url
        scoped = started
    }

    deinit {
        if scoped { url.stopAccessingSecurityScopedResource() }
    }

    static func resolve(_ folder: LibraryFolder) throws -> (LibraryFolderAccess, Bool) {
        var stale = false
        let url = try URL(resolvingBookmarkData: folder.bookmark, bookmarkDataIsStale: &stale)
        return (try LibraryFolderAccess(url), stale)
    }

    static func bookmark(_ url: URL) throws -> LibraryFolder {
        let access = try LibraryFolderAccess(url)
        return try access.read(url) { coordinated in
            let values = try coordinated.resourceValues(forKeys: [.isDirectoryKey, .isUbiquitousItemKey, .volumeIsLocalKey])
            guard values.isDirectory == true, values.isUbiquitousItem != true, values.volumeIsLocal != false else {
                throw LibraryError.folderAccess
            }
            return LibraryFolder(
                id: UUID(), name: coordinated.lastPathComponent, path: coordinated.resolvingSymlinksInPath().path,
                bookmark: try url.bookmarkData(options: .minimalBookmark), available: true
            )
        }
    }

    func read<T>(_ item: URL, _ accessor: (URL) throws -> T) throws -> T {
        var error: NSError?
        var result: Result<T, Error>?
        NSFileCoordinator().coordinate(readingItemAt: item, options: [.withoutChanges], error: &error) { coordinated in
            result = Result { try accessor(coordinated) }
        }
        if let error { throw error }
        guard let result else { throw LibraryError.unavailable }
        return try result.get()
    }
}

private struct ScannedFile: Sendable {
    let path: String
    let location: LibraryLocation
    let revision: FileRevision
}

private struct FolderScan: Sendable {
    var folder: LibraryFolder
    var files: [ScannedFile] = []

    static let fileKeys: Set<URLResourceKey> = [
        .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey,
        .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey
    ]

    static func scan(_ folder: LibraryFolder, discovered: ([ScannedFile]) -> Void) -> FolderScan {
        var result = FolderScan(folder: folder)
        do {
            let (access, stale) = try LibraryFolderAccess.resolve(folder)
            let directory = access.url
            if stale { result.folder.bookmark = try directory.bookmarkData(options: .minimalBookmark) }
            result.folder.name = directory.lastPathComponent
            result.folder.path = directory.resolvingSymlinksInPath().path
            result.files = try access.read(directory) { coordinated in
                guard try coordinated.resourceValues(forKeys: [.isDirectoryKey, .isUbiquitousItemKey]).isDirectory == true,
                      try coordinated.resourceValues(forKeys: [.isUbiquitousItemKey]).isUbiquitousItem != true else {
                    throw LibraryError.folderAccess
                }
                var enumerationError: Error?
                guard let items = FileManager.default.enumerator(
                    at: coordinated, includingPropertiesForKeys: Array(fileKeys),
                    options: [.skipsHiddenFiles, .skipsPackageDescendants],
                    errorHandler: { _, error in enumerationError = error; return false }
                ) else { throw LibraryError.folderAccess }
                let prefix = coordinated.standardizedFileURL.path + "/"
                let canonicalRoot = coordinated.resolvingSymlinksInPath()
                var files: [ScannedFile] = []
                var batch: [ScannedFile] = []
                for case let url as URL in items {
                    guard LocalTrack.formats.contains(url.pathExtension.lowercased()),
                          let values = try? url.resourceValues(forKeys: fileKeys),
                          values.isRegularFile == true, values.isSymbolicLink != true,
                          values.isUbiquitousItem != true || values.ubiquitousItemDownloadingStatus == .current,
                          let revision = try? FileRevision(values) else { continue }
                    let path = url.standardizedFileURL.path
                    guard path.hasPrefix(prefix) else { continue }
                    let relativePath = String(path.dropFirst(prefix.count))
                    batch.append(ScannedFile(path: canonicalRoot.appendingPathComponent(relativePath).path, location: .init(
                        folderID: folder.id, relativePath: relativePath
                    ), revision: revision))
                    if batch.count == 120 {
                        discovered(batch)
                        files.append(contentsOf: batch)
                        batch.removeAll(keepingCapacity: true)
                    }
                }
                if let enumerationError { throw enumerationError }
                discovered(batch)
                files.append(contentsOf: batch)
                return files
            }
            result.folder.available = true
        } catch {
            result.folder.available = false
        }
        return result
    }
}

private enum ScanEvent: Sendable {
    case discovered(LibraryFolder, [ScannedFile])
    case finished(original: LibraryFolder, scan: FolderScan)

    static func stream(for folders: [LibraryFolder]) -> AsyncStream<ScanEvent> {
        AsyncStream { continuation in
            let worker = Task.detached(priority: .utility) {
                for folder in folders {
                    guard !Task.isCancelled else { break }
                    let scan = FolderScan.scan(folder) { files in
                        if !files.isEmpty { continuation.yield(.discovered(folder, files)) }
                    }
                    continuation.yield(.finished(original: folder, scan: scan))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in worker.cancel() }
        }
    }
}

@MainActor @Observable
final class TrackLibrary {
    private(set) var folders: [LibraryFolder] = []
    private(set) var rows: [LibraryRow] = []
    private(set) var manualOrder: [UUID] = []
    private(set) var isScanning = false
    private(set) var isAnalyzing = false
    private(set) var prioritizing: Set<UUID> = []
    private(set) var issue: String?

    @ObservationIgnored private let database: LibraryDatabase
    @ObservationIgnored private var rowByID: [UUID: Int] = [:]
    @ObservationIgnored private var loaded = false
    @ObservationIgnored private var refreshPending = false
    @ObservationIgnored private var refreshWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var availabilityRefreshNeeded = false
    @ObservationIgnored private var analysisTask: Task<(LibraryAnalysis, [Float]), Error>?
    @ObservationIgnored private var analyzingID: UUID?
    @ObservationIgnored private var analysisLoop: Task<Void, Never>?
    @ObservationIgnored private var pendingLoads: [UUID: [CheckedContinuation<LibraryDeckTrack, Error>]] = [:]
    @ObservationIgnored private var loadOrder: [UUID] = []

    init(directory: URL? = nil) {
        database = LibraryDatabase(directory: directory)
    }

    func clearIssue() { issue = nil }

    var rowsInManualOrder: [LibraryRow] {
        let ranks = Dictionary(uniqueKeysWithValues: manualOrder.enumerated().map { ($0.element, $0.offset) })
        return rows.sorted { lhs, rhs in
            let left = ranks[lhs.id] ?? Int.max
            let right = ranks[rhs.id] ?? Int.max
            return left == right ? lhs.titlePrecedes(rhs) : left < right
        }
    }

    func tracksFollowing(_ id: UUID) -> [UUID] {
        let ordered = rowsInManualOrder
        guard let index = ordered.firstIndex(where: { $0.id == id }) else { return [] }
        return ordered.dropFirst(index + 1).compactMap { row in
            row.track.available && row.analysis?.failure == nil ? row.id : nil
        }
    }

    func saveManualOrder(_ order: [UUID]) async -> Bool {
        let currentOrder = order.filter { rowByID[$0] != nil }
        do {
            try await database.saveManualOrder(currentOrder)
            manualOrder = currentOrder
            return true
        } catch {
            issue = "Couldn't save track order. \(error.localizedDescription)"
            return false
        }
    }

    func addFolder(_ url: URL, replacing id: UUID? = nil) async {
        do {
            try await ensureLoaded()
            let existingFolders = folders
            let (selected, matchingBookmark) = try await Task.detached(priority: .userInitiated) {
                let selected = try LibraryFolderAccess.bookmark(url)
                // Bookmarks can follow a folder to a new path while the stored catalog still has the old path.
                let match = existingFolders.first { existing in
                    guard let (access, _) = try? LibraryFolderAccess.resolve(existing) else { return false }
                    return access.url.resolvingSymlinksInPath().path == selected.path
                }
                return (selected, match)
            }.value
            var folder = selected
            if let existing = folders.first(where: {
                $0.path == folder.path || ($0.id == matchingBookmark?.id && $0.bookmark == matchingBookmark?.bookmark)
            }), existing.id != id {
                // Keep both existing folder IDs intact if a relink points at a different linked folder.
                guard id == nil else { throw LibraryError.folderAlreadyLinked }
                folder = LibraryFolder(id: existing.id, name: folder.name, path: folder.path,
                                       bookmark: folder.bookmark, available: true)
            } else if let id {
                folder = LibraryFolder(id: id, name: folder.name, path: folder.path,
                                       bookmark: folder.bookmark, available: true)
            }
            let previous = folders.first { $0.id == folder.id }
            if let index = folders.firstIndex(where: { $0.id == folder.id }) {
                folders[index] = folder
            } else {
                folders.append(folder)
            }
            do {
                try await database.save(folder)
            } catch {
                if let index = indexOfCurrentFolder(folder) {
                    if let previous { folders[index] = previous } else { folders.remove(at: index) }
                }
                throw error
            }
            await refresh()
        } catch {
            issue = error.localizedDescription
        }
    }

    func refresh() async {
        if isScanning {
            refreshPending = true
            await withCheckedContinuation { refreshWaiters.append($0) }
            return
        }
        isScanning = true
        defer {
            isScanning = false
            startAnalysis()
            let waiters = refreshWaiters
            refreshWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }
        do {
            try await ensureLoaded()
            repeat {
                refreshPending = false
                var scans: [FolderScan] = []
                for await event in ScanEvent.stream(for: folders) {
                    switch event {
                    case .discovered(let folder, let files):
                        guard indexOfCurrentFolder(folder) != nil else { continue }
                        merge([FolderScan(folder: folder, files: files)], completed: false)
                    case .finished(let original, let scan):
                        guard let index = indexOfCurrentFolder(original) else { continue }
                        folders[index] = scan.folder
                        scans.append(scan)
                    }
                }
                merge(scans.filter { indexOfCurrentFolder($0.folder) != nil }, completed: true)
                try await database.saveScan(folders: folders, tracks: rows.map(\.track))
            } while refreshPending
        } catch {
            issue = error.localizedDescription
        }
    }

    func load(_ id: UUID) async throws -> LibraryDeckTrack {
        guard let row = row(for: id), row.track.available else { throw LibraryError.unavailable }
        if row.analysis?.failure != nil { throw LibraryError.invalidTrack }
        if let analysis = row.analysis,
           let peaks = try await database.peaks(for: row.track) {
            return try await open(row.track, analysis: analysis, peaks: peaks)
        }
        return try await withCheckedThrowingContinuation { continuation in
            if pendingLoads[id] == nil { loadOrder.append(id) }
            pendingLoads[id, default: []].append(continuation)
            prioritizing.insert(id)
            if let analyzingID, analyzingID != id, pendingLoads[analyzingID] == nil { analysisTask?.cancel() }
            startAnalysis()
        }
    }

    private func ensureLoaded() async throws {
        guard !loaded else { return }
        let snapshot = try await database.snapshot()
        guard !loaded else { return }
        folders = snapshot.folders
        rows = snapshot.rows
        manualOrder = snapshot.manualOrder
        rebuildIndex()
        loaded = true
    }

    private func rebuildIndex() {
        rowByID = Dictionary(uniqueKeysWithValues: rows.enumerated().map { ($0.element.id, $0.offset) })
    }

    private func row(for id: UUID) -> LibraryRow? { rowByID[id].map { rows[$0] } }

    private func indexOfCurrentFolder(_ folder: LibraryFolder) -> Int? {
        folders.firstIndex { $0.id == folder.id && $0.bookmark == folder.bookmark }
    }

    private func merge(_ scans: [FolderScan], completed: Bool) {
        let currentIDs = completed ? Set(scans.map(\.folder.id)) : []
        let successful = completed ? Set(scans.filter(\.folder.available).map(\.folder.id)) : []
        var byLocation: [LibraryLocation: LibraryRow] = [:]
        var byPath: [String: LibraryRow] = [:]
        for row in rows {
            byPath[row.track.path] = row
            for location in row.track.locations { byLocation[location] = row }
        }

        var merged: [UUID: LibraryRow] = [:]
        var mergedPaths: [String: UUID] = [:]
        var superseded = Set<UUID>()
        for file in scans.flatMap(\.files) {
            if let id = mergedPaths[file.path] {
                if !merged[id]!.track.locations.contains(file.location) { merged[id]!.track.locations.append(file.location) }
                if let old = byLocation[file.location], old.id != id { superseded.insert(old.id) }
                continue
            }
            let old = byPath[file.path] ?? byLocation[file.location]
            let id = old?.id ?? UUID()
            let offlineLocations = old?.track.locations.filter {
                $0 != file.location && !successful.contains($0.folderID)
            } ?? []
            let track = LibraryTrack(id: id, path: file.path, locations: [file.location] + offlineLocations,
                                     revision: file.revision, available: true)
            merged[id] = LibraryRow(track: track, analysis: old?.track.revision == file.revision ? old?.analysis : nil)
            mergedPaths[file.path] = id
        }
        for var row in rows where merged[row.id] == nil && !superseded.contains(row.id) {
            if row.track.locations.contains(where: { currentIDs.contains($0.folderID) }) { row.track.available = false }
            merged[row.id] = row
        }
        rows = Array(merged.values)
        rebuildIndex()
    }

    private func startAnalysis() {
        guard analysisLoop == nil, !isScanning else { return }
        analysisLoop = Task { [weak self] in await self?.analyzeQueue() }
    }

    private func analyzeQueue() async {
        defer {
            isAnalyzing = false
            analysisLoop = nil
            if availabilityRefreshNeeded {
                availabilityRefreshNeeded = false
                Task { await refresh() }
            }
        }
        isAnalyzing = true
        while !isScanning {
            let prioritized = loadOrder.first.flatMap { row(for: $0) }
            if let id = loadOrder.first, prioritized?.track.available != true {
                finishLoad(id, with: .failure(LibraryError.unavailable))
                continue
            }
            guard let row = prioritized ?? rows.first(where: { $0.track.available && $0.analysis == nil }) else { break }
            let candidates = folders
            let track = row.track
            analyzingID = row.id
            let operation = Task.detached(priority: prioritized == nil ? .utility : .userInitiated) {
                let original = try Self.openOriginal(track, folders: candidates)
                return try await LibraryAnalysis.analyze(original)
            }
            analysisTask = operation
            do {
                let (analysis, peaks) = try await operation.value
                if self.row(for: track.id)?.track.revision == track.revision {
                    try await database.save(analysis, peaks: peaks, for: track)
                    setAnalysis(analysis, for: track)
                    if pendingLoads[track.id] != nil {
                        let ready = try await open(track, analysis: analysis, peaks: peaks)
                        finishLoad(track.id, with: .success(ready))
                    }
                }
            } catch is CancellationError {
                // A deck request takes priority and the interrupted item stays queued.
            } catch {
                if case LibraryError.changed = error {
                    availabilityRefreshNeeded = true
                } else if case LibraryError.unavailable = error {
                    if let index = rowByID[track.id] { rows[index].track.available = false }
                } else if self.row(for: track.id)?.analysis == nil {
                    let analysis = LibraryAnalysis(failure: error.localizedDescription)
                    do {
                        try await database.save(analysis, peaks: [], for: track)
                        setAnalysis(analysis, for: track)
                    } catch {
                        issue = error.localizedDescription
                        for id in loadOrder { finishLoad(id, with: .failure(error)) }
                        break
                    }
                }
                finishLoad(track.id, with: .failure(error))
                if availabilityRefreshNeeded { break }
            }
            analysisTask = nil
            analyzingID = nil
        }
        analysisTask = nil
        analyzingID = nil
    }

    private func setAnalysis(_ analysis: LibraryAnalysis, for track: LibraryTrack) {
        guard let index = rowByID[track.id], rows[index].track.revision == track.revision else { return }
        rows[index].analysis = analysis
    }

    private func finishLoad(_ id: UUID, with result: Result<LibraryDeckTrack, Error>) {
        loadOrder.removeAll { $0 == id }
        prioritizing.remove(id)
        for continuation in pendingLoads.removeValue(forKey: id) ?? [] { continuation.resume(with: result) }
    }

    private func open(_ track: LibraryTrack, analysis: LibraryAnalysis, peaks: [Float]) async throws -> LibraryDeckTrack {
        let folders = folders
        do {
            let opened = try await Task.detached(priority: .userInitiated) {
                try Self.openOriginal(track, folders: folders)
            }.value
            return LibraryDeckTrack(id: track.id, track: opened, analysis: analysis, peaks: peaks)
        } catch {
            Task { await refresh() }
            throw error
        }
    }

    private nonisolated static func openOriginal(_ track: LibraryTrack, folders: [LibraryFolder]) throws -> LocalTrack {
        var lastError: Error = LibraryError.unavailable
        for location in track.locations {
            guard let folder = folders.first(where: { $0.id == location.folderID && $0.available }) else { continue }
            guard let (access, _) = try? LibraryFolderAccess.resolve(folder) else { continue }
            do {
                let url = access.url.appendingPathComponent(location.relativePath).standardizedFileURL
                let root = access.url.resolvingSymlinksInPath().path
                guard url.resolvingSymlinksInPath().path.hasPrefix(root + "/") else { continue }
                return try access.read(url) { coordinated in
                    guard let values = try? coordinated.resourceValues(forKeys: FolderScan.fileKeys),
                          values.isRegularFile == true, values.isSymbolicLink != true,
                          values.isUbiquitousItem != true || values.ubiquitousItemDownloadingStatus == .current else {
                        throw LibraryError.unavailable
                    }
                    guard try FileRevision(values) == track.revision else { throw LibraryError.changed }
                    return try LocalTrack.open(coordinated, access: access)
                }
            } catch let error as NSError where error.domain == NSCocoaErrorDomain {
                // A Files provider can revoke or move the original between scan and open.
                continue
            } catch {
                lastError = error
            }
        }
        throw lastError
    }
}
