import SwiftUI
import AppKit

@main
struct AirBridgeMacApp: App {
    @StateObject private var client: AirBridgeMacClient
    private let dropShelf: MenuBarDropShelfController
    @Environment(\.openWindow) private var openWindow

    init() {
        let c = AirBridgeMacClient()
        _client = StateObject(wrappedValue: c)
        self.dropShelf = MenuBarDropShelfController(client: c)
    }

    var body: some Scene {
        MenuBarExtra {
            VStack(alignment: .leading, spacing: 6) {
                Text(client.isConnected
                     ? "🟢 Wi-Fi/LAN: \(client.deviceName)"
                     : (client.isBluetoothConnected
                        ? "🔵 Bluetooth: \(client.bluetoothDeviceName)"
                        : "🟠 \(client.statusMessage)"))
                    .font(.caption.bold())
                if !client.isConnected && !client.isBluetoothConnected {
                    Button("Kết nối qua Bluetooth ngay") {
                        client.bluetoothBridge.connectToPairedAndroid(preferredName: client.deviceName)
                    }
                }
                if client.gboardSyncEnabled {
                    Text(client.isGboardConnected ? "⌨️ Gboard Web Clipboard: Đang đồng bộ tự động" : "⌨️ Gboard Web Clipboard: Chưa bật trên điện thoại")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Divider()

                Toggle("Tự động đồng bộ Clipboard", isOn: $client.autoSyncClipboard)

                Divider()

                Button("Mở AirBridge (Ảnh, Tệp & Clipboard)") {
                    NSApp.activate(ignoringOtherApps: true)
                    openWindow(id: "main-window")
                }

                if let receivedURL = client.lastReceivedFileURL {
                    Button("Mở tệp vừa nhận: \(receivedURL.lastPathComponent)") {
                        NSWorkspace.shared.activateFileViewerSelecting([receivedURL])
                    }
                }

                Button("Mở thư mục Downloads/AirBridge") {
                    let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads/AirBridge")
                    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    NSWorkspace.shared.open(dir)
                }

                Divider()

                Button("Thoát AirBridge") {
                    NSApp.terminate(nil)
                }
                .keyboardShortcut("q")
            }
            .padding(8)
        } label: {
            Image(systemName: client.isConnected ? "iphone.radiowaves.left.and.right" : "iphone")
        }

        Window("AirBridge", id: "main-window") {
            ContentView(client: client)
        }
        .windowStyle(.titleBar)

        Window("OnePlus Mirror", id: "phone-mirror") {
            PhoneMirrorWindowView(client: client)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .defaultSize(width: 380, height: 820)
    }
}
