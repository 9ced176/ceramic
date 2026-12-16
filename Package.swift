// swift-tools-version: 6.2
import PackageDescription
import Foundation

let fm = FileManager.default
let activeDev: String = {
    let raw: String
    if let env = ProcessInfo.processInfo.environment["DEVELOPER_DIR"], !env.isEmpty { raw = env }
    else if let link = try? fm.destinationOfSymbolicLink(atPath: "/var/db/xcode_select_link") { raw = link }
    else if fm.fileExists(atPath: "/Applications/Xcode.app/Contents/Developer") { raw = "/Applications/Xcode.app/Contents/Developer" }
    else { raw = "/Library/Developer/CommandLineTools" }
    return URL(fileURLWithPath: raw).standardizedFileURL.path
}()
let sdk = activeDev + "/Library/Developer"
let fw = sdk + "/Frameworks"
let clt = activeDev.hasSuffix("CommandLineTools") && fm.fileExists(atPath: fw + "/Testing.framework")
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
