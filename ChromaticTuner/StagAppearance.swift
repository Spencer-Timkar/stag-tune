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

    /// How far each jaw stays open when tuned. Broad or hooked jaws stop sooner,
    /// leaving the same gap around the note as Classic's.
    var tunedJawAngle: Double {
        switch beetle {
        case .classic: 6
        case .ember: 9.5
        case .jade: 10
        case .glacier: 11.5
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

/// Shared motion values so every screen moves with the same curves.
enum StagMotion {
    /// Strong ease-out (0.23, 1, 0.32, 1): starts fast, so the response feels immediate.
    static func easeOut(_ duration: Double) -> Animation {
        .timingCurve(0.23, 1, 0.32, 1, duration: duration)
    }

    static let enter = easeOut(0.35)
    static let exit = easeOut(0.2)
    static let press = easeOut(0.16)
    /// Ambient colour following a beetle change; the beetle itself switches instantly.
    static let palette = easeOut(0.28)
    /// Selection indicators moving between options.
    static let select = Animation.spring(duration: 0.35, bounce: 0.15)
    /// A small confirmation, such as the equipped checkmark arriving.
    static let confirm = Animation.spring(duration: 0.45, bounce: 0.25)
}

private extension Color {
    init(rgb: Int) {
        self.init(red: Double(rgb >> 16) / 255, green: Double(rgb >> 8 & 255) / 255, blue: Double(rgb & 255) / 255)
    }
}

extension EnvironmentValues {
    @Entry var stagAppearance = StagAppearance.classic
}
