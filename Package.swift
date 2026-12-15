// swift-tools-version: 6.2
import PackageDescription
import Foundation

let sdk = "/Library/Developer/CommandLineTools/Library/Developer"
let fw = sdk + "/Frameworks"
let clt = FileManager.default.fileExists(atPath: fw + "/Testing.framework")
let testFlags = clt ? ["-F", fw, "-Xfrontend", "-disable-cross-import-overlays"] : []
let linker = clt ? ["-F", fw, "-Xlinker", "-rpath", "-Xlinker", fw, "-Xlinker", "-rpath", "-Xlinker", sdk + "/usr/lib"] : []
let package = Package(
    name: "Ceramic", platforms: [.macOS(.v14)],
    dependencies: [.package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.18.7", traits: [])],
    targets: [
        .target(name: "DesktopIPC"),
        .executableTarget(name: "desktop-mcp", dependencies: ["DesktopIPC"]),
        .executableTarget(name: "VoiceApp", dependencies: ["DesktopIPC", .product(name: "FluidAudio", package: "FluidAudio")],
                          linkerSettings: [.linkedLibrary("sqlite3")]),
        .testTarget(name: "VoiceAppTests", dependencies: ["VoiceApp", "DesktopIPC"],
                    swiftSettings: [.unsafeFlags(testFlags)], linkerSettings: [.unsafeFlags(linker)])
    ], swiftLanguageModes: [.v5])
