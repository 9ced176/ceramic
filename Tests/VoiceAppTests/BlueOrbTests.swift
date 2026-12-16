import Foundation
import Testing
@testable import VoiceApp

@MainActor struct BlueOrbTests {
    @Test func everyStateUsesBlueGlass() throws {
        for state in GlassOrb.Appearance.allCases {
            for level in [0.0, 0.5, 1.0] {
                let image = try #require(OrbRenderer.render(appearance: state, time: 2.4 + level, level: level, speaking: true))
                let data = try #require(image.dataProvider?.data)
                let bytes = try #require(CFDataGetBytePtr(data))
                var blue = 0, warm = 0
                for i in stride(from: 0, to: CFDataGetLength(data), by: 4) where bytes[i+3] == 255 {
                    let r = Int(bytes[i]), g = Int(bytes[i+1]), b = Int(bytes[i+2])
                    if b > r + 30 && b > g { blue += 1 }
                    if r > b || g > b { warm += 1 }
                }
                #expect(blue > image.width * image.height / 12)
                #expect(warm == 0)
            }
        }
    }
}
