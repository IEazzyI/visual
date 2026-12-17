import XCTest
import AVFoundation
import UIKit
@testable import Visual

final class ExportSettingsTests: XCTestCase {
    func testHighFrameRateRecommendation() {
        let m = MediaItem(name: "test", kind: .video, fileName: "test.mov",
                          duration: 5, width: 1920, height: 1080, hasAudio: false, fps: 120)
        var p = Project()
        p.media = [m]
        p.main = [Clip(mediaID: m.id, track: .main, sourceDuration: 5)]
        XCTAssertEqual(ExportSettings.recommendedFPS(for: p), 120)
        p.main[0].speed = 0.5
        XCTAssertEqual(ExportSettings.recommendedFPS(for: p), 60)
        p.main[0].speed = 4
        XCTAssertEqual(ExportSettings.recommendedFPS(for: p), 120)
        XCTAssertEqual(ExportSettings.validFrameRate(999), 120)
        XCTAssertEqual(ExportSettings.validFrameRate(0), 1)
    }

    func testAutoBitrateScalesAndManualBitrate() {
        let size = CGSize(width: 1920, height: 1080)
        let a = ExportSettings(fps: 30, codec: .hevc)
        let b = ExportSettings(fps: 120, codec: .hevc)
        XCTAssertEqual(b.bitrate(for: size), a.bitrate(for: size) * 4)
        XCTAssertEqual(ExportSettings(bitrateMbps: 25).bitrate(for: size), 25_000_000)
    }

    private func projectWithImage() async throws -> Project {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 128, height: 128))
        let image = renderer.image { context in
            UIColor.magenta.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 128, height: 128))
        }
        let filename = "fps-test-\(UUID().uuidString).mov"
        try await ImageVideoMaker.make(from: image, to: Storage.url(filename), seconds: 1)
        let media = MediaItem(name: "image", kind: .image, fileName: filename,
                              duration: 1, width: 128, height: 128, hasAudio: false)
        var p = Project(aspect: .square)
        p.media = [media]
        p.main = [Clip(mediaID: media.id, track: .main, sourceDuration: 1)]
        return p
    }

    func testCompositionHonorsAllExplicitRates() async throws {
        let p = try await projectWithImage()
        defer { for item in p.media { try? FileManager.default.removeItem(at: Storage.url(item.fileName)) } }
        for fps in [24, 35, 60, 90, 120] {
            let result = try await CompositionBuilder.build(project: p, renderScale: 0.25, frameRate: fps)
            let built = try XCTUnwrap(result)
            XCTAssertEqual(built.videoComposition.frameDuration.seconds, 1.0 / Double(fps), accuracy: 0.000001)
        }
    }

    /// Читаем реально закодированные сэмплы, а не только настройки композиции.
    func test120FPSExportContains120Samples() async throws {
        let p = try await projectWithImage()
        defer { for item in p.media { try? FileManager.default.removeItem(at: Storage.url(item.fileName)) } }
        let url = try await Exporter.export(project: p,
                                            settings: ExportSettings(scale: 0.25, fps: 120, codec: .h264)) { _ in }
        defer { try? FileManager.default.removeItem(at: url) }
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let fps = try await track.load(.nominalFrameRate)
        XCTAssertEqual(Double(fps), 120, accuracy: 1)
        let reader = try AVAssetReader(asset: asset)
        let samples = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(samples)
        XCTAssertTrue(reader.startReading())
        var count = 0
        while let sample = samples.copyNextSampleBuffer() { count += CMSampleBufferGetNumSamples(sample) }
        XCTAssertEqual(reader.status, .completed)
        XCTAssertEqual(count, 120, accuracy: 1)
        let duration = try await asset.load(.duration).seconds
        XCTAssertEqual(duration, 1, accuracy: 0.03)
    }

    func testExportCancellation() async throws {
        let p = try await projectWithImage()
        defer { for item in p.media { try? FileManager.default.removeItem(at: Storage.url(item.fileName)) } }
        let task = Task {
            try await Exporter.export(project: p, settings: ExportSettings(scale: 0.25, fps: 30, codec: .h264)) { _ in }
        }
        task.cancel()
        do {
            let url = try await task.value
            try? FileManager.default.removeItem(at: url)
            XCTFail("Отменённый экспорт не должен возвращать видео")
        } catch is CancellationError {
            // Ожидаемое поведение.
        }
    }

    func testAudioMixExportKeepsAudio() async throws {
        var p = try await projectWithImage()
        let filename = "audio-test-\(UUID().uuidString).caf"
        let audioURL = Storage.url(filename)
        defer {
            for item in p.media { try? FileManager.default.removeItem(at: Storage.url(item.fileName)) }
            try? FileManager.default.removeItem(at: audioURL)
        }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48000))
        buffer.frameLength = 48000
        for channel in 0..<2 {
            for i in 0..<48000 {
                buffer.floatChannelData?[channel][i] = Float(sin(Double(i) * 2 * Double.pi * 440 / 48000)) * 0.1
            }
        }
        do {
            let file = try AVAudioFile(forWriting: audioURL, settings: format.settings)
            try file.write(from: buffer)
        }
        let media = MediaItem(name: "audio", kind: .audio, fileName: filename,
                              duration: 1, width: 0, height: 0, hasAudio: true)
        p.media.append(media)
        p.audios = [Clip(mediaID: media.id, track: .audio, sourceDuration: 1)]
        let url = try await Exporter.export(project: p, settings: ExportSettings(scale: 0.25, fps: 30, codec: .h264)) { _ in }
        defer { try? FileManager.default.removeItem(at: url) }
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let track = try XCTUnwrap(tracks.first)
        let duration = try await track.load(.timeRange).duration.seconds
        XCTAssertEqual(duration, 1, accuracy: 0.08)
    }
}
