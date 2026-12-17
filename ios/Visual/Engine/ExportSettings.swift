import Foundation
import AVFoundation

/// Настройки экспорта не зависят от параметров отдельного RIFE-клипа.
struct ExportSettings {
    enum Codec: String, CaseIterable, Identifiable {
        case h264, hevc
        var id: String { rawValue }
        var title: String { self == .h264 ? "H.264" : "HEVC (H.265)" }
        var avCodec: AVVideoCodecType { self == .h264 ? .h264 : .hevc }
    }

    static let frameRates = [15, 23, 24, 25, 30, 35, 40, 45, 50, 55, 60, 70, 80, 90, 100, 120]
    static let resolutions = [480, 720, 1080, 1440, 2160]
    var scale: CGFloat = 1
    var fps: Int = 30
    var codec: Codec = .hevc
    /// Мбит/с. 0 — автоматически.
    var bitrateMbps: Int = 0

    static func validFrameRate(_ fps: Int) -> Int {
        min(120, max(1, fps))
    }

    static func recommendedFPS(for project: Project) -> Int {
        let effective = (project.main + project.overlays).compactMap { clip -> Double? in
            guard let item = project.item(clip.mediaID), item.kind == .video,
                  item.fps.isFinite, clip.speed.isFinite else { return nil }
            return item.fps * clip.speed
        }.max() ?? 30
        // Для монтажа с фото рекомендуем 30 FPS; скорость клипа учитываем.
        let target = min(120, max(15, effective))
        return frameRates.min(by: { abs(Double($0) - target) < abs(Double($1) - target) }) ?? 30
    }

    func bitrate(for size: CGSize) -> Int {
        if bitrateMbps > 0 { return min(200, bitrateMbps) * 1_000_000 }
        // Масштабируем по числу пикселей и кадров; HEVC обычно эффективнее H.264.
        let pixelsPerSecond = Double(size.width * size.height) * Double(Self.validFrameRate(fps))
        let reference = 1920.0 * 1080 * 30
        let rate = (codec == .hevc ? 9_000_000.0 : 13_000_000.0) * pixelsPerSecond / reference
        return Int(min(180_000_000, max(2_000_000, rate)))
    }
}
