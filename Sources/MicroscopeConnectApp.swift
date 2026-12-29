import SwiftUI

@main struct MicroscopeConnectApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @StateObject private var scope: Microscope

    init() {
        if let i = CommandLine.arguments.firstIndex(of: "--selftest") { SelfTest.run(CommandLine.arguments.dropFirst(i + 1).first) }
        let s = Microscope()
        _scope = StateObject(wrappedValue: s)
        AppDelegate.scope = s
    }

    var body: some Scene {
        Window("MicroscopeConnect", id: "main") {
            MainView(scope: scope).frame(minWidth: 760, minHeight: 480).preferredColorScheme(.dark)
        }
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandMenu("Microscope") {
                Button("Take Photo") { scope.photo() }.keyboardShortcut("p")
                Button(scope.recordingSince == nil ? "Start Recording" : "Stop Recording") { scope.toggleRecording() }.keyboardShortcut("r")
                Button(scope.frozen ? "Unfreeze" : "Freeze") { scope.frozen.toggle() }.keyboardShortcut("f").disabled(scope.capturing)
                Button("New Surface Scan") { scope.startScan() }.keyboardShortcut("n").disabled(scope.capturing)
                Button("New Focus Stack") { scope.startStack() }.keyboardShortcut("t").disabled(scope.capturing)
                Divider()
                Button("Zoom In") { scope.zoom(by: 1.25) }.keyboardShortcut("=")
                Button("Zoom Out") { scope.zoom(by: 0.8) }.keyboardShortcut("-")
                Button("Fit to Window") { scope.zoom = 1; scope.pan = .zero }.keyboardShortcut("0")
                Divider()
                Button("Reconnect") { scope.connect() }.keyboardShortcut("r", modifiers: [.command, .shift])
                Button("Try Saving Again") { scope.saver.save() }.disabled(scope.unsaved == 0 || scope.saving)
                Button("Show Captures in Finder") { openCaptures() }.keyboardShortcut("o")
            }
        }
    }
}

func openCaptures() {
    try? FileManager.default.createDirectory(at: Microscope.folder, withIntermediateDirectories: true)
    NSWorkspace.shared.open(Microscope.folder)
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    static var scope: Microscope?
    func applicationDidFinishLaunching(_: Notification) {
        guard let window = NSApp.windows.first(where: \.canBecomeMain), let screen = window.screen else { return }
        window.setFrame(screen.visibleFrame, display: true)
        window.backgroundColor = .black
    }
    func applicationShouldTerminateAfterLastWindowClosed(_: NSApplication) -> Bool { true }
    func applicationWillTerminate(_: Notification) { Self.scope?.saveBeforeQuit() }
}
