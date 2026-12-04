import Foundation
import IOBluetooth
import AppKit

/// Classic Bluetooth RFCOMM (SPP) transport for AirBridge macOS <-> Gboard Android
/// when LAN/Wi-Fi is unavailable. Uses a simple binary framed protocol:
/// - 0x01: CLIPBOARD_TEXT   [1B type][4B uint32 BE len][UTF-8 bytes]
/// - 0x02: CLIPBOARD_IMAGE  [1B type][4B uint32 BE len][image bytes]
/// - 0x03: FILE_TRANSFER    [1B type][2B uint16 BE nameLen][UTF-8 name][8B uint64 BE fileLen][file bytes]
/// - 0x04: PING             [1B type][4B uint32 BE len=0]
final class BluetoothBridgeManager: NSObject, IOBluetoothRFCOMMChannelDelegate {
    static let serviceUUIDString = "A1B2C3D4-8771-4A7B-9C8D-0123456789AB"
    static let typeText: UInt8 = 0x01
    static let typeImage: UInt8 = 0x02
    static let typeFile: UInt8 = 0x03
    static let typePing: UInt8 = 0x04

    private var activeChannel: IOBluetoothRFCOMMChannel?
    private var activeDevice: IOBluetoothDevice?
    private var isConnecting = false
    private var rxBuffer = Data()
    private let ioQueue = DispatchQueue(label: "com.airbridge.mac.bluetooth", qos: .utility)
    private static let lastBtAddressKey = "airbridge_bt_last_address"

    // Streaming file receive state (so large Bluetooth files don't sit in RAM)
    private var receivingFileHandle: FileHandle?
    private var receivingFileURL: URL?
    private var receivingFileName: String = ""
    private var receivingFileRemaining: Int64 = 0
    private var receivingFileTotal: Int64 = 0

    var isConnected: Bool {
        activeChannel?.isOpen() == true
    }

    var connectedDeviceName: String {
        activeDevice?.name ?? "Android (Bluetooth)"
    }

    var onConnectionChanged: ((Bool, String) -> Void)?
    var onTextReceived: ((String) -> Void)?
    var onImageReceived: ((Data) -> Void)?
    var onFileReceived: ((URL, String, Int64) -> Void)?

    /// Attempts to connect to a paired Bluetooth device exposing the AirBridge RFCOMM service UUID.
    /// When `scanAllPaired` is false (auto background fallback), prioritizes the last known device
    /// to avoid waking Bluetooth radios on unrelated paired devices.
    func connectToPairedAndroid(preferredName: String? = nil, scanAllPaired: Bool = false) {
        ioQueue.async { [weak self] in
            guard let self = self else { return }
            if self.isConnected || self.isConnecting { return }
            guard let paired = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice], !paired.isEmpty else {
                return
            }
            self.isConnecting = true

            let savedAddress = UserDefaults.standard.string(forKey: Self.lastBtAddressKey) ?? ""

            // Sort: last known address first, then preferred device name, then currently connected
            let sorted = paired.sorted { a, b in
                let aAddr = a.addressString ?? ""
                let bAddr = b.addressString ?? ""
                if !savedAddress.isEmpty {
                    let aSaved = aAddr.caseInsensitiveCompare(savedAddress) == .orderedSame
                    let bSaved = bAddr.caseInsensitiveCompare(savedAddress) == .orderedSame
                    if aSaved != bSaved { return aSaved }
                }
                let aName = a.name ?? ""
                let bName = b.name ?? ""
                if let pref = preferredName, !pref.isEmpty {
                    let aMatch = aName.localizedCaseInsensitiveContains(pref)
                    let bMatch = bName.localizedCaseInsensitiveContains(pref)
                    if aMatch != bMatch { return aMatch }
                }
                if a.isConnected() != b.isConnected() { return a.isConnected() }
                return false
            }

            // Battery optimization: if we already know the paired phone's BT address and this is a
            // background auto-probe, only query that single device instead of waking every paired device.
            let candidates: [IOBluetoothDevice]
            if !scanAllPaired && !savedAddress.isEmpty,
               let known = sorted.first(where: { ($0.addressString ?? "").caseInsensitiveCompare(savedAddress) == .orderedSame }) {
                candidates = [known]
            } else {
                candidates = sorted
            }

            let targetUUID = IOBluetoothSDPUUID(uuidString: Self.serviceUUIDString)
            for device in candidates {
                // Skip obvious audio-only peripherals if we can check CoD (major class 2 = Phone)
                let majorClass = (device.classOfDevice >> 8) & 0x1F
                if majorClass != 2 && majorClass != 0 && majorClass != 1 {
                    continue
                }
                let status = device.performSDPQuery(nil, uuids: targetUUID != nil ? [targetUUID!] : nil)
                if status != kIOReturnSuccess {
                    continue
                }
                guard let uuid = targetUUID,
                      let serviceRecord = device.getServiceRecord(for: uuid) else {
                    continue
                }
                var channelID: BluetoothRFCOMMChannelID = 0
                if serviceRecord.getRFCOMMChannelID(&channelID) != kIOReturnSuccess || channelID == 0 {
                    continue
                }
                var channel: IOBluetoothRFCOMMChannel?
                let openRes = device.openRFCOMMChannelSync(&channel, withChannelID: channelID, delegate: self)
                if openRes == kIOReturnSuccess, let ch = channel {
                    self.activeDevice = device
                    self.activeChannel = ch
                    if let addr = device.addressString, !addr.isEmpty {
                        UserDefaults.standard.set(addr, forKey: Self.lastBtAddressKey)
                    }
                    self.rxBuffer.removeAll(keepingCapacity: false)
                    self.isConnecting = false
                    let devName = device.name ?? "Android"
                    DispatchQueue.main.async {
                        self.onConnectionChanged?(true, devName)
                    }
                    return
                }
            }
            self.isConnecting = false
        }
    }

    func disconnect() {
        ioQueue.async { [weak self] in
            guard let self = self else { return }
            self.cleanupFileReceive(deleteIncomplete: true)
            self.activeChannel?.setDelegate(nil)
            self.activeChannel?.close()
            self.activeChannel = nil
            self.activeDevice = nil
            self.rxBuffer.removeAll(keepingCapacity: false)
            DispatchQueue.main.async {
                self.onConnectionChanged?(false, "")
            }
        }
    }

    func sendText(_ text: String) -> Bool {
        guard let payload = text.data(using: .utf8), !payload.isEmpty else { return false }
        var frame = Data(capacity: 5 + payload.count)
        frame.append(Self.typeText)
        var lenBE = UInt32(payload.count).bigEndian
        frame.append(Data(bytes: &lenBE, count: 4))
        frame.append(payload)
        return writeAll(frame)
    }

    func sendImage(_ imageData: Data) -> Bool {
        guard !imageData.isEmpty, imageData.count <= 12 * 1024 * 1024 else { return false }
        var frame = Data(capacity: 5 + imageData.count)
        frame.append(Self.typeImage)
        var lenBE = UInt32(imageData.count).bigEndian
        frame.append(Data(bytes: &lenBE, count: 4))
        frame.append(imageData)
        return writeAll(frame)
    }

    func sendFile(url: URL, progress: ((Double) -> Void)? = nil) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let fileSizeNum = attrs[.size] as? NSNumber else { return false }
        let fileSize = fileSizeNum.int64Value
        let nameData = Data(url.lastPathComponent.utf8)
        guard nameData.count <= Int(UInt16.max),
              let fh = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? fh.close() }

        var header = Data(capacity: 1 + 2 + nameData.count + 8)
        header.append(Self.typeFile)
        var nameLenBE = UInt16(nameData.count).bigEndian
        header.append(Data(bytes: &nameLenBE, count: 2))
        header.append(nameData)
        var fileLenBE = UInt64(max(0, fileSize)).bigEndian
        header.append(Data(bytes: &fileLenBE, count: 8))

        guard writeAll(header) else { return false }

        var sent: Int64 = 0
        while true {
            let chunk = fh.readData(ofLength: 8192)
            if chunk.isEmpty { break }
            guard writeAll(chunk) else { return false }
            sent += Int64(chunk.count)
            if fileSize > 0 {
                let pct = min(1.0, Double(sent) / Double(fileSize))
                DispatchQueue.main.async { progress?(pct) }
            }
        }
        return true
    }

    private func writeAll(_ data: Data) -> Bool {
        var success = false
        ioQueue.sync {
            guard let ch = activeChannel, ch.isOpen() else { return }
            let mtu = max(128, Int(ch.getMTU()))
            var offset = 0
            while offset < data.count {
                let end = min(offset + mtu, data.count)
                var slice = Data(data[offset..<end])
                let count = slice.count
                let res = slice.withUnsafeMutableBytes { rawBuf -> IOReturn in
                    guard let base = rawBuf.baseAddress else { return kIOReturnBadArgument }
                    return ch.writeSync(base, length: UInt16(count))
                }
                if res != kIOReturnSuccess {
                    return
                }
                offset = end
            }
            success = true
        }
        return success
    }

    // MARK: - IOBluetoothRFCOMMChannelDelegate

    func rfcommChannelData(_ rfcommChannel: IOBluetoothRFCOMMChannel!, data dataPointer: UnsafeMutableRawPointer!, length dataLength: Int) {
        guard dataPointer != nil, dataLength > 0 else { return }
        let incoming = Data(bytes: dataPointer, count: dataLength)
        ioQueue.async { [weak self] in
            self?.processIncoming(incoming)
        }
    }

    func rfcommChannelClosed(_ rfcommChannel: IOBluetoothRFCOMMChannel!) {
        ioQueue.async { [weak self] in
            guard let self = self else { return }
            self.cleanupFileReceive(deleteIncomplete: true)
            self.activeChannel = nil
            self.activeDevice = nil
            self.rxBuffer.removeAll(keepingCapacity: false)
            DispatchQueue.main.async {
                self.onConnectionChanged?(false, "")
            }
        }
    }

    private func processIncoming(_ chunk: Data) {
        rxBuffer.append(chunk)
        while !rxBuffer.isEmpty {
            // 1. If currently streaming a file body, write straight to disk
            if receivingFileHandle != nil {
                let toTake = Int(min(Int64(rxBuffer.count), receivingFileRemaining))
                if toTake > 0 {
                    let slice = rxBuffer.prefix(toTake)
                    try? receivingFileHandle?.write(contentsOf: slice)
                    rxBuffer.removeFirst(toTake)
                    receivingFileRemaining -= Int64(toTake)
                }
                if receivingFileRemaining <= 0 {
                    let doneURL = receivingFileURL
                    let doneName = receivingFileName
                    let doneSize = receivingFileTotal
                    cleanupFileReceive(deleteIncomplete: false)
                    if let url = doneURL {
                        DispatchQueue.main.async {
                            NSSound(named: NSSound.Name("Glass"))?.play()
                            self.onFileReceived?(url, doneName, doneSize)
                        }
                    }
                } else {
                    break
                }
                continue
            }

            // 2. Parse frame header
            let frameType = rxBuffer[rxBuffer.startIndex]
            if frameType == Self.typeText || frameType == Self.typeImage || frameType == Self.typePing {
                guard rxBuffer.count >= 5 else { break }
                let len = Int(readUInt32BE(rxBuffer, offset: 1))
                if len < 0 || len > 16 * 1024 * 1024 {
                    rxBuffer.removeAll(keepingCapacity: false)
                    break
                }
                guard rxBuffer.count >= 5 + len else { break }
                let body = rxBuffer.subdata(in: 5..<(5 + len))
                rxBuffer.removeFirst(5 + len)

                if frameType == Self.typeText, let text = String(data: body, encoding: .utf8), !text.isEmpty {
                    DispatchQueue.main.async { self.onTextReceived?(text) }
                } else if frameType == Self.typeImage, !body.isEmpty {
                    DispatchQueue.main.async { self.onImageReceived?(body) }
                }
            } else if frameType == Self.typeFile {
                guard rxBuffer.count >= 3 else { break }
                let nameLen = Int(readUInt16BE(rxBuffer, offset: 1))
                let hdrTotal = 1 + 2 + nameLen + 8
                guard rxBuffer.count >= hdrTotal else { break }
                let nameData = rxBuffer.subdata(in: 3..<(3 + nameLen))
                let rawName = String(data: nameData, encoding: .utf8) ?? "bt_file.bin"
                let fileLen = Int64(readUInt64BE(rxBuffer, offset: 3 + nameLen))
                rxBuffer.removeFirst(hdrTotal)

                if let (url, fh) = openDestinationFile(named: rawName) {
                    receivingFileURL = url
                    receivingFileHandle = fh
                    receivingFileName = url.lastPathComponent
                    receivingFileRemaining = max(0, fileLen)
                    receivingFileTotal = max(0, fileLen)
                    if receivingFileRemaining == 0 {
                        cleanupFileReceive(deleteIncomplete: false)
                        DispatchQueue.main.async {
                            NSSound(named: NSSound.Name("Glass"))?.play()
                            self.onFileReceived?(url, url.lastPathComponent, 0)
                        }
                    }
                } else {
                    rxBuffer.removeAll(keepingCapacity: false)
                    break
                }
            } else {
                // Unknown byte — resync
                rxBuffer.removeFirst(1)
            }
        }
    }

    private func cleanupFileReceive(deleteIncomplete: Bool) {
        try? receivingFileHandle?.close()
        receivingFileHandle = nil
        if deleteIncomplete, let url = receivingFileURL {
            try? FileManager.default.removeItem(at: url)
        }
        receivingFileURL = nil
        receivingFileName = ""
        receivingFileRemaining = 0
        receivingFileTotal = 0
    }

    private func openDestinationFile(named raw: String) -> (URL, FileHandle)? {
        let base = (raw as NSString).lastPathComponent
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let name = base.isEmpty ? "bt_\(Int(Date().timeIntervalSince1970)).bin" : base
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
        let dir = downloads.appendingPathComponent("AirBridge", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        var candidate = dir.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: candidate.path) {
            let ext = candidate.pathExtension
            let stem = candidate.deletingPathExtension().lastPathComponent
            var idx = 1
            while FileManager.default.fileExists(atPath: candidate.path) && idx < 999 {
                let nextName = ext.isEmpty ? "\(stem) (\(idx))" : "\(stem) (\(idx)).\(ext)"
                candidate = dir.appendingPathComponent(nextName)
                idx += 1
            }
        }
        guard FileManager.default.createFile(atPath: candidate.path, contents: nil),
              let fh = try? FileHandle(forWritingTo: candidate) else { return nil }
        return (candidate, fh)
    }

    private func readUInt16BE(_ data: Data, offset: Int) -> UInt16 {
        let i = data.startIndex + offset
        return (UInt16(data[i]) << 8) | UInt16(data[i + 1])
    }

    private func readUInt32BE(_ data: Data, offset: Int) -> UInt32 {
        let i = data.startIndex + offset
        return (UInt32(data[i]) << 24) | (UInt32(data[i + 1]) << 16)
            | (UInt32(data[i + 2]) << 8) | UInt32(data[i + 3])
    }

    private func readUInt64BE(_ data: Data, offset: Int) -> UInt64 {
        let hi = UInt64(readUInt32BE(data, offset: offset))
        let lo = UInt64(readUInt32BE(data, offset: offset + 4))
        return (hi << 32) | lo
    }
}

private extension IOBluetoothSDPUUID {
    convenience init?(uuidString: String) {
        guard let uuid = UUID(uuidString: uuidString) else { return nil }
        var raw = uuid.uuid
        let bytes = withUnsafeBytes(of: &raw) { Array($0) }
        self.init(bytes: bytes, length: bytes.count)
    }
}
