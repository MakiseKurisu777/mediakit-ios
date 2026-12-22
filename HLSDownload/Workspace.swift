import CoreTransferable
import Foundation
import Observation
import OSLog
import Photos
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

private struct PickedFile: Transferable {
    let file: TemporaryImage

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { received in
            let suffix = received.file.pathExtension
            let file = try TemporaryImage(filename: suffix.isEmpty ? "Original" : "Original.\(suffix)")
            try FileManager.default.copyItem(at: received.file, to: file.url)
            return Self(file: file)
        }
    }
}

@Observable
@MainActor
final class Workspace {
    var kind: ImageKind = .anime
    var model: UpscaleModel = .animeDetail
    var refine = false
    var scale: Magnification = .two
    var photo: ImportedPhoto?
    var result: UpscaleResult?
    var error: String?
    private(set) var loading = false
    private(set) var saving = false
    private(set) var saved = false
    private(set) var fraction: Double?
    private(set) var cancelling = false

    @ObservationIgnored private var job: Task<Void, Never>?
    @ObservationIgnored private var runID: UUID?
    @ObservationIgnored private let upscaler = Upscaler(
        modelDirectory: Bundle.main.bundleURL.appendingPathComponent("Models", isDirectory: true)
    )
    @ObservationIgnored private let logger = Logger()

    var running: Bool { fraction != nil }
    var busy: Bool { loading || running || saving }
    var plan: OutputPlan? { photo.map { OutputPlan(original: $0.size, scale: scale) } }

    func select(_ kind: ImageKind) {
        guard self.kind != kind else { return }
        self.kind = kind
        model = kind == .photo ? .photoDetail : .animeDetail
    }

    func open(_ item: PhotosPickerItem) async {
        guard !busy else { return }
        loading = true
        defer { loading = false }
        do {
            let file: TemporaryImage
            if let picked = try? await item.loadTransferable(type: PickedFile.self) {
                file = picked.file
            } else if let data = try await item.loadTransferable(type: Data.self) {
                file = try TemporaryImage(filename: "Original")
                try data.write(to: file.url)
            } else {
                throw StillupError.unreadableImage
            }
            let imported = try await Task.detached(priority: .userInitiated) {
                try ImportedPhoto.read(file)
            }.value
            photo = imported
            result = nil
            saved = false
        } catch {
            logger.error("Photo import failed: \(error.localizedDescription, privacy: .private)")
            self.error = (error as? StillupError)?.localizedDescription ?? StillupError.unreadableImage.localizedDescription
        }
    }

    func start() {
        guard let photo, plan?.canEnlarge == true, !busy else { return }
        let model = model
        let scale = scale
        let refine = refine && model == .animeDetail
        let upscaler = upscaler
        let id = UUID()
        let updateProgress: @Sendable (Double) -> Void = { [weak self] progress in
            Task { @MainActor [weak self] in
                guard let self, self.runID == id, let current = self.fraction, !self.cancelling else { return }
                self.fraction = max(current, progress)
            }
        }
        runID = id
        fraction = 0
        job = Task { [weak self] in
            defer {
                self?.fraction = nil
                self?.cancelling = false
                self?.job = nil
                self?.runID = nil
            }
            do {
                let result = try await upscaler.run(photo: photo, variant: model, scale: scale, refine: refine, progress: updateProgress)
                try Task.checkCancellation()
                self?.result = result
                self?.saved = false
            } catch is CancellationError {
                return
            } catch {
                self?.logger.error("Upscale failed: \(error.localizedDescription, privacy: .private)")
                self?.error = (error as? StillupError)?.localizedDescription ?? StillupError.predictionFailed.localizedDescription
            }
        }
    }

    func cancel() {
        cancelling = true
        job?.cancel()
    }

    func save() async {
        guard let result, !busy else { return }
        saving = true
        defer { saving = false }
        do {
            let permission = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard permission == .authorized || permission == .limited else { throw StillupError.photosAccess }
            let url = result.file.url
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetCreationRequest.forAsset().addResource(with: .photo, fileURL: url, options: nil)
            }
            saved = true
        } catch {
            logger.error("Photo export failed: \(error.localizedDescription, privacy: .private)")
            self.error = (error as? StillupError)?.localizedDescription ?? StillupError.exportFailed.localizedDescription
        }
    }
}
