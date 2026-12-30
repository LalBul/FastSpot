import AppKit
import SwiftUI
import Combine

@main
struct FastSpotEntry {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private var hostingController: NSHostingController<MenuBarPopoverView>!
    private let engine = AudioRouterEngine()
    private var cancellables = Set<AnyCancellable>()
    private var signalSources: [DispatchSourceSignal] = []

    // Auto-dismiss monitors installed ONLY while the popover is visible (zero overhead when closed)
    private var globalClickMonitor: Any?
    private var localKeyMonitor: Any?
    private var resignActiveObserver: NSObjectProtocol?
    private var spaceChangeObserver: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        installSignalHandlers()
        setupStatusItem()
        setupPopover()
        observeStatusForMenuBarIcon()
        engine.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        removeDismissMonitors()
        engine.stopAll()
    }

    private func installSignalHandlers() {
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler {
                NSApp.terminate(nil)
            }
            src.resume()
            signalSources.append(src)
        }
    }

    // MARK: - Menu Bar UI

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        guard let button = statusItem.button else { return }
        button.image = FastSpotIcon.menuBarImage(playing: false)
        button.image?.isTemplate = true
        button.toolTip = "FastSpot — Per-App Audio Mixer, EQ & AirPlay 2"
        button.action = #selector(togglePopover(_:))
        button.target = self
    }

    private func setupPopover() {
        popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self

        let rootView = MenuBarPopoverView(
            engine: engine,
            onQuit: {
                NSApp.terminate(nil)
            }
        )

        let hosting = NSHostingController(rootView: rootView)
        hosting.sizingOptions = [.preferredContentSize]
        hostingController = hosting
        popover.contentViewController = hosting

        let initialSize = hosting.sizeThatFits(in: CGSize(width: 376, height: 2000))
        if initialSize.width > 0 && initialSize.height > 0 {
            popover.contentSize = initialSize
        }
    }

    private let idleIcon = FastSpotIcon.menuBarImage(playing: false)
    private let activeIcon = FastSpotIcon.menuBarImage(playing: true)

    private func observeStatusForMenuBarIcon() {
        engine.$status
            .map(\.isActive)
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] isActive in
                guard let self, let button = self.statusItem?.button else { return }
                button.image = isActive ? self.activeIcon : self.idleIcon
            }
            .store(in: &cancellables)
    }

    @objc private func togglePopover(_ sender: AnyObject?) {
        guard let button = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(sender)
        } else {
            let fitted = hostingController.sizeThatFits(in: CGSize(width: 376, height: 2000))
            if fitted.width > 0 && fitted.height > 0 {
                popover.contentSize = fitted
            }
            NSApp.activate(ignoringOtherApps: true)
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .maxY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    func popoverDidShow(_ notification: Notification) {
        engine.setPopoverVisible(true)
        installDismissMonitors()
    }

    func popoverDidClose(_ notification: Notification) {
        removeDismissMonitors()
        engine.setPopoverVisible(false)
    }

    // MARK: - Reliable Auto-Dismiss on Outside Click / App Switch / Space Change / Esc

    private func installDismissMonitors() {
        removeDismissMonitors()

        // 1. Click anywhere outside FastSpot (Desktop, other apps, other monitors)
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] _ in
            Task { @MainActor in
                self?.dismissPopoverIfClickOutside()
            }
        }

        // 2. Escape key while popover is focused
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53, let self, self.popover.isShown {
                self.popover.performClose(nil)
                return nil
            }
            return event
        }

        // 3. Switching away to another app (Cmd+Tab, clicking dock/window, etc.)
        resignActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: NSApp,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.popover.isShown else { return }
                self.popover.performClose(nil)
            }
        }

        // 4. Switching macOS Spaces / fullscreen apps (e.g. swiping to WoW)
        spaceChangeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.popover.isShown else { return }
                self.popover.performClose(nil)
            }
        }
    }

    private func removeDismissMonitors() {
        if let m = globalClickMonitor {
            NSEvent.removeMonitor(m)
            globalClickMonitor = nil
        }
        if let m = localKeyMonitor {
            NSEvent.removeMonitor(m)
            localKeyMonitor = nil
        }
        if let obs = resignActiveObserver {
            NotificationCenter.default.removeObserver(obs)
            resignActiveObserver = nil
        }
        if let obs = spaceChangeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            spaceChangeObserver = nil
        }
    }

    private func dismissPopoverIfClickOutside() {
        guard popover.isShown else { return }
        let clickPt = NSEvent.mouseLocation

        // Ignore clicks on our own status bar button (togglePopover handles closing it without flicker)
        if let button = statusItem.button, let btnWin = button.window {
            let btnScreenRect = btnWin.convertToScreen(button.convert(button.bounds, to: nil))
            if btnScreenRect.contains(clickPt) {
                return
            }
        }

        // Ignore clicks inside any visible FastSpot window (popover or open SwiftUI Menu)
        for win in NSApp.windows where win.isVisible && win.frame.contains(clickPt) {
            return
        }

        popover.performClose(nil)
    }
}
