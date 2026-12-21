import AppKit
import SwiftUI

@main
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.run()
    }

    private var listWindow: NSWindow?
    private var deviceWindows: [String: DeviceWindowController] = [:]
    private var pendingOpen: [String] = []
    private var observer: NSObjectProtocol?
    private var sigtermSource: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Quit cleanly on SIGTERM so sessions stop and adb forwards are removed.
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { NSApp.terminate(nil) }
        source.resume()
        sigtermSource = source

        buildMainMenu()
        DeviceManager.shared.start()
        #if DEBUG
        if DevTests.runIfRequested() { return }
        #endif
        showDeviceList()

        // Development aid: `PlugMirror --open <serial>` opens that device's window once it is online.
        let args = ProcessInfo.processInfo.arguments
        for (i, arg) in args.enumerated() where arg == "--open" && i + 1 < args.count {
            pendingOpen.append(args[i + 1])
        }
        #if DEBUG
        // Development aid: `--cycle-test <serial> <n>` opens and closes the window n times, then quits.
        if let i = args.firstIndex(of: "--cycle-test"), i + 2 < args.count, let n = Int(args[i + 2]) {
            runCycleTest(serial: args[i + 1], count: n)
        }
        #endif
        observer = NotificationCenter.default.addObserver(forName: DeviceManager.devicesChanged, object: nil,
                                                          queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.openPendingDevice() }
        }
        NSApp.activate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showDeviceList() }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Includes a stopped recording still in its save panel: quitting would lose it.
        if deviceWindows.values.contains(where: { $0.recorder != nil || $0.hasUnsavedRecording }) {
            let alert = NSAlert()
            alert.messageText = String(localized: "Recording in progress")
            alert.informativeText = String(localized: "Stop and save the recording before quitting PlugMirror.")
            alert.runModal()
            return .terminateCancel
        }
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        for wc in deviceWindows.values { wc.window?.close() }
        // Give the forward removals (fired asynchronously by the sessions) a moment.
        Thread.sleep(forTimeInterval: 0.3)
    }

    // MARK: Windows

    @objc func showDeviceList() {
        if let listWindow {
            listWindow.makeKeyAndOrderFront(nil)
            return
        }
        let view = DeviceListView(manager: DeviceManager.shared,
                                  open: { [weak self] device in self?.openDevice(device) },
                                  chooseADB: { [weak self] in self?.chooseADBPath() })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 400),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = String(localized: "My Devices")
        // Listed in the Window menu by its own item (⌘0), not a second automatic entry.
        window.isExcludedFromWindowsMenu = true
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.tabbingMode = .disallowed
        window.contentMinSize = NSSize(width: 460, height: 240)
        window.contentView = NSHostingView(rootView: view)
        window.center()
        window.setFrameAutosaveName("DeviceList")
        window.makeKeyAndOrderFront(nil)
        listWindow = window
    }

    func openDevice(_ device: Device) {
        if let existing = deviceWindows[device.serial] {
            if existing.window?.isMiniaturized == true { existing.window?.deminiaturize(nil) }
            existing.window?.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }
        let wc = DeviceWindowController(device: device)
        wc.onClose = { [weak self] wc in self?.deviceWindows[wc.serial] = nil }
        deviceWindows[device.serial] = wc
        wc.showAndConnect()
    }

    #if DEBUG
    private func runCycleTest(serial: String, count: Int) {
        Task {
            for round in 1...count {
                while DeviceManager.shared.device(serial)?.state != .online {
                    try? await Task.sleep(for: .milliseconds(200))
                }
                Log.info("cycle \(round): open")
                openDevice(DeviceManager.shared.device(serial)!)
                try? await Task.sleep(for: .seconds(6))
                Log.info("cycle \(round): close")
                deviceWindows[serial]?.window?.close()
                try? await Task.sleep(for: .seconds(3))
            }
            Log.info("cycle test done")
            NSApp.terminate(nil)
        }
    }
    #endif

    private func openPendingDevice() {
        for serial in pendingOpen {
            guard let device = DeviceManager.shared.device(serial), device.state == .online else { continue }
            pendingOpen.removeAll { $0 == serial }
            openDevice(device)
        }
    }

    @objc func chooseADBPath() {
        let panel = NSOpenPanel()
        panel.message = String(localized: "Choose the adb executable (usually in the platform-tools folder of the Android SDK)")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = true
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Android/sdk/platform-tools")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard FileManager.default.isExecutableFile(atPath: url.path) else {
            let alert = NSAlert()
            alert.messageText = String(localized: "This file isn't executable")
            alert.informativeText = url.path
            alert.runModal()
            return
        }
        DeviceManager.shared.setADBPath(url.path)
    }

    @objc func resetADBPath() {
        DeviceManager.shared.setADBPath(nil)
    }

    // MARK: Menu

    private func buildMainMenu() {
        let main = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: String(localized: "About PlugMirror"), action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        let adbItem = appMenu.addItem(withTitle: String(localized: "Choose adb Location…"), action: #selector(chooseADBPath), keyEquivalent: "")
        adbItem.target = self
        let resetItem = appMenu.addItem(withTitle: String(localized: "Find adb Automatically"), action: #selector(resetADBPath), keyEquivalent: "")
        resetItem.target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: String(localized: "Hide PlugMirror"), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = appMenu.addItem(withTitle: String(localized: "Hide Others"), action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: String(localized: "Show All"), action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: String(localized: "Quit PlugMirror"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: String(localized: "Edit"))
        editMenu.addItem(withTitle: String(localized: "Undo"), action: Selector(("undo:")), keyEquivalent: "z")
        let redo = editMenu.addItem(withTitle: String(localized: "Redo"), action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: String(localized: "Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: String(localized: "Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: String(localized: "Paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: String(localized: "Select All"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        main.addItem(editItem)

        let viewItem = NSMenuItem()
        let viewMenu = NSMenu(title: String(localized: "menu.view", defaultValue: "View", comment: "Menu bar title, not the View button in the device list"))
        let fs = viewMenu.addItem(withTitle: String(localized: "Enter Full Screen"), action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        fs.keyEquivalentModifierMask = [.command, .control]
        viewItem.submenu = viewMenu
        main.addItem(viewItem)

        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: String(localized: "Window"))
        windowMenu.addItem(withTitle: String(localized: "Minimize"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: String(localized: "Zoom"), action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowMenu.addItem(.separator())
        let list = windowMenu.addItem(withTitle: String(localized: "My Devices"), action: #selector(showDeviceList), keyEquivalent: "0")
        list.target = self
        windowMenu.addItem(.separator())
        windowMenu.addItem(withTitle: String(localized: "Bring All to Front"), action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        windowItem.submenu = windowMenu
        main.addItem(windowItem)
        NSApp.windowsMenu = windowMenu

        NSApp.mainMenu = main
    }
}
