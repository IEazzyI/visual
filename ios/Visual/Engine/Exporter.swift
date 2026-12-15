import AVFoundation
import Photos

enum Exporter {
    private static func describe(_ error: Error) -> String {
        let ns = error as NSError
        var s = "\(ns.domain) \(ns.code): \(ns.localizedDescription)"
        if let u = ns.userInfo[NSUnderlyingErrorKey] as? NSError {
            s += " [\(u.domain) \(u.code)]"
        }
        return s
    }

    static func export(project: Project, scale: CGFloat, progress: @escaping (Double) -> Void) async throws -> URL {
        guard let built = try await CompositionBuilder.build(project: project, renderScale: scale) else {
            throw MediaError.empty
        }
        let stamp = Int(Date().timeIntervalSince1970)
        var lastError = "неизвестная ошибка"

        // Пробуем несколько пресетов: на части устройств основной может не подойти.
        let presets = [AVAssetExportPresetHighestQuality, AVAssetExportPreset1920x1080, AVAssetExportPresetMediumQuality]
        for (n, preset) in presets.enumerated() {
            guard let session = AVAssetExportSession(asset: built.composition, presetName: preset) else {
                lastError = "пресет \(preset) недоступен"
                continue
            }
            let type: AVFileType = session.supportedFileTypes.contains(.mp4) ? .mp4 : .mov
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("Visual-\(stamp)-\(n).\(type == .mp4 ? "mp4" : "mov")")
            try? FileManager.default.removeItem(at: url)
            session.videoComposition = built.videoComposition
            session.audioMix = built.audioMix
            session.outputURL = url
            session.outputFileType = type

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

            if session.status == .completed {
                progress(1)
                return url
            }
            lastError = "\(preset): " + (session.error.map(describe) ?? "статус \(session.status.rawValue)")
        }
        throw NSError(domain: "Visual", code: 1, userInfo: [NSLocalizedDescriptionKey: "Не удалось собрать видео. \(lastError)"])
    }

    static func saveToPhotos(_ url: URL) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { throw MediaError.noPhotoAccess }
        try await PHPhotoLibrary.shared().performChanges {
            _ = PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
        }
    }
}
