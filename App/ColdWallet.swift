import SwiftUI
import Network
import CoreBluetooth
import LocalAuthentication

/// Build 61/257 (owner, 5 Dec: "I just want the airgap model"): an air-gapped cold wallet, by QR.
///
/// - **Cold signer** (a spare phone): holds the key, stays offline, and signs only what it shows. It refuses to sign
///   while any network is up or Bluetooth is on.
/// - **Everyday phone**: holds only the cold wallet's address. It plans a payment with its own verified node, shows it
///   as a QR code, reads the signed payment back, checks it is exactly the payment it planned, and sends it.
///
/// The signer uses the wallet core's existing review, unchanged: the payment must spend only this wallet's coins, pay
/// exactly the shown recipient and amount, return all change to this wallet, add up, and stay under the fee cap.
enum ColdWallet {
    static let roleKey = "cold.role.v1"          // "", "watch" or "signer"
    static let watchKey = "cold.watch.v1"        // the watched cold address
    static let speaksKey = "cold.speaks.v1"      // the format agreed with the watched cold phone (1 when it announced none)
    static let signedKey = "cold.signed.v1"      // what this signer has signed (display only)
    static let feeCap = "100000"                 // 0.1 NOID, the same cap as Send
    static var watched: String? {
        let saved = UserDefaults.standard.string(forKey: watchKey) ?? ""
        return AddressValidator.valid(saved) ? saved : nil
    }
    /// The address message a signer shows for pairing.
    static func addressMessage(_ address: String) -> [String: Any] { ["v": 1, "kind": "address", "address": address, "speaks": ColdQR.speaks] }
    /// The request the everyday phone shows: exactly the fields the wallet core reviews, nothing else.
    static func requestMessage(session: String, owner: String, to: String, amountRaw: String, feeRaw: String, unsignedHex: String,
                               reviewID: String, chain: String, sendMax: Bool, validThrough: UInt64?) -> [String: Any]? {
        guard let unsigned = Data(hex: unsignedHex) else { return nil }
        var message: [String: Any] = ["v": 1, "kind": "request", "session": session, "owner": owner, "to": to, "amount": amountRaw, "fee": feeRaw,
                                      "unsigned": unsigned.base64EncodedString(), "review": reviewID, "chain": chain, "max": sendMax]
        if let validThrough { message["through"] = String(validThrough) }
        return message
    }
    /// Turns a scanned request into the wallet core's review request. The owner is always this phone's own wallet and
    /// the fee cap is always this app's, whatever the QR code says.
    static func reviewRequest(_ message: [String: Any], owner: String) -> [String: Any]? {
        guard message["owner"] as? String == owner, let to = message["to"] as? String, AddressValidator.valid(to),
              let amount = message["amount"] as? String, UInt64(amount) != nil, let fee = message["fee"] as? String, UInt64(fee) != nil,
              let encoded = message["unsigned"] as? String, let unsigned = Data(base64Encoded: encoded), !unsigned.isEmpty, unsigned.count <= 400_000,
              let review = message["review"] as? String, review.count == 64, let chain = message["chain"] as? String, chain.count == 64,
              let session = message["session"] as? String, session.count == 8 else { return nil }
        return ["op": "payment_review", "unsigned_intent": ColdQR.hex(unsigned), "review_id": review, "owner": owner, "to": to,
                "amount_micronoid": amount, "fee_micronoid": fee, "maximum_fee_micronoid": feeCap, "chain_id": chain,
                "send_max": message["max"] as? Bool ?? false, "using_saved_state": false]
    }
    static func signedMessage(session: String, txid: String, intentHex: String) -> [String: Any]? {
        guard let intent = Data(hex: intentHex) else { return nil }
        return ["v": 1, "kind": "signed", "session": session, "txid": txid, "intent": intent.base64EncodedString()]
    }
    /// Where a cold signature's own record is kept: one folder per reviewed payment, apart from the everyday payment
    /// ledger (a cold signer never learns whether a payment confirmed, so it must not hold coins "pending" forever).
    static func signingDirectory(reviewID: String) throws -> URL {
        guard reviewID.count == 64, reviewID.allSatisfy(\.isHexDigit) else { throw AppFailure("Invalid payment review.") }
        var base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("ColdSigned", isDirectory: true).appendingPathComponent(String(reviewID.prefix(24)), isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete])
        var values = URLResourceValues(); values.isExcludedFromBackup = true; try base.setResourceValues(values)
        return base
    }
    /// The address in three parts for comparing at a glance: the first 7 and last 5 characters stand out.
    static func addressParts(_ address: String) -> (head: String, middle: String, tail: String) {
        guard address.count > 12 else { return (address, "", "") }
        return (String(address.prefix(7)), String(address.dropFirst(7).dropLast(5)), String(address.suffix(5)))
    }
    static func addressText(_ address: String) -> Text {
        let parts = addressParts(address)
        return Text(parts.head).bold().foregroundColor(Theme.mint) + Text(parts.middle).foregroundColor(Theme.secondary) + Text(parts.tail).bold().foregroundColor(Theme.mint)
    }
    /// Amount plus fee, as shown for "Total leaving this wallet".
    static func total(_ amount: String, _ fee: String) -> String? {
        guard let a = UInt64(amount), let f = UInt64(fee) else { return nil }
        let (sum, over) = a.addingReportingOverflow(f)
        return over ? nil : String(sum)
    }
    static func noid(_ raw: String) -> String {
        let shown: String = Amounts.format(raw) ?? "—"
        return shown + " NOID"
    }
    static func subtitle(_ entry: Signed) -> String {
        let when: String = entry.date.formatted(date: .abbreviated, time: .shortened)
        return AccountsView.short(entry.to) + " · " + when
    }
    struct Signed: Codable, Identifiable { let txid: String; let to: String; let amount: String; let fee: String; let date: Date; var id: String { txid } }
    static func signedList() -> [Signed] {
        guard let data = ProtectedStore.shared.data(forKey: signedKey) else { return [] }
        return (try? JSONDecoder().decode([Signed].self, from: data)) ?? []
    }
    static func remember(_ entry: Signed) {
        var list = signedList().filter { $0.txid != entry.txid }; list.insert(entry, at: 0)
        if list.count > 50 { list.removeLast(list.count - 50) }
        if let data = try? JSONEncoder().encode(list) { ProtectedStore.shared.set(data, forKey: signedKey) }
    }
}

/// Watches whether this phone is truly offline: no network path and Bluetooth off. Fails closed: until both are
/// known, it reports "not offline".
final class ColdConnection: NSObject, ObservableObject, CBCentralManagerDelegate {
    @Published private(set) var networkUp = true
    @Published private(set) var bluetooth = "checking"   // "off", "on", "checking", "denied", "unknown"
    private var monitor: NWPathMonitor?
    private var manager: CBCentralManager?
    /// Build 92/290 (tester report, iPad): with Bluetooth access not allowed for this app, iOS never says whether
    /// Bluetooth is on, so the check could never pass. Without that access this app can't use Bluetooth at all, so
    /// for the cold wallet it counts as off. It still fails closed while the state is unknown.
    var bluetoothQuiet: Bool { bluetooth == "off" || bluetooth == "denied" }
    var offline: Bool { !networkUp && bluetoothQuiet }
    var bluetoothLabel: String {
        switch bluetooth {
        case "off": return L10n.t("Off")
        case "on": return L10n.t("On")
        case "checking": return L10n.t("Checking…")
        case "denied": return L10n.t("Off for this app: Bluetooth access isn't allowed, so it can't use Bluetooth.")
        default: return L10n.t("Can't tell. Allow Bluetooth access in iOS Settings, then turn Bluetooth off.")
        }
    }
    func start() {
        guard monitor == nil else { return }
        let watcher = NWPathMonitor()
        watcher.pathUpdateHandler = { [weak self] path in
            // Build 92/290 (tester report: a VPN app's kill switch kept the check "On" in Airplane Mode): a VPN's own
            // tunnel can stay up with no network under it. Only Wi-Fi, cellular or wired links count as a way out.
            let physical = path.availableInterfaces.contains { [.wifi, .cellular, .wiredEthernet].contains($0.type) }
            let up = path.status != .unsatisfied && physical
            DispatchQueue.main.async { self?.networkUp = up }
        }
        watcher.start(queue: DispatchQueue(label: "parano1d.cold-path"))
        monitor = watcher
        manager = CBCentralManager(delegate: self, queue: .main, options: [CBCentralManagerOptionShowPowerAlertKey: false])
    }
    func stop() { monitor?.cancel(); monitor = nil; manager = nil; networkUp = true; bluetooth = "checking" }
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOff, .unsupported: bluetooth = "off"
        case .poweredOn: bluetooth = "on"
        case .unknown, .resetting: bluetooth = "checking"
        case .unauthorized: bluetooth = "denied"
        default: bluetooth = "unknown"
        }
    }
}

/// The whole app on a cold signer: only the cold signer screen, a constant "COLD · offline" banner, and a full-screen
/// warning that covers everything while any network or Bluetooth is on. App lock still comes first.
struct ColdSignerHome: View {
    @StateObject private var connection = ColdConnection()
    private var exposed: Bool { connection.networkUp || connection.bluetooth == "on" }
    var body: some View {
        NavigationStack { ColdWalletView() }
            .safeAreaInset(edge: .top, spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: exposed ? "exclamationmark.triangle.fill" : "snowflake")
                    Text(exposed ? L10n.t("COLD · NOT OFFLINE") : L10n.t("COLD · offline")).font(Theme.caption.weight(.bold))
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 16).padding(.vertical, 8)
                .foregroundStyle(exposed ? Color.white : Theme.background)
                .background(exposed ? Color.orange : Theme.mint)
                .accessibilityElement(children: .combine)
            }
            .overlay {
                if exposed {
                    ZStack {
                        Color.black.opacity(0.94).ignoresSafeArea()
                        VStack(spacing: 16) {
                            Image(systemName: "wifi.exclamationmark").font(.system(size: 52, weight: .semibold)).foregroundStyle(.orange)
                            Text("This cold phone is not offline").font(Theme.editorial(28)).multilineTextAlignment(.center).foregroundStyle(.white)
                            Text("Signing is off. Turn on Airplane Mode and turn off Wi-Fi and Bluetooth now. Signing works again as soon as this phone is offline.")
                                .font(Theme.subheadline).multilineTextAlignment(.center).foregroundStyle(.white.opacity(0.85))
                            Text("If this phone was online with the key on it, move your funds: make a new cold wallet on another phone while it is offline, then go offline here and, on your everyday phone, use Send everything to the new address and sign it here. Your paper backup also works on any phone.").font(Theme.caption).multilineTextAlignment(.center).foregroundStyle(.white.opacity(0.8))
                            Text("To leave cold mode, go offline first, then tap Stop at the bottom of the screen.").font(Theme.caption).multilineTextAlignment(.center).foregroundStyle(.white.opacity(0.7))
                            LabeledContent("Internet", value: L10n.t(connection.networkUp ? "On" : "Off")).foregroundStyle(.white)
                            LabeledContent("Bluetooth", value: connection.bluetoothLabel).foregroundStyle(.white)
                        }.padding(28).frame(maxWidth: 460)
                    }.accessibilityAddTraits(.isModal)
                }
            }
            .onAppear { connection.start() }.onDisappear { connection.stop() }
    }
}

struct ColdWalletView: View {
    @AppStorage(DisplayStyle.storageKey) private var appDisplayStyle = "system"
    @AppStorage(ColdWallet.roleKey) private var role = ""
    var body: some View {
        Group {
            if role == "signer" { ColdSignerView() }
            else if role == "watch" { ColdWatchView() }
            else { ColdSetupFlow() }
        }.navigationTitle("Cold wallet").navigationBarTitleDisplayMode(.inline)
    }
}

private struct ColdSteps: View {
    let title: String
    let steps: [String]
    var body: some View {
        Section(L10n.t(title)) {
            ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                HStack(alignment: .top, spacing: 10) {
                    Text("\(index + 1)").font(Theme.caption.weight(.bold)).foregroundStyle(Theme.background)
                        .frame(width: 22, height: 22).background(Theme.mint, in: Circle())
                    Text(L10n.t(step)).font(Theme.subheadline).fixedSize(horizontal: false, vertical: true)
                }
            }
        }.themedRow()
    }
}

private struct ColdIntroView: View {
    @AppStorage(ColdWallet.roleKey) private var role = ""
    @EnvironmentObject private var wallet: WalletState
    @StateObject private var connection = ColdConnection()
    var body: some View {
        List {
            Section {
                Text("Keep savings on a spare phone that never goes online. It signs payments by QR code; your everyday phone sends them.")
                    .font(Theme.subheadline)
                Text("The key never leaves the cold phone and never appears in a QR code.").font(Theme.caption).foregroundStyle(Theme.secondary)
            }.themedRow()
            ColdSteps(title: "On the spare phone", steps: [
                "Erase the phone and install this app. Don't create a wallet yet.",
                "Turn on Airplane Mode. Turn off Wi-Fi and Bluetooth. Keep it that way.",
                "Create the wallet now, offline, and write down its master key on paper.",
                "Open More, Cold wallet and choose “This is the cold signer”."])
            ColdSteps(title: "On your everyday phone", steps: [
                "Open More, Cold wallet and choose “Watch a cold wallet”.",
                "Scan the address code the cold phone shows.",
                "To send: prepare the payment here, scan it with the cold phone, approve there, then scan its answer here."])
            Section {
                Button { role = "signer" } label: { Label("This is the cold signer", systemImage: "snowflake").frame(maxWidth: .infinity) }
                    .buttonStyle(MintButtonStyle()).disabled(!connection.offline || wallet.localWallet == nil)
                if wallet.localWallet == nil { Text("Create the wallet on this phone first, while it is offline.").font(Theme.caption).foregroundStyle(Theme.secondary) }
                else if !connection.offline { Text("To choose this, the phone must be offline: Airplane Mode on, Wi-Fi and Bluetooth off.").font(Theme.caption).foregroundStyle(.orange) }
                Button { role = "watch" } label: { Label("Watch a cold wallet", systemImage: "eye").frame(maxWidth: .infinity) }
                    .buttonStyle(ThemedButtonStyle())
            } footer: {
                Text("A phone's radios are switched off, not removed, so this is below a dedicated hardware wallet. It is the strongest option available for NOID.")
            }.themedRow()
        }.scrollContentBackground(.hidden).background(AmbientBackground())
            .onAppear { connection.start() }.onDisappear { connection.stop() }
    }
}

// MARK: - Cold signer

private struct ColdSignerView: View {
    @AppStorage(ColdWallet.roleKey) private var role = ""
    @EnvironmentObject private var wallet: WalletState
    @StateObject private var connection = ColdConnection()
    @State private var scanning = false
    @State private var assembler = ColdQR.Assembler()
    @State private var scanNote: String?
    @State private var request: [String: Any]?
    @State private var review: [String: Any]?
    @State private var session = ""
    @State private var answer: [String] = []
    @State private var working = false
    @State private var error: String?
    @State private var signed = ColdWallet.signedList()
    @State private var leaving = false
    @State private var signPassphrase = ""
    @AppStorage(KeySeal.enabledKey) private var sealed = false
    private var backedUp: Bool { wallet.localWallet?.recoveryVerified == true }
    private var canScan: Bool { connection.offline && !wallet.locked && backedUp && sealed }
    private var usedOnline: Bool {
        let base = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
        return base.map { FileManager.default.fileExists(atPath: $0.appendingPathComponent("VerifiedNode/accepted.json").path) } ?? false
    }
    var body: some View {
        List {
            Section {
                ColdStatusHero(offline: connection.offline, internetOff: !connection.networkUp, bluetoothOff: connection.bluetoothQuiet, bluetoothLabel: connection.bluetoothLabel)
                if !connection.offline { Text("Turn on Airplane Mode and turn off Wi-Fi and Bluetooth. This phone signs only while fully offline.").font(Theme.caption).foregroundStyle(.orange) }
                if usedOnline { Text("This phone has checked the chain online before. For a true cold wallet, erase the phone and create a new wallet while offline.").font(Theme.caption).foregroundStyle(.orange) }
            }.themedRow()
            if !answer.isEmpty {
                Section("Signed. Show this to your everyday phone") {
                    ColdQRLoop(frames: answer)
                    Button("Done") { answer = []; review = nil; request = nil }.buttonStyle(MintButtonStyle())
                }.themedRow()
            } else if let review, request != nil {
                Section("Check this payment") {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Sending").font(Theme.caption).foregroundStyle(Theme.secondary)
                        Text(ColdWallet.noid(review["amount_micronoid"] as? String ?? "")).font(.system(size: 32, weight: .semibold, design: .rounded)).minimumScaleFactor(0.6).lineLimit(1)
                    }.padding(.vertical, 4)
                    VStack(alignment: .leading, spacing: 6) {
                        Text("To").font(Theme.caption).foregroundStyle(Theme.secondary)
                        ColdWallet.addressText(review["to"] as? String ?? "").font(.callout.monospaced()).textSelection(.enabled)
                    }
                    LabeledContent("Network fee", value: ColdWallet.noid(review["fee_micronoid"] as? String ?? ""))
                    if let total = ColdWallet.total(review["amount_micronoid"] as? String ?? "", review["fee_micronoid"] as? String ?? "") {
                        LabeledContent("Total leaving this wallet", value: ColdWallet.noid(total)).font(Theme.subheadline.weight(.semibold))
                    }
                    Text("Change returns to this wallet. Compare the address with your everyday phone before you approve.").font(Theme.caption).foregroundStyle(Theme.secondary)
                    if let earlier = signed.first(where: { $0.txid == review["txid"] as? String }) {
                        Text(L10n.f("You already signed this exact payment on %@. Signing it again can't pay twice, but check your everyday phone before you do.", earlier.date.formatted(date: .abbreviated, time: .shortened)))
                            .font(Theme.caption).foregroundStyle(.orange)
                    }
                    SecureField("Key passphrase", text: $signPassphrase).textContentType(.password).autocorrectionDisabled().textInputAutocapitalization(.never).privacySensitive()
                    Button { approve() } label: { Group { if working { ProgressView() } else { Label("Approve and sign", systemImage: "signature") } }.frame(maxWidth: .infinity) }
                        .buttonStyle(MintButtonStyle()).disabled(working || !connection.offline || wallet.locked || signPassphrase.isEmpty)
                    Button("Cancel", role: .cancel) { self.review = nil; request = nil }.disabled(working)
                }.themedRow()
            } else {
                Section {
                    Button { assembler.reset(); scanNote = nil; error = nil; scanning = true } label: { Label("Sign a payment", systemImage: "qrcode.viewfinder").frame(maxWidth: .infinity) }
                        .buttonStyle(MintButtonStyle()).disabled(!canScan)
                    if !backedUp { Text("Confirm your paper backup first.").font(Theme.caption).foregroundStyle(.orange) }
                    if !sealed {
                        NavigationLink { KeyPassphraseView() } label: { Label("Set a key passphrase (required to sign)", systemImage: "lock.shield") }
                        Text("A cold signer seals its key a second time with a passphrase. You'll type it to unlock and before every signature.").font(Theme.caption).foregroundStyle(.orange)
                    }
                }.themedRow()
                Section("This cold wallet's address") {
                    ColdQRLoop(frames: ColdQR.frames(json: ColdWallet.addressMessage(wallet.address), session: "00000000"))
                    Text(wallet.address).font(.caption.monospaced()).textSelection(.enabled)
                    Text("Scan this once with your everyday phone (More, Cold wallet, Watch a cold wallet).").font(Theme.caption).foregroundStyle(Theme.secondary)
                }.themedRow()
            }
            if let error { Section { Text(L10n.t(error)).font(Theme.subheadline).foregroundStyle(.orange) }.themedRow() }
            if !signed.isEmpty {
                Section {
                    ForEach(signed) { entry in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(ColdWallet.noid(entry.amount)).font(Theme.subheadline.weight(.semibold))
                            Text(ColdWallet.subtitle(entry)).font(Theme.caption).foregroundStyle(Theme.secondary)
                        }
                    }
                } header: { Text("Signed on this phone") } footer: { Text("Signing isn't sending. Your everyday phone shows whether a payment confirmed.") }.themedRow()
            }
            Section {
                Button("Stop using this phone as a cold signer") { leaving = true }.foregroundStyle(.orange)
            } footer: {
                Text("Update only for a security fix. Before any app or iOS update: check your paper backup, tap Stop above, remove the wallet from this phone (More, Your wallets), update, go offline again, then restore from paper.")
            }.themedRow()
        }.scrollContentBackground(.hidden).background(AmbientBackground())
            .onAppear { connection.start() }.onDisappear { connection.stop() }
            .onChange(of: wallet.locked) { _, locked in if locked { review = nil; request = nil; answer = []; scanning = false } }
            .confirmationDialog("Stop using this phone as a cold signer?", isPresented: $leaving, titleVisibility: .visible) {
                Button("Stop", role: .destructive) { role = "" }
            } message: { Text("The wallet stays on this phone and the full app returns. Offline mode stays on until you turn it off in Settings.") }
            .sheet(isPresented: $scanning) {
                NavigationStack {
                    ZStack(alignment: .bottom) {
                        ColdQRScanner { text in scanned(text) }.ignoresSafeArea()
                        ColdScanOverlay(note: scanNote ?? L10n.t("Point the camera at the code on your everyday phone."), have: assembler.have, total: assembler.total, received: assembler.received)
                    }.navigationTitle("Scan payment").navigationBarTitleDisplayMode(.inline)
                        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { scanning = false } } }
                }
            }
    }
    private func scanned(_ text: String) {
        guard scanning else { return }
        switch assembler.add(text) {
        case .ignored: break
        case .progress: scanNote = L10n.f("%@ of %@ parts", String(assembler.have), String(assembler.total))
        case .failed(let reason): scanNote = L10n.t(reason); ColdScanOverlay.failed()
        case .done(let body):
            scanning = false; ColdScanOverlay.done()
            if ColdQR.newer(body) { error = ColdQR.newerNote; return }
            guard let message = ColdQR.message(body, kind: "request"), let made = ColdWallet.reviewRequest(message, owner: wallet.address),
                  let id = message["session"] as? String else {
                error = "This isn't a payment request for this cold wallet. Nothing was signed."; return
            }
            Task { @MainActor in
                do {
                    let checked = try await NativeCore.shared.call(made)
                    guard checked["owner"] as? String == wallet.address, checked["review_id"] as? String == made["review_id"] as? String else {
                        throw AppFailure("The payment didn't pass this phone's checks. Nothing was signed.")
                    }
                    request = made; review = checked; session = id; error = nil
                } catch { self.error = error.localizedDescription + " " + L10n.t("Nothing was signed.") }
            }
        }
    }
    private func approve() {
        guard let request, let review, let expected = review["txid"] as? String, !working else { return }
        working = true; error = nil
        Task { @MainActor in
            defer { working = false }
            do {
                guard connection.offline else { throw AppFailure("This phone isn't offline. Nothing was signed.") }
                let phrase = signPassphrase; signPassphrase = ""
                try await KeySeal.confirm(phrase)
                let context = try await wallet.requireAuthentication("Approve this cold wallet payment", fresh: true, keyPassphraseChecked: true)
                // Checked again after Face ID or the PIN, right before the key is used.
                guard connection.offline, !wallet.locked, request["owner"] as? String == wallet.address else { throw AppFailure("This phone isn't offline. Nothing was signed.") }
                var authorization = request; authorization["offline_delivery"] = true
                let authorized = try await WalletVault.shared.authorizeColdPayment(authorization, context: context)
                guard authorized["txid"] as? String == expected, let intent = authorized["intent_hex"] as? String,
                      let message = ColdWallet.signedMessage(session: session, txid: expected, intentHex: intent) else {
                    throw AppFailure("The signed payment didn't match the review. Don't use it.")
                }
                let frames = ColdQR.frames(json: message, session: session)
                guard !frames.isEmpty else { throw AppFailure("The signed payment is too large for a QR code. On your everyday phone, combine coins first, then try again.") }
                ColdWallet.remember(.init(txid: expected, to: review["to"] as? String ?? "", amount: review["amount_micronoid"] as? String ?? "", fee: review["fee_micronoid"] as? String ?? "", date: Date()))
                signed = ColdWallet.signedList(); answer = frames
            } catch { self.error = error.localizedDescription }
        }
    }
}

// MARK: - Everyday phone

private struct ColdWatchView: View {
    @AppStorage(ColdWallet.roleKey) private var role = ""
    @AppStorage(ColdWallet.watchKey) private var watched = ""
    @EnvironmentObject private var wallet: WalletState
    @EnvironmentObject private var node: DeviceNode
    @State private var scanning = ""            // "", "address" or "signed"
    @State private var assembler = ColdQR.Assembler()
    @State private var scanNote: String?
    @State private var recipient = ""
    @State private var amount = ""
    @State private var pickRecipient = false
    /// Moves everything (owner, 6 Dec: "make sure if it does go online and funds need moved it can actually be done"):
    /// the whole balance minus the fee, planned by this phone's node and checked by the cold phone like any payment.
    @State private var sendAll = false
    @State private var frames: [String] = []
    @State private var session = ""
    @State private var expected = ""
    @State private var planned: (to: String, amount: String, fee: String, through: UInt64?)?
    @State private var balance: (amount: String, height: UInt64)?
    @State private var working = false
    @State private var status: String?
    @State private var error: String?
    @State private var forgetting = false
    private var cold: String? { AddressValidator.valid(watched) ? watched : nil }
    private var canPrepare: Bool {
        guard !working, !wallet.locked, !wallet.offlineMode, AddressValidator.valid(recipient) else { return false }
        if sendAll { return true }
        let raw: UInt64 = Amounts.parse(amount).flatMap { UInt64($0) } ?? 0
        return raw > 0
    }
    var body: some View {
        List {
            if let cold {
                Section {
                    ColdBalanceCard(address: cold, amount: balance.map { ColdWallet.noid($0.amount) }, height: balance?.height)
                    Text(cold).font(.caption2.monospaced()).foregroundStyle(Theme.secondary).textSelection(.enabled)
                    Button { Task { await loadBalance() } } label: { Label("Check balance", systemImage: "arrow.clockwise") }.disabled(working)
                    DisclosureGroup("Receive to the cold wallet") { if let image = ReceiveView.qr(cold) { Image(uiImage: image).interpolation(.none).resizable().scaledToFit().padding(12).background(Color.white, in: RoundedRectangle(cornerRadius: 12)).frame(maxWidth: 260) } }
                }.themedRow()
                if frames.isEmpty {
                    Section("Send from the cold wallet") {
                        HStack {
                            TextField("Recipient address", text: $recipient).textInputAutocapitalization(.never).autocorrectionDisabled().font(.caption.monospaced())
                            Button { pickRecipient = true } label: { Image(systemName: "qrcode.viewfinder") }.buttonStyle(.borderless).accessibilityLabel("Scan address")
                        }
                        Toggle("Send everything", isOn: $sendAll)
                        if sendAll { Text("Moves the whole balance, minus the network fee. Use this to move savings to a new cold wallet.").font(Theme.caption).foregroundStyle(Theme.secondary) }
                        // Build 75: Send-style amount; "available" is the cold wallet's own checked balance.
                        else { AmountEntry(mode: .pay, amount: $amount, accessibility: "Amount to send from the cold wallet", balanceMicro: balance?.amount, otherWallet: true) }
                        Button { prepare(cold) } label: { Group { if working { ProgressView() } else { Label("Prepare payment", systemImage: "qrcode") } }.frame(maxWidth: .infinity) }
                            .buttonStyle(MintButtonStyle()).disabled(!canPrepare)
                        if wallet.offlineMode { Text("This phone is in Offline mode. Go online to prepare and send.").font(Theme.caption).foregroundStyle(.orange) }
                    }.themedRow()
                } else if let planned {
                    Section("1. Scan this with the cold phone") {
                        ColdQRLoop(frames: frames)
                        LabeledContent("To") { ColdWallet.addressText(planned.to).font(.caption.monospaced()).multilineTextAlignment(.trailing) }
                        LabeledContent("Amount", value: ColdWallet.noid(planned.amount))
                        LabeledContent("Network fee", value: ColdWallet.noid(planned.fee))
                        if let left = minutesLeft(planned.through) { Text(L10n.f("Finish within about %@ minutes, or prepare it again.", String(left))).font(Theme.caption).foregroundStyle(left < 10 ? .orange : Theme.secondary) }
                    }.themedRow()
                    Section("2. Then scan the cold phone's answer") {
                        Button { assembler.reset(); scanNote = nil; scanning = "signed" } label: { Label("Scan signed payment", systemImage: "qrcode.viewfinder").frame(maxWidth: .infinity) }
                            .buttonStyle(MintButtonStyle()).disabled(working)
                        Button("Cancel this payment", role: .cancel) { frames = []; self.planned = nil; expected = "" }.disabled(working)
                    }.themedRow()
                }
            } else {
                Section {
                    Text("Scan the address code shown on the cold phone (More, Cold wallet).").font(Theme.subheadline)
                    Button { assembler.reset(); scanNote = nil; scanning = "address" } label: { Label("Scan cold wallet address", systemImage: "qrcode.viewfinder").frame(maxWidth: .infinity) }
                        .buttonStyle(MintButtonStyle())
                }.themedRow()
            }
            if let status { Section { Label(L10n.t(status), systemImage: "checkmark.circle").font(Theme.subheadline).foregroundStyle(Theme.mint) }.themedRow() }
            if let error { Section { Text(L10n.t(error)).font(Theme.subheadline).foregroundStyle(.orange) }.themedRow() }
            Section {
                if cold != nil { Button("Stop watching this cold wallet") { forgetting = true }.foregroundStyle(.orange) }
                else { Button("Back") { role = "" } }
            } footer: { Text("This phone holds no key for the cold wallet. It can't spend from it; it prepares payments and sends what the cold phone signs.") }.themedRow()
        }.scrollContentBackground(.hidden).background(AmbientBackground())
            .task(id: watched) { await loadBalance() }
            .confirmationDialog("Stop watching this cold wallet?", isPresented: $forgetting, titleVisibility: .visible) {
                Button("Stop watching", role: .destructive) { watched = ""; role = ""; frames = []; planned = nil; balance = nil }
            } message: { Text("Nothing changes on the cold phone or on the chain.") }
            .sheet(isPresented: $pickRecipient) { AddressScanner { recipient = $0 } }
            .sheet(isPresented: Binding(get: { !scanning.isEmpty }, set: { if !$0 { scanning = "" } })) {
                NavigationStack {
                    ZStack(alignment: .bottom) {
                        ColdQRScanner { text in scanned(text) }.ignoresSafeArea()
                        ColdScanOverlay(note: scanNote ?? L10n.t("Point the camera at the code on the cold phone."), have: assembler.have, total: assembler.total, received: assembler.received)
                    }.navigationTitle("Scan").navigationBarTitleDisplayMode(.inline)
                        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { scanning = "" } } }
                }
            }
    }
    private func minutesLeft(_ through: UInt64?) -> Int? {
        guard let through, let height = node.verifiedHeight, through > height else { return through == nil ? nil : 0 }
        return Int((through - height) * 30 / 60)
    }
    private func loadBalance() async {
        guard let cold, node.enabled, !wallet.offlineMode, !wallet.locked, !PrivacyLevel.peerWallet,
              let artifacts = Bundle.main.url(forResource: "NodeParameters", withExtension: nil),
              let base = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true).appendingPathComponent("VerifiedNode", isDirectory: true) else { return }
        let request: [String: Any] = ["op": "wallet_balance_light", "artifacts": artifacts.path, "data_dir": base.path, "owner": cold]
        let result = await NodeWork.detached(priority: .utility) { try? DeviceNodeBridge.call(request) }.value
        guard let result, result["owner"] as? String == cold, result["proofs_verified"] as? Bool == true,
              let amount = result["amount_micronoid"] as? String, Amounts.format(amount) != nil,
              let height = (result["balance_height"] as? NSNumber)?.uint64Value, watched == cold else { return }
        balance = (amount, height)
    }
    private func prepare(_ cold: String) {
        let everything = sendAll
        let typed = everything ? nil : Amounts.parse(amount)
        guard !working, everything || typed.flatMap({ Amounts.format($0) }) != nil else { return }
        let to = recipient
        working = true; error = nil; status = nil
        Task { @MainActor in
            defer { working = false }
            do {
                guard to != cold else { throw AppFailure("That's the cold wallet's own address.") }
                var input: [String: Any] = ["op": "payment_plan", "owner": cold, "address": to, "use_cached": false]
                if everything { input["send_max"] = true } else if let typed, let formatted = Amounts.format(typed) { input["amount"] = formatted }
                let result = try await node.paymentOperation(input)
                guard result["owner"] as? String == cold, result["to"] as? String == to, (result["send_max"] as? Bool == true) == everything,
                      let plannedAmount = result["amount"] as? String, let requested = Amounts.parse(plannedAmount),
                      everything || requested == typed, (UInt64(requested) ?? 0) > 0,
                      let fee = result["fee"] as? String, let feeRaw = Amounts.parse(fee),
                      let unsigned = result["unsigned_intent"] as? String, let digest = result["review_id"] as? String,
                      let chain = result["chain_id"] as? String else { throw AppFailure("Payment plan differs from your request.") }
                let reviewRequest: [String: Any] = ["op": "payment_review", "unsigned_intent": unsigned, "review_id": digest, "owner": cold, "to": to,
                                                    "amount_micronoid": requested, "fee_micronoid": feeRaw, "maximum_fee_micronoid": ColdWallet.feeCap,
                                                    "chain_id": chain, "send_max": everything, "using_saved_state": false]
                let checked = try await NativeCore.shared.call(reviewRequest)
                guard let txid = checked["txid"] as? String, txid.count == 64 else { throw AppFailure("The payment couldn't be reviewed.") }
                let through = (result["valid_through_height"] as? NSNumber)?.uint64Value
                // Design rule: the round trip to the cold phone needs time, so a period with under 10 minutes left isn't started.
                if let left = minutesLeft(through), left < 10 {
                    throw AppFailure("This payment period ends in under 10 minutes, too soon to sign on the cold phone. Try again after it ends.")
                }
                let id = ColdQR.newSession()
                guard let message = ColdWallet.requestMessage(session: id, owner: cold, to: to, amountRaw: requested, feeRaw: feeRaw, unsignedHex: unsigned,
                                                              reviewID: digest, chain: chain, sendMax: everything, validThrough: through) else { throw AppFailure("The payment couldn't be prepared.") }
                let made = ColdQR.frames(json: message, session: id)
                guard !made.isEmpty else { throw AppFailure("This payment is too large for a QR code. Try a smaller amount first.") }
                session = id; expected = txid; planned = (to, requested, feeRaw, through); frames = made
            } catch { self.error = error.localizedDescription }
        }
    }
    private func scanned(_ text: String) {
        guard !scanning.isEmpty else { return }
        switch assembler.add(text) {
        case .ignored: break
        case .progress: scanNote = L10n.f("%@ of %@ parts", String(assembler.have), String(assembler.total))
        case .failed(let reason): scanNote = L10n.t(reason); ColdScanOverlay.failed()
        case .done(let body):
            let kind = scanning; scanning = ""; ColdScanOverlay.done()
            if ColdQR.newer(body) { error = ColdQR.newerNote; return }
            if kind == "address" {
                guard let message = ColdQR.message(body, kind: "address"), let address = message["address"] as? String, AddressValidator.valid(address) else {
                    error = "That isn't a cold wallet address code."; return
                }
                guard !wallet.accounts.contains(where: { $0.address == address }) else { error = "That's a wallet on this phone, not a cold wallet."; return }
                UserDefaults.standard.set(ColdQR.agreed(message["speaks"] as? [Int]), forKey: ColdWallet.speaksKey)
                watched = address; error = nil; status = "Cold wallet added. This phone only watches it."
            } else { send(body) }
        }
    }
    /// The answer must be the exact payment this phone planned: same session, same transaction, signed by the cold wallet.
    private func send(_ body: Data) {
        guard let cold, let message = ColdQR.message(body, kind: "signed"), message["session"] as? String == session,
              message["txid"] as? String == expected, let encoded = message["intent"] as? String, let bytes = Data(base64Encoded: encoded),
              !bytes.isEmpty, bytes.count <= 400_000 else { error = "That isn't the signed answer for this payment. Nothing was sent."; return }
        let intent = ColdQR.hex(bytes), id = expected
        working = true; error = nil
        Task { @MainActor in
            defer { working = false }
            do {
                let inspected = try await NativeCore.shared.call(["op": "payment_inspect", "intent_hex": intent])
                guard inspected["txid"] as? String == id, inspected["owner"] as? String == cold, inspected["authorized"] as? Bool == true else {
                    throw AppFailure("The signed payment doesn't match what this phone prepared. Nothing was sent.")
                }
                let sent = try await node.paymentOperation(["op": "broadcast_send", "intent_hex": intent, "txid": id])
                guard sent["txid"] as? String == id else { throw AppFailure("The network answered for a different payment. Check the explorer before trying again.") }
                frames = []; planned = nil; expected = ""; recipient = ""; amount = ""; sendAll = false
                status = "Sent to the network. It confirms in a few minutes; check the balance here."
            } catch { self.error = error.localizedDescription }
        }
    }
}
