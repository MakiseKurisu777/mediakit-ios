import AVFoundation
import Foundation

enum VideoMuxer {
    static func merge(video: URL, audio: URL, to destination: URL) async throws {
        let videoAsset = AVURLAsset(url: video)
        let audioAsset = AVURLAsset(url: audio)
        guard let videoTrack = try await videoAsset.loadTracks(withMediaType: .video).first,
              let audioTrack = try await audioAsset.loadTracks(withMediaType: .audio).first else {
            throw ClipnestError.mediaUnavailable
        }

        let pictureRange = try await videoTrack.load(.timeRange)
        let soundRange = try await audioTrack.load(.timeRange)
        guard pictureRange.duration.isNumeric, soundRange.duration.isNumeric,
              pictureRange.duration > .zero, soundRange.duration > .zero else {
            throw ClipnestError.mediaUnavailable
        }

        let composition = AVMutableComposition()
        guard let picture = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              let sound = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw ClipnestError.mediaUnavailable
        }
        // Keep any start offset between the two tracks and trim audio to the picture length.
        let offset = soundRange.start - pictureRange.start
        let audioStart = max(.zero, offset)
        let audioTrim = max(.zero, .zero - offset)
        let audioLength = min(soundRange.duration - audioTrim, pictureRange.duration - audioStart)
        guard audioLength > .zero else { throw ClipnestError.mediaUnavailable }
        try picture.insertTimeRange(pictureRange, of: videoTrack, at: .zero)
        picture.preferredTransform = try await videoTrack.load(.preferredTransform)
        try sound.insertTimeRange(
            CMTimeRange(start: soundRange.start + audioTrim, duration: audioLength),
            of: audioTrack, at: audioStart
        )
        try Task.checkCancellation()

        guard let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough),
              exporter.supportedFileTypes.contains(.mp4) else { throw ClipnestError.mediaUnavailable }
        try await exporter.export(to: destination, as: .mp4)
    }
}
