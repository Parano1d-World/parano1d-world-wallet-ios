import SwiftUI
import CoreBluetooth

/// Mesh chain refresh (owner, 6 Dec: "I do want you to build the mesh upgrade"; "I want mesh and tap to pay in this").
/// A phone with no internet whose saved data is from an earlier payment period asks a nearby online phone for a newer
/// verified chain point and fresh proofs of its own coins, over Bluetooth. The nearby phone is a courier only: the node
/// engine on this phone checks everything with the same verifier as a download from mainnet peers, and installs it only
/// if every check passes (see Node/src/mesh_refresh.rs). Helping is off unless its owner turns it on.
///
/// Bluetooth: service …E130, active only while "Refresh through a nearby phone" is open on the offline phone.
/// - …E131 (read): the request, JSON ≤ 512 bytes: public chain facts and one public address, valid 10 minutes.
/// - …E132 (write without response): the chain update, a 4-byte big-endian length then the bytes (≤ 6 MiB).
enum MeshRefresh {
    static let serviceID = CBUUID(string: "65D68A2D-F65A-4A18-AC79-D9DC654AE130")
    static let requestCharID = CBUUID(string: "65D68A2D-F65A-4A18-AC79-D9DC654AE131")
    static let dataCharID = CBUUID(string: "65D68A2D-F65A-4A18-AC79-D9DC654AE132")
    static let helpKey = "mesh.helpNearby.v1"
    static let maxBytes = 6 * 1024 * 1024
    static let lifetimeMS: UInt64 = 600_000
    /// A helper serves at most this many requests in ten minutes.
    static let helperLimit = 3

    struct Request: Codable, Equatable {
        let v: Int
        let type: String
        let request_id: String
        let owner: String
        let have_height: UInt64
        let have_hash: String
        let origin_key: String
        let created_ms: UInt64
    }

    static func encode(_ request: Request) -> Data? {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(request), data.count <= 512 else { return nil }
        return data
    }
    static func parse(_ bytes: Data, now: Date = Date()) throws -> Request {
        guard bytes.count <= 512, let r = try? JSONDecoder().decode(Request.self, from: bytes) else { throw AppFailure("That phone's refresh request couldn't be read.") }
        let nowMS = UInt64(now.timeIntervalSince1970 * 1000)
        guard r.v == 1, r.type == "mesh_request", r.request_id.count == 32, r.request_id.allSatisfy(\.isHexDigit),
              AddressValidator.valid(r.owner), r.have_hash.count == 64, r.have_hash.allSatisfy(\.isHexDigit),
              r.origin_key.count <= 64, r.origin_key.allSatisfy(\.isHexDigit), r.have_height > 0 else { throw AppFailure("That phone's refresh request isn't valid.") }
        guard r.created_ms <= nowMS + 60_000, nowMS < r.created_ms + lifetimeMS else { throw AppFailure("That refresh request has expired.") }
        return r
    }
    /// Length-prefixed framing for the transfer.
    static func frame(_ body: Data) -> Data {
        var length = UInt32(body.count).bigEndian
        return Data(bytes: &length, count: 4) + body
    }
    /// The expected total, once the first four bytes have arrived (nil before then, or if it's too large).
    static func expectedLength(_ received: Data) -> Int? {
        guard received.count >= 4 else { return nil }
        let b = [UInt8](received.prefix(4))
        let n = Int(UInt32(b[0]) << 24 | UInt32(b[1]) << 16 | UInt32(b[2]) << 8 | UInt32(b[3]))
        return (n > 12 && n <= maxBytes) ? n : -1
    }
    /// Rate limit for helping: request ids served in the last ten minutes.
    static func allowed(_ served: [Date], now: Date = Date()) -> Bool {
        served.filter { now.timeIntervalSince($0) < 600 }.count < helperLimit
    }
    static func folder() throws -> URL {
        let url = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true).appendingPathComponent("MeshRefresh", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    /// Node engine call with this phone's verified chain folder (public data only; no keys).
    static func node(_ input: [String: Any]) async throws -> [String: Any] {
        guard DeviceNodeBridge.available, let artifacts = Bundle.main.url(forResource: "NodeParameters", withExtension: nil) else { throw AppFailure("Turn on the on-device node first.") }
        let directory = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true).appendingPathComponent("VerifiedNode", isDirectory: true)
        var request = input; request["artifacts"] = artifacts.path; request["data_dir"] = directory.path
        let result = await NodeWork.detached(priority: .userInitiated) { Result { try DeviceNodeBridge.call(request) } }.value
        return try result.get()
    }
    /// The Send error that offers this refresh.
    static func offers(_ error: String?) -> Bool { error?.contains("earlier payment period") == true }
}

// MARK: - Offline phone: "Refresh through a nearby phone"

final class MeshRequester: NSObject, ObservableObject, CBPeripheralManagerDelegate {
    @Published private(set) var state = "Starting Bluetooth…"
    @Published private(set) var progress: Double = 0
    @Published private(set) var refreshedHeight: UInt64?
    @Published private(set) var failure: String?
    private var manager: CBPeripheralManager?
    private var requestBytes = Data()
    private var buffer = Data()
    private var sender: UUID?
    private var owner = ""
    private var installing = false
    func start(owner: String) async {
        stop(); failure = nil; refreshedHeight = nil; progress = 0; self.owner = owner
        do {
            let info = try await MeshRefresh.node(["op": "mesh_request_info"])
            guard let have = info["have_height"] as? UInt64 ?? (info["have_height"] as? NSNumber)?.uint64Value,
                  let hash = info["have_hash"] as? String else { throw AppFailure("This phone has no verified chain yet. Go online once first.") }
            let id = Data((0..<16).map { _ in UInt8.random(in: 0...255) }).map { String(format: "%02x", $0) }.joined()
            let request = MeshRefresh.Request(v: 1, type: "mesh_request", request_id: id, owner: owner, have_height: have, have_hash: hash,
                                              origin_key: info["origin_key"] as? String ?? "", created_ms: UInt64(Date().timeIntervalSince1970 * 1000))
            guard let bytes = MeshRefresh.encode(request) else { throw AppFailure("The refresh request couldn't be made.") }
            await MainActor.run {
                requestBytes = bytes
                manager = CBPeripheralManager(delegate: self, queue: .main, options: [CBPeripheralManagerOptionShowPowerAlertKey: true])
            }
        } catch { await MainActor.run { failure = error.localizedDescription; state = "Couldn't start" } }
    }
    func stop() { manager?.stopAdvertising(); manager?.removeAllServices(); manager = nil; buffer = Data(); sender = nil }
    func peripheralManagerDidUpdateState(_ manager: CBPeripheralManager) {
        guard manager.state == .poweredOn else { state = manager.state == .poweredOff ? "Turn on Bluetooth (Airplane Mode can stay on)." : "Bluetooth isn't available."; return }
        let read = CBMutableCharacteristic(type: MeshRefresh.requestCharID, properties: [.read], value: requestBytes, permissions: [.readable])
        let write = CBMutableCharacteristic(type: MeshRefresh.dataCharID, properties: [.writeWithoutResponse], value: nil, permissions: [.writeable])
        let service = CBMutableService(type: MeshRefresh.serviceID, primary: true); service.characteristics = [read, write]
        manager.removeAllServices(); manager.add(service)
    }
    func peripheralManager(_ manager: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        guard error == nil else { state = "Bluetooth couldn't start. Try again."; return }
        manager.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [MeshRefresh.serviceID]])
        state = "Waiting for a nearby phone that helps with refreshes…"
    }
    func peripheralManager(_ manager: CBPeripheralManager, didReceiveRead request: CBATTRequest) {
        guard request.characteristic.uuid == MeshRefresh.requestCharID, request.offset <= requestBytes.count else { manager.respond(to: request, withResult: .invalidOffset); return }
        request.value = requestBytes.subdata(in: request.offset..<requestBytes.count); manager.respond(to: request, withResult: .success)
    }
    func peripheralManager(_ manager: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        for request in requests where request.characteristic.uuid == MeshRefresh.dataCharID {
            guard !installing, let value = request.value else { continue }
            // One sender at a time; a different phone starts over only if nothing is in progress.
            if sender != request.central.identifier { if buffer.isEmpty { sender = request.central.identifier } else { continue } }
            buffer.append(value)
            guard let expected = MeshRefresh.expectedLength(buffer) else { continue }
            if expected < 0 || buffer.count > expected + 4 { buffer = Data(); sender = nil; failure = "The nearby phone sent something unexpected. Waiting for another try."; continue }
            progress = Double(buffer.count) / Double(expected + 4)
            state = L10n.f("Receiving the chain update… %@%", String(Int(progress * 100)))
            if buffer.count == expected + 4 { finish(buffer.dropFirst(4)) }
        }
    }
    private func finish(_ body: Data) {
        installing = true; state = "Checking the update on this phone…"
        let owner = self.owner
        Task { @MainActor in
            defer { installing = false; buffer = Data(); sender = nil }
            do {
                let file = try MeshRefresh.folder().appendingPathComponent("incoming.bin")
                try Data(body).write(to: file, options: [.atomic, .completeFileProtection])
                defer { try? FileManager.default.removeItem(at: file) }
                let result = try await MeshRefresh.node(["op": "mesh_import", "owner": owner, "courier_path": file.path])
                refreshedHeight = (result["height"] as? NSNumber)?.uint64Value
                state = "Refreshed through a nearby phone"
                failure = nil
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                stop()
            } catch {
                failure = error.localizedDescription; state = "Update refused. Your saved data is unchanged."
                UINotificationFeedbackGenerator().notificationOccurred(.error)
            }
        }
    }
}

struct MeshRefreshView: View {
    @EnvironmentObject private var wallet: WalletState
    @StateObject private var requester = MeshRequester()
    @State private var asked = false
    var body: some View {
        List {
            Section { SettingsHero(icon: "dot.radiowaves.left.and.right", title: L10n.t("Refresh through a nearby phone"), subtitle: L10n.t("For when this phone has no internet and its saved balance is from an earlier payment period.")) }.themedRow()
            if NodeEndpoints.paranoid {
                Section { Text("Off in Parano1d mode: the nearby phone would look up this wallet's coins through a server.").foregroundStyle(.orange) }.themedRow()
            } else if !asked {
                Section {
                    SettingsLabel(title: "Checked on this phone", subtitle: "The nearby phone only carries the data. This phone verifies it exactly like a download from mainnet peers, and keeps its old data if anything is wrong.", icon: "checkmark.shield")
                    SettingsLabel(title: "What the nearby phone learns", subtitle: "This wallet's public address. It looks up the coins through Parano1d World nodes, which also see the address. No keys leave this phone.", icon: "eye")
                    Button { asked = true; Task { await requester.start(owner: wallet.address) } } label: { Label("Ask a nearby phone", systemImage: "dot.radiowaves.left.and.right").frame(maxWidth: .infinity) }
                        .buttonStyle(MintButtonStyle()).disabled(wallet.address.isEmpty)
                } footer: { Text("The other phone needs internet, this app, and \"Help nearby phones refresh\" turned on.") }.themedRow()
            } else {
                Section {
                    VStack(spacing: 10) {
                        Image(systemName: requester.refreshedHeight == nil ? "dot.radiowaves.left.and.right" : "checkmark.circle").font(.system(size: 44)).foregroundStyle(Theme.mint)
                        Text(L10n.t(requester.state)).font(Theme.headline).multilineTextAlignment(.center)
                        if requester.progress > 0 && requester.refreshedHeight == nil { ProgressView(value: requester.progress).tint(Theme.mint) }
                        if let height = requester.refreshedHeight { Text(L10n.f("Verified block %@. You can send offline again.", height.formatted())).font(Theme.caption).foregroundStyle(Theme.secondary) }
                        if let failure = requester.failure { Text(L10n.t(failure)).font(Theme.caption).foregroundStyle(.orange).multilineTextAlignment(.center) }
                    }.frame(maxWidth: .infinity).padding(.vertical, 8)
                }.themedRow()
            }
        }.modifier(WalletSettingsSurface()).navigationTitle("Nearby refresh").navigationBarTitleDisplayMode(.inline)
            .onDisappear { requester.stop() }
    }
}

// MARK: - Online phone: "Help nearby phones refresh" (off by default)

final class MeshHelper: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    static let shared = MeshHelper()
    @Published private(set) var served: [Date] = []
    @Published private(set) var lastNote: String?
    private var manager: CBCentralManager?
    private var target: CBPeripheral?
    private var dataChar: CBCharacteristic?
    private var outgoing = Data()
    private var offset = 0
    private var busy = false
    private var seen = Set<String>()
    /// Called every 30 s from the app: runs only while allowed (setting on, online, unlocked, not Parano1d).
    func update(allowed: Bool) {
        if allowed && manager == nil { manager = CBCentralManager(delegate: self, queue: .main) }
        else if !allowed && manager != nil { stopAll() }
    }
    private func stopAll() { manager?.stopScan(); if let target { manager?.cancelPeripheralConnection(target) }; manager = nil; reset() }
    private func reset() { target = nil; dataChar = nil; outgoing = Data(); offset = 0; busy = false }
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn { central.scanForPeripherals(withServices: [MeshRefresh.serviceID]) }
    }
    func centralManager(_ central: CBCentralManager, didDiscover device: CBPeripheral, advertisementData: [String: Any], rssi: NSNumber) {
        guard !busy, target == nil, rssi.intValue > -85, rssi.intValue < 0, MeshRefresh.allowed(served) else { return }
        busy = true; target = device; device.delegate = self; central.stopScan(); central.connect(device)
    }
    func centralManager(_ central: CBCentralManager, didConnect device: CBPeripheral) { device.discoverServices([MeshRefresh.serviceID]) }
    func centralManager(_ central: CBCentralManager, didFailToConnect device: CBPeripheral, error: Error?) { done() }
    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral device: CBPeripheral, error: Error?) { done() }
    private func done() { reset(); if let manager, manager.state == .poweredOn { DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.manager?.scanForPeripherals(withServices: [MeshRefresh.serviceID]) } } }
    func peripheral(_ device: CBPeripheral, didDiscoverServices error: Error?) {
        guard let service = device.services?.first(where: { $0.uuid == MeshRefresh.serviceID }) else { manager?.cancelPeripheralConnection(device); return }
        device.discoverCharacteristics([MeshRefresh.requestCharID, MeshRefresh.dataCharID], for: service)
    }
    func peripheral(_ device: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard let read = service.characteristics?.first(where: { $0.uuid == MeshRefresh.requestCharID }),
              let write = service.characteristics?.first(where: { $0.uuid == MeshRefresh.dataCharID }) else { manager?.cancelPeripheralConnection(device); return }
        dataChar = write; device.readValue(for: read)
    }
    func peripheral(_ device: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == MeshRefresh.requestCharID, let bytes = characteristic.value,
              let request = try? MeshRefresh.parse(bytes), !seen.contains(request.request_id) else { manager?.cancelPeripheralConnection(device); return }
        seen.insert(request.request_id); served.append(Date())
        Task { @MainActor in
            do {
                let out = try MeshRefresh.folder().appendingPathComponent("outgoing-\(request.request_id).bin")
                defer { try? FileManager.default.removeItem(at: out) }
                _ = try await MeshRefresh.node(["op": "mesh_export", "owner": request.owner, "have_height": request.have_height, "have_hash": request.have_hash,
                                                "origin_key": request.origin_key, "out_path": out.path])
                let body = try Data(contentsOf: out)
                guard body.count <= MeshRefresh.maxBytes, target === device else { throw AppFailure("The update is too large.") }
                outgoing = MeshRefresh.frame(body); offset = 0
                lastNote = "Helped a nearby phone refresh"
                send(device)
            } catch { lastNote = error.localizedDescription; manager?.cancelPeripheralConnection(device) }
        }
    }
    private func send(_ device: CBPeripheral) {
        guard let dataChar, device.state == .connected else { return }
        let size = max(20, device.maximumWriteValueLength(for: .withoutResponse))
        while offset < outgoing.count && device.canSendWriteWithoutResponse {
            let end = min(outgoing.count, offset + size)
            device.writeValue(outgoing.subdata(in: offset..<end), for: dataChar, type: .withoutResponse)
            offset = end
        }
        if offset >= outgoing.count {
            // Let the last packets leave before closing the link.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.manager?.cancelPeripheralConnection(device) }
        }
    }
    func peripheralIsReady(toSendWriteWithoutResponse device: CBPeripheral) { send(device) }
}
