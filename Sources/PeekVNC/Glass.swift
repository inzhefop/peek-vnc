import SwiftUI

/// Liquid Glass on macOS 26+, with material/bordered fallbacks for macOS 14–15.
/// Glass only appears when the binary is stamped with a macOS 26+ SDK (see scripts/build-app.sh).
extension View {
    /// A floating glass panel (falls back to a material card).
    @ViewBuilder
    func glassCard(cornerRadius: CGFloat = 20) -> some View {
        if #available(macOS 26, *) {
            glassEffect(.regular, in: .rect(cornerRadius: cornerRadius))
        } else {
            background(.regularMaterial, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        }
    }

    /// Prominent (tinted) glass button: the primary action of a screen.
    @ViewBuilder
    func prominentGlassButton() -> some View {
        if #available(macOS 26, *) {
            buttonStyle(.glassProminent)
        } else {
            buttonStyle(.borderedProminent)
        }
    }

    /// Plain glass button: secondary actions next to a prominent one.
    @ViewBuilder
    func glassButton() -> some View {
        if #available(macOS 26, *) {
            buttonStyle(.glass)
        } else {
            buttonStyle(.bordered)
        }
    }
}

/// A rounded, tinted tile holding an SF Symbol: used for list rows and the detail hero.
struct SymbolTile: View {
    let systemName: String
    var size: CGFloat = 28
    var tint: Color = .accentColor

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: size * 0.5, weight: .medium))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(
                RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
                    .fill(tint.gradient)
            )
    }
}
