import AppKit
import SwiftUI
import UniformTypeIdentifiers

extension DeviceWindowController {
    /// Captures the device's real resolution with `adb exec-out screencap -p` (not from the video stream).
    /// The image stays in memory until the user saves it.
    func takeScreenshot() {
        guard screenshotButton.isEnabled else { return }
        screenshotButton.isEnabled = false
        let captureDate = Date()
        Task {
            defer { screenshotButton.isEnabled = true }
            let r = await ADB.shared.run(serial: serial, ["exec-out", "screencap", "-p"], timeout: 20)
            guard r.status == 0, r.stdout.count > 8, r.stdout.starts(with: [0x89, 0x50, 0x4E, 0x47]),
                  let rep = NSBitmapImageRep(data: r.stdout) else {
                let reason = r.message.isEmpty ? String(localized: "No image was received") : r.message
                flash(String(localized: "Screenshot failed: \(reason)"), seconds: 5)
                return
            }
            let image = NSImage(size: NSSize(width: rep.pixelsWide, height: rep.pixelsHigh))
            image.addRepresentation(rep)
            Log.info("[\(serial)] screenshot \(rep.pixelsWide)x\(rep.pixelsHigh)")
            presentScreenshot(png: r.stdout, image: image, pixelSize: (rep.pixelsWide, rep.pixelsHigh), date: captureDate)
        }
    }

    private func presentScreenshot(png: Data, image: NSImage, pixelSize: (Int, Int), date: Date) {
        guard let parent = window else { return }
        let sheet = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        let model = self.model
        let name = SaveLocations.defaultName(model: model, date: date, ext: "png")

        let state = ScreenshotPreviewState()
        let view = ScreenshotPreviewView(
            image: image, model: model, pixelSize: pixelSize, state: state,
            onClose: { parent.endSheet(sheet) },
            onCopy: {
                NSPasteboard.general.clearContents()
                let item = NSPasteboardItem()
                item.setData(png, forType: .png)
                NSPasteboard.general.writeObjects([item, image])
                state.copied = true
            },
            onSave: { [weak self] in
                let panel = SaveLocations.makeSavePanel(kind: .screenshot, name: name, type: .png)
                panel.beginSheetModal(for: sheet) { response in
                    guard response == .OK, let url = panel.url else { return }
                    do {
                        try png.write(to: url, options: .atomic)
                        SaveLocations.remember(.screenshot, savedFile: url)
                        parent.endSheet(sheet)
                        self?.flash(String(localized: "Saved \(url.lastPathComponent)"))
                    } catch {
                        let alert = NSAlert(error: error)
                        alert.beginSheetModal(for: sheet)
                    }
                }
            })
        sheet.contentView = NSHostingView(rootView: view)
        // Fit the preview inside the device window, keeping the image's aspect ratio.
        let available = parent.contentRect(forFrameRect: parent.frame).size
        let maxImage = NSSize(width: max(240, available.width - 40), height: max(240, available.height - 150))
        let aspect = CGFloat(pixelSize.0) / CGFloat(pixelSize.1)
        var imageSize = NSSize(width: maxImage.width, height: maxImage.width / aspect)
        if imageSize.height > maxImage.height { imageSize = NSSize(width: maxImage.height * aspect, height: maxImage.height) }
        state.imageSize = imageSize
        sheet.setContentSize(NSSize(width: max(imageSize.width + 32, 300), height: imageSize.height + 130))
        parent.beginSheet(sheet)
    }
}

@Observable
final class ScreenshotPreviewState {
    var copied = false
    var imageSize = NSSize(width: 300, height: 500)
}

struct ScreenshotPreviewView: View {
    let image: NSImage
    let model: String
    let pixelSize: (Int, Int)
    let state: ScreenshotPreviewState
    let onClose: () -> Void
    let onCopy: () -> Void
    let onSave: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "camera")
                    .frame(width: 32, height: 32)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(0.12)))
                VStack(alignment: .leading, spacing: 1) {
                    Text("Screenshot").font(.headline)
                    Text(verbatim: "\(model) · \(pixelSize.0) × \(pixelSize.1)").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            Divider()
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: state.imageSize.width, height: state.imageSize.height)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .shadow(radius: 3)
                .padding(16)
            Divider()
            HStack {
                Button("Close", action: onClose)
                    .keyboardShortcut(.cancelAction)
                if state.copied {
                    Text("Copied").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(action: onCopy) { Label("Copy", systemImage: "doc.on.doc") }
                    .keyboardShortcut("c", modifiers: .command)
                Button(action: onSave) { Label("Save…", systemImage: "square.and.arrow.down") }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
    }
}
