import CoreGraphics
import SwiftUI

/// Luminous fluid sphere inspired by organic voice orbs.
/// All states use the same blue glass. Size and motion convey activity.
package struct GlassOrb: View {
    package enum Appearance: Equatable, Hashable, Sendable, CaseIterable {
        case dictate, locked, command, assistant, processing, done, cancel
    }

    package var time: Double
    package var level: Double
    package var appearance: Appearance
    package var speaking: Bool
    package var phaseElapsed: Double

    package init(
        time: Double,
        level: Double,
        appearance: Appearance = .dictate,
        speaking: Bool = false,
        phaseElapsed: Double = 0.25
    ) {
        self.time = time
        self.level = level
        self.appearance = appearance
        self.speaking = speaking
        self.phaseElapsed = phaseElapsed
    }

    package var body: some View {
        let clampedLevel = min(1, max(0, level))
        let breathScale: CGFloat = {
            switch appearance {
            case .dictate, .locked, .assistant:
                return 1 + CGFloat(clampedLevel) * 0.04
            case .command:
                return 1 + CGFloat(clampedLevel) * 0.03
            case .processing:
                return 0.88
            case .done:
                let bloom = OrbRenderer.smoothstep(0, 0.18, phaseElapsed) * (1 - OrbRenderer.smoothstep(0.32, 0.95, phaseElapsed))
                return 1 + CGFloat(bloom) * 0.07
            case .cancel:
                let collapse = OrbRenderer.smoothstep(0, 0.45, phaseElapsed)
                return 1 - CGFloat(collapse) * 0.12
            }
        }()

        ZStack {
            Canvas { context, size in
                let side = min(size.width, size.height)
                guard side > 1 else { return }
                let rect = CGRect(
                    x: (size.width - side) * 0.5,
                    y: (size.height - side) * 0.5,
                    width: side,
                    height: side
                )
                if let image = OrbRenderer.render(
                    appearance: appearance,
                    time: time,
                    level: clampedLevel,
                    speaking: speaking,
                    phaseElapsed: phaseElapsed
                ) {
                    context.draw(Image(decorative: image, scale: 2.0), in: rect)
                }
            }
            .clipShape(Circle())
            .overlay(
                Circle().strokeBorder(
                    LinearGradient(
                        stops: [
                            .init(color: .white.opacity(0.78), location: 0),
                            .init(color: Color(red: 0.22, green: 0.31, blue: 0.44).opacity(0.18), location: 0.52),
                            .init(color: Color(red: 0.18, green: 0.25, blue: 0.38).opacity(0.30), location: 1)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 0.85
                )
            )
            .overlay(
                // Whisper-fine neutral hairline ensures crisp separation on bright white app pages.
                Circle().stroke(
                    Color(red: 0.11, green: 0.16, blue: 0.27).opacity(0.14),
                    lineWidth: 0.5
                )
            )
            .shadow(
                color: Color(red: 0.09, green: 0.15, blue: 0.26).opacity(0.24),
                radius: 5.5,
                y: 2.5
            )
            .scaleEffect(breathScale)
        }
        .aspectRatio(1, contentMode: .fit)
    }
}

/// Pure Swift/CoreGraphics 3D-projected domain-warped fluid renderer.
/// Runs cleanly under Command Line Tools (`swift build`) and SwiftUI `ImageRenderer`
/// without requiring an Xcode `.metallib` build step.
package enum OrbRenderer {
    private struct RGB {
        var r: Float
        var g: Float
        var b: Float
    }

    private static let colorSpace = CGColorSpaceCreateDeviceRGB()
    private static let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)

    private static let bluePalette: (RGB, RGB, RGB, RGB) = (
        RGB(r: 62, g: 114, b: 214),
        RGB(r: 124, g: 172, b: 238),
        RGB(r: 208, g: 228, b: 254),
        RGB(r: 252, g: 254, b: 255)
    )

    static func smoothstep(_ edge0: Double, _ edge1: Double, _ x: Double) -> Double {
        let t = min(1, max(0, (x - edge0) / (edge1 - edge0)))
        return t * t * (3 - 2 * t)
    }

    @inline(__always)
    private static func clampF(_ v: Float, _ lo: Float, _ hi: Float) -> Float {
        min(hi, max(lo, v))
    }

    @inline(__always)
    private static func sample(_ p: (RGB, RGB, RGB, RGB), _ v: Float) -> RGB {
        let x = clampF(v, 0, 1) * 3
        let a: RGB
        let b: RGB
        let f: Float
        if x < 1 {
            a = p.0; b = p.1; f = x
        } else if x < 2 {
            a = p.1; b = p.2; f = x - 1
        } else {
            a = p.2; b = p.3; f = x - 2
        }
        let s = f * f * (3 - 2 * f)
        return RGB(
            r: a.r + (b.r - a.r) * s,
            g: a.g + (b.g - a.g) * s,
            b: a.b + (b.b - a.b) * s
        )
    }

    /// Renders a square premultiplied-RGBA fluid sphere image.
    package static func render(
        appearance: GlassOrb.Appearance,
        time: Double,
        level: Double,
        speaking: Bool = false,
        phaseElapsed: Double = 0.25,
        pixels size: Int = 96
    ) -> CGImage? {
        let lvl = Float(min(1, max(0, level)))
        let t = Float(time.truncatingRemainder(dividingBy: 3600))
        let isProc = appearance == .processing
        let isAsst = appearance == .assistant
        let isDone = appearance == .done
        let isCancel = appearance == .cancel

        // Audio changes the warp and gives the surface a small push. Multiplying
        // a live level by the clock made tiny level changes skip entire turns.
        let ph: Float = isProc ? t * 1.05 : isCancel ? t * 0.16 : t * 0.52 + lvl * 1.42
        let half = Float(size) * 0.5
        let invHalf = 1.0 / (half - 1.0)
        let rotA = ph * (isProc ? 0.95 : 0.32)
        let cr = cosf(rotA)
        let sr = sinf(rotA)
        let warp: Float = 0.62 + lvl * 0.42

        let doneGlow: Float = isDone
            ? Float(smoothstep(0, 0.18, phaseElapsed) * (1 - smoothstep(0.28, 0.95, phaseElapsed))) * 46
            : 0
        let speakBoost: Float = (isAsst && speaking) ? 0.08 * lvl : 0

        var bytes = [UInt8](repeating: 0, count: size * size * 4)
        bytes.withUnsafeMutableBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            for py in 0..<size {
                let ny = (Float(py) + 0.5 - half) * invHalf
                let ny2 = ny * ny
                let rowOffset = py * size * 4
                for px in 0..<size {
                    let nx = (Float(px) + 0.5 - half) * invHalf
                    let r2 = nx * nx + ny2
                    if r2 > 1.04 { continue }

                    let r = sqrtf(r2)
                    let alpha = clampF((1 - r) * half * 0.9, 0, 1)
                    let z = sqrtf(max(0, 1 - min(1, r2)))

                    let u0 = nx * cr - ny * sr
                    let v0 = nx * sr + ny * cr
                    let wrap = 1.0 / (0.78 + 0.45 * z)
                    let u = u0 * wrap
                    let v = v0 * wrap

                    let qx = sinf(u * 1.15 + ph * 0.55) * 0.72 + cosf(v * 1.35 - ph * 0.42) * 0.48
                    let qy = cosf(u * 1.25 - ph * 0.48) * 0.68 + sinf(v * 1.05 + ph * 0.62) * 0.52
                    let su = u * 0.95 + qx * warp
                    let sv = v * 0.95 + qy * warp

                    var f: Float = 0.46
                        + 0.36 * sinf(su * 1.75 + cosf(sv * 1.45 + ph * 0.45))
                        + 0.18 * cosf(sv * 2.05 - su * 1.1 - ph * 0.52)

                    let oneMinusZ = 1 - z
                    let innerGlow = powf(oneMinusZ, 2.2) * 0.30
                    f = clampF(f * 0.88 + innerGlow + speakBoost, 0, 1)

                    let rgb = sample(bluePalette, f)
                    let ndl = clampF(0.74 + 0.28 * (nx * -0.32 + ny * -0.46 + z * 0.82), 0.46, 1.05)
                    let fres = powf(oneMinusZ, 2.8) * 0.30
                    let dx = nx + 0.28
                    let dy = ny + 0.34
                    let distSpec = sqrtf(dx * dx + dy * dy)
                    let spec = powf(clampF(1 - distSpec * 1.55, 0, 1), 3.4) * 0.34
                    let lift = fres + spec

                    let rCol = clampF(rgb.r * ndl + (255 - rgb.r) * lift + doneGlow, 0, 255)
                    let gCol = clampF(rgb.g * ndl + (255 - rgb.g) * lift + doneGlow, 0, 255)
                    let bCol = clampF(rgb.b * ndl + (255 - rgb.b) * lift + doneGlow, 0, 255)

                    let idx = rowOffset + px * 4
                    base[idx] = UInt8(rCol * alpha)
                    base[idx + 1] = UInt8(gCol * alpha)
                    base[idx + 2] = UInt8(bCol * alpha)
                    base[idx + 3] = UInt8(alpha * 255)
                }
            }
        }

        let data = Data(bytes)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(
            width: size,
            height: size,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: size * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }
}
