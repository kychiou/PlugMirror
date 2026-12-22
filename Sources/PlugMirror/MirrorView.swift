import AppKit
import AVFoundation

@MainActor
protocol MirrorViewDelegate: AnyObject {
    func mirrorView(_ view: MirrorView, send message: Data)
    func mirrorViewPaste(_ view: MirrorView)
    func mirrorView(_ view: MirrorView, didDropAPKs urls: [URL])
}

/// Shows the device video and turns mouse / keyboard input into scrcpy control messages.
final class MirrorView: NSView {
    nonisolated(unsafe) let displayLayer: AVSampleBufferDisplayLayer
    nonisolated(unsafe) private let renderer: AVSampleBufferVideoRenderer
    weak var delegate: MirrorViewDelegate?
    /// Pixel size of the current video stream; touch coordinates are expressed in it.
    var videoSize: CGSize = .zero
    var inputEnabled = true

    private var touchActive = false
    private var pinchActive = false
    private var dropHighlight = false {
        didSet { needsDisplay = true; dropOverlay.isHidden = !dropHighlight }
    }
    private let dropOverlay = NSView()

    override init(frame: NSRect) {
        let layer = AVSampleBufferDisplayLayer()
        displayLayer = layer
        renderer = layer.sampleBufferRenderer
        super.init(frame: frame)
        wantsLayer = true
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = NSColor.black.cgColor
        registerForDraggedTypes([.fileURL])

        dropOverlay.wantsLayer = true
        dropOverlay.layer?.borderColor = NSColor.controlAccentColor.cgColor
        dropOverlay.layer?.borderWidth = 4
        dropOverlay.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.15).cgColor
        dropOverlay.isHidden = true
        dropOverlay.autoresizingMask = [.width, .height]
        addSubview(dropOverlay)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func makeBackingLayer() -> CALayer { displayLayer }
    override var wantsUpdateLayer: Bool { true }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    /// Like scrcpy, a click on an inactive window only activates it (no accidental tap on the device).
    /// `--click-through` (debug builds) forwards that first click too, so UI automation can drive an inactive window.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        #if DEBUG
        return ProcessInfo.processInfo.arguments.contains("--click-through")
        #else
        return false
        #endif
    }

    override func layout() {
        super.layout()
        dropOverlay.frame = bounds
    }

    /// Shows a decoded frame (from VideoDecoder). Thread-safe enough for one producer thread.
    nonisolated func enqueue(_ sample: CMSampleBuffer) {
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
            renderer.flush()
        }
        renderer.enqueue(sample)
    }

    var videoRect: CGRect {
        guard videoSize.width > 0, videoSize.height > 0 else { return bounds }
        return AVMakeRect(aspectRatio: videoSize, insideRect: bounds)
    }

    private func devicePoint(_ event: NSEvent, clampInside: Bool) -> (x: Int, y: Int)? {
        guard videoSize.width > 0, videoSize.height > 0 else { return nil }
        let p = convert(event.locationInWindow, from: nil)
        let r = videoRect
        if !clampInside && !r.contains(p) { return nil }
        let x = (p.x - r.minX) / r.width * videoSize.width
        let y = (p.y - r.minY) / r.height * videoSize.height
        return (Int(min(max(x, 0), videoSize.width - 1)), Int(min(max(y, 0), videoSize.height - 1)))
    }

    private func send(_ data: Data) {
        delegate?.mirrorView(self, send: data)
    }

    private static let logInput = ProcessInfo.processInfo.arguments.contains("--log-input")

    private func touch(_ action: Control.Action, pointer: Int64, x: Int, y: Int) {
        if MirrorView.logInput { Log.info("touch \(action) pointer=\(pointer) \(x),\(y) in \(Int(videoSize.width))x\(Int(videoSize.height))") }
        send(Control.touch(action, pointer: pointer, x: x, y: y,
                           width: Int(videoSize.width), height: Int(videoSize.height),
                           pressure: action == .up ? 0 : 1,
                           actionButton: action == .move ? 0 : Control.buttonPrimary,
                           buttons: action == .up ? 0 : Control.buttonPrimary))
    }

    /// The pinch's second finger mirrors the first around the screen center.
    private func mirrored(_ p: (x: Int, y: Int)) -> (x: Int, y: Int) {
        let w = Int(videoSize.width), h = Int(videoSize.height)
        return (min(max(w - 1 - p.x, 0), w - 1), min(max(h - 1 - p.y, 0), h - 1))
    }

    // MARK: Mouse

    override func mouseDown(with event: NSEvent) {
        if MirrorView.logInput { Log.info("mouseDown at \(convert(event.locationInWindow, from: nil)) bounds=\(bounds)") }
        window?.makeFirstResponder(self)
        guard inputEnabled, let p = devicePoint(event, clampInside: false) else { return }
        if event.modifierFlags.contains(.control) {
            pinchActive = true
            let q = mirrored(p)
            touch(.down, pointer: Control.fingerPointer, x: p.x, y: p.y)
            touch(.down, pointer: Control.virtualFingerPointer, x: q.x, y: q.y)
        } else {
            touchActive = true
            touch(.down, pointer: Control.fingerPointer, x: p.x, y: p.y)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard inputEnabled, touchActive || pinchActive, let p = devicePoint(event, clampInside: true) else { return }
        touch(.move, pointer: Control.fingerPointer, x: p.x, y: p.y)
        if pinchActive {
            let q = mirrored(p)
            touch(.move, pointer: Control.virtualFingerPointer, x: q.x, y: q.y)
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard touchActive || pinchActive else { return }
        let p = devicePoint(event, clampInside: true) ?? (0, 0)
        if pinchActive {
            let q = mirrored(p)
            touch(.up, pointer: Control.virtualFingerPointer, x: q.x, y: q.y)
        }
        touch(.up, pointer: Control.fingerPointer, x: p.x, y: p.y)
        touchActive = false
        pinchActive = false
    }

    override func rightMouseDown(with event: NSEvent) {
        guard inputEnabled else { return }
        send(Control.backOrScreenOn(.down))
    }

    override func rightMouseUp(with event: NSEvent) {
        guard inputEnabled else { return }
        send(Control.backOrScreenOn(.up))
    }

    override func scrollWheel(with event: NSEvent) {
        guard inputEnabled, let p = devicePoint(event, clampInside: false) else { return }
        var dx = Float(event.scrollingDeltaX)
        var dy = Float(event.scrollingDeltaY)
        if event.hasPreciseScrollingDeltas {
            // Trackpads report points; Android expects roughly one unit per wheel notch.
            dx /= 12
            dy /= 12
        }
        if dx == 0 && dy == 0 { return }
        send(Control.scroll(x: p.x, y: p.y, width: Int(videoSize.width), height: Int(videoSize.height),
                            hScroll: -dx, vScroll: dy))
    }

    override func menu(for event: NSEvent) -> NSMenu? { nil }

    // MARK: Keyboard

    private static let keyMap: [UInt16: Int32] = [
        36: Control.Keycode.enter, 76: Control.Keycode.enter,
        51: Control.Keycode.del, 117: Control.Keycode.forwardDel,
        123: Control.Keycode.dpadLeft, 124: Control.Keycode.dpadRight,
        125: Control.Keycode.dpadDown, 126: Control.Keycode.dpadUp,
        48: Control.Keycode.tab, 53: Control.Keycode.escape,
        115: Control.Keycode.moveHome, 119: Control.Keycode.moveEnd,
        116: Control.Keycode.pageUp, 121: Control.Keycode.pageDown,
    ]

    private func metaState(_ event: NSEvent) -> Int32 {
        event.modifierFlags.contains(.shift) ? 0x41 : 0 // META_SHIFT_ON | META_SHIFT_LEFT_ON
    }

    override func keyDown(with event: NSEvent) {
        guard inputEnabled else { return }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.command) || flags.contains(.control) || flags.contains(.option) {
            super.keyDown(with: event)
            return
        }
        if let keycode = MirrorView.keyMap[event.keyCode] {
            if MirrorView.logInput { Log.info("keyDown \(event.keyCode) -> \(keycode) repeat=\(event.isARepeat)") }
            send(Control.key(.down, keycode: keycode, repeatCount: event.isARepeat ? 1 : 0, metaState: metaState(event)))
            return
        }
        // Alphanumeric input only (no IME): printable ASCII.
        let text = (event.characters ?? "").unicodeScalars.filter { $0.value >= 0x20 && $0.value < 0x7F }
        if !text.isEmpty {
            send(Control.text(String(String.UnicodeScalarView(text))))
        }
    }

    override func keyUp(with event: NSEvent) {
        guard inputEnabled else { return }
        if let keycode = MirrorView.keyMap[event.keyCode] {
            if MirrorView.logInput { Log.info("keyUp \(event.keyCode) -> \(keycode)") }
            send(Control.key(.up, keycode: keycode, metaState: metaState(event)))
        }
    }

    @objc func paste(_ sender: Any?) {
        delegate?.mirrorViewPaste(self)
    }

    // MARK: Drag and drop APK

    private func apkURLs(_ info: NSDraggingInfo) -> [URL] {
        let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                                                       options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        return urls.filter { $0.pathExtension.lowercased() == "apk" }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let ok = !apkURLs(sender).isEmpty
        dropHighlight = ok
        return ok ? .copy : []
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        dropHighlight = false
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        dropHighlight = false
        let urls = apkURLs(sender)
        guard !urls.isEmpty else { return false }
        delegate?.mirrorView(self, didDropAPKs: urls)
        return true
    }
}
