import Foundation
import Testing
@testable import VoiceApp

struct MirroredLabelTests {
    @Test func iconAboveCaptionUsesMirroredWindowPoints() {
        let window = DisplayGeometry(id: 1, x: -600, y: 37, widthPt: 326, heightPt: 696, scale: 2)
        let retina = Mapping(shotW: 652, shotH: 1392, display: window)
        let label = CGRect(x: 358, y: 447, width: 81, height: 17)
        let icon = CGPoint(x: 393, y: 416)
        let app = "com.apple.ScreenContinuity"
        #expect(retina.agreesWithLabel(label, at: icon, appID: app))
        #expect(!retina.agreesWithLabel(label, at: icon, appID: "com.apple.Safari"))
        #expect(!retina.agreesWithLabel(label, at: CGPoint(x: 393, y: 410), appID: app))
        #expect(!retina.agreesWithLabel(label, at: CGPoint(x: 440, y: 416), appID: app))
        #expect(!retina.agreesWithLabel(label, at: CGPoint(x: 393, y: 490), appID: app))
        #expect(!retina.agreesWithLabel(.zero, at: .zero, appID: app))
        let reduced = Mapping(shotW: 326, shotH: 696, display: window)
        #expect(!reduced.agreesWithLabel(label, at: icon, appID: app))
        #expect(reduced.agreesWithLabel(label, at: CGPoint(x: 393, y: 440), appID: "other"))
    }
}
