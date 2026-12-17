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

    @Test func exactLabelOutranksADistantPointer() {
        let window = DisplayGeometry(id: 1, x: -600, y: 37, widthPt: 326, heightPt: 696, scale: 2)
        let map = Mapping(shotW: 652, shotH: 1392, display: window)
        let label = CGRect(x: 358, y: 447, width: 80, height: 18)
        let center = CGPoint(x: 398, y: 456)
        let wrong = map.target(label: label, pointer: CGPoint(x: 40, y: 900), appID: "other")
        #expect(wrong.point == center && wrong.usesLabel)
        let missing = map.target(label: label, pointer: nil, appID: "other")
        #expect(missing.point == center && missing.usesLabel)
        // A checkbox beside its text, and an icon above its mirrored caption.
        let beside = CGPoint(x: 340, y: 456), icon = CGPoint(x: 393, y: 416)
        let near = map.target(label: label, pointer: beside, appID: "other")
        #expect(near.point == beside && !near.usesLabel)
        let mirrored = map.target(label: label, pointer: icon, appID: "com.apple.ScreenContinuity")
        #expect(mirrored.point == icon && !mirrored.usesLabel)
        #expect(map.target(label: label, pointer: icon, appID: "other").point == center)
    }
}
