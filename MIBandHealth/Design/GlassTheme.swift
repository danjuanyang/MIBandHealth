import SwiftUI

/// Liquid Glass design language (iOS 26).
///
/// A deep, calm canvas with slow aurora colour fields gives the glass
/// something to refract; content floats in interactive glass cards,
/// grouped in a GlassEffectContainer so neighbouring surfaces blend
/// and morph the way the system material intends.
enum Palette {
    static let mint = Color(red: 0.36, green: 0.92, blue: 0.72)
    static let sky = Color(red: 0.35, green: 0.72, blue: 1.0)
    static let violet = Color(red: 0.62, green: 0.48, blue: 1.0)
    static let coral = Color(red: 1.0, green: 0.52, blue: 0.45)
    static let amber = Color(red: 1.0, green: 0.76, blue: 0.35)
    static let rose = Color(red: 1.0, green: 0.45, blue: 0.62)

    static func recovery(_ score: Int?) -> Color {
        guard let score else { return .secondary }
        switch score {
        case 67...: return mint
        case 34...: return amber
        default: return coral
        }
    }
}

struct AuroraBackground: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ZStack {
            (scheme == .dark
                ? Color(red: 0.03, green: 0.05, blue: 0.10)
                : Color(red: 0.93, green: 0.96, blue: 1.0))
                .ignoresSafeArea()
            blob(Palette.mint, x: -140, y: -320, size: 420)
            blob(Palette.violet, x: 170, y: -180, size: 380)
            blob(Palette.sky, x: 150, y: 330, size: 440)
            blob(Palette.rose, x: -180, y: 420, size: 340)
        }
    }

    private func blob(_ color: Color, x: CGFloat, y: CGFloat, size: CGFloat) -> some View {
        Circle()
            .fill(color.opacity(scheme == .dark ? 0.34 : 0.30))
            .frame(width: size, height: size)
            .blur(radius: 90)
            .offset(x: x, y: y)
    }
}

extension View {
    /// Standard content card: interactive Liquid Glass, generous radius.
    func glassCard(radius: CGFloat = 28, tint: Color? = nil) -> some View {
        let glass: Glass = tint.map { .regular.tint($0.opacity(0.16)).interactive() }
            ?? .regular.interactive()
        return self
            .padding(20)
            .glassEffect(glass, in: .rect(cornerRadius: radius))
    }
}

struct GlassCard<Content: View>: View {
    var radius: CGFloat = 28
    var tint: Color?
    @ViewBuilder var content: Content

    var body: some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassCard(radius: radius, tint: tint)
    }
}

struct SectionTitle: View {
    var icon: String
    var title: String
    var trailing: String?

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
                .kerning(0.6)
            Spacer()
            if let trailing {
                Text(trailing)
                    .font(.footnote)
                    .foregroundStyle(.tertiary)
            }
        }
    }
}

/// Big score ring with a glass centre — the hero element on Today.
struct ScoreRing: View {
    var score: Int?
    var caption: String
    var diameter: CGFloat = 196

    var body: some View {
        let color = Palette.recovery(score)
        ZStack {
            Circle()
                .stroke(color.opacity(0.16), lineWidth: 15)
            Circle()
                .trim(from: 0, to: CGFloat(score ?? 0) / 100)
                .stroke(
                    AngularGradient(colors: [color.opacity(0.55), color, color],
                                    center: .center,
                                    startAngle: .degrees(-90),
                                    endAngle: .degrees(270)),
                    style: StrokeStyle(lineWidth: 15, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.spring(duration: 1.0), value: score)
            VStack(spacing: 2) {
                Text(score.map(String.init) ?? "—")
                    .font(.system(size: 58, weight: .bold, design: .rounded))
                    .contentTransition(.numericText())
                Text(caption)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.secondary)
            }
            .frame(width: diameter - 56, height: diameter - 56)
            .glassEffect(.regular, in: .circle)
        }
        .frame(width: diameter, height: diameter)
    }
}

struct MetricTile: View {
    var icon: String
    var label: String
    var value: String
    var unit: String = ""
    var detail: String?
    var tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.footnote.weight(.bold))
                    .foregroundStyle(tint)
                Text(label)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.secondary)
            }
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(value)
                    .font(.system(.title2, design: .rounded).weight(.bold))
                    .contentTransition(.numericText())
                if !unit.isEmpty {
                    Text(unit)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.secondary)
                }
            }
            if let detail {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .lineLimit(2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .glassEffect(.regular.tint(tint.opacity(0.10)).interactive(),
                     in: .rect(cornerRadius: 24))
    }
}

struct EmptyStateCard: View {
    var icon: String
    var title: String
    var message: String

    var body: some View {
        GlassCard {
            VStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
                Text(title).font(.headline)
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
        }
    }
}

func formatMinutes(_ minutes: Int?) -> String {
    guard let minutes else { return "—" }
    return "\(minutes / 60) 小时 \(minutes % 60) 分"
}

func formatClock(_ timestamp: Int64?) -> String {
    guard let timestamp else { return "—" }
    let formatter = DateFormatter()
    formatter.dateFormat = "HH:mm"
    return formatter.string(from: Date(timeIntervalSince1970: TimeInterval(timestamp)))
}
