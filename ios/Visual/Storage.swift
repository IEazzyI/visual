import Foundation
import AVFoundation
import UIKit
import CoreTransferable
import UniformTypeIdentifiers

enum Storage {
    static let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]

    static var mediaDir: URL {
        let u = docs.appendingPathComponent("Media", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    static func url(_ fileName: String) -> URL { mediaDir.appendingPathComponent(fileName) }
    static var projectURL: URL { docs.appendingPathComponent("project.json") }
}

/// Видео, выбранное в «Фото»: копируется в папку приложения.
struct MovieFile: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie, exporting: { movie in
            SentTransferredFile(movie.url)
        }, importing: { received in
            let ext = received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension
            let dest = Storage.url(UUID().uuidString + "." + ext)
            try FileManager.default.copyItem(at: received.file, to: dest)
            return MovieFile(url: dest)
        })
    }
}

enum MediaError: Error, LocalizedError {
    case unreadable, noPhotoAccess, exportFailed, empty
    var errorDescription: String? {
        switch self {
        case .unreadable: return "Не удалось прочитать файл"
        case .noPhotoAccess: return "Нет доступа к «Фото»: разрешите сохранение в настройках"
        case .exportFailed: return "Не удалось собрать видео"
        case .empty: return "Добавьте на таймлайн хотя бы одно видео или фото"
        }
    }
}

enum MediaProbe {
    static func probe(url: URL, name: String, kind: MediaKind) async throws -> MediaItem {
        let asset = AVURLAsset(url: url)
        let dur = try await asset.load(.duration).seconds
        guard dur.isFinite, dur > 0 else { throw MediaError.unreadable }
        var w = 0.0, h = 0.0, fps = 30.0
        if kind == .video, let vt = try await asset.loadTracks(withMediaType: .video).first {
            let size = try await vt.load(.naturalSize)
            let tf = try await vt.load(.preferredTransform)
            let s = size.applying(tf)
            w = abs(Double(s.width))
            h = abs(Double(s.height))
            let nominal = try await vt.load(.nominalFrameRate)
            if nominal > 0 { fps = Double(nominal) }
        }
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        return MediaItem(name: name, kind: kind, fileName: url.lastPathComponent,
                         duration: dur, width: w, height: h, hasAudio: !audioTracks.isEmpty, fps: fps)
    }
}

/// Превращает фото в видеофайл, чтобы дальше оно монтировалось как обычное видео.
enum ImageVideoMaker {
    static func make(from image: UIImage, to url: URL, seconds: Int) async throws {
        let maxDim: CGFloat = 1920
        let srcW = image.size.width, srcH = image.size.height
        guard srcW > 0, srcH > 0 else { throw MediaError.unreadable }
        let k = min(1, maxDim / max(srcW, srcH))
        let w = max(2, Int((srcW * k / 2).rounded(.down)) * 2)
        let h = max(2, Int((srcH * k / 2).rounded(.down)) * 2)

        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        fmt.opaque = true
        let upright = UIGraphicsImageRenderer(size: CGSize(width: w, height: h), format: fmt).image { _ in
            image.draw(in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        guard let cg = upright.cgImage else { throw MediaError.unreadable }

        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: w,
            AVVideoHeightKey: h,
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
                kCVPixelBufferWidthKey as String: w,
                kCVPixelBufferHeightKey as String: h,
            ])
        guard writer.canAdd(input) else { throw MediaError.unreadable }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? MediaError.unreadable }
        writer.startSession(atSourceTime: .zero)

        let fps: Int32 = 2
        for i in 0..<(seconds * Int(fps)) {
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            guard let pool = adaptor.pixelBufferPool else { throw MediaError.unreadable }
            var out: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out)
            guard let pb = out else { throw MediaError.unreadable }
            CVPixelBufferLockBaseAddress(pb, [])
            if let ctx = CGContext(
                data: CVPixelBufferGetBaseAddress(pb), width: w, height: h, bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(pb), space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) {
                ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
            CVPixelBufferUnlockBaseAddress(pb, [])
            adaptor.append(pb, withPresentationTime: CMTime(value: Int64(i), timescale: fps))
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: Int64(seconds), timescale: 1))
        await writer.finishWriting()
        if writer.status != .completed { throw writer.error ?? MediaError.unreadable }
    }
}
