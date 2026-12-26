import AppKit
import SwiftUI

enum DeskPalette {
    private static func adaptive(_ light: UInt32, _ dark: UInt32) -> Color {
        func rgb(_ hex: UInt32) -> NSColor {
            NSColor(srgbRed: CGFloat((hex >> 16) & 255) / 255,
                    green: CGFloat((hex >> 8) & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: 1)
        }
        return Color(nsColor: NSColor(name: nil) { appearance in
            rgb(appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light)
        })
    }
    static let accent = adaptive(0x5352C9, 0xA7A4FF)
    static let accentFill = adaptive(0x5856CE, 0x6761DD)
    static let canvas = adaptive(0xF6F7F9, 0x18191E)
    static let sidebar = adaptive(0xEFEFF3, 0x202127)
    static let panel = adaptive(0xFFFFFF, 0x26272E)
    static let inset = adaptive(0xF4F4F8, 0x303139)
    static let selection = adaptive(0xE2E1F6, 0x383650)
    static let ink = adaptive(0x222332, 0xEEEEF3)
    static let muted = adaptive(0x676B7C, 0xB3B5C2)
    static let line = adaptive(0xDDDDE6, 0x3D3F49)
}

struct DeskSectionHeader: View {
    let title: String
    var subtitle: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.system(size: 27, weight: .semibold)).tracking(-0.7)
                .foregroundStyle(DeskPalette.ink).accessibilityAddTraits(.isHeader)
            if let subtitle, !subtitle.isEmpty {
                Text(subtitle).font(.system(size: 12)).foregroundStyle(DeskPalette.muted)
            }
        }
    }
}

extension View {
    func deskCard() -> some View {
        self.background(DeskPalette.panel, in: RoundedRectangle(cornerRadius: 12))
            .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(DeskPalette.line, lineWidth: 1).allowsHitTesting(false) }
    }
}

struct DeskButtonStyle: ButtonStyle {
    var primary = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .medium))
            .padding(.horizontal, 12).frame(minHeight: 32)
            .foregroundStyle(primary ? .white : DeskPalette.ink)
            .background(primary ? DeskPalette.accentFill : DeskPalette.panel, in: RoundedRectangle(cornerRadius: 7))
            .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(primary ? .clear : DeskPalette.line).allowsHitTesting(false) }
            .contentShape(RoundedRectangle(cornerRadius: 7))
            .opacity(!enabled ? 0.48 : (configuration.isPressed ? 0.74 : 1))
    }
}

/// A two-unit server, drawn on a 24-point grid to stay legible in both library layouts.
struct RackGlyph: View {
    var body: some View {
        Canvas { graphics, size in
            let scale = min(size.width, size.height) / 24
            graphics.scaleBy(x: scale, y: scale)
            let tint = GraphicsContext.Shading.color(DeskPalette.accent)
            for y in [4.0, 13.0] {
                let box = CGRect(x: 2, y: y, width: 20, height: 7)
                graphics.stroke(Path(roundedRect: box, cornerRadius: 2.1), with: tint, lineWidth: 1.5)
                graphics.fill(Path(ellipseIn: CGRect(x: 5, y: y + 2.55, width: 1.9, height: 1.9)), with: tint)
                var slot = Path()
                slot.move(to: CGPoint(x: 14, y: y + 3.5))
                slot.addLine(to: CGPoint(x: 18, y: y + 3.5))
                graphics.stroke(slot, with: tint, style: StrokeStyle(lineWidth: 1.4, lineCap: .round))
            }
        }
        .accessibilityHidden(true)
    }
}

// Keep SwiftTerm and the SwiftUI surfaces around it in the same color space.
enum TerminalTheme {
    static let background = NSColor(srgbRed: 0.063, green: 0.075, blue: 0.106, alpha: 1)
    static let canvas = Color(nsColor: background)
    static let bar = Color(red: 0.101, green: 0.117, blue: 0.161)
    static let surface = Color(red: 0.178, green: 0.203, blue: 0.267)
    static let line = Color.white.opacity(0.10)
    static let ink = Color(red: 0.93, green: 0.94, blue: 0.98)
    static let muted = Color(red: 0.66, green: 0.70, blue: 0.79)
    static let accent = Color(red: 0.71, green: 0.69, blue: 1)
    static let live = Color(red: 0.36, green: 0.86, blue: 0.70)
    static let waiting = Color(red: 0.98, green: 0.76, blue: 0.42)
    static let offline = Color(red: 1, green: 0.55, blue: 0.57)
}

struct TerminalButtonStyle: ButtonStyle {
    var filled = false
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, 7).frame(minHeight: 24)
            .background(Color.white.opacity(configuration.isPressed ? 0.16 : hovering ? 0.10 : filled ? 0.06 : 0),
                        in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
    }
}
