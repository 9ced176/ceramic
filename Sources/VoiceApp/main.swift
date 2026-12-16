import AppKit
import Foundation

signal(SIGPIPE, SIG_IGN)

let diagnostic: Diagnostics.Mode?
do { diagnostic = try MainActor.assumeIsolated { try Diagnostics.parse(CommandLine.arguments) } }
catch {
    FileHandle.standardError.write(Data("Invalid diagnostic arguments.\n".utf8))
    exit(64)
}
let app = NSApplication.shared
app.setActivationPolicy(diagnostic == nil ? .accessory : .prohibited)
let delegate = MainActor.assumeIsolated { AppDelegate(diagnostic: diagnostic) }
app.delegate = delegate
app.run()
