import Foundation
import CoreGraphics

enum MediaKind: String, Codable {
    case video, image, audio
}

struct MediaItem: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var kind: MediaKind
    var fileName: String      // файл лежит в Documents/Media
    var duration: Double
    var width: Double
    var height: Double
    var hasAudio: Bool
    var fps: Double = 30
}

// Свой декодер, чтобы старые сохранённые проекты (без fps) продолжали открываться.
extension MediaItem {
    enum CodingKeys: String, CodingKey {
        case id, name, kind, fileName, duration, width, height, hasAudio, fps
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        kind = try c.decode(MediaKind.self, forKey: .kind)
        fileName = try c.decode(String.self, forKey: .fileName)
        duration = try c.decode(Double.self, forKey: .duration)
        width = try c.decode(Double.self, forKey: .width)
        height = try c.decode(Double.self, forKey: .height)
        hasAudio = try c.decode(Bool.self, forKey: .hasAudio)
        fps = try c.decodeIfPresent(Double.self, forKey: .fps) ?? 30
    }
}

enum FilterPreset: String, Codable, CaseIterable, Identifiable {
    case none, vivid, warm, cool, bw, vintage, drama
    var id: String { rawValue }
    var title: String {
        switch self {
        case .none: return "Без фильтра"
        case .vivid: return "Яркий"
        case .warm: return "Тёплый"
        case .cool: return "Холодный"
        case .bw: return "Ч/Б"
        case .vintage: return "Винтаж"
        case .drama: return "Драма"
        }
    }
}

enum TrackKind: String, Codable {
    case main, overlay, audio
}

enum TextAnim: String, Codable, CaseIterable, Identifiable {
    case none, fade, pop, slide
    var id: String { rawValue }
    var title: String {
        switch self {
        case .none: return "Нет"
        case .fade: return "Появление"
        case .pop: return "Всплытие"
        case .slide: return "Снизу"
        }
    }
}

enum AspectOption: String, Codable, CaseIterable, Identifiable {
    case vertical, horizontal, square
    var id: String { rawValue }
    var title: String {
        switch self {
        case .vertical: return "9:16"
        case .horizontal: return "16:9"
        case .square: return "1:1"
        }
    }
    var size: CGSize {
        switch self {
        case .vertical: return CGSize(width: 1080, height: 1920)
        case .horizontal: return CGSize(width: 1920, height: 1080)
        case .square: return CGSize(width: 1080, height: 1080)
        }
    }
    var ratio: CGFloat { size.width / size.height }
}

struct Clip: Codable, Identifiable, Equatable {
    var id = UUID()
    var mediaID: UUID
    var track: TrackKind
    var start: Double = 0            // позиция на таймлайне (на основной дорожке считается по порядку)
    var sourceStart: Double = 0      // с какой секунды файла
    var sourceDuration: Double       // сколько секунд файла берём
    var speed: Double = 1
    var volume: Double = 1
    var fadeIn: Double = 0
    var fadeOut: Double = 0
    var filter: FilterPreset = .none
    var brightness: Double = 0       // -0.5 ... 0.5
    var contrast: Double = 1         // 0.5 ... 1.5
    var saturation: Double = 1       // 0 ... 2
    var opacity: Double = 1
    var scale: Double = 1            // 1 = вписать в кадр
    var posX: Double = 0.5           // 0...1 слева направо
    var posY: Double = 0.5           // 0...1 сверху вниз
    var rotation: Double = 0         // градусы

    var duration: Double { sourceDuration / max(speed, 0.01) }
    var end: Double { start + duration }
}

struct TextItem: Codable, Identifiable, Equatable {
    var id = UUID()
    var text: String
    var start: Double = 0
    var duration: Double = 3
    var size: Double = 0.07          // доля высоты кадра
    var colorHex: String = "FFFFFF"
    var posX: Double = 0.5
    var posY: Double = 0.75
    var bold: Bool = true
    var outline: Bool = false
    var box: Bool = false
    var shadow: Bool = true
    var anim: TextAnim = .pop
    var end: Double { start + duration }
}

struct Project: Codable, Equatable {
    var aspect: AspectOption = .vertical
    var media: [MediaItem] = []
    var main: [Clip] = []
    var overlays: [Clip] = []
    var audios: [Clip] = []
    var texts: [TextItem] = []

    var duration: Double { main.reduce(0) { $0 + $1.duration } }

    func item(_ id: UUID) -> MediaItem? { media.first { $0.id == id } }

    /// Приводит проект в согласованное состояние: основная дорожка идёт подряд, длины не выходят за файл.
    mutating func normalize() {
        let items = media
        func fix(_ c: inout Clip) {
            guard let m = items.first(where: { $0.id == c.mediaID }) else { return }
            c.sourceStart = min(max(0, c.sourceStart), max(0, m.duration - 0.1))
            c.sourceDuration = min(max(0.1, c.sourceDuration), max(0.1, m.duration - c.sourceStart))
            c.speed = min(max(0.1, c.speed), 8)
        }
        var t = 0.0
        for i in main.indices {
            fix(&main[i])
            main[i].start = t
            t += main[i].duration
        }
        for i in overlays.indices {
            fix(&overlays[i])
            overlays[i].start = max(0, overlays[i].start)
        }
        for i in audios.indices {
            fix(&audios[i])
            audios[i].start = max(0, audios[i].start)
        }
        for i in texts.indices {
            texts[i].start = max(0, texts[i].start)
            texts[i].duration = max(0.2, texts[i].duration)
        }
    }
}
