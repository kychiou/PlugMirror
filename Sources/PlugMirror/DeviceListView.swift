import AppKit
import SwiftUI

struct DeviceListView: View {
    let manager: DeviceManager
    let open: (Device) -> Void
    let chooseADB: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("My Devices").font(.headline)
                Spacer()
                if manager.isRestarting {
                    ProgressView().controlSize(.small)
                }
                Button {
                    manager.restartADB()
                } label: {
                    Label("Restart adb", systemImage: "arrow.clockwise")
                }
                .disabled(manager.isRestarting || manager.adbPath == nil)
                .help("Restarts the adb server on this Mac and rescans (use when a connected device doesn't show up)")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider()

            if let error = manager.lastError {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(error).font(.callout).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Choose adb Location…", action: chooseADB)
                }
                .padding(12)
                .background(Color.orange.opacity(0.08))
                Divider()
            }

            if let message = manager.wifiMessage {
                HStack(spacing: 8) {
                    if manager.wifiBusy { ProgressView().controlSize(.small) }
                    Text(message).font(.callout)
                    Spacer()
                    if !manager.wifiBusy {
                        Button { manager.wifiMessage = nil } label: { Image(systemName: "xmark") }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Close")
                            .help("Close")
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Color.accentColor.opacity(0.08))
                Divider()
            }

            if manager.devices.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Image(systemName: "cable.connector").font(.system(size: 28)).foregroundStyle(.secondary)
                    Text(manager.isRestarting ? String(localized: "Restarting adb…") : String(localized: "No Devices Found")).font(.title3)
                    if !manager.isRestarting {
                        Text("Connect a device with a USB cable and turn on USB debugging.\nIf it still doesn't show up, click Restart adb.")
                            .multilineTextAlignment(.center)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(manager.devices) { device in
                            DeviceRow(device: device, manager: manager, open: { open(device) })
                            Divider().padding(.leading, 64)
                        }
                    }
                }
            }

            Divider()
            HStack {
                Text(manager.adbPath.map { String(localized: "adb: \($0)") } ?? String(localized: "adb: not found"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
        }
        .frame(minWidth: 460, minHeight: 240)
    }
}

private struct DeviceRow: View {
    let device: Device
    let manager: DeviceManager
    let open: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.green.opacity(device.state == .online ? 0.15 : 0.06))
                    .frame(width: 36, height: 36)
                Image(systemName: device.isNetwork ? "wifi" : "smartphone")
                    .foregroundStyle(device.state == .online ? Color.green : Color.secondary)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(device.displayName).font(.body.weight(.semibold))
                Text(device.serial).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                if let reason = device.unavailableReason {
                    Text(reason).font(.caption).foregroundStyle(.orange)
                }
            }
            Spacer()
            Menu {
                if device.isNetwork {
                    Button("End Wi-Fi Connection") { manager.disconnectWiFi(device) }
                } else {
                    Button("Connect over Wi-Fi") { manager.connectWiFi(device) }
                        .disabled(device.state != .online || manager.wifiBusy)
                }
                Divider()
                Button("Copy Serial Number") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(device.serial, forType: .string)
                }
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("More")

            Button(action: open) {
                Label("View", systemImage: "play.fill").font(.callout.weight(.semibold))
            }
            .buttonStyle(.bordered)
            .disabled(device.state != .online)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
    }
}
