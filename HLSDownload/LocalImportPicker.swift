import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// UIDocumentPicker wrapper for importing videos or sidecar subtitles from Files / iCloud Drive.
struct LocalFilePicker: UIViewControllerRepresentable {
    var contentTypes: [UTType] = [UTType.data]
    var allowsMultipleSelection = false
    let onPicked: ([URL]) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onPicked: onPicked) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: contentTypes, asCopy: true)
        picker.allowsMultipleSelection = allowsMultipleSelection
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {
        context.coordinator.onPicked = onPicked
    }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        var onPicked: ([URL]) -> Void
        init(onPicked: @escaping ([URL]) -> Void) { self.onPicked = onPicked }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            onPicked(urls)
        }
    }
}

enum LocalMediaImporter {
    static var documentsURL: URL {
        (try? FileManager.default.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
    }

    static func registerDefaults() {
        UserDefaults.standard.register(defaults: [
            PlayerPreferenceKey.defaultEngine: PlaybackEngineKind.automatic.rawValue,
            PlayerPreferenceKey.autoLoadExternalSubtitles: true,
            PlayerPreferenceKey.preferExternalSubtitles: true,
            PlayerPreferenceKey.preferredSubtitleLanguage: "zh",
            PlayerPreferenceKey.resumePlayback: true,
            PlayerPreferenceKey.backgroundPlayback: true,
            PlayerPreferenceKey.autoPlayNextEpisode: true,
            PlayerPreferenceKey.subtitleFontScale: 1.0,
            PlayerPreferenceKey.doubleTapSeekSeconds: 10.0
        ])
    }

    /// Copies a picked/opened subtitle into a persistent folder inside Documents if not already there.
    /// Reuses an identical existing copy so external subtitle references stay stable across launches.
    static func persistSubtitle(_ sourceURL: URL) -> URL? {
        let docs = documentsURL
        if let rel = MediaFileSupport.relativePath(of: sourceURL, under: docs),
           !rel.split(separator: "/").contains(where: { $0.hasPrefix(".") }) {
            return sourceURL
        }
        let accessed = sourceURL.startAccessingSecurityScopedResource()
        defer { if accessed { sourceURL.stopAccessingSecurityScopedResource() } }
        let destDir = docs.appendingPathComponent("Subtitles", isDirectory: true)
        try? FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
        let named = destDir.appendingPathComponent(sourceURL.lastPathComponent)
        if FileManager.default.fileExists(atPath: named.path) {
            if FileManager.default.contentsEqual(atPath: sourceURL.path, andPath: named.path) { return named }
            let unique = MediaFileSupport.uniqueDestination(for: sourceURL.lastPathComponent, in: destDir)
            do {
                try FileManager.default.copyItem(at: sourceURL, to: unique)
                return unique
            } catch { return nil }
        }
        do {
            try FileManager.default.copyItem(at: sourceURL, to: named)
            return named
        } catch { return nil }
    }

    /// Places a sidecar next to the video using `<stem>.<tag>.<ext>` so auto-matching also works forever.
    static func attachSidecarNextToVideo(_ sourceURL: URL, for videoURL: URL) -> URL? {
        let accessed = sourceURL.startAccessingSecurityScopedResource()
        defer { if accessed { sourceURL.stopAccessingSecurityScopedResource() } }
        let folder = videoURL.deletingLastPathComponent()
        let videoStem = videoURL.deletingPathExtension().lastPathComponent
        let pickedStem = sourceURL.deletingPathExtension().lastPathComponent
        let tag = pickedStem == videoStem ? "外挂" : pickedStem.replacingOccurrences(of: videoStem + ".", with: "")
        let filename = "\(videoStem).\(tag).\(sourceURL.pathExtension.lowercased())"
        let candidate = folder.appendingPathComponent(filename)
        if candidate.standardizedFileURL.path == sourceURL.standardizedFileURL.path { return sourceURL }
        if FileManager.default.fileExists(atPath: candidate.path) {
            if FileManager.default.contentsEqual(atPath: sourceURL.path, andPath: candidate.path) { return candidate }
            let unique = MediaFileSupport.uniqueDestination(for: filename, in: folder)
            do { try FileManager.default.copyItem(at: sourceURL, to: unique); return unique }
            catch { return nil }
        }
        do { try FileManager.default.copyItem(at: sourceURL, to: candidate); return candidate }
        catch { return nil }
    }
}
