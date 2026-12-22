import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Recording

enum RecordingPrefs {
    static let scaleKey = "recordScalePercent"
    static var lastScale: Int {
        get {
            let v = UserDefaults.standard.integer(forKey: scaleKey)
            return [100, 75, 50].contains(v) ? v : 100
        }
        set { UserDefaults.standard.set(newValue, forKey: scaleKey) }
    }
}

extension DeviceWindowController {
    func toggleRecording() {
        if recorder != nil {
            stopRecording()
            return
        }
        guard session != nil, let info, let window else {
            flash(String(localized: "Not connected"))
            return
        }
        let sheet = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        let view = RecordOptionsView(
            initialScale: RecordingPrefs.lastScale,
            longSide: info.longSide,
            shortSide: min(info.screenWidth, info.screenHeight),
            audioSupported: info.supportsAudio,
            onCancel: { window.endSheet(sheet) },
            onStart: { [weak self] scale, includeAudio in
                window.endSheet(sheet)
                RecordingPrefs.lastScale = scale
                self?.startRecording(scalePercent: scale, includeAudio: includeAudio)
            })
        sheet.contentView = NSHostingView(rootView: view)
        sheet.setContentSize(sheet.contentView!.fittingSize)
        window.beginSheet(sheet)
    }

    /// Records from the mirroring stream when it already has the chosen size, otherwise
    /// (or if that fails to deliver a key frame) from a separate session.
    func startRecording(scalePercent: Int, includeAudio: Bool) {
        guard let info else { return }
        let maxSize = DeviceSettings.maxSize(longSide: info.longSide, percent: scalePercent)
        let expected = maxSize == 0 ? info.longSide : maxSize
        let mirror = mirrorStream(forMaxSize: maxSize)
        let r = Recorder(serial: serial, maxSize: maxSize, expectedLongSide: expected,
                         includeAudio: includeAudio, audioDup: info.supportsAudioDup, mirror: mirror)
        r.onVideoSize = { [weak self] w, h in
            DispatchQueue.main.async {
                guard let self, self.recorder === r else { return }
                if max(w, h) + 16 < expected {
                    self.flash(String(localized: "The device's encoder can't record at \(String(expected)) px on the long side, so it's using \(String(w)) × \(String(h))"),
                               seconds: 8)
                }
            }
        }
        r.onInterrupted = { [weak self] message in
            DispatchQueue.main.async {
                guard let self, self.recorder === r else { return }
                self.flash(String(localized: "Recording stopped: \(message)"), seconds: 6)
                self.stopRecording()
            }
        }
        r.onAudioUnavailable = { [weak self] message in
            DispatchQueue.main.async { self?.flash(String(localized: "Recording video only. Couldn't capture audio: \(message)"), seconds: 6) }
        }
        recorder = r
        r.start()
        Self.setSymbol(recordButton, "record.circle.fill", tip: String(localized: "Stop Recording"))
        recordButton.contentTintColor = .systemRed
        Log.info("[\(serial)] recording started: scale=\(scalePercent)% maxSize=\(maxSize) audio=\(includeAudio) mirrorStream=\(mirror != nil)")
    }

    func stopRecording(thenClose: Bool = false) {
        guard let r = recorder else { return }
        recorder = nil
        hasUnsavedRecording = true
        Self.setSymbol(recordButton, "video", tip: String(localized: "Record Screen"))
        recordButton.contentTintColor = nil
        recordButton.isEnabled = false
        flash(String(localized: "Finishing recording…"), seconds: 30)
        r.stop { [weak self] result in
            guard let self else { return }
            self.recordButton.isEnabled = true
            switch result {
            case .success(let url):
                self.flash(String(localized: "Recording finished"), seconds: 1)
                let name = SaveLocations.defaultName(model: self.model, date: r.startDate, ext: "mp4")
                self.presentRecordingSave(tempURL: url, name: name, thenClose: thenClose)
            case .failure(let error):
                try? FileManager.default.removeItem(at: r.tempURL)
                self.hasUnsavedRecording = false
                self.flash(String(localized: "Recording failed: \(error.localizedDescription)"), seconds: 6)
                if thenClose { self.close() }
            }
        }
    }

    /// Save dialog; cancelling asks once more before discarding.
    private func presentRecordingSave(tempURL: URL, name: String, thenClose: Bool) {
        guard let window else { return }
        #if DEBUG
        if let output = DevTests.recordUITestOutput {
            try? FileManager.default.removeItem(at: output)
            do {
                try FileManager.default.moveItem(at: tempURL, to: output)
                Log.info("test: saved \(output.path)")
            } catch {
                Log.error("test: couldn't save: \(error)")
            }
            hasUnsavedRecording = false
            NSApp.terminate(nil)
            return
        }
        #endif
        let panel = SaveLocations.makeSavePanel(kind: .recording, name: name, type: .mpeg4Movie)
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            if response == .OK, let dest = panel.url {
                do {
                    if FileManager.default.fileExists(atPath: dest.path) {
                        try FileManager.default.removeItem(at: dest)
                    }
                    try FileManager.default.moveItem(at: tempURL, to: dest)
                    SaveLocations.remember(.recording, savedFile: dest)
                    self.hasUnsavedRecording = false
                    self.flash(String(localized: "Saved \(dest.lastPathComponent)"))
                    if thenClose { self.close() }
                } catch {
                    let alert = NSAlert(error: error)
                    alert.beginSheetModal(for: window) { _ in
                        self.presentRecordingSave(tempURL: tempURL, name: name, thenClose: thenClose)
                    }
                }
                return
            }
            let alert = NSAlert()
            alert.messageText = String(localized: "Discard this recording?")
            alert.informativeText = String(localized: "You can't undo this action.")
            alert.addButton(withTitle: String(localized: "Don't Discard"))
            alert.addButton(withTitle: String(localized: "Discard")).hasDestructiveAction = true
            alert.beginSheetModal(for: window) { choice in
                if choice == .alertSecondButtonReturn {
                    try? FileManager.default.removeItem(at: tempURL)
                    self.hasUnsavedRecording = false
                    self.flash(String(localized: "Recording discarded"))
                    if thenClose { self.close() }
                } else {
                    self.presentRecordingSave(tempURL: tempURL, name: name, thenClose: thenClose)
                }
            }
        }
    }
}

struct RecordOptionsView: View {
    let longSide: Int
    let shortSide: Int
    let audioSupported: Bool
    let onCancel: () -> Void
    let onStart: (Int, Bool) -> Void
    @State private var scale: Int
    @State private var includeAudio = false

    init(initialScale: Int, longSide: Int, shortSide: Int, audioSupported: Bool,
         onCancel: @escaping () -> Void, onStart: @escaping (Int, Bool) -> Void) {
        self.longSide = longSide
        self.shortSide = shortSide
        self.audioSupported = audioSupported
        self.onCancel = onCancel
        self.onStart = onStart
        _scale = State(initialValue: initialScale)
    }

    private func sizeText(_ percent: Int) -> String {
        guard longSide > 0 else { return "" }
        let maxSize = DeviceSettings.maxSize(longSide: longSide, percent: percent)
        let l = maxSize == 0 ? longSide : maxSize
        let s = Int((Double(shortSide) * Double(l) / Double(longSide)).rounded())
        return "\(s) × \(l)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Record Screen").font(.headline)
            VStack(alignment: .leading, spacing: 6) {
                Text("Recording scale")
                Picker("Recording scale", selection: $scale) {
                    ForEach([100, 75, 50], id: \.self) { Text(verbatim: "\($0)%").tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                if longSide > 0 {
                    Text("About \(sizeText(scale)), independent of the mirroring resolution")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                Toggle("Include audio", isOn: $includeAudio).disabled(!audioSupported)
                if !audioSupported {
                    Text("Requires Android 11 or later").font(.caption).foregroundStyle(.secondary)
                }
            }
            HStack {
                Spacer()
                Button("Cancel", action: onCancel).keyboardShortcut(.cancelAction)
                Button("Start") { onStart(scale, includeAudio && audioSupported) }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 300)
    }
}

// MARK: - Audio

extension DeviceWindowController {
    func toggleAudio() {
        audioEnabled.toggle()
        if audioEnabled {
            guard info?.supportsAudio != false else {
                audioEnabled = false
                flash(String(localized: "Audio requires Android 11 or later"))
                return
            }
            startAudio()
        } else {
            stopAudio()
        }
        updateAudioButton()
    }

    func startAudio() {
        guard audioPlayer == nil, let info else { return }
        let player = AudioPlayer(serial: serial)
        player.onFailure = { [weak self] message in
            DispatchQueue.main.async {
                guard let self, self.audioPlayer === player else { return }
                self.audioPlayer = nil
                // On a disconnect the audio socket may close before the video session notices;
                // wait, and only treat it as an audio problem if mirroring is still up.
                // Otherwise audio restarts with the next connection (firstFrameArrived).
                let mirror = self.session
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    guard self.audioEnabled, self.audioPlayer == nil, let mirror, self.session === mirror,
                          DeviceManager.shared.isOnline(self.serial) else { return }
                    self.audioEnabled = false
                    self.updateAudioButton()
                    self.flash(String(localized: "Couldn't play audio: \(message)"), seconds: 6)
                }
            }
        }
        audioPlayer = player
        player.start(audioDup: info.supportsAudioDup)
    }

    func stopAudio() {
        audioPlayer?.stop()
        audioPlayer = nil
    }

    private func updateAudioButton() {
        Self.setSymbol(audioButton, "headphones",
                       tip: audioEnabled ? String(localized: "Audio: On") : String(localized: "Audio: Off"))
        audioButton.contentTintColor = audioEnabled ? .controlAccentColor : .tertiaryLabelColor
    }
}

// MARK: - Settings

extension DeviceWindowController {
    func showSettings() {
        guard let window else { return }
        let sheet = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        let view = DeviceSettingsView(
            model: model, longSide: info?.longSide ?? 0, settings: settings,
            onChange: { [weak self] new in
                guard let self, new != self.settings else { return }
                self.settings = new
                new.save(serial: self.serial)
                self.restartSession()
            },
            onDone: { window.endSheet(sheet) })
        sheet.contentView = NSHostingView(rootView: view)
        sheet.setContentSize(sheet.contentView!.fittingSize)
        window.beginSheet(sheet)
    }
}

struct DeviceSettingsView: View {
    let model: String
    let longSide: Int
    let onChange: (DeviceSettings) -> Void
    let onDone: () -> Void
    @State private var settings: DeviceSettings

    init(model: String, longSide: Int, settings: DeviceSettings,
         onChange: @escaping (DeviceSettings) -> Void, onDone: @escaping () -> Void) {
        self.model = model
        self.longSide = longSide
        self.onChange = onChange
        self.onDone = onDone
        _settings = State(initialValue: settings)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("\(model) Settings").font(.headline)
            Form {
                Picker("Bitrate", selection: $settings.bitrateMbps) {
                    ForEach(DeviceSettings.bitrateOptions, id: \.self) { Text(verbatim: "\($0) Mbps").tag($0) }
                }
                Picker("Resolution", selection: $settings.resolutionPercent) {
                    ForEach(DeviceSettings.resolutionOptions, id: \.self) { p in
                        resolutionLabel(p).tag(p)
                    }
                }
            }
            Text("Changing these reconnects the device. Settings are saved per device.").font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Done", action: onDone).keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 320)
        .onChange(of: settings) { _, new in onChange(new) }
    }

    private func resolutionLabel(_ percent: Int) -> Text {
        let size = DeviceSettings.maxSize(longSide: longSide, percent: percent)
        if percent == 100 || longSide == 0 { return Text(verbatim: "\(percent)%") }
        // String, not Int: a localized Int gets a thousands separator ("1,800").
        return Text("\(percent)% (long side \(String(size)))")
    }
}

// MARK: - APK install

extension DeviceWindowController {
    func installAPKs(_ urls: [URL]) {
        Task {
            for url in urls {
                let name = url.lastPathComponent
                flash(String(localized: "Installing \(name)…"), seconds: 600)
                let r = await ADB.shared.run(serial: serial, ["install", "-r", "-t", url.path], timeout: 600)
                let output = r.out + "\n" + r.err
                if r.status == 0 && output.contains("Success") {
                    flash(String(localized: "Installed \(name)"))
                } else {
                    hideFlash()
                    showInstallFailure(name: name, output: output)
                }
            }
        }
    }

    private func showInstallFailure(name: String, output: String) {
        guard let window else { return }
        var reason = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = output.range(of: #"Failure \[[^\]]+\]"#, options: .regularExpression) {
            reason = String(output[range])
        } else if let line = output.split(whereSeparator: \.isNewline).last(where: { $0.contains("rror") || $0.contains("ailure") }) {
            reason = String(line)
        }
        let alert = NSAlert()
        alert.messageText = String(localized: "Couldn't install \(name)")
        alert.informativeText = reason.isEmpty ? String(localized: "adb didn't report a reason") : reason
        alert.alertStyle = .warning
        alert.beginSheetModal(for: window)
    }
}
