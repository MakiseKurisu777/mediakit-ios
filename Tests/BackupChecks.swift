import Foundation
import ZIPFoundation

@main
enum BackupChecks {
    static func main() throws {
        let manager = FileManager.default
        let fixture = manager.temporaryDirectory.appendingPathComponent("MediaKit-BackupChecks-" + UUID().uuidString)
        let library = fixture.appendingPathComponent("App/MP4", isDirectory: true)
        let external = fixture.appendingPathComponent("Backup", isDirectory: true)
        let movie = library.appendingPathComponent("访问.mp4")
        let folder = library.appendingPathComponent("Archive", isDirectory: true)
        let empty = library.appendingPathComponent("Empty", isDirectory: true)
        let archived = folder.appendingPathComponent("Interview.mp4")
        let original = Data([0, 2, 4, 8])
        let different = Data([65, 23])
        let address = "https://backup.example.test"
        defer { try? manager.removeItem(at: fixture) }
        for directory in [folder, empty, external] {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try original.write(to: movie)
        try different.write(to: archived)
        try Data([1, 2]).write(to: folder.appendingPathComponent("Other.txt"))
        let creating = Progress(totalUnitCount: 0)
        let links = Data("[{\"url\":\"https://example.test/a.m3u8\"}]".utf8)
        let favorites = Data("[{\"owner\":\"octo\",\"repo\":\"kit\"}]".utf8)
        let ferryDefaults = Data("<?xml version=\"1.0\" encoding=\"UTF-8\"?><plist version=\"1.0\"><dict/></plist>".utf8)
        let ferryHistory = Data("[{\"id\":\"1\"}]".utf8)
        let ferrySources = Data("{\"sources\":[]}".utf8)
        let item = try BackupArchive.create(in: external, library: library, resolverAddress: address,
                                           linkBookmarks: links, gitHubFavorites: favorites,
                                           ferryDefaults: ferryDefaults, ferryHistory: ferryHistory,
                                           ferrySources: ferrySources, progress: creating)
        let zip = external.appendingPathComponent(item.name)
        let listed = try BackupArchive.list(in: external)
        precondition(listed.map(\.name) == [item.name] && item.bytes > original.count)
        precondition(creating.fractionCompleted == 1)

        // Simulate a new application container while the exported ZIP remains available.
        try manager.removeItem(at: library.deletingLastPathComponent())
        try manager.createDirectory(at: library, withIntermediateDirectories: true)
        let restoring = Progress(totalUnitCount: 0)
        let fresh = try BackupArchive.restore(from: zip, library: library, progress: restoring)
        precondition(fresh.copied == 2 && fresh.alreadyPresent == 0 && fresh.resolverAddress == address)
        precondition(fresh.linkBookmarks == links && fresh.gitHubFavorites == favorites)
        precondition(fresh.ferryDefaults == ferryDefaults && fresh.ferryHistory == ferryHistory
                     && fresh.ferrySources == ferrySources)
        precondition(restoring.fractionCompleted == 1)
        let restoredVideo = try Data(contentsOf: movie)
        let restoredChild = try Data(contentsOf: archived)
        precondition(restoredVideo == original && restoredChild == different)
        precondition(manager.fileExists(atPath: empty.path))
        precondition(!manager.fileExists(atPath: folder.appendingPathComponent("Other.txt").path))

        try different.write(to: movie)
        let merged = try BackupArchive.restore(from: zip, library: library, progress: Progress(totalUnitCount: 0))
        let copy = library.appendingPathComponent("访问 (2).mp4")
        let existing = try Data(contentsOf: movie)
        let copied = try Data(contentsOf: copy)
        precondition(merged.copied == 1 && merged.alreadyPresent == 1)
        precondition(existing == different && copied == original)
        let repeated = try BackupArchive.restore(from: zip, library: library, progress: Progress(totalUnitCount: 0))
        precondition(repeated.copied == 0 && repeated.alreadyPresent == 2)

        let invalid = external.appendingPathComponent("invalid.zip")
        try manager.copyItem(at: zip, to: invalid)
        do {
            let archive = try Archive(url: invalid, accessMode: .update)
            try archive.addEntry(with: "Extra.txt", type: .file, uncompressedSize: Int64(1)) { _, _ in Data([7]) }
        }
        do {
            _ = try BackupArchive.restore(from: invalid, library: library, progress: Progress(totalUnitCount: 0))
            preconditionFailure("Accepted a file outside the approved archive structure")
        } catch BackupArchive.Issue.invalidArchive {
            let intact = try Data(contentsOf: movie)
            precondition(intact == different)
        }
        try BackupArchive.delete(item, in: external)
        let remaining = try BackupArchive.list(in: external)
        precondition(remaining.isEmpty && !manager.fileExists(atPath: zip.path))
        precondition(manager.fileExists(atPath: invalid.path) && manager.fileExists(atPath: copy.path))
        print("Verified ZIP export, recovery into a new library, folder and byte integrity, settings round-trip, conflicts, repeated recovery, invalid archives, and deletion.")
    }
}
