import AVFoundation
import Photos

enum Exporter {
    private static func error(_ message: String) -> NSError {
        NSError(domain: "Visual.Export", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    // Совместимость с тестами и существующими вызовами.
    static func export(project: Project, scale: CGFloat, progress: @escaping (Double) -> Void) async throws -> URL {
        try await export(project: project,
                         settings: ExportSettings(scale: scale, fps: ExportSettings.recommendedFPS(for: project),
                                                  codec: .h264),
                         progress: progress)
    }

    /// Явный AVAssetReader/Writer не подменяет заданные FPS и разрешение пресетом.
    /// Видео компонуется Core Image, звук смешивается и кодируется в AAC.
    static func export(project: Project, settings: ExportSettings,
                       progress: @escaping (Double) -> Void) async throws -> URL {
        try Task.checkCancellation()
        let fps = ExportSettings.validFrameRate(settings.fps)
        guard let built = try await CompositionBuilder.build(project: project, renderScale: settings.scale, frameRate: fps) else {
            throw MediaError.empty
        }
        try Task.checkCancellation()
        let size = built.videoComposition.renderSize
        let reader = try AVAssetReader(asset: built.composition)
        let videoTracks = try await built.composition.loadTracks(withMediaType: .video)
        let video = AVAssetReaderVideoCompositionOutput(videoTracks: videoTracks, videoSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey as String: true
        ])
        video.videoComposition = built.videoComposition
        video.alwaysCopiesSampleData = false
        guard reader.canAdd(video) else { throw error("Не удалось создать видеорендер.") }
        reader.add(video)

        let audioTracks = try await built.composition.loadTracks(withMediaType: .audio)
        var audio: AVAssetReaderAudioMixOutput?
        if !audioTracks.isEmpty {
            let output = AVAssetReaderAudioMixOutput(audioTracks: audioTracks, audioSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM
            ])
            output.audioMix = built.audioMix
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else { throw error("Не удалось создать аудиомикс.") }
            reader.add(output)
            audio = output
        }

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Visual-\(UUID().uuidString).mp4")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        var succeeded = false
        defer {
            if !succeeded {
                reader.cancelReading()
                if writer.status == .writing { writer.cancelWriting() }
                try? FileManager.default.removeItem(at: url)
            }
        }

        let videoSettings: [String: Any] = [
            AVVideoCodecKey: settings.codec.avCodec,
            AVVideoWidthKey: Int(size.width),
            AVVideoHeightKey: Int(size.height),
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: settings.bitrate(for: size),
                AVVideoExpectedSourceFrameRateKey: fps,
                AVVideoMaxKeyFrameIntervalKey: fps * 2,
                AVVideoAllowFrameReorderingKey: false
            ]
        ]
        guard writer.canApply(outputSettings: videoSettings, forMediaType: .video) else {
            throw error("Устройство не поддерживает выбранные разрешение, FPS или кодек. Уменьшите параметры экспорта.")
        }
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = false
        videoInput.mediaTimeScale = CMTimeScale(fps * 1000)
        guard writer.canAdd(videoInput) else { throw error("Не удалось запустить видеокодировщик.") }
        writer.add(videoInput)

        var audioInput: AVAssetWriterInput?
        if audio != nil {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48000,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 192_000
            ])
            input.expectsMediaDataInRealTime = false
            guard writer.canAdd(input) else { throw error("Не удалось запустить AAC-кодировщик.") }
            writer.add(input)
            audioInput = input
        }

        guard reader.startReading() else { throw reader.error ?? MediaError.unreadable }
        guard writer.startWriting() else { throw writer.error ?? MediaError.exportFailed }
        writer.startSession(atSourceTime: .zero)

        // Подаём видео и звук попеременно, не накапливая массив кадров в памяти.
        // Если кодировщик временно занят, не блокируем поток и проверяем отмену.
        var videoDone = false
        var audioDone = audio == nil
        var frames = 0
        var lastProgress = 0.0
        var lastActivity = Date()
        while !videoDone || !audioDone {
            try Task.checkCancellation()
            if reader.status == .failed { throw reader.error ?? MediaError.unreadable }
            if writer.status == .failed || writer.status == .cancelled { throw writer.error ?? MediaError.exportFailed }
            var didWork = false

            if !videoDone, videoInput.isReadyForMoreMediaData {
                try autoreleasepool {
                    if let sample = video.copyNextSampleBuffer() {
                        guard videoInput.append(sample) else { throw writer.error ?? MediaError.exportFailed }
                        frames += CMSampleBufferGetNumSamples(sample)
                        let seconds = CMSampleBufferGetPresentationTimeStamp(sample).seconds
                        let p = min(0.94, max(0, seconds / built.duration * 0.94))
                        if p - lastProgress >= 0.005 {
                            lastProgress = p
                            progress(p)
                        }
                    } else {
                        if reader.status == .failed { throw reader.error ?? MediaError.unreadable }
                        videoInput.markAsFinished()
                        videoDone = true
                    }
                }
                didWork = true
            }
            if !audioDone, let audio, let audioInput, audioInput.isReadyForMoreMediaData {
                try autoreleasepool {
                    if let sample = audio.copyNextSampleBuffer() {
                        guard audioInput.append(sample) else { throw writer.error ?? MediaError.exportFailed }
                    } else {
                        if reader.status == .failed { throw reader.error ?? MediaError.unreadable }
                        audioInput.markAsFinished()
                        audioDone = true
                    }
                }
                didWork = true
            }
            if didWork { lastActivity = Date() }
            else {
                if Date().timeIntervalSince(lastActivity) > 60 { throw error("Кодировщик не отвечает. Попробуйте другое разрешение или кодек.") }
                try await Task.sleep(nanoseconds: 2_000_000)
            }
        }
        try Task.checkCancellation()
        guard frames > 0 else { throw error("В экспортируемом файле нет видеокадров.") }
        progress(0.95)
        writer.endSession(atSourceTime: CMTime(seconds: built.duration, preferredTimescale: 90000))
        await withTaskCancellationHandler(operation: {
            await writer.finishWriting()
        }, onCancel: {
            if writer.status == .writing { writer.cancelWriting() }
        })
        try Task.checkCancellation()
        guard writer.status == .completed else { throw writer.error ?? MediaError.exportFailed }
        // Проверяем и реальные записанные сэмплы, и заявленную частоту.
        try await verifyVideo(url: url, fps: fps, duration: built.duration, size: size, expectedFrames: frames)
        try Task.checkCancellation()
        succeeded = true
        progress(1)
        return url
    }

    /// Проверка результата нужна в том числе для RIFE: метаданных 120 FPS недостаточно.
    static func verifyVideo(url: URL, fps: Int, duration: Double, size: CGSize? = nil,
                            expectedFrames: Int? = nil) async throws {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw error("Результат не содержит видеодорожку.")
        }
        let actualFPS = Double(try await track.load(.nominalFrameRate))
        let actualDuration = try await track.load(.timeRange).duration.seconds
        let expectedCount = Int(ceil(duration * Double(fps)))
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw MediaError.unreadable }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? MediaError.unreadable }
        defer { if reader.status == .reading { reader.cancelReading() } }
        var count = 0
        while true {
            try Task.checkCancellation()
            let samples: Int? = autoreleasepool {
                output.copyNextSampleBuffer().map { CMSampleBufferGetNumSamples($0) }
            }
            guard let samples else { break }
            count += samples
        }
        guard reader.status == .completed else { throw reader.error ?? MediaError.unreadable }
        let tolerance = max(1, Int(ceil(Double(fps) * 0.02)))
        // У очень коротких отрезков nominalFrameRate может быть оценочным.
        guard abs(count - expectedCount) <= tolerance,
              expectedFrames.map({ abs(count - $0) <= 1 }) ?? true,
              abs(actualDuration - duration) <= max(0.08, 2.0 / Double(fps)),
              duration < 0.2 || abs(actualFPS - Double(fps)) <= max(1, Double(fps) * 0.03) else {
            throw error("Файл не соответствует настройкам: \(count) кадров, \(String(format: "%.2f", actualFPS)) FPS. Ожидалось \(expectedCount) кадров при \(fps) FPS.")
        }
        if let size {
            let actual = try await track.load(.naturalSize)
            guard abs(actual.width - size.width) <= 1, abs(actual.height - size.height) <= 1 else {
                throw error("Разрешение результата не соответствует выбранному.")
            }
        }
    }

    static func saveToPhotos(_ url: URL) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { throw MediaError.noPhotoAccess }
        try await PHPhotoLibrary.shared().performChanges {
            _ = PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
        }
    }
}
