import AppKit
import SwiftUI
import Combine
import QuartzCore
import PRMonitorCore

@main
struct PRMonitorMain {
    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
        withExtendedLifetime(delegate) {}
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let store = MonitorStore()
    private var item: NSStatusItem!
    private let popover = NSPopover()
    private var settingsWindow: NSWindow?
    private var monitorController: NSHostingController<MonitorView>!
    private var subscription: AnyCancellable?
    private var visualState = ""
    private lazy var mark: NSImage = {
        guard let url = Bundle.main.url(forResource: "github-mark", withExtension: "svg"),
              let image = NSImage(contentsOf: url) else {
            fatalError("Bundled GitHub mark could not be loaded.")
        }
        return image
    }()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        installMainMenu()
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            button.target = self
            button.action = #selector(clicked)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.setAccessibilityLabel("PRMonitor")
        }
        popover.behavior = .transient
        monitorController = NSHostingController(rootView: MonitorView(store: store))
        popover.contentViewController = monitorController
        store.openSettings = { [weak self] in self?.showSettings() }
        store.openAbout = { [weak self] in self?.showAbout() }
        subscription = store.objectWillChange.sink { [weak self] in
            DispatchQueue.main.async { self?.updateStatus() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(woke),
            name: NSWorkspace.didWakeNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(updateStatus),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        updateStatus()
        store.start()
        if CommandLine.arguments.contains("--settings") { showSettings() }
        else if CommandLine.arguments.contains("--show") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { self.showPopover() }
        }
    }
    private func installMainMenu() {
        let menu = NSMenu()
        let application = NSMenu(title: "PRMonitor")
        let about = application.addItem(withTitle: "About PRMonitor",
            action: #selector(showAbout), keyEquivalent: "")
        about.target = self
        application.addItem(.separator())
        application.addItem(withTitle: "Quit PRMonitor",
            action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(withTitle: "PRMonitor", action: nil, keyEquivalent: "").submenu = application

        // Text editors receive standard shortcuts through the responder chain, including in an accessory app.
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        menu.addItem(withTitle: "Edit", action: nil, keyEquivalent: "").submenu = edit
        NSApp.mainMenu = menu
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showPopover(); return true
    }
    @objc private func woke() { store.refreshNow() }
    @objc private func updateStatus() {
        guard let button = item?.button else { return }
        button.toolTip = "PRMonitor · \(store.statusText)"
        button.setAccessibilityValue(store.statusText)
        let signal = store.signal
        let pulse = store.configuration.blinking && !store.paused && signal != .idle &&
            !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let key = signal.rawValue + ":\(pulse)"
        guard visualState != key else { return }
        visualState = key
        let color: NSColor
        switch signal {
        case .failure: color = .systemRed
        case .success: color = .systemGreen
        case .waiting, .running, .unknown: color = .systemYellow
        case .idle: color = .white
        }
        let source = mark
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
            source.draw(in: rect)
            color.setFill()
            rect.fill(using: .sourceIn)
            return true
        }
        image.isTemplate = false
        button.image = image
        button.wantsLayer = true
        button.layer?.removeAnimation(forKey: "beaconPulse")
        button.layer?.opacity = 1
        if pulse {
            let animation = CABasicAnimation(keyPath: "opacity")
            animation.fromValue = 1
            animation.toValue = 0.50
            animation.duration = 1.8
            animation.autoreverses = true
            animation.repeatCount = .infinity
            animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            button.layer?.add(animation, forKey: "beaconPulse")
        }
    }
    @objc private func clicked() {
        if NSApp.currentEvent?.type == .rightMouseUp || NSApp.currentEvent?.modifierFlags.contains(.control) == true {
            popover.performClose(nil)
            let menu = NSMenu()
            let pause = NSMenuItem(title: store.paused ? "Resume checks" : "Pause checks", action: #selector(pauseChecks), keyEquivalent: "")
            pause.target = self; menu.addItem(pause)
            let refresh = NSMenuItem(title: "Refresh now", action: #selector(refreshChecks), keyEquivalent: "r")
            refresh.target = self; refresh.isEnabled = store.canRefresh; menu.addItem(refresh)
            menu.addItem(.separator())
            let settings = NSMenuItem(title: "Settings…", action: #selector(showSettings), keyEquivalent: ",")
            settings.target = self; menu.addItem(settings)
            let about = NSMenuItem(title: "About PRMonitor", action: #selector(showAbout), keyEquivalent: "")
            about.target = self; menu.addItem(about)
            let quit = NSMenuItem(title: "Quit PRMonitor", action: #selector(quit), keyEquivalent: "q")
            quit.target = self; menu.addItem(quit)
            menu.autoenablesItems = false
            if let button = item.button { menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.minY), in: button) }
        } else if popover.isShown { popover.performClose(nil) }
        else { showPopover() }
    }
    private func showPopover() {
        guard let button = item.button else { return }
        let screen = button.window?.screen ?? NSScreen.main
        let height = min(960, (screen?.visibleFrame.height ?? 900) - 24)
        monitorController.rootView = MonitorView(store: store, maximumHeight: height)
        popover.contentSize = NSSize(width: 460, height: height)
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }
    @objc private func pauseChecks() { store.togglePause() }
    @objc private func refreshChecks() { store.refreshNow() }
    @objc private func quit() { NSApp.terminate(nil) }
    @objc private func showAbout() {
        popover.performClose(nil)
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        let credits = NSMutableAttributedString(string: "PRMonitor on GitHub", attributes: [
            .font: font,
            .link: "https://github.com/lukaszciechanowicz/prmonitor"
        ])
        credits.append(NSAttributedString(
            string: "\n\n“You have to forge sadness into anger, and anger into pull requests.”\n",
            attributes: [.font: NSFont.boldSystemFont(ofSize: NSFont.systemFontSize)]))
        credits.append(NSAttributedString(string: "— ", attributes: [.font: font]))
        credits.append(NSAttributedString(string: "Maciek", attributes: [
            .font: font,
            .link: "https://maciek.lewkowi.cz/"
        ]))
        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(options: [.credits: credits])
    }
    @objc private func showSettings() {
        popover.performClose(nil)
        if let settingsWindow, settingsWindow.isVisible {
            NSApp.activate(ignoringOtherApps: true)
            settingsWindow.makeKeyAndOrderFront(nil)
            return
        }
        let controller = NSHostingController(rootView: SettingsView(store: store) { [weak self] in
            self?.settingsWindow?.close()
        })
        let window = NSWindow(contentViewController: controller)
        window.title = "PRMonitor Settings"
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.isReleasedWhenClosed = false
        window.center()
        settingsWindow = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
}
