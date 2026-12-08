import SwiftUI
import CoreBluetooth
import CryptoKit

/// Tap to pay over Bluetooth (owner, 5 Dec: "just through Bluetooth… no applying or dues"; 6 Dec: "build out tap").
/// Same protocol as the Android app, so an iPhone and an Android phone can pay each other:
/// - service …E120, active only while the "Get paid by tap" screen is open;
/// - …E121 (read): the request, JSON ≤ 512 bytes, valid 10 minutes;
/// - …E122 (write): the signed payment in nearby frames (4-byte length + JSON).
/// The receiver checks the payment pays its own address at least the amount before it says "Received". Nothing here
/// can move money by itself: the payer approves the normal review with Face ID or the PIN, and a payment counts only
/// once it is in a block.
enum TapPay {
    static let serviceID = CBUUID(string: "65D68A2D-F65A-4A18-AC79-D9DC654AE120")
    static let requestCharID = CBUUID(string: "65D68A2D-F65A-4A18-AC79-D9DC654AE121")
    static let paymentCharID = CBUUID(string: "65D68A2D-F65A-4A18-AC79-D9DC654AE122")
    static let lifetimeMS: UInt64 = 600_000
    /// Closest-phone rule (same as Android): seen twice at −55 dBm or stronger, and 8 dB stronger than any other.
    static let nearRSSI = -55, margin = 8

    struct Request: Codable, Equatable {
        let v: Int
        let type: String
        let request_id: String
        let address: String
        let amount: String
        let name: String
        let created_ms: UInt64
    }

    static func newRequest(address: String, amount: String, name: String, now: Date = Date()) -> (request: Request, bytes: Data)? {
        guard AddressValidator.valid(address), let raw = Amounts.parse(amount), (UInt64(raw) ?? 0) > 0, let shown = Amounts.format(raw) else { return nil }
        let id = Data((0..<16).map { _ in UInt8.random(in: 0...255) }).map { String(format: "%02x", $0) }.joined()
        let clean = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40))
        let request = Request(v: 1, type: "tap_request", request_id: id, address: address, amount: shown, name: clean,
                              created_ms: UInt64(now.timeIntervalSince1970 * 1000))
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        guard let bytes = try? encoder.encode(request), bytes.count <= 512 else { return nil }
        return (request, bytes)
    }

    /// The 4-digit code both screens show: the first 4 bytes of SHA-256 of the request bytes (big-endian), mod 10000.
    static func code(_ bytes: Data) -> String {
        let digest = Array(SHA256.hash(data: bytes))
        let value = digest.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        return String(format: "%04d", value % 10000)
    }

    static func parse(_ bytes: Data, now: Date = Date()) throws -> Request {
        guard bytes.count <= 512, let request = try? JSONDecoder().decode(Request.self, from: bytes) else { throw AppFailure("That phone's payment request couldn't be read.") }
        let nowMS = UInt64(now.timeIntervalSince1970 * 1000)
        guard request.v == 1, request.type == "tap_request", request.request_id.count == 32, request.request_id.allSatisfy(\.isHexDigit),
              AddressValidator.valid(request.address), let raw = Amounts.parse(request.amount), (UInt64(raw) ?? 0) > 0,
              request.name.count <= 40 else { throw AppFailure("That phone's payment request isn't valid.") }
        guard request.created_ms <= nowMS + 60_000, nowMS < request.created_ms + lifetimeMS else {
            throw AppFailure("That payment request has expired. Ask them to start a new one.")
        }
        return request
    }

    static func paymentMessage(requestID: String, intentHex: String) -> Data? {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        struct Payment: Codable { let v: Int; let type: String; let request_id: String; let intent_hex: String }
        return try? encoder.encode(Payment(v: 1, type: "tap_payment", request_id: requestID, intent_hex: intentHex))
    }

    /// The phone held against this one, or nil ("move closer").
    static func closest(_ readings: [UUID: [Int]]) -> UUID? {
        let near = readings.filter { $0.value.count >= 2 && $0.value.suffix(2).allSatisfy { $0 >= nearRSSI && $0 < 0 } }
        guard let best = near.max(by: { ($0.value.last ?? -127) < ($1.value.last ?? -127) }) else { return nil }
        let bestRSSI = best.value.last ?? -127
        for (id, values) in readings where id != best.key {
            if let other = values.last, bestRSSI - other < margin { return nil }
        }
        return best.key
    }

    /// Why a received payment doesn't pay this request, or nil when it does.
    static func problem(_ inspected: [String: Any], request: Request) -> String? {
        guard inspected["authorized"] as? Bool == true else { return "The payment isn't signed." }
        guard let wanted = Amounts.parse(request.amount).flatMap({ UInt64($0) }) else { return "The request amount is invalid." }
        let outputs = inspected["outputs"] as? [[String: Any]] ?? []
        var paid: UInt64 = 0
        for output in outputs where output["address"] as? String == request.address {
            guard let amount = (output["amount_micronoid"] as? String).flatMap({ UInt64($0) }) else { continue }
            let (sum, over) = paid.addingReportingOverflow(amount); if over { return "The payment amount is invalid." }
            paid = sum
        }
        if paid == 0 { return "This payment doesn't pay this wallet." }
        if paid < wanted { return "This payment is less than the amount asked." }
        return nil
    }

    /// Received payments waiting to reach the network (kept under complete file protection).
    /// A payment received by tap. Build 69 (owner, 6 Dec: "make sure everything is flawless"): it's followed until it is
    /// in a block or refused, and the person is told either way; nothing is dropped silently.
    struct Incoming: Codable, Identifiable {
        let txid: String; let intent: String; let amount: String; let date: Date
        var status: String? = nil      // nil or "waiting", "sent", "confirmed", "failed"
        var sentAt: Date? = nil
        var note: String? = nil
        var onlineSince: Date? = nil     // build 70: when the 1-minute clock started (first moment online)
        var failedForTime: Bool? = nil   // build 70: failed for time, not refused; still watched for a late landing
        var id: String { txid }
        var state: String { status ?? "waiting" }
    }
    static let incomingKey = "tap.incoming.v1"
    static func incoming(_ store: KeyValueStore = ProtectedStore.shared) -> [Incoming] {
        guard let data = store.data(forKey: incomingKey) else { return [] }
        return (try? JSONDecoder().decode([Incoming].self, from: data)) ?? []
    }
    static func saveIncoming(_ list: [Incoming], store: KeyValueStore = ProtectedStore.shared) {
        if list.isEmpty { store.removeObject(forKey: incomingKey); return }
        if let data = try? JSONEncoder().encode(Array(list.prefix(50))) { store.set(data, forKey: incomingKey) }
    }
    /// True when the network refused the payment itself (its coins were already spent, or it isn't valid), as opposed
    /// to the network simply not being reachable. Only a refusal ends the attempt early.
    static func refused(_ message: String) -> Bool {
        let text = message.lowercased()
        if ["timed out", "timeout", "offline", "connection", "network unavailable", "no peer", "couldn't reach", "unreachable"].contains(where: text.contains) { return false }
        return ["spent", "conflict", "double", "rejected", "invalid", "refused"].contains(where: text.contains)
    }
    private static var following = false
    /// Build 70 (owner, 6 Dec 20:31–20:45): a shop can't wait 3 hours. Online, a received payment gets 1 minute to
    /// reach the network; a send still running at 1 minute gets its answer, up to 2 minutes. Offline, it keeps trying
    /// for 3 hours, and the minute starts again when the phone comes back online. Returns "broadcast", "wait" or "fail".
    static func waitingAction(received: Date, onlineSince: Date?, now: Date, offline: Bool, sending: Bool) -> String {
        if offline { return now.timeIntervalSince(received) >= 3 * 3600 ? "fail" : "wait" }
        let elapsed = now.timeIntervalSince(onlineSince ?? now)
        if sending { return elapsed >= 120 ? "fail" : "broadcast" }
        return elapsed >= 60 ? "fail" : "broadcast"
    }
    /// What happens to a payment that failed earlier and is later seen by the network: one failed for time can still
    /// land (its bytes may already be with peers), so it is watched; a real refusal is final.
    static func lateAction(failedForTime: Bool, stage: String?) -> String {
        failedForTime && stage == "included" ? "confirm_late" : "none"
    }
    @MainActor private final class SendBox { var result: Result<[String: Any], Error>? }
    @MainActor private static func failForTime(_ item: inout Incoming, offline: Bool) {
        item.status = "failed"; item.failedForTime = true
        item.note = offline ? "It couldn't be sent to the network for 3 hours." : "It didn't reach the network within a minute."
        WalletActivityNotifications.tapPayment(txid: item.txid, amount: item.amount, confirmed: false)
    }
    /// Sends every received tap payment to the network (same bytes; it can't pay twice), then follows it until it is in
    /// a block. Not reaching the network in time, or a refusal, marks it "Not accepted" and always notifies. A payment
    /// failed for time stays watched: if it lands later, it becomes Confirmed with a notice to refund a second payment.
    @MainActor static func sendWaiting(node: DeviceNode, offline: Bool) async {
        guard !following else { return }
        following = true; defer { following = false }
        let snapshot = incoming(); guard !snapshot.isEmpty else { return }
        var changed: [String: Incoming] = [:]
        for original in snapshot {
            var item = original
            switch item.state {
            case "waiting":
                if offline {
                    item.onlineSince = nil
                    if waitingAction(received: item.date, onlineSince: nil, now: Date(), offline: true, sending: false) == "fail" { failForTime(&item, offline: true) }
                    break
                }
                let start = item.onlineSince ?? Date(); item.onlineSince = start
                if waitingAction(received: item.date, onlineSince: start, now: Date(), offline: false, sending: false) == "fail" { failForTime(&item, offline: false); break }
                let box = SendBox()
                let request: [String: Any] = ["op": "broadcast_send", "intent_hex": item.intent, "txid": item.txid]
                Task { @MainActor in
                    do { box.result = .success(try await node.paymentOperation(request)) } catch { box.result = .failure(error) }
                }
                // A send still running at 1 minute gets its answer, up to 2 minutes from the start.
                while box.result == nil && waitingAction(received: item.date, onlineSince: start, now: Date(), offline: false, sending: true) != "fail" {
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
                switch box.result {
                case .success(let sent)? where sent["txid"] as? String == item.txid:
                    item.status = "sent"; item.sentAt = Date()
                case .failure(let error)? where refused(error.localizedDescription):
                    item.status = "failed"; item.note = "The network refused it: the payer's coins were already spent or the payment isn't valid."
                    WalletActivityNotifications.tapPayment(txid: item.txid, amount: item.amount, confirmed: false)
                case nil:
                    failForTime(&item, offline: false)
                default:
                    if waitingAction(received: item.date, onlineSince: start, now: Date(), offline: false, sending: false) == "fail" { failForTime(&item, offline: false) }
                }
            case "sent":
                guard !offline, let status = try? await node.paymentOperation(["op": "transaction_status", "txid": item.txid]),
                      status["txid"] as? String == item.txid, let stage = status["stage"] as? String else { break }
                if stage == "included" {
                    item.status = "confirmed"; item.note = nil
                    WalletActivityNotifications.tapPayment(txid: item.txid, amount: item.amount, confirmed: true)
                } else if stage == "unknown", let sentAt = item.sentAt, Date().timeIntervalSince(sentAt) > 20 * 60 {
                    // The network no longer has it: send the same bytes again once; a refusal means it can't confirm.
                    do {
                        _ = try await node.paymentOperation(["op": "broadcast_send", "intent_hex": item.intent, "txid": item.txid])
                        item.sentAt = Date()
                    } catch let failure where refused(failure.localizedDescription) {
                        item.status = "failed"; item.note = "The network refused it: the payer's coins were already spent."
                        WalletActivityNotifications.tapPayment(txid: item.txid, amount: item.amount, confirmed: false)
                    } catch {}
                }
            case "failed":
                guard !offline, item.failedForTime == true,
                      let status = try? await node.paymentOperation(["op": "transaction_status", "txid": item.txid]),
                      status["txid"] as? String == item.txid else { break }
                if lateAction(failedForTime: true, stage: status["stage"] as? String) == "confirm_late" {
                    item.status = "confirmed"; item.failedForTime = nil
                    item.note = "Confirmed after it was reported as not accepted. If the payer paid again, refund one payment."
                    WalletActivityNotifications.tapLateConfirmed(txid: item.txid, amount: item.amount)
                }
            default: break
            }
            if item.status != original.status || item.sentAt != original.sentAt || item.onlineSince != original.onlineSince || item.note != original.note {
                changed[item.txid] = item
            }
        }
        // Merge into the list as it is now, so a payment received during this pass is never lost.
        var list = incoming().map { changed[$0.txid] ?? $0 }
        list.removeAll { ($0.state == "confirmed" || $0.state == "failed") && Date().timeIntervalSince($0.date) > 3 * 86400 }
        saveIncoming(list)
    }
}

// MARK: - Receiver: "Get paid by tap"

final class TapReceiver: NSObject, ObservableObject, CBPeripheralManagerDelegate {
    @Published private(set) var state = "Starting Bluetooth…"
    @Published private(set) var code = ""
    @Published private(set) var received: TapPay.Incoming?
    @Published private(set) var failure: String?
    private var manager: CBPeripheralManager?
    private var requestBytes = Data()
    private var request: TapPay.Request?
    private var decoders: [UUID: NearbyFrameDecoder] = [:]
    private var checking = false
    func start(_ request: TapPay.Request, bytes: Data) {
        stop(); self.request = request; requestBytes = bytes; code = TapPay.code(bytes); received = nil; failure = nil
        manager = CBPeripheralManager(delegate: self, queue: .main, options: [CBPeripheralManagerOptionShowPowerAlertKey: true])
    }
    func stop() {
        manager?.stopAdvertising(); manager?.removeAllServices(); manager = nil; decoders = [:]; checking = false
    }
    func peripheralManagerDidUpdateState(_ manager: CBPeripheralManager) {
        guard manager.state == .poweredOn else { state = manager.state == .poweredOff ? "Turn on Bluetooth to get paid by tap." : "Bluetooth isn't available."; return }
        let read = CBMutableCharacteristic(type: TapPay.requestCharID, properties: [.read], value: requestBytes, permissions: [.readable])
        let write = CBMutableCharacteristic(type: TapPay.paymentCharID, properties: [.write], value: nil, permissions: [.writeable])
        let service = CBMutableService(type: TapPay.serviceID, primary: true); service.characteristics = [read, write]
        manager.removeAllServices(); manager.add(service)
    }
    func peripheralManager(_ manager: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        guard error == nil else { state = "Bluetooth couldn't start. Try again."; return }
        manager.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [TapPay.serviceID]])
        state = "Hold the other phone next to this one."
    }
    func peripheralManager(_ manager: CBPeripheralManager, didReceiveRead request: CBATTRequest) {
        guard request.characteristic.uuid == TapPay.requestCharID, request.offset <= requestBytes.count else { manager.respond(to: request, withResult: .invalidOffset); return }
        request.value = requestBytes.subdata(in: request.offset..<requestBytes.count); manager.respond(to: request, withResult: .success)
    }
    func peripheralManager(_ manager: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        guard let first = requests.first, requests.count == 1, first.offset == 0, first.characteristic.uuid == TapPay.paymentCharID,
              let data = first.value, let request else { if let first = requests.first { manager.respond(to: first, withResult: .unlikelyError) }; return }
        guard received == nil, !checking else { manager.respond(to: first, withResult: received == nil ? .insufficientResources : .success); return }
        let id = first.central.identifier
        do {
            var decoder = decoders[id] ?? NearbyFrameDecoder(); let frames = try decoder.feed(data); decoders[id] = decoder
            guard let frame = frames.first else { manager.respond(to: first, withResult: .success); return }
            checking = true; state = "Checking the payment…"
            Task { @MainActor in
                let outcome = await Self.check(frame, request: request)
                self.checking = false; self.decoders[id] = nil
                switch outcome {
                case .success(let incoming):
                    var list = TapPay.incoming().filter { $0.txid != incoming.txid }; list.insert(incoming, at: 0); TapPay.saveIncoming(list)
                    self.received = incoming; self.state = "Received · not confirmed yet"
                    manager.respond(to: first, withResult: .success)
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                case .failure(let error):
                    self.failure = error.localizedDescription; self.state = "Payment refused"
                    manager.respond(to: first, withResult: .unlikelyError)
                    UINotificationFeedbackGenerator().notificationOccurred(.error)
                }
            }
        } catch { decoders[id] = nil; manager.respond(to: first, withResult: .invalidAttributeValueLength) }
    }
    private static func check(_ frame: Data, request: TapPay.Request) async -> Result<TapPay.Incoming, AppFailure> {
        guard let object = try? JSONSerialization.jsonObject(with: frame) as? [String: Any], object["v"] as? Int == 1,
              object["type"] as? String == "tap_payment", object["request_id"] as? String == request.request_id,
              let intent = object["intent_hex"] as? String, !intent.isEmpty, intent.count <= 1_600_000, intent.allSatisfy(\.isHexDigit) else {
            return .failure(AppFailure("That payment isn't for this request."))
        }
        guard let inspected = try? await NativeCore.shared.call(["op": "payment_inspect", "intent_hex": intent]),
              let txid = inspected["txid"] as? String, txid.count == 64 else { return .failure(AppFailure("That payment couldn't be checked.")) }
        if let problem = TapPay.problem(inspected, request: request) { return .failure(AppFailure(problem)) }
        return .success(TapPay.Incoming(txid: txid, intent: intent, amount: request.amount, date: Date()))
    }
}

struct TapReceiveView: View {
    @EnvironmentObject private var wallet: WalletState
    @EnvironmentObject private var node: DeviceNode
    @StateObject private var receiver = TapReceiver()
    @State private var amount = ""
    @State private var name = ""
    @State private var active: TapPay.Request?
    @State private var error: String?
    @State private var recent: [TapPay.Incoming] = []
    private func icon(_ state: String) -> String { ["sent": "arrow.up.circle", "confirmed": "checkmark.circle.fill", "failed": "exclamationmark.triangle.fill"][state] ?? "clock" }
    /// Build 70: what the shop sees right after the tap, live.
    private func liveStatus(_ item: TapPay.Incoming, offline: Bool) -> String {
        switch item.state {
        case "sent": return "Sent to the network · not confirmed yet"
        case "confirmed": return "Confirmed"
        case "failed": return "Not accepted. Ask the payer to pay again."
        default: return offline ? "Offline: not sent yet. It keeps trying for 3 hours. Don't hand over goods until it's sent." : "Sending to the network… (about a minute at most)"
        }
    }
    private func label(_ state: String) -> String {
        ["sent": "Sent to the network · waiting for a block", "confirmed": "Confirmed in a block", "failed": "Not accepted"][state] ?? "Received · waiting to send to the network"
    }
    var body: some View {
        List {
            if let active {
                Section {
                    VStack(spacing: 14) {
                        if receiver.received == nil { TapPulse(symbol: "wave.3.left", active: true) }
                        Text(active.amount + " NOID").font(.system(size: 44, weight: .bold, design: .rounded)).minimumScaleFactor(0.5).lineLimit(1)
                        if !active.name.isEmpty { Text(active.name).font(Theme.subheadline).foregroundStyle(Theme.secondary) }
                        TapCodeView(code: receiver.code)
                        if receiver.received == nil { Text(L10n.t(receiver.state)).font(Theme.subheadline).multilineTextAlignment(.center) }
                        if let failure = receiver.failure { Text(L10n.t(failure)).font(Theme.caption).foregroundStyle(.orange).multilineTextAlignment(.center) }
                        if let got = receiver.received {
                            let item = recent.first { $0.txid == got.txid } ?? got
                            let offlineNow = wallet.offlineMode || !NetworkReach.shared.online
                            TapSteps(state: item.state).padding(.top, 4)
                            Text(L10n.t(liveStatus(item, offline: offlineNow))).font(Theme.subheadline.weight(.semibold))
                                .foregroundStyle(item.state == "failed" || (item.state == "waiting" && offlineNow) ? StatusColor.bad : (item.state == "confirmed" ? StatusColor.good : Color.primary))
                                .multilineTextAlignment(.center)
                            Text("Not in your balance until the network confirms it.")
                                .font(Theme.caption).foregroundStyle(Theme.secondary).multilineTextAlignment(.center)
                        }
                    }.frame(maxWidth: .infinity).padding(.vertical, 8)
                } footer: { Text("Ask the other person to check that this code matches their screen before they approve.") }.themedRow()
                Section { Button(receiver.received == nil ? "Cancel" : "Done") { receiver.stop(); self.active = nil } }.themedRow()
            } else {
                Section {
                    VStack(spacing: 6) {
                        TapPulse(symbol: "wave.3.left", active: false)
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            TextField("0", text: $amount).keyboardType(.decimalPad).multilineTextAlignment(.center)
                                .font(.system(size: 44, weight: .bold, design: .rounded)).fixedSize()
                            Text("NOID").font(Theme.headline).foregroundStyle(Theme.secondary)
                        }.frame(maxWidth: .infinity).accessibilityElement(children: .combine).accessibilityLabel(L10n.t("Amount in NOID"))
                    }.frame(maxWidth: .infinity).padding(.vertical, 4)
                    TextField("Your name (optional)", text: $name).textInputAutocapitalization(.words)
                    Button { start() } label: { Label("Ask to be paid", systemImage: "wave.3.left").frame(maxWidth: .infinity) }
                        .buttonStyle(MintButtonStyle()).disabled(Amounts.parse(amount).flatMap { UInt64($0) }.map { $0 == 0 } ?? true || wallet.address.isEmpty)
                } footer: { Text("Works without internet. The other phone pays over Bluetooth; the payment counts once it's in a block.") }.themedRow()
                if let error { Section { Text(L10n.t(error)).foregroundStyle(.orange) }.themedRow() }
                if !recent.isEmpty {
                    Section("Tap payments") {
                        ForEach(recent) { item in
                            HStack(alignment: .top, spacing: 12) {
                                Image(systemName: icon(item.state)).foregroundStyle(item.state == "failed" ? StatusColor.bad : (item.state == "confirmed" ? StatusColor.good : Theme.secondary))
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(item.amount + " NOID").font(Theme.body.weight(.semibold))
                                    TapPill(state: item.state)
                                    Text(L10n.t(label(item.state))).font(Theme.caption).foregroundStyle(Theme.secondary)
                                    if let note = item.note { Text(L10n.t(note)).font(Theme.caption).foregroundStyle(item.state == "confirmed" ? StatusColor.good : StatusColor.bad) }
                                }
                                Spacer()
                                Text(item.date, style: .time).font(Theme.caption).foregroundStyle(Theme.secondary)
                            }
                        }
                    }.themedRow()
                }
            }
        }.scrollContentBackground(.hidden).background(AmbientBackground())
            .onAppear { recent = TapPay.incoming() }
            .task {
                // Every 5 seconds while a payment is waiting (so the shop knows within the minute), otherwise every 30.
                while !Task.isCancelled {
                    await TapPay.sendWaiting(node: node, offline: wallet.offlineMode || !NetworkReach.shared.online)
                    recent = TapPay.incoming()
                    let busy = recent.contains { $0.state == "waiting" }
                    try? await Task.sleep(nanoseconds: busy ? 5_000_000_000 : 30_000_000_000)
                }
            }
            .onDisappear { receiver.stop() }
            .onChange(of: receiver.received?.txid) { _, id in if id != nil { Task { await TapPay.sendWaiting(node: node, offline: wallet.offlineMode) } } }
    }
    private func start() {
        guard let made = TapPay.newRequest(address: wallet.address, amount: amount, name: name) else { error = "Enter an amount above zero."; return }
        error = nil; active = made.request; receiver.start(made.request, bytes: made.bytes)
    }
}

// MARK: - Payer: "Tap to pay"

final class TapScanner: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    @Published private(set) var state = "Starting Bluetooth…"
    @Published private(set) var request: TapPay.Request?
    @Published private(set) var code = ""
    @Published private(set) var delivered = false
    @Published private(set) var failure: String?
    private var manager: CBCentralManager?
    private var readings: [UUID: [Int]] = [:]
    private var devices: [UUID: CBPeripheral] = [:]
    private var target: CBPeripheral?
    private var paymentChar: CBCharacteristic?
    private var outgoing: Data?
    private var offset = 0
    func start() { stop(); manager = CBCentralManager(delegate: self, queue: .main, options: [CBCentralManagerOptionShowPowerAlertKey: true]) }
    func stop() { manager?.stopScan(); if let target { manager?.cancelPeripheralConnection(target) }; manager = nil; target = nil; readings = [:]; devices = [:] }
    func centralManagerDidUpdateState(_ manager: CBCentralManager) {
        guard manager.state == .poweredOn else { state = manager.state == .poweredOff ? "Turn on Bluetooth to tap to pay." : "Bluetooth isn't available."; return }
        state = "Hold your phone next to theirs."
        manager.scanForPeripherals(withServices: [TapPay.serviceID], options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
    }
    func centralManager(_ manager: CBCentralManager, didDiscover device: CBPeripheral, advertisementData: [String: Any], rssi: NSNumber) {
        guard target == nil else { return }
        let value = rssi.intValue; guard value < 0 else { return }
        readings[device.identifier, default: []].append(value); readings[device.identifier] = Array(readings[device.identifier]!.suffix(4))
        devices[device.identifier] = device
        if let chosen = TapPay.closest(readings), let found = devices[chosen] {
            manager.stopScan(); target = found; found.delegate = self; state = "Connecting…"; manager.connect(found)
        } else if readings.values.contains(where: { ($0.last ?? -127) >= -70 }) { state = "Move closer to their phone." }
    }
    func centralManager(_ manager: CBCentralManager, didConnect device: CBPeripheral) { device.discoverServices([TapPay.serviceID]) }
    func centralManager(_ manager: CBCentralManager, didFailToConnect device: CBPeripheral, error: Error?) { lost() }
    func centralManager(_ manager: CBCentralManager, didDisconnectPeripheral device: CBPeripheral, error: Error?) { if !delivered { lost() } }
    private func lost() {
        target = nil; paymentChar = nil; readings = [:]
        state = request == nil ? "Hold your phone next to theirs." : "Connection lost. Hold the phones together again."
        manager?.scanForPeripherals(withServices: [TapPay.serviceID], options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
    }
    func peripheral(_ device: CBPeripheral, didDiscoverServices error: Error?) {
        guard let service = device.services?.first(where: { $0.uuid == TapPay.serviceID }) else { manager?.cancelPeripheralConnection(device); return }
        device.discoverCharacteristics([TapPay.requestCharID, TapPay.paymentCharID], for: service)
    }
    func peripheral(_ device: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard let read = service.characteristics?.first(where: { $0.uuid == TapPay.requestCharID }),
              let write = service.characteristics?.first(where: { $0.uuid == TapPay.paymentCharID }) else { manager?.cancelPeripheralConnection(device); return }
        paymentChar = write; device.readValue(for: read)
    }
    func peripheral(_ device: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == TapPay.requestCharID, let bytes = characteristic.value else { return }
        do {
            let parsed = try TapPay.parse(bytes)
            // After a dropped link, only the same request may continue.
            if let request, request.request_id != parsed.request_id { manager?.cancelPeripheralConnection(device); return }
            request = parsed; code = TapPay.code(bytes); state = "Check the code matches their screen, then review."
            if outgoing != nil { offset = 0; sendNext() }
        } catch { failure = error.localizedDescription; manager?.cancelPeripheralConnection(device) }
    }
    /// Called once the payment is signed (normal review, Face ID or PIN).
    func deliver(intentHex: String) {
        guard let request, let message = TapPay.paymentMessage(requestID: request.request_id, intentHex: intentHex),
              let framed = try? NearbyFrameDecoder.encode(message) else { failure = "The payment couldn't be prepared for Bluetooth."; return }
        outgoing = framed; offset = 0; delivered = false; failure = nil; state = "Sending over Bluetooth…"
        if target != nil, paymentChar != nil { sendNext() } else { lost() }
    }
    private func sendNext() {
        guard let target, let paymentChar, let outgoing, offset < outgoing.count else { return }
        let size = min(512, target.maximumWriteValueLength(for: .withResponse))
        let piece = outgoing.subdata(in: offset..<min(outgoing.count, offset + size))
        target.writeValue(piece, for: paymentChar, type: .withResponse)
    }
    func peripheral(_ device: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == TapPay.paymentCharID, let outgoing else { return }
        if let error = error as? CBATTError {
            if error.code == .insufficientResources { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.sendNext() }; return }
            failure = error.code == .unlikelyError ? "Their phone refused the payment. Check the amount and try again." : "Bluetooth stopped. Hold the phones together again."
            if error.code != .unlikelyError { lost() }
            return
        }
        guard error == nil else { lost(); return }
        let size = min(512, device.maximumWriteValueLength(for: .withResponse))
        offset += min(size, outgoing.count - offset)
        if offset >= outgoing.count {
            delivered = true; self.outgoing = nil; state = "Handed to their phone · not confirmed until it reaches the network"
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            manager?.cancelPeripheralConnection(device)
        } else { sendNext() }
    }
}

struct TapPayView: View {
    @StateObject private var scanner = TapScanner()
    @State private var reviewing = false
    var body: some View {
        List {
            Section {
                VStack(spacing: 12) {
                    if scanner.delivered {
                        Image(systemName: "checkmark.circle.fill").font(.system(size: 64)).foregroundStyle(StatusColor.good).accessibilityHidden(true)
                    } else {
                        TapPulse(symbol: "wave.3.right", active: scanner.request == nil)
                    }
                    Text(L10n.t(scanner.state)).font(Theme.headline).multilineTextAlignment(.center)
                    if scanner.request == nil && !scanner.delivered {
                        Text("Hold your phone next to theirs, top to top.").font(Theme.caption).foregroundStyle(Theme.secondary).multilineTextAlignment(.center)
                    }
                    if let failure = scanner.failure { Text(L10n.t(failure)).font(Theme.caption).foregroundStyle(.orange).multilineTextAlignment(.center) }
                }.frame(maxWidth: .infinity).padding(.vertical, 8)
            }.themedRow()
            if let request = scanner.request, !scanner.delivered {
                Section {
                    VStack(spacing: 10) {
                        Text(request.amount + " NOID").font(.system(size: 40, weight: .bold, design: .rounded)).minimumScaleFactor(0.5).lineLimit(1)
                        if !request.name.isEmpty { Text(L10n.f("To %@", request.name)).font(Theme.subheadline).foregroundStyle(Theme.secondary) }
                        TapCodeView(code: scanner.code)
                        Text(request.address).font(.caption.monospaced()).foregroundStyle(Theme.secondary).multilineTextAlignment(.center).textSelection(.enabled)
                    }.frame(maxWidth: .infinity).padding(.vertical, 6)
                    Button { reviewing = true } label: { Label("Review payment", systemImage: "arrow.right").frame(maxWidth: .infinity) }.buttonStyle(MintButtonStyle())
                } header: { Text("Payment request") } footer: { Text("Check the code matches their screen. You'll see the fee and approve with Face ID or your PIN.") }.themedRow()
            }
        }.scrollContentBackground(.hidden).background(AmbientBackground())
            .onAppear { scanner.start() }.onDisappear { scanner.stop() }
            .sheet(isPresented: $reviewing) {
                if let request = scanner.request {
                    NavigationStack {
                        SendView(initialRecipient: request.address, initialAmount: request.amount, returnsHome: false,
                                 onAuthorized: { _, intent in reviewing = false; scanner.deliver(intentHex: intent) }).sheetDone()
                    }
                }
            }
    }
}

// MARK: - Build 73 (owner, 7 Dec: "tap to pay and get paid by tap should live together under separate tabs … make them look really nice")

/// One place for both sides of a tap payment, with a Pay / Get paid switch at the top.
struct TapHubView: View {
    enum Side: Hashable { case pay, receive }
    @State private var side: Side
    init(start: Side = .pay) { _side = State(initialValue: start) }
    var body: some View {
        VStack(spacing: 0) {
            Picker(L10n.t("Tap to pay"), selection: $side) {
                Text(L10n.t("Pay")).tag(Side.pay)
                Text(L10n.t("Get paid")).tag(Side.receive)
            }.pickerStyle(.segmented).labelsHidden().padding(.horizontal, 16).padding(.vertical, 10)
            // Only one side runs at a time, so Bluetooth never scans and advertises together.
            switch side {
            case .pay: TapPayView()
            case .receive: TapReceiveView()
            }
        }.background(AmbientBackground()).navigationTitle("Tap to pay").navigationBarTitleDisplayMode(.inline)
    }
}

/// Soft rings that spread out while the phone is looking for the other one. Still when Reduce Motion is on.
struct TapPulse: View {
    let symbol: String
    let active: Bool
    @State private var spread = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        ZStack {
            ForEach(0..<3, id: \.self) { ring in
                Circle().stroke(Theme.mint.opacity(0.45), lineWidth: 2)
                    .scaleEffect(spread ? 1.0 : 0.55).opacity(spread ? 0 : 0.9)
                    .animation(active && !reduceMotion ? .easeOut(duration: 2.4).repeatForever(autoreverses: false).delay(Double(ring) * 0.8) : .default, value: spread)
            }
            Circle().fill(Theme.mint.opacity(0.14)).frame(width: 92, height: 92)
            Circle().stroke(Theme.mint.opacity(0.6), lineWidth: 1.5).frame(width: 92, height: 92)
            Image(systemName: symbol).font(.system(size: 38, weight: .semibold)).foregroundStyle(Theme.mint)
        }
        .frame(width: 168, height: 168)
        .onAppear { spread = active && !reduceMotion }
        .onChange(of: active) { _, on in spread = on && !reduceMotion }
        .accessibilityHidden(true)
    }
}

/// The 4-digit match code, one large box per digit, so both people can compare it at a glance.
struct TapCodeView: View {
    let code: String
    var body: some View {
        VStack(spacing: 6) {
            Text("Match this code").font(Theme.caption).foregroundStyle(Theme.secondary)
            HStack(spacing: 8) {
                ForEach(Array(code.enumerated()), id: \.offset) { _, digit in
                    Text(String(digit)).font(.system(size: 34, weight: .bold, design: .monospaced)).foregroundStyle(Theme.mint)
                        .frame(width: 50, height: 62)
                        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.mint.opacity(0.12)))
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Theme.mint.opacity(0.55), lineWidth: 1))
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L10n.t("Match this code") + " " + code.map(String.init).joined(separator: " "))
    }
}

/// Received → Sent → Confirmed (or Not accepted), filled in as the payment moves.
struct TapSteps: View {
    let state: String
    var body: some View {
        let failed = state == "failed"
        let reached = ["sent": 2, "confirmed": 3][state] ?? 1
        HStack(alignment: .top, spacing: 0) {
            step("Received", done: true, bad: false)
            line(reached >= 2)
            step("Sent", done: reached >= 2, bad: false)
            line(reached >= 3 || failed)
            step(failed ? "Not accepted" : "Confirmed", done: reached >= 3, bad: failed)
        }
        .accessibilityElement(children: .combine)
    }
    private func step(_ title: String, done: Bool, bad: Bool) -> some View {
        VStack(spacing: 4) {
            Image(systemName: bad ? "xmark.circle.fill" : (done ? "checkmark.circle.fill" : "circle"))
                .font(.title3).foregroundStyle(bad ? StatusColor.bad : (done ? StatusColor.good : Theme.secondary))
            Text(L10n.t(title)).font(Theme.caption).foregroundStyle(bad ? StatusColor.bad : (done ? Color.primary : Theme.secondary))
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
        }.frame(width: 84)
    }
    private func line(_ on: Bool) -> some View {
        Capsule().fill(on ? StatusColor.good.opacity(0.8) : Theme.secondary.opacity(0.25)).frame(height: 3).frame(maxWidth: .infinity).padding(.top, 10)
    }
}

/// A small coloured label for a tap payment's state.
struct TapPill: View {
    let state: String
    var body: some View {
        let text = ["sent": "Sent", "confirmed": "Confirmed", "failed": "Not accepted"][state] ?? "Waiting"
        let colour: Color = state == "failed" ? StatusColor.bad : (state == "confirmed" ? StatusColor.good : Theme.secondary)
        Text(L10n.t(text)).font(.caption2.weight(.semibold)).foregroundStyle(colour)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(Capsule().fill(colour.opacity(0.14)))
    }
}
