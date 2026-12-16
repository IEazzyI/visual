import AVFoundation
import CoreVideo
import RifeMetal

/// Генерация кадров нейросетью RIFE, как в нашем скрин-рекордере:
/// выбираешь целевой FPS и качество, модель достраивает кадры в нужные моменты времени.
enum RifeGenerator {
    enum Quality: String, CaseIterable, Identifiable {
        case fast, balanced, best
        var id: String { rawValue }
        var title: String {
            switch self {
            case .fast: return "Быстро"
            case .balanced: return "Баланс"
            case .best: return "Максимум"
            }
        }
    }

    /// Целевая частота кадров (меньше 30 не имеет смысла).
    static let fpsOptions = [30, 35, 40, 45, 50, 55, 60, 70, 80, 90, 100, 120]

    struct ModelError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    struct Output {
        let duration: Double
        let fps: Double
        let hasAudio: Bool
    }

    static func generate(source: URL, start: Double, duration: Double, targetFPS: Int,
                         quality: Quality, hasAudio: Bool, output: URL,
                         progress: @escaping (Double) -> Void) async throws -> Output {
        let asset = AVURLAsset(url: source)
        let videoOnly = FileManager.default.temporaryDirectory
            .appendingPathComponent("rife-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: videoOnly) }

        let realDuration = try await renderVideo(asset: asset, destination: videoOnly, start: start,
                                                 duration: duration, targetFPS: targetFPS,
                                                 quality: quality, progress: progress)
        let audio = try await muxAudio(video: videoOnly, original: asset, start: start,
                                       duration: realDuration, wantAudio: hasAudio, destination: output)
        return Output(duration: realDuration, fps: Double(targetFPS), hasAudio: audio)
    }

    // MARK: - видео

    private static func renderVideo(asset: AVURLAsset, destination: URL, start: Double, duration: Double,
                                    targetFPS: Int, quality: Quality,
                                    progress: @escaping (Double) -> Void) async throws -> Double {
        let outputFPS = Double(targetFPS)
        let timescale = CMTimeScale(targetFPS * 1000)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw MediaError.unreadable }
        let transform = try await track.load(.preferredTransform)
        let sourceRate = try await track.load(.estimatedDataRate)

        let range = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 90000),
                                duration: CMTime(seconds: duration, preferredTimescale: 90000))
        let total = max(duration, 0.001)
        let targetFrameCount = Int(ceil(total * outputFPS))

        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = range
        let readerOutput = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ])
        guard reader.canAdd(readerOutput) else { throw MediaError.unreadable }
        reader.add(readerOutput)
        try? FileManager.default.removeItem(at: destination)
        guard reader.startReading() else { throw reader.error ?? MediaError.unreadable }

        var writer: AVAssetWriter?
        var videoInput: AVAssetWriterInput?
        var adaptor: AVAssetWriterInputPixelBufferAdaptor?
        var stream: RifeStream?
        var firstTime: Double?
        var previousTime: Double?
        var nextIndex = 0
        var lastFrame: CVPixelBuffer?

        func outputTime(_ i: Int) -> CMTime { CMTime(value: CMTimeValue(i) * 1000, timescale: timescale) }

        func append(_ buffer: CVPixelBuffer, at time: CMTime) async throws {
            guard let writer, let videoInput, let adaptor else { throw MediaError.exportFailed }
            while !videoInput.isReadyForMoreMediaData {
                if Task.isCancelled { throw CancellationError() }
                if writer.status == .failed { throw writer.error ?? MediaError.exportFailed }
                try await Task.sleep(nanoseconds: 2_000_000)
            }
            guard adaptor.append(buffer, withPresentationTime: time) else {
                throw writer.error ?? MediaError.exportFailed
            }
        }

        func fail(_ e: Error) -> Error {
            reader.cancelReading()
            writer?.cancelWriting()
            try? FileManager.default.removeItem(at: destination)
            return e
        }

        do {
            while let sample = readerOutput.copyNextSampleBuffer() {
                if Task.isCancelled { throw CancellationError() }
                guard let frame = CMSampleBufferGetImageBuffer(sample) else { continue }
                let sampleTime = CMSampleBufferGetPresentationTimeStamp(sample).seconds
                lastFrame = frame

                if writer == nil {
                    let width = CVPixelBufferGetWidth(frame)
                    let height = CVPixelBufferGetHeight(frame)
                    let bitrate = Int(min(max(sourceRate * 2, 8_000_000), 60_000_000))
                    let w = try AVAssetWriter(url: destination, fileType: .mp4)
                    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
                        AVVideoCodecKey: AVVideoCodecType.hevc,
                        AVVideoWidthKey: width,
                        AVVideoHeightKey: height,
                        AVVideoCompressionPropertiesKey: [
                            AVVideoAverageBitRateKey: bitrate,
                            AVVideoExpectedSourceFrameRateKey: targetFPS,
                            AVVideoMaxKeyFrameIntervalKey: targetFPS,
                        ],
                    ])
                    input.transform = transform
                    input.mediaTimeScale = timescale
                    let pa = AVAssetWriterInputPixelBufferAdaptor(
                        assetWriterInput: input,
                        sourcePixelBufferAttributes: [
                            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                            kCVPixelBufferWidthKey as String: width,
                            kCVPixelBufferHeightKey as String: height,
                            kCVPixelBufferMetalCompatibilityKey as String: true,
                            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
                        ])
                    guard w.canAdd(input) else { throw MediaError.exportFailed }
                    w.add(input)
                    guard w.startWriting() else { throw w.error ?? MediaError.exportFailed }
                    w.startSession(atSourceTime: .zero)

                    let rife: RifeInterpolator
                    let rifeStream: RifeStream
                    do {
                        switch quality {
                        case .fast: rife = try RifeInterpolator(configuration: .bundled(qualityTier: .fast))
                        case .balanced: rife = try RifeInterpolator(configuration: .bundled(qualityTier: .balanced))
                        case .best: rife = try RifeInterpolator(configuration: .bundled(qualityTier: .hq))
                        }
                        rifeStream = try rife.makeStream(width: width, height: height)
                        // первый push только заполняет кэш модели
                        _ = try rifeStream.push(frame, timesteps: [])
                    } catch {
                        w.cancelWriting()
                        throw ModelError(message: "RIFE: \(error.localizedDescription)")
                    }
                    writer = w; videoInput = input; adaptor = pa; stream = rifeStream
                    firstTime = sampleTime
                    previousTime = 0
                    try await append(frame, at: outputTime(0))
                    nextIndex = 1
                    continue
                }

                guard let origin = firstTime, let prev = previousTime, let stream else { continue }
                let current = sampleTime - origin
                let gap = current - prev
                guard gap > 0 else { continue }

                var targets: [(index: Int, t: Float?)] = []
                var timesteps: [Float] = []
                while nextIndex < targetFrameCount {
                    let targetTime = Double(nextIndex) / outputFPS
                    if targetTime > current + 0.0000001 { break }
                    let fraction = (targetTime - prev) / gap
                    if fraction >= 0.99999 {
                        targets.append((nextIndex, nil))
                    } else if fraction > 0 {
                        let t = Float(fraction)
                        targets.append((nextIndex, t))
                        timesteps.append(t)
                    }
                    nextIndex += 1
                }

                let generated = try stream.push(frame, timesteps: timesteps)
                var gi = 0
                for target in targets {
                    if target.t == nil {
                        try await append(frame, at: outputTime(target.index))
                    } else {
                        guard gi < generated.count else { throw ModelError(message: "Модель вернула недостаточно кадров.") }
                        try await append(generated[gi], at: outputTime(target.index))
                        gi += 1
                    }
                }
                previousTime = current
                progress(min(max(current / total, 0), 1))
            }

            if reader.status == .failed { throw reader.error ?? MediaError.unreadable }
            guard let writer, let videoInput, let lastFrame else { throw MediaError.unreadable }
            while nextIndex < targetFrameCount {
                try await append(lastFrame, at: outputTime(nextIndex))
                nextIndex += 1
            }
            progress(1)
            videoInput.markAsFinished()
            await writer.finishWriting()
            guard writer.status == .completed else { throw writer.error ?? MediaError.exportFailed }
        } catch {
            throw fail(error)
        }
        return Double(targetFrameCount) / outputFPS
    }

    // MARK: - звук

    /// Склеивает новое видео с исходным звуком нужного отрезка. Возвращает, есть ли звук в результате.
    private static func muxAudio(video: URL, original: AVURLAsset, start: Double, duration: Double,
                                 wantAudio: Bool, destination: URL) async throws -> Bool {
        let videoAsset = AVURLAsset(url: video)
        guard let vt = try await videoAsset.loadTracks(withMediaType: .video).first else { throw MediaError.unreadable }
        let vRange = try await vt.load(.timeRange)
        let comp = AVMutableComposition()
        guard let cv = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw MediaError.exportFailed }
        try cv.insertTimeRange(vRange, of: vt, at: .zero)
        cv.preferredTransform = try await vt.load(.preferredTransform)

        var hasAudio = false
        if wantAudio {
            let want = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 90000),
                                   duration: CMTime(seconds: duration, preferredTimescale: 90000))
            for at in try await original.loadTracks(withMediaType: .audio) {
                let ar = try await at.load(.timeRange)
                let clipped = ar.intersection(want)
                guard clipped.duration.seconds > 0,
                      let ca = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
                else { continue }
                try ca.insertTimeRange(clipped, of: at, at: CMTimeSubtract(clipped.start, want.start))
                hasAudio = true
            }
        }

        guard let session = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetPassthrough)
        else { throw MediaError.exportFailed }
        try? FileManager.default.removeItem(at: destination)
        session.outputURL = destination
        session.outputFileType = .mov
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            session.exportAsynchronously { c.resume() }
        }
        guard session.status == .completed else { throw session.error ?? MediaError.exportFailed }
        return hasAudio
    }
}
