import AppKit
import QoLCore
import InputKit
import DeskKit
import CareKit
import NotchKit
import FlowKit

let arguments = CommandLine.arguments

if arguments.contains("--mcp") {
    // Bridges an AI app (stdio) to the running app (local socket). Never starts features itself.
    MCPServer.runStdio()
    exit(0)
}

MainActor.assumeIsolated {
    FeatureRegistry.shared.register(
        NotchKit.features() + InputKit.features() + DeskKit.features() + CareKit.features() + FlowKit.features()
    )
    let app = NSApplication.shared
    if arguments.contains("--list-features") { DevTools.listFeatures(); exit(0) }
    if arguments.contains("--list-commands") { DevTools.listCommands(); exit(0) }
    if arguments.contains("--selftest") {
        app.setActivationPolicy(.prohibited)
        exit(DevTools.selfTest())
    }
    if let i = arguments.firstIndex(of: "--snapshot"), arguments.count > i + 1 {
        app.setActivationPolicy(.prohibited)
        DevTools.snapshot(to: URL(fileURLWithPath: arguments[i + 1])); exit(0)
    }
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    withExtendedLifetime(delegate) { app.run() }
}
