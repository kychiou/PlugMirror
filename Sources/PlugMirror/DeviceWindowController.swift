import AppKit
import AVFoundation

/// One window per device: toolbar (title bar accessory), device screen, Back / Home / Recent Apps buttons.
@MainActor
final class DeviceWindowController: NSWindowController, NSWindowDelegate, MirrorViewDelegate {
    static let navBarHeight: CGFloat = 40

    let serial: String
    private(set) var model: String
    let mirrorView = MirrorView()
    private let navBar = NSView()
    private let statusPanel = StatusPanel()
    private let toast = StatusPanel()
    private var toastToken = 0

    private(set) var info: DeviceInfo?
    var settings: DeviceSettings
    private(set) var session: ServerSession?
    /// The current mirroring session's video, for a recording that shares it.
    private var videoTap: VideoTap?
    /// The current mirroring session has shown its first frame.
    private var streaming = false
    private var connecting = false
    private var wantsConnection = true
    private var failureCount = 0
    private var wasOnline = true
    private var devicesObserver: NSObjectProtocol?

    // Gear menu toggles (not persisted).
    private(set) var screenOff = false
    private(set) var stayAwake = false
    private(set) var showTouches = false

    let screenshotButton = DeviceWindowController.toolbarButton("camera", tip: String(localized: "Screenshot"))
    let recordButton = DeviceWindowController.toolbarButton("video", tip: String(localized: "Record Screen"))
    let audioButton = DeviceWindowController.toolbarButton("headphones", tip: String(localized: "Audio: Off"))
    let gearButton = DeviceWindowController.toolbarButton("gearshape", tip: String(localized: "More"))

    // Feature state owned by extensions.
    var recorder: Recorder?
    /// A stopped recording that is still finishing or waiting in its save panel.
    var hasUnsavedRecording = false
    var audioPlayer: AudioPlayer?
    /// The headphone toggle; playback restarts with it after a reconnect.
    var audioEnabled = false

    var onClose: ((DeviceWindowController) -> Void)?

    init(device: Device) {
        serial = device.serial
        model = device.displayName
        settings = DeviceSettings.load(serial: device.serial)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 760),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = model
        window.isRestorable = false
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.collectionBehavior = [.fullScreenPrimary]
        window.backgroundColor = .black
        window.contentMinSize = NSSize(width: 200, height: 200)
        super.init(window: window)
        window.delegate = self
        buildContent()
        buildToolbar()
        devicesObserver = NotificationCenter.default.addObserver(
            forName: DeviceManager.devicesChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.devicesChanged() }
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    func showAndConnect() {
        window?.center()
        showWindow(nil)
        window?.makeFirstResponder(mirrorView)
        connect()
    }

    // MARK: Layout

    private func buildContent() {
        guard let window else { return }
        let content = NSView(frame: window.contentRect(forFrameRect: window.frame))
        content.wantsLayer = true
        content.layer?.backgroundColor = NSColor.black.cgColor

        let h = content.bounds.height, w = content.bounds.width
        mirrorView.frame = NSRect(x: 0, y: Self.navBarHeight, width: w, height: h - Self.navBarHeight)
        mirrorView.autoresizingMask = [.width, .height]
        mirrorView.delegate = self
        content.addSubview(mirrorView)

        navBar.frame = NSRect(x: 0, y: 0, width: w, height: Self.navBarHeight)
        navBar.autoresizingMask = [.width, .maxYMargin]
        navBar.wantsLayer = true
        navBar.layer?.backgroundColor = NSColor(white: 0.12, alpha: 1).cgColor
        let back = Self.navButton("chevron.backward", tip: String(localized: "Back"), action: #selector(navBack))
        let home = Self.navButton("circle", tip: String(localized: "Home"), action: #selector(navHome))
        let recent = Self.navButton("line.3.horizontal", tip: String(localized: "Recent Apps"), action: #selector(navRecent))
        for b in [back, home, recent] { b.target = self }
        let stack = NSStackView(views: [back, home, recent])
        stack.orientation = .horizontal
        stack.distribution = .equalSpacing
        stack.spacing = 56
        stack.translatesAutoresizingMaskIntoConstraints = false
        navBar.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: navBar.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: navBar.centerYAnchor),
        ])
        content.addSubview(navBar)

        for panel in [statusPanel, toast] {
            panel.translatesAutoresizingMaskIntoConstraints = false
            panel.isHidden = true
            content.addSubview(panel)
        }
        NSLayoutConstraint.activate([
            statusPanel.centerXAnchor.constraint(equalTo: mirrorView.centerXAnchor),
            statusPanel.centerYAnchor.constraint(equalTo: mirrorView.centerYAnchor),
            statusPanel.widthAnchor.constraint(lessThanOrEqualTo: mirrorView.widthAnchor, constant: -24),
            toast.centerXAnchor.constraint(equalTo: mirrorView.centerXAnchor),
            toast.bottomAnchor.constraint(equalTo: mirrorView.bottomAnchor, constant: -16),
            toast.widthAnchor.constraint(lessThanOrEqualTo: mirrorView.widthAnchor, constant: -24),
        ])
        window.contentView = content
    }

    private func buildToolbar() {
        guard let window else { return }
        screenshotButton.target = self; screenshotButton.action = #selector(screenshotClicked)
        recordButton.target = self; recordButton.action = #selector(recordClicked)
        audioButton.target = self; audioButton.action = #selector(audioClicked)
        gearButton.target = self; gearButton.action = #selector(gearClicked)
        audioButton.contentTintColor = .tertiaryLabelColor

        let stack = NSStackView(views: [screenshotButton, recordButton, audioButton, gearButton])
        stack.orientation = .horizontal
        stack.spacing = 4
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 8)
        stack.frame = NSRect(x: 0, y: 0, width: 4 * 26 + 3 * 4 + 12, height: 28)
        let accessory = NSTitlebarAccessoryViewController()
        accessory.layoutAttribute = .trailing
        accessory.view = stack
        window.addTitlebarAccessoryViewController(accessory)
    }

    static func toolbarButton(_ symbol: String, tip: String) -> NSButton {
        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)?.withSymbolConfiguration(config)
        let b = NSButton(image: image ?? NSImage(), target: nil, action: nil)
        b.isBordered = false
        b.bezelStyle = .accessoryBarAction
        b.toolTip = tip
        b.setButtonType(.momentaryPushIn)
        b.widthAnchor.constraint(equalToConstant: 26).isActive = true
        b.heightAnchor.constraint(equalToConstant: 24).isActive = true
        return b
    }

    static func setSymbol(_ button: NSButton, _ symbol: String, tip: String) {
        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)?.withSymbolConfiguration(config)
        button.toolTip = tip
    }

    private static func navButton(_ symbol: String, tip: String, action: Selector) -> NSButton {
        let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .medium)
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)?.withSymbolConfiguration(config)
        let b = NSButton(image: image ?? NSImage(), target: nil, action: action)
        b.isBordered = false
        b.contentTintColor = NSColor(white: 0.85, alpha: 1)
        b.toolTip = tip
        b.widthAnchor.constraint(equalToConstant: 44).isActive = true
        b.heightAnchor.constraint(equalToConstant: 32).isActive = true
        return b
    }

    // MARK: Status

    func showStatus(_ text: String?, buttonTitle: String? = nil, buttonAction: Selector? = nil) {
        guard let text else {
            statusPanel.isHidden = true
            return
        }
        statusPanel.configure(text: text, buttonTitle: buttonTitle, target: self, action: buttonAction)
        statusPanel.isHidden = false
    }

    /// Hides the transient message, if any.
    func hideFlash() {
        toastToken += 1
        toast.isHidden = true
    }

    /// Transient message near the bottom of the screen.
    func flash(_ text: String, seconds: Double = 3) {
        toastToken += 1
        let token = toastToken
        toast.configure(text: text, buttonTitle: nil, target: nil, action: nil)
        toast.isHidden = false
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, self.toastToken == token else { return }
            self.toast.isHidden = true
        }
    }

    // MARK: Connection

    func connect() {
        guard wantsConnection, session == nil, !connecting else { return }
        connecting = true
        showStatus(String(localized: "Connecting…"))
        Task {
            let loaded = await DeviceInfo.load(serial: serial)
            connecting = false
            guard wantsConnection, session == nil else { return }
            guard let loaded else {
                handleFailure(.failed(String(localized: "Couldn't read device information")))
                return
            }
            info = loaded
            startMirrorSession()
        }
    }

    private func startMirrorSession() {
        let options = ServerOptions.mirror(
            bitRate: settings.bitrateMbps * 1_000_000,
            maxSize: DeviceSettings.maxSize(longSide: info?.longSide ?? 0, percent: settings.resolutionPercent),
            stayAwake: stayAwake, showTouches: showTouches)
        let s = ServerSession(serial: serial, options: options, label: "\(serial)/mirror")
        let builder = H264SampleBuilder()
        let view = mirrorView
        let firstFrame = FlagBox()
        let tap = VideoTap()
        // The callbacks hold the session weakly: it owns them, and a strong reference would keep
        // it, the view and the decoder alive after the session ends.
        let decoder = VideoDecoder(
            label: "\(serial)/mirror",
            onFrame: { [weak self, weak s] frame in
                view.enqueue(frame)
                if let s, firstFrame.setOnce() {
                    DispatchQueue.main.async { self?.firstFrameArrived(from: s) }
                }
            },
            onNeedKeyFrame: { [weak s] in s?.send(Control.resetVideo()) })
        s.onVideoSize = { [weak self, weak s] w, h in
            tap.size(w, h)
            guard let s else { return }
            DispatchQueue.main.async { self?.videoSizeChanged(width: w, height: h, from: s) }
        }
        s.onVideoPacket = { packet in
            tap.packet(packet)
            guard let sample = builder.sampleBuffer(for: packet) else { return }
            decoder.decode(sample)
        }
        s.onClosed = { [weak self, weak s] end in
            guard let s else { return }
            DispatchQueue.main.async { self?.sessionClosed(s, end: end) }
        }
        session = s
        videoTap = tap
        streaming = false
        s.start()
    }

    /// Ends the mirroring stream for a recording that shares it (the recording then stops).
    private func endVideoTap(_ message: String) {
        videoTap?.end(message)
        videoTap = nil
        streaming = false
    }

    /// The mirroring session's video, for a recording of the same size; nil when the recording
    /// needs a separate session (another size, or mirroring isn't streaming yet).
    func mirrorStream(forMaxSize maxSize: Int) -> Recorder.MirrorStream? {
        guard let s = session, streaming, let tap = videoTap, let info,
              maxSize == DeviceSettings.maxSize(longSide: info.longSide, percent: settings.resolutionPercent)
        else { return nil }
        #if DEBUG
        // `--test-skip-reset`: no new key frame arrives, to exercise the fallback to a separate session.
        if ProcessInfo.processInfo.arguments.contains("--test-skip-reset") {
            return Recorder.MirrorStream(tap: tap, resetVideo: {})
        }
        #endif
        return Recorder.MirrorStream(tap: tap, resetVideo: { [weak s] in s?.send(Control.resetVideo()) })
    }

    /// Restarts the mirroring session (settings changed); the last frame stays until a new one arrives.
    func restartSession() {
        guard let old = session else { return }
        endVideoTap(String(localized: "Mirroring restarted"))
        old.stop()
        session = nil
        startMirrorSession()
    }

    private func firstFrameArrived(from s: ServerSession) {
        guard s === session else { return }
        Log.info("[\(serial)] first frame")
        streaming = true
        failureCount = 0
        showStatus(nil)
        mirrorView.inputEnabled = true
        if screenOff { s.send(Control.setDisplayPower(on: false)) }
        if audioEnabled && audioPlayer == nil { startAudio() }
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--input-self-test") { runInputSelfTest() }
        runRecordUITestIfRequested()
        #endif
    }

    #if DEBUG
    /// Development aid: sends a tap, a drag and a scroll through the normal control path.
    private func runInputSelfTest() {
        let w = Int(mirrorView.videoSize.width), h = Int(mirrorView.videoSize.height)
        let cx = w / 2, cy = h / 2
        func touch(_ a: Control.Action, _ x: Int, _ y: Int) {
            send(Control.touch(a, pointer: Control.fingerPointer, x: x, y: y, width: w, height: h,
                               pressure: a == .up ? 0 : 1, actionButton: a == .move ? 0 : 1, buttons: a == .up ? 0 : 1))
        }
        Task {
            Log.info("self-test: tap")
            touch(.down, cx, cy); try? await Task.sleep(for: .milliseconds(80)); touch(.up, cx, cy)
            try? await Task.sleep(for: .seconds(1))
            Log.info("self-test: drag")
            touch(.down, cx, cy)
            for i in 1...10 { try? await Task.sleep(for: .milliseconds(16)); touch(.move, cx, cy - i * 10) }
            touch(.up, cx, cy - 100)
            try? await Task.sleep(for: .seconds(1))
            Log.info("self-test: scroll")
            send(Control.scroll(x: cx, y: cy, width: w, height: h, hScroll: 0, vScroll: -1))
            try? await Task.sleep(for: .seconds(1))
            Log.info("self-test: done")
        }
    }
    #endif

    private func sessionClosed(_ s: ServerSession, end: SessionEnd) {
        guard s === session else { return }
        session = nil
        endVideoTap(end.message)
        handleFailure(end)
    }

    private func handleFailure(_ end: SessionEnd) {
        guard wantsConnection else { return }
        mirrorView.inputEnabled = false
        // A plain disconnect needs no reason: "Disconnected: Lost connection" would say it twice.
        let reason: String? = if case .failed(let message) = end { message } else { nil }
        if DeviceManager.shared.isOnline(serial) {
            failureCount += 1
            if failureCount > 3 {
                let text = reason.map { String(localized: "Couldn't connect\n\($0)") } ?? String(localized: "Couldn't connect")
                showStatus(text, buttonTitle: String(localized: "Reconnect"), buttonAction: #selector(retryClicked))
                return
            }
            showStatus(reason.map { String(localized: "Disconnected: \($0)\nReconnecting…") }
                       ?? String(localized: "Disconnected\nReconnecting…"))
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.connect() }
        } else {
            showStatus(String(localized: "Disconnected\nWaiting for the device to reconnect…"))
        }
    }

    @objc private func retryClicked() {
        failureCount = 0
        connect()
    }

    private func devicesChanged() {
        let online = DeviceManager.shared.isOnline(serial)
        if let d = DeviceManager.shared.device(serial), let m = d.model, m != model {
            model = m
            window?.title = m
        }
        defer { wasOnline = online }
        guard online, !wasOnline else { return }
        // The device came back (replugged, or adb restarted): reconnect.
        failureCount = 0
        if session == nil && !connecting {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.connect() }
        }
    }

    // MARK: Window sizing

    private func videoSizeChanged(width: Int, height: Int, from s: ServerSession) {
        guard s === session, width > 0, height > 0 else { return }
        let new = CGSize(width: width, height: height)
        let old = mirrorView.videoSize
        mirrorView.videoSize = new
        guard let window, !window.styleMask.contains(.fullScreen) else { return }
        if old == .zero {
            fitWindowToVideo(initial: true)
        } else if abs(old.width / old.height - new.width / new.height) > 0.01 {
            fitWindowToVideo(initial: false)
        }
    }

    private func fitWindowToVideo(initial: Bool) {
        guard let window, let screen = window.screen ?? NSScreen.main else { return }
        let video = mirrorView.videoSize
        let aspect = video.width / video.height
        let visible = screen.visibleFrame
        let chrome = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: 100, height: 100)).size
        let chromeH = chrome.height - 100 + Self.navBarHeight
        let chromeW = chrome.width - 100
        let maxW = visible.width * 0.9 - chromeW
        let maxH = visible.height * 0.92 - chromeH

        var w: CGFloat, h: CGFloat
        if initial {
            h = min(maxH, visible.height * 0.8)
            w = h * aspect
        } else {
            // Keep about the same area after a rotation.
            let current = mirrorView.bounds.size
            let area = max(current.width * current.height, 10_000)
            w = sqrt(area * aspect)
            h = w / aspect
        }
        if w > maxW { w = maxW; h = w / aspect }
        if h > maxH { h = maxH; w = h * aspect }
        let scale = window.backingScaleFactor
        w = (w * scale).rounded() / scale
        h = (h * scale).rounded() / scale

        let oldFrame = window.frame
        var frame = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: w, height: h + Self.navBarHeight))
        frame.origin = NSPoint(x: oldFrame.midX - frame.width / 2, y: oldFrame.maxY - frame.height)
        if initial {
            frame.origin = initialOrigin(for: frame.size, in: visible)
        }
        frame.origin.x = min(max(frame.origin.x, visible.minX), visible.maxX - frame.width)
        frame.origin.y = min(max(frame.origin.y, visible.minY), visible.maxY - frame.height)
        window.setFrame(frame, display: true, animate: !initial)
    }

    /// First window centered; later ones to the right of the existing device windows,
    /// wrapping to the left edge (slightly lower) when they no longer fit.
    private func initialOrigin(for size: NSSize, in visible: NSRect) -> NSPoint {
        // Only windows already sized to their device; others are still placeholders.
        let others = NSApp.windows.filter {
            guard $0 !== window, $0.isVisible, let wc = $0.windowController as? DeviceWindowController else { return false }
            return wc.mirrorView.videoSize != .zero
        }
        let centered = NSPoint(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2)
        guard let rightmost = others.max(by: { $0.frame.maxX < $1.frame.maxX }) else { return centered }
        let gap: CGFloat = 12
        var x = rightmost.frame.maxX + gap
        var y = rightmost.frame.maxY - size.height
        if x + size.width > visible.maxX {
            x = visible.minX + gap + CGFloat(others.count) * 24
            y = visible.maxY - size.height - CGFloat(others.count) * 24
        }
        return NSPoint(x: x, y: max(y, visible.minY))
    }

    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        let video = mirrorView.videoSize
        guard video.width > 0, video.height > 0, !sender.styleMask.contains(.fullScreen) else { return frameSize }
        let aspect = video.width / video.height
        let proposed = sender.contentRect(forFrameRect: NSRect(origin: .zero, size: frameSize)).size
        let current = sender.contentRect(forFrameRect: sender.frame).size
        var w = proposed.width
        var h = proposed.height - Self.navBarHeight
        // Follow whichever edge the user is dragging; on corners, the larger change wins.
        if abs(proposed.width - current.width) >= abs(proposed.height - current.height) {
            h = w / aspect
        } else {
            w = h * aspect
        }
        let minW: CGFloat = 180
        if w < minW { w = minW; h = w / aspect }
        if h < minW { h = minW; w = h * aspect }
        let scale = sender.backingScaleFactor
        w = (w * scale).rounded() / scale
        h = (h * scale).rounded() / scale
        return sender.frameRect(forContentRect: NSRect(x: 0, y: 0, width: w, height: h + Self.navBarHeight)).size
    }

    func window(_ window: NSWindow, willUseFullScreenContentSize proposedSize: NSSize) -> NSSize {
        proposedSize
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        fitWindowToVideo(initial: false)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if hasUnsavedRecording { return false }   // its save panel is already on screen
        guard recorder != nil else { return true }
        let alert = NSAlert()
        alert.messageText = String(localized: "Recording in progress")
        alert.informativeText = String(localized: "Stop recording, save it, and close the window?")
        alert.addButton(withTitle: String(localized: "Stop and Save"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.beginSheetModal(for: sender) { [weak self] response in
            if response == .alertFirstButtonReturn { self?.stopRecording(thenClose: true) }
        }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        wantsConnection = false
        endVideoTap(String(localized: "Lost connection to the device"))
        session?.stop()
        session = nil
        stopAudio()
        if let devicesObserver { NotificationCenter.default.removeObserver(devicesObserver) }
        devicesObserver = nil
        onClose?(self)
    }

    // MARK: Input

    func send(_ message: Data) {
        session?.send(message)
    }

    func pressKey(_ keycode: Int32) {
        send(Control.key(.down, keycode: keycode))
        send(Control.key(.up, keycode: keycode))
    }

    func mirrorView(_ view: MirrorView, send message: Data) {
        send(message)
    }

    func mirrorViewPaste(_ view: MirrorView) {
        guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else { return }
        send(Control.setClipboard(text, paste: true))
    }

    func mirrorView(_ view: MirrorView, didDropAPKs urls: [URL]) {
        installAPKs(urls)
    }

    @objc private func navBack() { pressKey(Control.Keycode.back) }
    @objc private func navHome() { pressKey(Control.Keycode.home) }
    @objc private func navRecent() { pressKey(Control.Keycode.appSwitch) }

    // MARK: Toolbar

    @objc private func screenshotClicked() { takeScreenshot() }
    @objc private func recordClicked() { toggleRecording() }
    @objc private func audioClicked() { toggleAudio() }

    @objc private func gearClicked() {
        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ title: String, _ symbol: String, _ action: Selector, state: Bool? = nil, enabled: Bool = true) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            if let state { item.state = state ? .on : .off }
            item.isEnabled = enabled
            menu.addItem(item)
        }
        let connected = session != nil
        if info?.hasTouchscreen == true {
            add(String(localized: "Rotate Screen"), "rotate.right", #selector(rotateDevice), enabled: connected)
        }
        add(String(localized: "Full Screen"), "arrow.up.left.and.arrow.down.right", #selector(toggleFullScreenClicked))
        add(String(localized: "Lock/Wake"), "power", #selector(lockOrWake), enabled: connected)
        menu.addItem(.separator())
        add(String(localized: "Turn Off Device Screen"), "iphone.slash", #selector(toggleScreenOff), state: screenOff, enabled: connected)
        add(String(localized: "Stay Awake"), "sun.max", #selector(toggleStayAwake), state: stayAwake, enabled: connected)
        add(String(localized: "Show Taps"), "hand.tap", #selector(toggleShowTouches), state: showTouches, enabled: connected)
        menu.addItem(.separator())
        add(String(localized: "Copy Logcat"), "doc.on.clipboard", #selector(copyLogcat))
        add(String(localized: "Settings…"), "gearshape", #selector(showSettingsClicked))
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: gearButton.bounds.height + 4), in: gearButton)
    }

    @objc private func rotateDevice() { send(Control.rotateDevice()) }
    @objc private func toggleFullScreenClicked() { window?.toggleFullScreen(nil) }
    @objc private func lockOrWake() { pressKey(Control.Keycode.power) }

    @objc private func toggleScreenOff() {
        screenOff.toggle()
        send(Control.setDisplayPower(on: !screenOff))
        flash(screenOff ? String(localized: "Device screen turned off (mirroring continues)")
                        : String(localized: "Device screen turned on"))
    }

    @objc private func toggleStayAwake() {
        stayAwake.toggle()
        restartSession()
        flash(stayAwake ? String(localized: "Stay Awake: On") : String(localized: "Stay Awake: Off"))
    }

    @objc private func toggleShowTouches() {
        showTouches.toggle()
        restartSession()
        flash(showTouches ? String(localized: "Show Taps: On") : String(localized: "Show Taps: Off"))
    }

    @objc private func copyLogcat() {
        flash(String(localized: "Reading Logcat…"), seconds: 30)
        Task {
            let r = await ADB.shared.run(serial: serial, ["logcat", "-d"], timeout: 30)
            if r.succeeded {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(r.out, forType: .string)
                let lines = r.out.split(whereSeparator: \.isNewline).count
                flash(String(localized: "Copied Logcat (\(lines) lines)"))
            } else {
                flash(String(localized: "Couldn't read Logcat: \(r.message)"))
            }
        }
    }

    @objc private func showSettingsClicked() { showSettings() }
}

/// Set-once flag usable from a background thread.
final class FlagBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    /// Returns true the first time only.
    func setOnce() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if value { return false }
        value = true
        return true
    }
}

/// Rounded HUD with a message and an optional button.
final class StatusPanel: NSVisualEffectView {
    private let label = NSTextField(wrappingLabelWithString: "")
    private let button = NSButton(title: "", target: nil, action: nil)
    private let stack = NSStackView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        material = .hudWindow
        blendingMode = .withinWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 10
        appearance = NSAppearance(named: .darkAqua)
        label.alignment = .center
        label.textColor = .white
        label.font = .systemFont(ofSize: 13)
        label.maximumNumberOfLines = 0
        button.bezelStyle = .rounded
        stack.orientation = .vertical
        stack.spacing = 8
        stack.alignment = .centerX
        stack.addArrangedSubview(label)
        stack.addArrangedSubview(button)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(text: String, buttonTitle: String?, target: AnyObject?, action: Selector?) {
        label.stringValue = text
        if let buttonTitle {
            button.title = buttonTitle
            button.target = target
            button.action = action
            button.isHidden = false
        } else {
            button.isHidden = true
        }
    }
}
