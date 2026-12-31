#if os(macOS)
import AppKit
import HerdOfMacsCore

JobLog.openForMenuBar()
MainActor.assumeIsolated {
    let app = NSApplication.shared, delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    withExtendedLifetime(delegate) { app.run() } // NSApplication holds its delegate weakly.
}
#else
print("HerdOfMacs.app needs macOS")
#endif
