import Foundation
import ZIPFoundation

enum BackupArchive {
    struct Item: Identifiable, Equatable, Sendable {
        let name: String
        let bytes: Int
        let date: Date?
        var id: String { name }
    }

    struct Restore: Sendable {
        var copied = 0
        var alreadyPresent = 0
        var resolverAddress: String?
        var linkBookmarks: Data?
        var gitHubFavorites: Data?
        var playbackHistory: Data?
    }

    private struct Manifest: Codable {
        var format = "MediaKit"
        var version = 3
        let resolverAddress: String?
    }

    enum Issue: LocalizedError {
        case appFolder, invalidArchive, inconsistentLibrary, unsupportedName(String)

        var errorDescription: String? {
            switch self {
            case .appFolder: "请选择 MediaKit 文件夹之外的位置，例如「我的 iPhone」下自己新建的文件夹。"
            case .invalidArchive: "无法验证此文件。请选择完整的 MediaKit ZIP 备份。"
            case .inconsistentLibrary: "备份期间视频目录发生了变化，请重试。"
            case .unsupportedName(let name): "请先在「文件」中重命名「\(name)」，再创建备份。"
            }
        }
    }

    private static let manager = FileManager.default
    private static let prefix = "MediaKit-Backup-"
    private static let manifestPath = "MediaKit.json"
    private static let libraryPath = "MP4/"
    private static let settingsPath = "Settings/"
    private static let linkBookmarksEntry = settingsPath + "LinkBookmarks.json"
    private static let gitHubFavoritesEntry = settingsPath + "GitHubFavorites.json"
    private static let settingsLimit = 4 * 1024 * 1024
    private static let playbackHistoryLimit = 8 * 1024 * 1024
    private static let backupVideoExtensions: Set<String> = [
        "mp4", "mkv", "webm", "avi", "mov", "m4v", "flv", "ts", "m2ts", "mts",
        "rmvb", "rm", "wmv", "asf", "mpg", "mpeg", "vob", "ogv", "3gp", "3g2", "divx", "f4v", "m2v"
    ]
    private static let backupSubtitleExtensions: Set<String> = ["srt", "ass", "ssa", "vtt", "sup"]
    // MediaKit 1.8.0 and earlier could include these files. Never extract them.
    private static let legacyEntries: Set<String> = [
        "Settings/FerryDefaults.plist", "Ferry/ferry-history.json", "Ferry/CustomSources.json"
    ]
    private static let payloadLimits: [String: Int] = [
        linkBookmarksEntry: settingsLimit,
        gitHubFavoritesEntry: settingsLimit,
        playbackHistoryEntry: playbackHistoryLimit,
    ]
    private static var playbackHistoryEntry: String { settingsPath + "PlaybackHistory.json" }
    private static var allowedMediaExtensions: Set<String> { backupVideoExtensions.union(backupSubtitleExtensions) }
    private static let fileKeys: Set<URLResourceKey> = [
        .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey
    ]

    static func create(in folder: URL, library: URL, resolverAddress: String?,
                       linkBookmarks: Data? = nil, gitHubFavorites: Data? = nil,
                       playbackHistory: Data? = nil,
                       progress: Progress) throws -> Item {
        try coordinated(folder, write: true) { folder in
            try requireExternal(folder)
            let timestamp = Date.now.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false)
                .timeSeparator(.omitted).dateSeparator(.dash))
            let name = prefix + timestamp + "-" + String(UUID().uuidString.prefix(8)) + ".zip"
            let destination = folder.appendingPathComponent(name)
            let temporary = folder.appendingPathComponent(".mediakit-" + UUID().uuidString + ".part")
            defer { try? manager.removeItem(at: temporary) }
            try makeZip(at: temporary, library: library, resolverAddress: resolverAddress,
                        linkBookmarks: linkBookmarks, gitHubFavorites: gitHubFavorites,
                        playbackHistory: playbackHistory,
                        progress: progress)
            try manager.moveItem(at: temporary, to: destination)
            return try item(at: destination)
        }
    }

    static func list(in folder: URL) throws -> [Item] {
        try coordinated(folder, write: false) { folder in
            try requireExternal(folder)
            return try children(of: folder).filter {
                isBackupName($0.lastPathComponent) && (try? regularFile($0)) == true
            }.map { try item(at: $0) }.sorted { $0.name > $1.name }
        }
    }

    static func delete(_ item: Item, in folder: URL) throws {
        guard isBackupName(item.name) else { throw Issue.invalidArchive }
        try coordinated(folder, write: true) { folder in
            try requireExternal(folder)
            let file = folder.appendingPathComponent(item.name)
            guard try regularFile(file) else { throw Issue.invalidArchive }
            try manager.removeItem(at: file)
        }
    }

    static func restore(from file: URL, library: URL, progress: Progress) throws -> Restore {
        try coordinated(file, write: false) {
            try restoreZip(at: $0, library: library, progress: progress)
        }
    }

    static func makeZip(at destination: URL, library: URL, resolverAddress: String?,
                        linkBookmarks: Data? = nil, gitHubFavorites: Data? = nil,
                        playbackHistory: Data? = nil,
                        progress: Progress) throws {
        try requireLibrary(library)
        var sources: [(url: URL, path: String, bytes: Int)] = []
        for url in try children(of: library) {
            let attributes = try url.resourceValues(forKeys: fileKeys)
            guard attributes.isSymbolicLink != true else { continue }
            let name = url.lastPathComponent
            if attributes.isDirectory == true {
                guard validComponent(name) else { throw Issue.unsupportedName(name) }
                sources.append((url, libraryPath + name + "/", 0))
                for video in try children(of: url) where try isBackupMedia(video) {
                    sources.append((video, libraryPath + name + "/" + video.lastPathComponent, try size(of: video)))
                }
            } else if try isBackupMedia(url) {
                sources.append((url, libraryPath + name, attributes.fileSize ?? 0))
            }
        }

        var settings: [(path: String, data: Data)] = []
        if let linkBookmarks { settings.append((linkBookmarksEntry, linkBookmarks)) }
        if let gitHubFavorites { settings.append((gitHubFavoritesEntry, gitHubFavorites)) }
        if let playbackHistory { settings.append((playbackHistoryEntry, playbackHistory)) }
        var settingsBytes = 0
        for entry in settings { settingsBytes += entry.data.count }

        let manifest = try JSONEncoder().encode(Manifest(resolverAddress: resolverAddress))
        let archive = try Archive(url: destination, accessMode: .create)
        progress.totalUnitCount = sources.reduce(Int64(manifest.count + settingsBytes), { $0 + Int64(max(1, $1.bytes)) })
        try archive.addEntry(with: manifestPath, type: .file, uncompressedSize: Int64(manifest.count)) { offset, count in
            let start = Int(offset)
            return manifest.subdata(in: start..<(start + count))
        }
        progress.completedUnitCount = Int64(manifest.count)
        for entry in settings {
            let data = entry.data
            try archive.addEntry(with: entry.path, type: .file, uncompressedSize: Int64(data.count)) { offset, count in
                let start = Int(offset)
                return data.subdata(in: start..<(start + count))
            }
            progress.completedUnitCount += Int64(data.count)
        }
        for source in sources {
            let entryProgress = Progress(totalUnitCount: Int64(source.bytes))
            progress.addChild(entryProgress, withPendingUnitCount: Int64(max(1, source.bytes)))
            // MP4s already use compression. Store them directly in the ZIP.
            try archive.addEntry(with: source.path, fileURL: source.url, progress: entryProgress)
            entryProgress.totalUnitCount = Int64(max(1, source.bytes))
            entryProgress.completedUnitCount = entryProgress.totalUnitCount
        }
    }

    static func restoreZip(at file: URL, library: URL, progress: Progress) throws -> Restore {
        try requireLibrary(library)
        guard try regularFile(file) else { throw Issue.invalidArchive }
        let archive: Archive
        do { archive = try Archive(url: file, accessMode: .read) }
        catch { throw Issue.invalidArchive }
        guard let header = archive[manifestPath], header.type == .file, header.uncompressedSize <= 8192 else {
            throw Issue.invalidArchive
        }
        var data = Data()
        let manifestChecksum = try archive.extract(header) { chunk in
            guard chunk.count <= 8192 - data.count else { throw Issue.invalidArchive }
            data.append(chunk)
        }
        guard manifestChecksum == header.checksum, let manifest = try? JSONDecoder().decode(Manifest.self, from: data),
              manifest.format == "MediaKit", manifest.version == 1 || manifest.version == 2 || manifest.version == 3 else {
            throw Issue.invalidArchive
        }

        let stage = library.deletingLastPathComponent().appendingPathComponent(".restore-" + UUID().uuidString)
        try manager.createDirectory(at: stage, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: stage) }
        let all = Array(archive)
        var names = Set<String>()
        var bytes: Int64 = 0
        for entry in all where entry.type == .file && entry.path != manifestPath {
            guard let size = Int64(exactly: entry.uncompressedSize), size < Int64.max - bytes - 1 else {
                throw Issue.invalidArchive
            }
            bytes += max(1, size)
        }
        progress.totalUnitCount = max(1, bytes + 1)
        var linkBookmarks: Data?
        var gitHubFavorites: Data?
        var playbackHistory: Data?
        for entry in all {
            let path = entry.path.hasSuffix("/") ? String(entry.path.dropLast()) : entry.path
            guard names.insert(path.precomposedStringWithCanonicalMapping).inserted else { throw Issue.invalidArchive }
            if path == manifestPath { continue }
            if legacyEntries.contains(path) {
                guard entry.type == .file, entry.uncompressedSize <= 64 * 1024 * 1024 else {
                    throw Issue.invalidArchive
                }
                progress.completedUnitCount += max(1, Int64(entry.uncompressedSize))
                continue
            }
            if let limit = payloadLimits[path] {
                guard entry.type == .file, let size = Int64(exactly: entry.uncompressedSize),
                      size <= Int64(limit) else { throw Issue.invalidArchive }
                var payload = Data()
                let checksum = try archive.extract(entry) { chunk in
                    guard chunk.count <= limit - payload.count else { throw Issue.invalidArchive }
                    payload.append(chunk)
                }
                guard checksum == entry.checksum, payload.count == Int(size) else { throw Issue.invalidArchive }
                switch path {
                case linkBookmarksEntry: linkBookmarks = payload
                case gitHubFavoritesEntry: gitHubFavorites = payload
                case playbackHistoryEntry: playbackHistory = payload
                default: throw Issue.invalidArchive
                }
                continue
            }
            guard path.hasPrefix(libraryPath) else { throw Issue.invalidArchive }
            let components = path.dropFirst(libraryPath.count).split(separator: "/", omittingEmptySubsequences: false)
                .map(String.init)
            guard (1...2).contains(components.count), components.allSatisfy(validComponent) else {
                throw Issue.invalidArchive
            }
            let target = components.reduce(stage) { $0.appendingPathComponent($1) }
            if entry.type == .directory, components.count == 1 {
                try manager.createDirectory(at: target, withIntermediateDirectories: true)
            } else if entry.type == .file, allowedMediaExtensions.contains(target.pathExtension.lowercased()) {
                let expected = Int64(entry.uncompressedSize)
                let entryProgress = Progress(totalUnitCount: expected)
                progress.addChild(entryProgress, withPendingUnitCount: max(1, expected))
                let actual = try archive.extract(entry, to: target, progress: entryProgress)
                guard actual == entry.checksum, try size(of: target) == expected else { throw Issue.invalidArchive }
                entryProgress.totalUnitCount = max(1, expected)
                entryProgress.completedUnitCount = entryProgress.totalUnitCount
            } else {
                throw Issue.invalidArchive
            }
        }
        var result = try merge(stage, into: library, resolverAddress: manifest.resolverAddress)
        result.linkBookmarks = linkBookmarks
        result.gitHubFavorites = gitHubFavorites
        result.playbackHistory = playbackHistory
        progress.completedUnitCount = progress.totalUnitCount
        return result
    }

    private static func merge(_ stage: URL, into library: URL, resolverAddress: String?) throws -> Restore {
        var result = Restore(resolverAddress: resolverAddress)
        var created: [URL] = []
        do {
            for file in try children(of: stage) {
                let values = try file.resourceValues(forKeys: fileKeys)
                if values.isDirectory == true {
                    let destination = library.appendingPathComponent(file.lastPathComponent, isDirectory: true)
                    if manager.fileExists(atPath: destination.path) {
                        try requireLibrary(destination)
                    } else {
                        try manager.createDirectory(at: destination, withIntermediateDirectories: false)
                        created.append(destination)
                    }
                    for video in try children(of: file) {
                        try mergeVideo(video, into: destination, created: &created, result: &result)
                    }
                } else {
                    try mergeVideo(file, into: library, created: &created, result: &result)
                }
            }
        } catch {
            for url in created.reversed() {
                // A directory may have received a file from Files while the restore was running.
                let values = try? url.resourceValues(forKeys: [.isDirectoryKey])
                if values?.isDirectory == true, (try? manager.contentsOfDirectory(atPath: url.path).isEmpty) != true {
                    continue
                }
                try? manager.removeItem(at: url)
            }
            throw error
        }
        return result
    }

    private static func mergeVideo(_ file: URL, into folder: URL, created: inout [URL], result: inout Restore) throws {
        let stem = file.deletingPathExtension().lastPathComponent
        let extensionName = file.pathExtension
        var target = folder.appendingPathComponent(file.lastPathComponent)
        var index = 2
        while manager.fileExists(atPath: target.path) {
            if try regularFile(target), try size(of: file) == size(of: target),
               manager.contentsEqual(atPath: file.path, andPath: target.path) {
                result.alreadyPresent += 1
                return
            }
            let ending = " (\(index))." + extensionName
            var shortStem = stem
            while shortStem.utf8.count + ending.utf8.count > 255 { shortStem.removeLast() }
            target = folder.appendingPathComponent(shortStem + ending)
            index += 1
        }
        try manager.moveItem(at: file, to: target)
        created.append(target)
        result.copied += 1
    }

    private static func coordinated<T>(_ url: URL, write: Bool, _ action: @escaping (URL) throws -> T) throws -> T {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        var result: Result<T, Error>?
        var coordinationError: NSError?
        let accessor: (URL) -> Void = { location in result = Result { try action(location) } }
        let coordinator = NSFileCoordinator()
        if write {
            coordinator.coordinate(writingItemAt: url, options: .forMerging, error: &coordinationError, byAccessor: accessor)
        } else {
            coordinator.coordinate(readingItemAt: url, options: .withoutChanges, error: &coordinationError, byAccessor: accessor)
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw CocoaError(.fileReadUnknown) }
        return try result.get()
    }

    static func requireExternal(_ folder: URL) throws {
        let path = folder.resolvingSymlinksInPath().standardizedFileURL.path
        let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).resolvingSymlinksInPath().standardizedFileURL.path
        guard path != home, !path.hasPrefix(home + "/") else { throw Issue.appFolder }
    }

    private static func requireLibrary(_ url: URL) throws {
        let values = try url.resourceValues(forKeys: fileKeys)
        guard values.isDirectory == true, values.isSymbolicLink != true else { throw Issue.inconsistentLibrary }
    }

    private static func validComponent(_ value: String) -> Bool {
        !value.isEmpty && !value.hasPrefix(".") && value.utf8.count <= 255 &&
        value.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\").union(.controlCharacters)) == nil
    }

    private static func children(of url: URL) throws -> [URL] {
        try manager.contentsOfDirectory(at: url, includingPropertiesForKeys: Array(fileKeys), options: .skipsHiddenFiles)
    }

    private static func isVideo(_ url: URL) throws -> Bool {
        guard backupVideoExtensions.contains(url.pathExtension.lowercased()), try regularFile(url) else { return false }
        guard validComponent(url.lastPathComponent) else { throw Issue.unsupportedName(url.lastPathComponent) }
        return true
    }

    private static func isBackupMedia(_ url: URL) throws -> Bool {
        let ext = url.pathExtension.lowercased()
        if backupSubtitleExtensions.contains(ext) {
            guard try regularFile(url) else { return false }
            return validComponent(url.lastPathComponent)
        }
        return try isVideo(url)
    }

    private static func regularFile(_ url: URL) throws -> Bool {
        let values = try url.resourceValues(forKeys: fileKeys)
        return values.isRegularFile == true && values.isSymbolicLink != true
    }

    private static func size(of url: URL) throws -> Int {
        try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
    }

    private static func isBackupName(_ name: String) -> Bool {
        name.hasPrefix(prefix) && name.hasSuffix(".zip") && validComponent(name)
    }

    private static func item(at url: URL) throws -> Item {
        let values = try url.resourceValues(forKeys: fileKeys)
        return Item(name: url.lastPathComponent, bytes: values.fileSize ?? 0, date: values.contentModificationDate)
    }
}
