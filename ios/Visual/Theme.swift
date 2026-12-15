import SwiftUI
import UIKit

extension Color {
    init(hex: String) {
        var s = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        if s.count == 3 { s = s.map { "\($0)\($0)" }.joined() }
        var v: UInt64 = 0
        Scanner(string: s).scanHexInt64(&v)
        self.init(.sRGB,
                  red: Double((v >> 16) & 0xFF) / 255,
                  green: Double((v >> 8) & 0xFF) / 255,
                  blue: Double(v & 0xFF) / 255,
                  opacity: 1)
    }
}

extension UIColor {
    convenience init(hex: String) {
        var s = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        if s.count == 3 { s = s.map { "\($0)\($0)" }.joined() }
        var v: UInt64 = 0
        Scanner(string: s).scanHexInt64(&v)
        self.init(red: CGFloat((v >> 16) & 0xFF) / 255,
                  green: CGFloat((v >> 8) & 0xFF) / 255,
                  blue: CGFloat(v & 0xFF) / 255,
                  alpha: 1)
    }
}

enum Theme {
    static let bg = Color(hex: "0D0E12")
    static let panel = Color(hex: "15171E")
    static let panel2 = Color(hex: "1C1F29")
    static let line = Color(hex: "2A2E3B")
    static let accent = Color(hex: "7C5CFF")
    static let muted = Color(hex: "8B91A4")
    static let mainTrack = Color(hex: "4338CA")
    static let overlayTrack = Color(hex: "0369A1")
    static let textTrack = Color(hex: "B45309")
    static let audioTrack = Color(hex: "047857")
    static let playhead = Color(hex: "FF4D6D")
}

func formatTime(_ t: Double) -> String {
    let t = max(0, t)
    let m = Int(t) / 60
    let s = t - Double(m * 60)
    return String(format: "%d:%04.1f", m, s)
}
