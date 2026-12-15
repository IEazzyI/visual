import AVFoundation
import Photos

enum Exporter {
    static func export(project: Project, scale: CGFloat, progress: @escaping (Double) -> Void) async throws -> URL {
        guard let built = try await CompositionBuilder.build(project: project, renderScale: scale) else {
            throw MediaError.empty
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("Visual-\(Int(Date().timeIntervalSince1970)).mp4")
        try? FileManager.default.removeItem(at: url)

        guard let session = AVAssetExportSession(asset: built.composition, presetName: AVAssetExportPresetHighestQuality) else {
            throw MediaError.exportFailed
        }
        session.videoComposition = built.videoComposition
        session.audioMix = built.audioMix
        session.outputURL = url
        session.outputFileType = .mp4

        let poll = Task {
            while !Task.isCancelled {
                progress(Double(session.progress))
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            session.exportAsynchronously { c.resume() }
        }
        poll.cancel()

        if session.status != .completed {
            throw session.error ?? MediaError.exportFailed
        }
        progress(1)
        return url
    }

    static func saveToPhotos(_ url: URL) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { throw MediaError.noPhotoAccess }
        try await PHPhotoLibrary.shared().performChanges {
            _ = PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
        }
    }
}
