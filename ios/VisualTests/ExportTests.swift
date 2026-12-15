import XCTest
import AVFoundation
import UIKit
@testable import Visual

final class ExportTests: XCTestCase {

    private func solidImage(_ color: UIColor, _ size: CGSize) -> UIImage {
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        return UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
            color.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
        }
    }

    private func makeMedia(_ color: UIColor, seconds: Int) async throws -> MediaItem {
        let name = "test-\(UUID().uuidString).mov"
        try await ImageVideoMaker.make(from: solidImage(color, CGSize(width: 640, height: 360)),
                                       to: Storage.url(name), seconds: seconds)
        return MediaItem(name: "t", kind: .image, fileName: name, duration: Double(seconds),
                         width: 640, height: 360, hasAudio: false)
    }

    /// RGB пикселя в точке (x, y) — доли кадра, начало сверху слева.
    private func pixel(_ cg: CGImage, _ x: Double, _ y: Double) -> (r: Int, g: Int, b: Int) {
        var data = [UInt8](repeating: 0, count: 4)
        let ctx = CGContext(data: &data, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let px = Double(cg.width) * x, py = Double(cg.height) * y
        ctx.draw(cg, in: CGRect(x: -px, y: -(Double(cg.height) - py - 1), width: Double(cg.width), height: Double(cg.height)))
        return (Int(data[0]), Int(data[1]), Int(data[2]))
    }

    private func frame(_ url: URL, at t: Double) async throws -> CGImage {
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        gen.requestedTimeToleranceBefore = .zero
        gen.requestedTimeToleranceAfter = .zero
        return try await gen.image(at: CMTime(seconds: t, preferredTimescale: 600)).image
    }

    func testExportWithOverlayAndText() async throws {
        let red = try await makeMedia(.red, seconds: 3)
        let blue = try await makeMedia(.blue, seconds: 3)

        var p = Project()
        p.aspect = .vertical
        p.media = [red, blue]
        p.main = [Clip(mediaID: red.id, track: .main, sourceDuration: 2)]
        p.overlays = [Clip(mediaID: blue.id, track: .overlay, start: 0.5, sourceDuration: 1.2,
                           scale: 0.3, posX: 0.75, posY: 0.2)]
        p.texts = [TextItem(text: "Hello", start: 0, duration: 2, size: 0.1, posY: 0.85, anim: .none)]

        let url = try await Exporter.export(project: p, scale: 0.5) { _ in }
        let asset = AVURLAsset(url: url)
        let dur = try await asset.load(.duration).seconds
        XCTAssertEqual(dur, 2, accuracy: 0.25, "длительность файла")

        let size = try await asset.loadTracks(withMediaType: .video).first!.load(.naturalSize)
        XCTAssertEqual(size.width, 540, accuracy: 2)
        XCTAssertEqual(size.height, 960, accuracy: 2)

        // t = 1.0: основной красный кадр, сверху справа синяя накладка
        let cg = try await frame(url, at: 1.0)
        let center = pixel(cg, 0.5, 0.5)
        XCTAssertGreaterThan(center.r, 170, "центр должен быть красным: \(center)")
        XCTAssertLessThan(center.b, 90, "центр должен быть красным: \(center)")

        let ov = pixel(cg, 0.75, 0.2)
        XCTAssertGreaterThan(ov.b, 170, "накладка должна быть синей: \(ov)")
        XCTAssertLessThan(ov.r, 90, "накладка должна быть синей: \(ov)")

        // t = 0.2: накладки ещё нет
        let early = try await frame(url, at: 0.2)
        let noOv = pixel(early, 0.75, 0.2)
        XCTAssertLessThan(noOv.b, 90, "до старта накладки точка не синяя: \(noOv)")

        // текст: рядом с (0.5, 0.85) должны быть светлые пиксели
        var whitish = 0
        for i in 0..<40 {
            let px = pixel(cg, 0.30 + Double(i) * 0.01, 0.85)
            if px.g > 200 && px.b > 200 { whitish += 1 }
        }
        XCTAssertGreaterThan(whitish, 0, "текст должен быть виден")
    }

    func testSpeedAndSplitChangeDuration() async throws {
        let red = try await makeMedia(.red, seconds: 4)
        var p = Project()
        p.media = [red]
        p.main = [
            Clip(mediaID: red.id, track: .main, sourceDuration: 2, speed: 2),
            Clip(mediaID: red.id, track: .main, sourceStart: 1, sourceDuration: 2),
        ]
        p.normalize()
        XCTAssertEqual(p.duration, 3, accuracy: 0.001)
        XCTAssertEqual(p.main[1].start, 1, accuracy: 0.001)

        let built = try await CompositionBuilder.build(project: p, renderScale: 0.25)
        XCTAssertNotNil(built)
        XCTAssertEqual(built!.duration, 3, accuracy: 0.1)
    }

    func testFilterBlackAndWhite() async throws {
        let red = try await makeMedia(.red, seconds: 2)
        var p = Project()
        p.media = [red]
        var c = Clip(mediaID: red.id, track: .main, sourceDuration: 1)
        c.filter = .bw
        p.main = [c]
        let url = try await Exporter.export(project: p, scale: 0.25) { _ in }
        let px = pixel(try await frame(url, at: 0.5), 0.5, 0.5)
        XCTAssertLessThan(abs(px.r - px.g), 40, "ч/б фильтр: \(px)")
        XCTAssertLessThan(abs(px.g - px.b), 40, "ч/б фильтр: \(px)")
    }
}
