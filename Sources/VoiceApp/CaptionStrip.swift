import AppKit
import SwiftUI

/// The desktop is the backdrop, even in a borderless, transparent panel.
/// Preserve a readable fill on older systems and for Reduce Transparency.
struct CaptionGlass: View {
    @Environment(\.accessibilityReduceTransparency) private var solid
    @Environment(\.colorSchemeContrast) private var contrast
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        Group {
            if solid {
                shape.fill(Color(nsColor: .windowBackgroundColor))
            } else if #available(macOS 26.0, *) {
                shape.fill(.black.opacity(contrast == .increased ? 0.55 : 0.30))
                    .glassEffect(.clear, in: shape)
            } else {
                shape.fill(.ultraThinMaterial)
                    .overlay(shape.fill(.black.opacity(0.22)))
            }
        }
        .overlay(shape.strokeBorder(.white.opacity(contrast == .increased ? 0.60 : 0.34), lineWidth: 0.85))
        .shadow(color: .black.opacity(0.16), radius: 7, y: 3)
        .allowsHitTesting(false)
    }
}

struct CaptionStrip: View {
    let text: String
    let limit: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static func width(for text: String, limit: CGFloat) -> CGFloat {
        let font = NSFont.systemFont(ofSize: 22, weight: .medium)
        let natural = (text as NSString).size(withAttributes: [.font: font]).width
        return min(max(96, limit), ceil(natural) + 48)
    }

    var body: some View {
        let width = Self.width(for: text, limit: limit)
        Text(verbatim: text)
            .font(.system(size: 22, weight: .medium))
            .foregroundStyle(.white)
            .shadow(color: .black.opacity(0.36), radius: 1.3, y: 1)
            .multilineTextAlignment(.center)
            .lineLimit(2)
            .truncationMode(.head)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 23)
            .padding(.vertical, 8)
            .frame(width: width).frame(minHeight: 44)
            .background {
                // Animate the glass independently of the host panel's measured size.
                CaptionGlass().frame(width: width)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: width)
            }
            .privacySensitive()
    }
}

struct ScorePanel: View {
    let result: ScoreCard
    let limit: CGFloat
    let snapshot: Bool
    let resized: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var expanded = false

    private func team(_ name: String, _ points: Int) -> some View {
        VStack(spacing: 6) {
            Text(verbatim: name).font(.system(size: 23, weight: .semibold))
            Text(verbatim: String(points)).font(.system(size: 38, weight: .bold)).monospacedDigit()
        }
        .frame(maxWidth: .infinity)
        .lineLimit(1).minimumScaleFactor(0.60)
        .accessibilityElement(children: .combine)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                team(result.team, result.points)
                Text("Final").font(.system(size: 18, weight: .medium))
                    .opacity(0.85).frame(width: min(90, limit * 0.2))
                team(result.rival, result.opponentPoints)
            }
            .frame(height: 116)
            if let next = result.next, expanded || snapshot || reduceMotion {
                VStack(spacing: 0) {
                    Rectangle().fill(.white.opacity(0.30)).frame(height: 0.75)
                    Text(verbatim: next).font(.system(size: 20, weight: .medium))
                        .lineLimit(1).minimumScaleFactor(0.58).frame(height: 55)
                }
                .padding(.horizontal, 23)
                .transition(.opacity)
            }
        }
        .frame(width: min(limit, 506))
        .shadow(color: .black.opacity(0.29), radius: 1.2, y: 1)
        .background(CaptionGlass())
        .task(id: result) {
            guard !snapshot, !reduceMotion, result.next != nil else { return }
            do { try await Task.sleep(for: .seconds(2.4)) } catch { return }
            expanded = true
            resized()
        }
        .accessibilityElement(children: .combine)
    }
}
