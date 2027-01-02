import SwiftUI
import MultumCore

struct MessengerBadgeView: View {
    let descriptor: ProviderDescriptor?
    let fallbackID: ProviderID
    var size: CGFloat = 24
    var isDimmed: Bool = false

    private var color: Color {
        Color(hex: descriptor?.brandColorHex ?? "#64748B")
    }

    private var iconName: String {
        descriptor?.sfSymbolName ?? "bubble.left.fill"
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                .fill(color.gradient)
            if let assetName = descriptor?.assetIconName {
                Image(assetName)
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    .frame(width: size * 0.62, height: size * 0.62)
                    .foregroundStyle(.white)
            } else {
                Image(systemName: iconName)
                    .font(.system(size: size * 0.52, weight: .semibold))
                    .foregroundStyle(.white)
            }
            if isDimmed {
                RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                    .fill(Color.black.opacity(0.45))
            }
        }
        .frame(width: size, height: size)
        .accessibilityLabel(descriptor?.displayName ?? fallbackID.rawValue)
    }
}

struct AIProviderBadgeView: View {
    let provider: AIProviderID
    var size: CGFloat = 32
    var isDimmed: Bool = false

    private var color: Color {
        Color(hex: provider.brandColorHex)
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                .fill(color.gradient)
            Image(systemName: provider.sfSymbolName)
                .font(.system(size: size * 0.52, weight: .semibold))
                .foregroundStyle(.white)
            if isDimmed {
                RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                    .fill(Color.black.opacity(0.45))
            }
        }
        .frame(width: size, height: size)
        .saturation(isDimmed ? 0.0 : 1.0)
        .opacity(isDimmed ? 0.55 : 1.0)
        .accessibilityLabel(provider.displayName)
    }
}

extension Color {
    init(hex: String) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&int)
        let r, g, b: Double
        if cleaned.count == 6 {
            r = Double((int >> 16) & 0xFF) / 255.0
            g = Double((int >> 8) & 0xFF) / 255.0
            b = Double(int & 0xFF) / 255.0
        } else {
            r = 0.4; g = 0.5; b = 0.7
        }
        self.init(red: r, green: g, blue: b)
    }
}
