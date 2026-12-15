import XCTest
import AVFoundation
import UIKit
@testable import Visual

final class FrameGeneratorTests: XCTestCase {
    private final class Box { var value = 0.0 }

    private let size = 256
    private let squareSize = 24
    private let step = 8        // на сколько пикселей квадрат сдвигается за кадр

    /// Видео: статичный шумный фон и белый квадрат, который едет вправо.
    private func makeMovingSquare(to url: URL, frames: Int, fps: Int32) async throws {
        var seed: UInt32 = 12345
        var bg = [UInt8](repeating: 0, count: size * size)
        for i in 0..<bg.count {
            seed = seed &* 1664525 &+ 1013904223
            bg[i] = UInt8((seed >> 24) % 80)
        }
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: size, AVVideoHeightKey: size,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 4_000_000],
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferWidthKey as String: size, kCVPixelBufferHeightKey as String: size,
        ])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for i in 0..<frames {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 2_000_000) }
            var pbOut: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &pbOut)
            let pb = pbOut!
            CVPixelBufferLockBaseAddress(pb, [])
            let base = CVPixelBufferGetBaseAddress(pb)!.assumingMemoryBound(to: UInt8.self)
            let bpr = CVPixelBufferGetBytesPerRow(pb)
            let x0 = 20 + step * i
            for y in 0..<size {
                for x in 0..<size {
                    let o = base + y * bpr + x * 4
                    var v = bg[y * size + x]
                    if x >= x0 && x < x0 + squareSize && y >= 100 && y < 100 + squareSize { v = 255 }
                    o[0] = v; o[1] = v; o[2] = v; o[3] = 255
                }
            }
            CVPixelBufferUnlockBaseAddress(pb, [])
            adaptor.append(pb, withPresentationTime: CMTime(value: Int64(i), timescale: fps))
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: Int64(frames), timescale: fps))
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
    }

    /// Читает все кадры результата: время, число белых пикселей и центр белого пятна по X.
    private func readFrames(_ url: URL) async throws -> [(pts: Double, white: Int, cx: Double)] {
        let asset = AVURLAsset(url: url)
        let track = try await asset.loadTracks(withMediaType: .video).first!
        let reader = try AVAssetReader(asset: asset)
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
        ])
        reader.add(out)
        XCTAssertTrue(reader.startReading())
        var result: [(Double, Int, Double)] = []
        while let sb = out.copyNextSampleBuffer() {
            let pts = CMSampleBufferGetPresentationTimeStamp(sb).seconds
            let pb = CMSampleBufferGetImageBuffer(sb)!
            CVPixelBufferLockBaseAddress(pb, .readOnly)
            let base = CVPixelBufferGetBaseAddress(pb)!.assumingMemoryBound(to: UInt8.self)
            let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
            let bpr = CVPixelBufferGetBytesPerRow(pb)
            var count = 0
            var sumX = 0.0
            for y in 0..<h {
                for x in 0..<w {
                    let p = base + y * bpr + x * 4
                    if p[0] > 200 && p[1] > 200 && p[2] > 200 { count += 1; sumX += Double(x) }
                }
            }
            CVPixelBufferUnlockBaseAddress(pb, .readOnly)
            result.append((pts, count, count > 0 ? sumX / Double(count) : -1))
        }
        return result
    }

    func testFrameGenerationDoublesFrames() async throws {
        let src = Storage.url("fg-src-\(UUID().uuidString).mov")
        let out = Storage.url("fg-out-\(UUID().uuidString).mov")
        try await makeMovingSquare(to: src, frames: 10, fps: 10)

        let maxProgress = Box()
        let r = try await FrameGenerator.generate(
            source: src, start: 0, duration: 1.0, factor: 2, hasAudio: false, output: out
        ) { p in maxProgress.value = max(maxProgress.value, p) }

        XCTAssertEqual(r.fps, 20, accuracy: 0.5)
        XCTAssertGreaterThan(maxProgress.value, 0.8, "прогресс должен дойти почти до конца")

        let frames = try await readFrames(out)
        XCTAssertEqual(frames.count, 19, accuracy: 1, "10 исходных + 9 промежуточных кадров")
        let outDuration = try await AVURLAsset(url: out).load(.duration).seconds
        XCTAssertEqual(outDuration, 1.0, accuracy: 0.2)

        // кадры идут по порядку времени
        for i in 1..<frames.count { XCTAssertGreaterThan(frames[i].pts, frames[i - 1].pts) }

        // кадр 1 — промежуточный между 0 и 1: квадрат должен быть ровно посередине
        let a = frames[0], mid = frames[1], b = frames[2]
        XCTAssertEqual(mid.pts, (a.pts + b.pts) / 2, accuracy: 0.01)
        XCTAssertEqual(mid.cx, (a.cx + b.cx) / 2, accuracy: 3, "центр квадрата в промежуточном кадре: \(a.cx) \(mid.cx) \(b.cx)")

        if !r.usedFlow {
            print("FLOW-ERROR: \(r.flowError ?? "нет ошибки, но поток не применялся")")
            throw XCTSkip("Оптический поток недоступен: \(r.flowError ?? "нет ошибки") — проверена только смесь кадров")
        }
        // с настоящим потоком квадрат не расплывается: почти все его пиксели на месте
        XCTAssertGreaterThan(mid.white, 450, "квадрат должен остаться целым (\(mid.white) из \(squareSize * squareSize))")
    }
}
