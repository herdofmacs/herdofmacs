#if os(macOS)
import AppKit
import Combine
import HerdOfMacsCore
import ServiceManagement
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let popover = NSPopover()
    private let dot = NSView(frame: NSRect(x: 0, y: 0, width: 7, height: 7))
    private var model: AppModel?
    private var watch: AnyCancellable?

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let button = item.button else { return }
        let model: AppModel
        do { model = try AppModel() } catch {
            NSLog("HerdOfMacs cannot start: %@", "\(error)")
            return NSApp.terminate(nil)
        }
        self.model = model
        button.action = #selector(toggle)
        button.target = self
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 3.5
        dot.autoresizingMask = [.minXMargin, button.isFlipped ? .maxYMargin : .minYMargin]
        button.addSubview(dot)
        popover.behavior = .transient
        let content = NSHostingController(rootView: PanelView(model: model))
        content.sizingOptions = .preferredContentSize
        popover.contentViewController = content
        // macOS can refuse to activate the app, and a transient popover then ignores clicks and switches to other apps.
        NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated { self?.clickedOutside() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(appActivated), name: NSWorkspace.didActivateApplicationNotification, object: nil)
        watch = model.$dashboard.sink { [weak self] in self?.show($0.state, critical: $0.critical, title: $0.title) }
        model.start()
        // Not from a build folder. Someone who turned the login item off keeps it off:
        // its status is then .requiresApproval.
        if Bundle.main.bundlePath.hasPrefix("/Applications/"), [.notRegistered, .notFound].contains(SMAppService.mainApp.status) {
            do { try SMAppService.mainApp.register() } catch { NSLog("Cannot open at login: %@", "\(error)") }
        }
    }
    private func show(_ state: MacState, critical: Bool, title: String) {
        guard let button = item.button else { return }
        // macOS tints a template image for the light or dark menu bar; the dot keeps its colour.
        let face = NSImage(named: state == .update ? "menu-ok" : "menu-\(state.rawValue)")
        face?.isTemplate = true
        button.image = face
        button.toolTip = "HerdOfMacs: \(title)"
        button.setAccessibilityLabel("HerdOfMacs, \(title)")
        dot.isHidden = state != .update && state != .alert
        dot.layer?.backgroundColor = (state != .alert ? NSColor.systemBlue : critical ? .systemRed : .systemOrange).cgColor
        let bounds = button.bounds
        dot.setFrameOrigin(NSPoint(x: bounds.midX + 2.5, y: button.isFlipped ? bounds.midY - 9 : bounds.midY + 2))
    }
    private func clickedOutside() {
        // toggle() handles a click on the menu bar item; closing here first would make it reopen the popover.
        if item.button?.window?.frame.contains(NSEvent.mouseLocation) != true { popover.close() }
    }
    @objc private func appActivated(_ notification: Notification) {
        let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        if app != .current { popover.close() }
    }
    @objc private func toggle() {
        guard let button = item.button else { return }
        if popover.isShown { return popover.performClose(nil) }
        model?.refresh()
        model?.checkRelease()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        NSApp.activate(ignoringOtherApps: true)
        // Activating an app that is already active changes nothing, and the window would open without focus.
        popover.contentViewController?.view.window?.makeKey()
    }
}
#endif
