import SwiftUI

extension Color {
    init(hex: UInt32) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255.0,
            green: Double((hex >> 8) & 0xFF) / 255.0,
            blue: Double(hex & 0xFF) / 255.0,
            opacity: 1.0
        )
    }
}

/// 液态玻璃界面配色：冷色光晕、半透明材质与柔和高光。
enum Palette {
    static let background = Color(hex: 0x07101F)
    static let card = Color.white.opacity(0.07)
    static let cardStroke = Color.white.opacity(0.16)
    static let inputBackground = Color.white.opacity(0.055)
    static let text = Color(hex: 0xF4F8FF)
    static let muted = Color(hex: 0xA5B4CC)
    static let blue = Color(hex: 0x67D7FF)
    static let cyan = Color(hex: 0x72F1E5)
    static let violet = Color(hex: 0xB39BFF)
    static let green = Color(hex: 0x65EDB3)
    static let amber = Color(hex: 0xFFC673)
    static let red = Color(hex: 0xFF8295)
    static let altButton = Color(hex: 0x7794C7)
}

struct LiquidBackground: View {
    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Color(hex: 0x07101F), Color(hex: 0x10172B), Color(hex: 0x080D18)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            Circle()
                .fill(
                    RadialGradient(
                        colors: [Palette.blue.opacity(0.38), Palette.blue.opacity(0)],
                        center: .center,
                        startRadius: 4,
                        endRadius: 210
                    )
                )
                .frame(width: 420, height: 420)
                .blur(radius: 24)
                .offset(x: 145, y: -330)

            Circle()
                .fill(
                    RadialGradient(
                        colors: [Palette.violet.opacity(0.28), Palette.violet.opacity(0)],
                        center: .center,
                        startRadius: 4,
                        endRadius: 230
                    )
                )
                .frame(width: 460, height: 460)
                .blur(radius: 34)
                .offset(x: -175, y: 40)

            Circle()
                .fill(
                    RadialGradient(
                        colors: [Palette.cyan.opacity(0.16), Palette.cyan.opacity(0)],
                        center: .center,
                        startRadius: 4,
                        endRadius: 230
                    )
                )
                .frame(width: 460, height: 460)
                .blur(radius: 38)
                .offset(x: 160, y: 490)
        }
        .ignoresSafeArea()
    }
}

extension LogEntry.Level {
    var color: Color {
        switch self {
        case .info: return Palette.muted
        case .success: return Palette.green
        case .warning: return Palette.amber
        case .error: return Palette.red
        }
    }
}
