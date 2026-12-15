import SwiftUI
import TunerCore

struct StagAppearance: Equatable, Sendable {
    let beetle: Beetle
    let accessory: Accessory?

    static let classic = StagAppearance(beetle: .classic, accessory: nil)
    let background = Color(red: 0.025, green: 0.03, blue: 0.028)
    let text = Color(red: 0.92, green: 0.91, blue: 0.85)
    var buttonText: Color { background }
    var accentText: Color { beetle == .classic ? Color(rgb: 0xCE9FFF) : accent }
    var accent: Color {
        switch beetle {
        case .classic: Color(red: 0.68, green: 0.35, blue: 0.96)
        case .jade: Color(rgb: 0x57E3AD)
        case .ember: Color(rgb: 0xFF996C)
        case .glacier: Color(rgb: 0x87D7FF)
        }
    }

    var middle: Color {
        switch beetle {
        case .classic: Color(red: 0.042, green: 0.025, blue: 0.056)
        case .jade: Color(rgb: 0x08271F)
        case .ember: Color(rgb: 0x2C140E)
        case .glacier: Color(rgb: 0x0B2130)
        }
    }

    /// Rotates the violet (273°) tuned glow to this beetle's accent hue.
    var glowHueShift: Double {
        switch beetle {
        case .classic: 0
        case .jade: -116
        case .ember: 105
        case .glacier: -73
        }
    }

    var gradient: LinearGradient {
        LinearGradient(colors: [background, middle, background], startPoint: .top, endPoint: .bottom)
    }
}

private extension Color {
    init(rgb: Int) {
        self.init(red: Double(rgb >> 16) / 255, green: Double(rgb >> 8 & 255) / 255, blue: Double(rgb & 255) / 255)
    }
}

extension EnvironmentValues {
    @Entry var stagAppearance = StagAppearance.classic
}
