import SwiftUI
import CryptoKit
import AVFoundation
import UniformTypeIdentifiers
import LocalAuthentication

// MARK: Hub

/// Settings › Move to another device, and "Move from my other device" on the welcome screen.
struct MoveHubView: View {
    @EnvironmentObject private var wallet: WalletState
    var newDevice = false
    var body: some View {
        List {
            Section {
                Text("Keep the same wallets, contacts, chats, picture and settings on your phone, desktop and browser. Use it once to move to a new device, or any time to keep two or more devices the same. Each run adds what the other device has that this one doesn't; nothing is ever replaced or deleted. Nothing syncs on its own: run it again whenever you want the devices to match. It goes straight from one device to the other: on the same Wi-Fi, by QR codes on screen, or in an encrypted file you keep. No server is involved.")
                    .font(Theme.subheadline).foregroundStyle(Theme.secondary)
            }.themedRow()
            Section {
                NavigationLink { MoveReceiveView() } label: {
                    SettingsLabel(title: "Get wallets from my other device", subtitle: "Use this on the device that should get them", icon: "arrow.down.to.line", tint: SettingsTint.color("wallet"))
                }
                if !newDevice {
                    NavigationLink { MoveSendView() } label: {
                        SettingsLabel(title: "Send my wallets", subtitle: "Use this on the device that has your wallets", icon: "arrow.up.forward.app", tint: SettingsTint.color("wallet"))
                    }.disabled(wallet.locked)
                }
            } header: { Text("Device to device") }.themedRow()
            Section {
                if !newDevice {
                    NavigationLink { BackupExportView() } label: {
                        SettingsLabel(title: "Save an encrypted backup file", subtitle: "For a lost phone, or a device without a camera", icon: "lock.doc", tint: SettingsTint.color("wallet"))
                    }.disabled(wallet.locked)
                }
                NavigationLink { BackupImportView() } label: {
                    SettingsLabel(title: "Restore from a backup file", subtitle: "Opens a .p1wbackup file with its passphrase", icon: "doc.badge.arrow.up", tint: SettingsTint.color("wallet"))
                }
            } header: { Text("Encrypted file") }.themedRow()
            Section {
                Label("Your recovery key is still the only way back if every device is lost. Keep it written down.", systemImage: "key.horizontal")
                Label("Wallet Link site connections and paired mining computers aren't copied. Link them again on the other device.", systemImage: "link")
            }.font(Theme.caption).foregroundStyle(Theme.secondary).themedRow()
        }
        .scrollContentBackground(.hidden).background(AmbientBackground())
        .navigationTitle("Move or sync devices")
    }
}

// MARK: Shared pieces

struct MoveCodeCard: View {
    let code: String
    let prompt: String
    var body: some View {
        VStack(spacing: 10) {
            Text(L10n.t(prompt)).font(Theme.subheadline).foregroundStyle(Theme.secondary).multilineTextAlignment(.center)
            Text(DeviceMove.spaced(code)).font(.system(size: 46, weight: .bold, design: .monospaced)).foregroundStyle(Theme.mint)
                .accessibilityLabel(code.map(String.init).joined(separator: " "))
        }.frame(maxWidth: .infinity).padding(20).background(Theme.panel, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}

/// A 6-digit entry box: digits only, at most six.
struct MoveCodeField: View {
    @Binding var text: String
    let placeholder: String
    var body: some View {
        TextField(L10n.t(placeholder), text: $text).keyboardType(.numberPad).textContentType(.oneTimeCode)
            .font(.system(size: 28, weight: .semibold, design: .monospaced)).multilineTextAlignment(.center)
            .padding(12).background(Theme.panel, in: RoundedRectangle(cornerRadius: 12))
            .onChange(of: text) { _, new in let digits = String(new.filter { $0.isASCII && $0.isNumber }.prefix(6)); if digits != new { text = digits } }
    }
}

struct MoveQR: View {
    let text: String
    var body: some View {
        if let image = ColdQRLoop.picture(text) {
            Image(uiImage: image).interpolation(.none).resizable().scaledToFit().frame(maxWidth: 300).padding(14)
                .background(Color.white, in: RoundedRectangle(cornerRadius: 16)).accessibilityLabel("Move code")
        }
    }
}

struct MoveSummaryList: View {
    let summary: DeviceMoveBundle.Summary
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if summary.wallets > 0 { Label(L10n.f("%@ wallets with their keys", String(summary.wallets)), systemImage: "wallet.pass") }
            if let watch = summary.watchOnly { Label(L10n.f("Watch-only address %@", String(watch.prefix(10)) + "…"), systemImage: "eye") }
            if summary.contacts > 0 { Label(L10n.f("%@ contacts", String(summary.contacts)), systemImage: "person.2") }
            if summary.messages > 0 { Label(L10n.f("%@ messages in %@ conversations", String(summary.messages), String(summary.conversations)), systemImage: "bubble.left.and.bubble.right") }
            if summary.addresses > 0 { Label(L10n.f("%@ saved addresses", String(summary.addresses)), systemImage: "book.closed") }
            if summary.settings > 0 { Label(L10n.f("%@ settings", String(summary.settings)), systemImage: "gearshape") }
            if summary.keyPassphrase { Label("Your old device used a key passphrase. You'll set it on this device too.", systemImage: "lock.shield").foregroundStyle(.orange) }
            ForEach(summary.notes, id: \.self) { Label($0, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
        }.font(Theme.subheadline)
    }
}

/// Shows what arrived and saves it. Used after a device move and after opening a backup file.
struct MoveImportStep: View {
    @EnvironmentObject private var wallet: WalletState
    let bundle: [String: Any]
    /// Called as soon as everything is saved (the old device is told then).
    var saved: () -> Void = {}
    /// Called when the person leaves this step.
    let finished: (Bool) -> Void
    @State private var opened: WalletSummary?
    @State private var working = false
    @State private var error: String?
    @State private var result: DeviceMoveBundle.Summary?
    @State private var phrase = ""
    @State private var again = ""
    @State private var phraseSet = false
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            if let result {
                Label("Saved on this device.", systemImage: "checkmark.circle.fill").font(Theme.headline).foregroundStyle(StatusColor.good)
                MoveSummaryList(summary: result)
                if result.keyPassphrase && !phraseSet && !KeySeal.enabled {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Set your key passphrase").font(Theme.headline)
                        Text("Your old device sealed its key with a passphrase. Set one here too, so this device is just as protected. It isn't sent anywhere.").font(Theme.caption).foregroundStyle(Theme.secondary)
                        SecureField("Key passphrase (8 or more characters)", text: $phrase).textContentType(.newPassword)
                        SecureField("Type it again", text: $again).textContentType(.newPassword)
                        Button { setPassphrase() } label: { Text("Turn on key passphrase").frame(maxWidth: .infinity) }
                            .buttonStyle(MintButtonStyle()).disabled(working || phrase.count < KeySeal.minimumLength || phrase != again)
                    }
                }
                Button("Done") { if let opened { wallet.apply(opened) }; finished(true) }.buttonStyle(MintButtonStyle())
            } else {
                Text("Ready to save").font(Theme.headline)
                MoveSummaryList(summary: DeviceMoveBundle.preview(bundle))
                if wallet.localWallet != nil, bundle["wallets"] != nil {
                    Text("This device already has wallets. Only wallets, contacts, messages and addresses it doesn't have yet are added. Nothing here is replaced.")
                        .font(Theme.caption).foregroundStyle(Theme.secondary)
                }
                Button { save() } label: { HStack { if working { ProgressView() }; Text("Save on this device") }.frame(maxWidth: .infinity) }
                    .buttonStyle(MintButtonStyle()).disabled(working)
                Button("Cancel", role: .cancel) { finished(false) }.frame(maxWidth: .infinity).disabled(working)
            }
            if let error { Text(L10n.t(error)).font(Theme.footnote).foregroundStyle(StatusColor.bad) }
        }
    }
    private func save() {
        working = true; error = nil
        Task {
            do {
                let context = try await wallet.requireAuthentication("Save what you moved on this device", fresh: true, keyPassphraseChecked: true)
                let (summary, wallets) = try await DeviceMoveBundle.apply(bundle, wallet: wallet, context: context)
                opened = wallets; result = summary; saved()
            } catch { self.error = error.localizedDescription }
            working = false
        }
    }
    private func setPassphrase() {
        guard phrase == again, phrase.count >= KeySeal.minimumLength else { return }
        working = true; error = nil
        Task {
            do {
                let context = try await wallet.requireAuthentication("Turn on the key passphrase", fresh: true, keyPassphraseChecked: true)
                try await WalletVault.shared.setKeyPassphrase(phrase, context: context)
                phrase = ""; again = ""; phraseSet = true
            } catch { self.error = error.localizedDescription }
            working = false
        }
    }
}

// MARK: New device

@MainActor final class MoveReceiver: ObservableObject {
    enum Phase: Equatable { case starting, waiting, code, receiving, scanningFrames, ready, done, failed(String) }
    @Published var phase: Phase = .starting
    @Published var offerText = ""
    @Published var code = ""
    @Published var senderCode = ""
    @Published var received = 0
    @Published var have = 0
    @Published var total = 0
    @Published var connected = false
    var bundle: [String: Any] = [:]
    private var key = P256.KeyAgreement.PrivateKey()
    private var sid = Data()
    private var keys: DeviceMove.Keys?
    private var listener: DeviceMoveLink.Listener?
    private var channel: DeviceMoveLink.Channel?
    private var assembler: DeviceMove.Assembler?
    private var task: Task<Void, Never>?
    private var started = Date()

    func start() async {
        stop()
        key = P256.KeyAgreement.PrivateKey(); sid = DeviceMove.random(16); keys = nil; code = ""; senderCode = ""; received = 0; bundle = [:]
        started = Date(); phase = .starting; connected = false
        let canScan = AVCaptureDevice.default(for: .video) != nil
        var endpoints: [String] = []
        let addresses = DeviceMoveLink.localAddresses()
        if !addresses.isEmpty, let made = try? DeviceMoveLink.Listener() {
            do {
                try await made.start()
                if made.port >= 1024 { listener = made; endpoints = addresses.map { "\($0):\(made.port)" } } else { made.stop() }
            } catch { made.stop() }
        }
        guard canScan || !endpoints.isEmpty,
              let text = DeviceMove.offerText(.init(sid: sid, publicKey: key.publicKey.x963Representation, canScan: canScan, platform: .ios, endpoints: endpoints)) else {
            phase = .failed("Connect both devices to the same Wi-Fi, or use a device with a camera. You can also move with an encrypted backup file."); return
        }
        offerText = text; phase = .waiting
        if let listener {
            task = Task { [weak self] in
                do {
                    let channel = try await listener.next()
                    let line = try await channel.line(max: DeviceMoveLink.maxHello)
                    await self?.hello(line, channel: channel)
                } catch { if Task.isCancelled == false { await self?.listenFailed() } }
            }
        }
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(DeviceMove.offerLifetime * 1_000_000_000))
            guard let self, self.phase == .waiting, Date().timeIntervalSince(self.started) >= DeviceMove.offerLifetime - 1 else { return }
            self.stop(); self.phase = .failed("This code expired. Start again for a new one.")
        }
    }
    private func listenFailed() { if phase == .waiting { listener = nil } }
    /// A hello over the network or from a scanned QR. Anything that doesn't match this session is ignored.
    func hello(_ text: String, channel: DeviceMoveLink.Channel? = nil) {
        guard phase == .waiting, keys == nil, let theirs = DeviceMove.parseHello(text, sid: sid), let shared = try? DeviceMove.shared(key, theirs: theirs) else {
            channel?.close(); return
        }
        keys = DeviceMove.keys(shared: shared, sid: sid, receiverKey: key.publicKey.x963Representation, senderKey: theirs)
        code = keys?.code ?? ""; senderCode = keys?.senderCode ?? ""
        self.channel = channel; connected = channel != nil
        if channel == nil { listener?.stop(); listener = nil; task?.cancel() }
        phase = .code
    }
    /// A desktop's own QR (`P1WMV1:S`): join its session, connect to it and answer with this device's hello. From here on
    /// it is the ordinary receive path: R shown here and typed there, then S shown there and typed here.
    func senderOffer(_ text: String) {
        guard phase == .waiting, keys == nil, channel == nil, let offer = DeviceMove.parseSenderOffer(text) else { return }
        task?.cancel(); task = nil; listener?.stop(); listener = nil
        sid = offer.sid; phase = .starting
        task = Task { [weak self] in
            do {
                let channel = try await DeviceMoveLink.connect(.init(sid: offer.sid, publicKey: offer.publicKey, canScan: false, platform: .desktop, endpoints: offer.endpoints))
                guard let self, !Task.isCancelled else { channel.close(); return }
                try await channel.send(Data((DeviceMove.helloText(sid: offer.sid, publicKey: self.key.publicKey.x963Representation) + "\n").utf8))
                self.joined(offer, channel: channel)
            } catch { if !Task.isCancelled { self?.fail("The other device couldn't be reached on this Wi-Fi. Make sure both are on the same network, then start again.") } }
        }
    }
    private func joined(_ offer: DeviceMove.SenderOffer, channel: DeviceMoveLink.Channel) {
        guard phase == .starting, keys == nil, let shared = try? DeviceMove.shared(key, theirs: offer.publicKey) else { channel.close(); return }
        keys = DeviceMove.keys(shared: shared, sid: offer.sid, receiverKey: key.publicKey.x963Representation, senderKey: offer.publicKey)
        code = keys?.code ?? ""; senderCode = keys?.senderCode ?? ""
        self.channel = channel; connected = true; phase = .code
    }
    /// Only after the person typed the code the old device shows: proves the old device is the one in this session.
    func confirm(typed: String) {
        guard phase == .code, let keys, DeviceMove.typed(typed, matches: keys.senderCode) else { return }
        if let channel {
            phase = .receiving
            task = Task { [weak self] in
                do {
                    try await channel.send(try DeviceMove.record(Data("ready".utf8), key: keys.receiverToSender, counter: 0, final: true))
                    var opener = DeviceMove.Opener(key: keys.senderToReceiver)
                    while true {
                        guard let chunk = try await channel.receive() else { throw AppFailure("The other device disconnected before it finished.") }
                        await MainActor.run { self?.received += chunk.count }
                        if let stream = try opener.add(chunk) { await self?.opened(stream); return }
                    }
                } catch { await self?.fail(error.localizedDescription) }
            }
        } else {
            assembler = DeviceMove.Assembler(sid: sid); have = 0; total = 0
            phase = .scanningFrames
        }
    }
    func frame(_ text: String) {
        guard phase == .scanningFrames, var assembler else { return }
        let step = assembler.add(text)
        self.assembler = assembler; have = assembler.have; total = assembler.total
        switch step {
        case .done(let stream): ColdScanOverlay.done(); opened(stream)
        case .failed(let message): ColdScanOverlay.failed(); fail(message)
        default: break
        }
    }
    private func opened(_ stream: Data) {
        guard let keys else { return }
        do {
            let compressed = channel == nil ? try DeviceMove.open(stream, key: keys.senderToReceiver) : stream
            bundle = try DeviceMoveBundle.parse(try DeviceMove.decompress(compressed))
            phase = .ready
        } catch { fail(error.localizedDescription) }
    }
    /// Everything is saved: tell the old device, then close the connection.
    func saved() {
        guard let keys, let channel else { return }
        self.channel = nil
        Task { try? await channel.send(try DeviceMove.record(Data("done".utf8), key: keys.receiverToSender, counter: 1, final: true)); channel.close() }
    }
    func finished(_ saved: Bool) {
        channel?.close()
        channel = nil; bundle = [:]; keys = nil
        phase = saved ? .done : .failed("Nothing was saved.")
    }
    private func fail(_ message: String) { stop(); phase = .failed(message) }
    func stop() {
        task?.cancel(); task = nil
        listener?.stop(); listener = nil
        channel?.close(); channel = nil
        keys = nil; assembler = nil
    }
}

struct MoveReceiveView: View {
    @EnvironmentObject private var wallet: WalletState
    @Environment(\.dismiss) private var dismiss
    @StateObject private var move = MoveReceiver()
    @State private var scanningHello = false
    @State private var typed = ""
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                switch move.phase {
                case .starting:
                    ProgressView("Getting ready…").frame(maxWidth: .infinity)
                case .waiting:
                    Text("On your other device, open Settings › Move or sync devices › Send my wallets, and scan this code.").font(Theme.subheadline)
                    MoveQR(text: move.offerText).frame(maxWidth: .infinity)
                    Label("Same Wi-Fi is fastest. Without it, the other device shows a code for this one to scan.", systemImage: "wifi").font(Theme.caption).foregroundStyle(Theme.secondary)
                    Label("From a computer: choose Send my wallets there and scan the code it shows.", systemImage: "desktopcomputer").font(Theme.caption).foregroundStyle(Theme.secondary)
                    Label("This code works once and expires in 10 minutes. It holds no keys or personal data.", systemImage: "clock").font(Theme.caption).foregroundStyle(Theme.secondary)
                    if AVCaptureDevice.default(for: .video) != nil {
                        Button("Scan the code on my other device") { scanningHello = true }.frame(maxWidth: .infinity)
                    }
                case .code:
                    MoveCodeCard(code: move.code, prompt: "Step 1: type this code on your other device.")
                    Text("Step 2: your other device then shows its own code. Type it here.").font(Theme.subheadline)
                    MoveCodeField(text: $typed, placeholder: "Code from your other device")
                    if typed.count == 6 && !DeviceMove.typed(typed, matches: move.senderCode) {
                        Text("That code doesn't match. If you typed it correctly, someone else may be trying to connect: tap Start over.").font(Theme.caption).foregroundStyle(StatusColor.bad)
                    }
                    Button("Continue") { ForegroundScene.closeKeyboard(); move.confirm(typed: typed) }.buttonStyle(MintButtonStyle()).disabled(!DeviceMove.typed(typed, matches: move.senderCode))
                    Button("Start over", role: .destructive) { typed = ""; move.stop(); Task { await move.start() } }.frame(maxWidth: .infinity)
                case .receiving:
                    ProgressView(L10n.f("Receiving… %@", ByteCountFormatter.string(fromByteCount: Int64(move.received), countStyle: .file))).frame(maxWidth: .infinity)
                    Text("Keep both devices open and on the same Wi-Fi.").font(Theme.caption).foregroundStyle(Theme.secondary)
                case .scanningFrames:
                    ZStack {
                        ColdQRScanner { move.frame($0) }.frame(height: 420).clipShape(RoundedRectangle(cornerRadius: 18))
                        ColdScanOverlay(note: L10n.t("Point this camera at the moving code on your other device."), have: move.have, total: move.total)
                    }
                case .ready:
                    MoveImportStep(bundle: move.bundle, saved: { move.saved() }) { saved in move.finished(saved) }
                case .done:
                    Label("Your wallets are on this device now.", systemImage: "checkmark.circle.fill").font(Theme.headline).foregroundStyle(StatusColor.good)
                    Button("Done") { dismiss() }.buttonStyle(MintButtonStyle())
                case .failed(let message):
                    Label(L10n.t(message), systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    Button("Start again") { Task { await move.start() } }.buttonStyle(MintButtonStyle())
                }
            }.padding(24)
        }
        .background(AmbientBackground()).navigationTitle("Get wallets from my other device").navigationBarTitleDisplayMode(.inline)
        .task { if move.phase == .starting { await move.start() } }
        .onDisappear { move.stop() }
        .sheet(isPresented: $scanningHello) {
            NavigationStack {
                ColdQRScanner { text in
                    if text.hasPrefix("P1WMV1:H:") { move.hello(text); scanningHello = false }
                    else if text.hasPrefix("P1WMV1:S:") { move.senderOffer(text); scanningHello = false }
                }
                .ignoresSafeArea()
                .navigationTitle("Scan the other device's code").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { scanningHello = false } } }
            }
        }
    }
}

// MARK: Old device

@MainActor final class MoveSender: ObservableObject {
    enum Phase: Equatable { case scanning, connecting, code, preparing, sending, showingFrames, waitingForDone, done, failed(String) }
    @Published var phase: Phase = .scanning
    @Published var code = ""
    @Published var senderCode = ""
    @Published var helloText = ""
    @Published var frames: [String] = []
    @Published var sent = 0
    @Published var size = 0
    private(set) var offer: DeviceMove.Offer?
    private var key = P256.KeyAgreement.PrivateKey()
    private var keys: DeviceMove.Keys?
    private var channel: DeviceMoveLink.Channel?
    private var task: Task<Void, Never>?
    var viaNetwork: Bool { channel != nil }

    func scanned(_ text: String) {
        guard phase == .scanning, let offer = DeviceMove.parseOffer(text) else { return }
        self.offer = offer
        key = P256.KeyAgreement.PrivateKey()
        guard let shared = try? DeviceMove.shared(key, theirs: offer.publicKey) else { phase = .failed("That code couldn't be read. Start again on the new device."); return }
        keys = DeviceMove.keys(shared: shared, sid: offer.sid, receiverKey: offer.publicKey, senderKey: key.publicKey.x963Representation)
        code = keys?.code ?? ""; senderCode = keys?.senderCode ?? ""
        helloText = DeviceMove.helloText(sid: offer.sid, publicKey: key.publicKey.x963Representation)
        phase = .connecting
        task = Task { [weak self] in
            guard let self else { return }
            if offer.canConnect, let channel = try? await DeviceMoveLink.connect(offer) {
                do { try await channel.send(Data((self.helloText + "\n").utf8)); self.channel = channel }
                catch { channel.close() }
            }
            if self.channel == nil && !offer.canScan {
                self.phase = .failed("The new device couldn't be reached on this Wi-Fi, and it has no camera to scan a code. Put both on the same Wi-Fi, or use an encrypted backup file.")
                return
            }
            self.phase = .code
        }
    }
    /// Only after the person typed the code the new device shows: nothing leaves this device before that.
    func confirm(wallet: WalletState, includeChats: Bool, typed: String) {
        guard phase == .code, let keys, let offer, DeviceMove.typed(typed, matches: keys.code) else { return }
        phase = .preparing
        task = Task { [weak self] in
            guard let self else { return }
            do {
                let context = try await wallet.requireAuthentication("Copy your wallets to another device", fresh: true, keyPassphraseChecked: true)
                if KeySeal.enabled {
                    let phrase = try await PassphraseChoice.request(reason: "Copy your wallets to another device")
                    try await KeySeal.confirm(phrase)
                }
                let bundle = try await DeviceMoveBundle.build(context: context, native: offer.platform == .ios, includeChats: includeChats)
                let stream = try DeviceMove.seal(try DeviceMove.compress(bundle), key: keys.senderToReceiver)
                self.size = stream.count
                if let channel = self.channel {
                    self.phase = .sending
                    guard try await channel.control(key: keys.receiverToSender, counter: 0) == "ready" else { throw AppFailure("The new device didn't confirm the code.") }
                    var offset = 0
                    while offset < stream.count {
                        let end = min(stream.count, offset + 65_536)
                        try await channel.send(stream.subdata(in: offset..<end))
                        offset = end; self.sent = offset
                    }
                    self.phase = .waitingForDone
                    guard try await channel.control(key: keys.receiverToSender, counter: 1) == "done" else { throw AppFailure("The new device didn't confirm it saved everything.") }
                    channel.close(); self.channel = nil
                    self.phase = .done
                } else {
                    guard stream.count <= DeviceMove.qrLimit else {
                        throw AppFailure("That's too much to show as QR codes. Put both devices on the same Wi-Fi, turn off chat history, or use an encrypted backup file.")
                    }
                    self.frames = DeviceMove.frames(stream, sid: offer.sid)
                    self.phase = .showingFrames
                }
            } catch {
                self.channel?.close(); self.channel = nil
                self.phase = .failed(error.localizedDescription)
            }
        }
    }
    func framesDone() { if phase == .showingFrames { frames = []; phase = .done } }
    func stop() { task?.cancel(); task = nil; channel?.close(); channel = nil; keys = nil; frames = [] }
}

struct MoveSendView: View {
    @EnvironmentObject private var wallet: WalletState
    @Environment(\.dismiss) private var dismiss
    @StateObject private var move = MoveSender()
    @State private var includeChats = true
    @State private var typedCode = ""
    @State private var erase = false
    @State private var erasing = false
    @State private var error: String?
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                switch move.phase {
                case .scanning:
                    Text("On the other device, open Get wallets from my other device, then scan the code it shows.").font(Theme.subheadline)
                    ColdQRScanner { move.scanned($0) }.frame(height: 380).clipShape(RoundedRectangle(cornerRadius: 18))
                case .connecting:
                    ProgressView("Looking for the new device…").frame(maxWidth: .infinity)
                case .code:
                    if !move.viaNetwork {
                        Text("Not on the same Wi-Fi: on the new device, tap Scan the code on my other device and scan this first.").font(Theme.caption).foregroundStyle(Theme.secondary)
                        MoveQR(text: move.helloText).frame(maxWidth: .infinity)
                    }
                    Text("Step 1: type the 6-digit code shown on your other device.").font(Theme.subheadline)
                    MoveCodeField(text: $typedCode, placeholder: "Code on the new device")
                    if typedCode.count == 6 && !DeviceMove.typed(typedCode, matches: move.code) {
                        Text("That code doesn't match. If you typed it correctly, someone else may be trying to connect: tap Stop.").font(Theme.caption).foregroundStyle(StatusColor.bad)
                    }
                    Toggle("Include chat history", isOn: $includeChats).tint(Theme.mint)
                    Text("Your keys are copied too. Only continue if the other device is yours and in front of you.").font(Theme.caption).foregroundStyle(.orange)
                    Button("Continue") { ForegroundScene.closeKeyboard(); move.confirm(wallet: wallet, includeChats: includeChats, typed: typedCode) }.buttonStyle(MintButtonStyle())
                        .disabled(!DeviceMove.typed(typedCode, matches: move.code))
                    Button("Stop", role: .destructive) { move.stop(); dismiss() }.frame(maxWidth: .infinity)
                case .preparing:
                    ProgressView("Preparing…").frame(maxWidth: .infinity)
                    MoveCodeCard(code: move.senderCode, prompt: "Step 2: type this code on your new device.")
                case .sending, .waitingForDone:
                    if move.phase == .sending && move.sent == 0 { MoveCodeCard(code: move.senderCode, prompt: "Step 2: type this code on your new device.") }
                    ProgressView(value: Double(move.sent), total: Double(max(1, move.size))) {
                        Text(move.phase == .sending ? "Sending…" : "Waiting for the new device to save everything…")
                    }
                case .showingFrames:
                    MoveCodeCard(code: move.senderCode, prompt: "Step 2: type this code on your new device, then let it scan below.")
                    Text("Point the new device's camera at this moving code until it says it has everything.").font(Theme.subheadline)
                    ColdQRLoop(frames: move.frames).frame(maxWidth: .infinity)
                    Button("The other device has everything") { move.framesDone() }.buttonStyle(MintButtonStyle())
                case .done:
                    Label("Your wallets are now on both devices.", systemImage: "checkmark.circle.fill").font(Theme.headline).foregroundStyle(StatusColor.good)
                    Text("Keep it here too, or erase this device now. If you keep both, chat messages arrive on whichever device checks first.").font(Theme.caption).foregroundStyle(Theme.secondary)
                    Button("Keep them on this device") { dismiss() }.buttonStyle(MintButtonStyle())
                    Button("Erase this device", role: .destructive) { erase = true }.frame(maxWidth: .infinity).disabled(erasing)
                case .failed(let message):
                    Label(L10n.t(message), systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    Button("Close") { dismiss() }.buttonStyle(MintButtonStyle())
                }
                if let error { Text(L10n.t(error)).font(Theme.footnote).foregroundStyle(StatusColor.bad) }
            }.padding(24)
        }
        .background(AmbientBackground()).navigationTitle("Send my wallets").navigationBarTitleDisplayMode(.inline)
        .onDisappear { move.stop() }
        .onChange(of: wallet.locked) { _, locked in if locked { move.stop(); dismiss() } }
        .confirmationDialog("Erase everything from this device?", isPresented: $erase, titleVisibility: .visible) {
            Button("Erase this device", role: .destructive) { eraseNow() }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Only do this after you've checked the new device opens your wallet and shows your balance. Your recovery key still restores everything.") }
    }
    private func eraseNow() {
        erasing = true
        Task {
            do { _ = try await DeleteData.eraseEverything(wallet: wallet, hidePosts: false) }
            catch { self.error = error.localizedDescription }
            erasing = false
        }
    }
}

// MARK: Encrypted backup file

struct BackupExportView: View {
    @EnvironmentObject private var wallet: WalletState
    @State private var phrase = ""
    @State private var again = ""
    @State private var includeChats = true
    @State private var working = false
    @State private var error: String?
    @State private var file: URL?
    private var strongEnough: Bool { phrase.count >= DeviceMove.backupMinimum && phrase == again }
    var body: some View {
        Form {
            Section {
                Text("Makes one file with your wallets, contacts, chats, profile picture and settings, locked with a passphrase you choose. Keep it somewhere safe, like a USB drive. Anyone with the file and the passphrase can open your wallet.")
                    .font(Theme.caption).foregroundStyle(Theme.secondary)
            }.themedRow()
            Section {
                SecureField("Backup passphrase (12 or more characters)", text: $phrase).textContentType(.newPassword)
                SecureField("Type it again", text: $again).textContentType(.newPassword)
                Toggle("Include chat history", isOn: $includeChats).tint(Theme.mint)
            } footer: { Text("The passphrase isn't stored anywhere. If you forget it, the file can't be opened.") }.themedRow()
            Section {
                Button { make() } label: { HStack { if working { ProgressView() }; Text("Make backup file") } }.disabled(!strongEnough || working)
                if let file { ShareLink(item: file) { Label("Save or send the file", systemImage: "square.and.arrow.up") } }
            }.themedRow()
            if let error { Section { Text(L10n.t(error)).foregroundStyle(StatusColor.bad) }.themedRow() }
        }
        .scrollContentBackground(.hidden).background(AmbientBackground()).navigationTitle("Encrypted backup")
        .onDisappear { phrase = ""; again = ""; if let file { try? FileManager.default.removeItem(at: file) } }
    }
    private func make() {
        guard strongEnough else { return }
        working = true; error = nil; file = nil
        Task {
            do {
                let context = try await wallet.requireAuthentication("Make an encrypted backup", fresh: true, keyPassphraseChecked: true)
                if KeySeal.enabled { try await KeySeal.confirm(try await PassphraseChoice.request(reason: "Make an encrypted backup")) }
                let bundle = try await DeviceMoveBundle.build(context: context, native: true, includeChats: includeChats)
                let sealed = try await DeviceMove.sealFile(bundle: bundle, passphrase: phrase)
                let day = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withFullDate])
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Backup", isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let url = folder.appendingPathComponent("Parano1d-Backup-\(day).p1wbackup")
                try sealed.write(to: url, options: [.atomic, .completeFileProtection])
                phrase = ""; again = ""; file = url
            } catch { self.error = error.localizedDescription }
            working = false
        }
    }
}

struct BackupImportView: View {
    @State private var choosing = false
    @State private var data: Data?
    @State private var phrase = ""
    @State private var working = false
    @State private var error: String?
    @State private var bundle: [String: Any]?
    @State private var done = false
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if done {
                    Label("Restored on this device.", systemImage: "checkmark.circle.fill").font(Theme.headline).foregroundStyle(StatusColor.good)
                    Button("Done") { dismiss() }.buttonStyle(MintButtonStyle())
                } else if let bundle {
                    MoveImportStep(bundle: bundle) { saved in if saved { done = true } else { self.bundle = nil; data = nil } }
                } else if data != nil {
                    Text("Enter the passphrase you chose for this file.").font(Theme.subheadline)
                    SecureField("Backup passphrase", text: $phrase).textContentType(.password).padding(12).background(Theme.panel, in: RoundedRectangle(cornerRadius: 12))
                    Button { open() } label: { HStack { if working { ProgressView() }; Text("Open backup") }.frame(maxWidth: .infinity) }
                        .buttonStyle(MintButtonStyle()).disabled(phrase.isEmpty || working)
                    Text("Opening takes a few seconds on purpose: it makes guessing the passphrase slow.").font(Theme.caption).foregroundStyle(Theme.secondary)
                } else {
                    Text("Choose a .p1wbackup file from Files, iCloud Drive or a USB drive.").font(Theme.subheadline)
                    Button("Choose backup file") { choosing = true }.buttonStyle(MintButtonStyle())
                }
                if let error { Text(L10n.t(error)).font(Theme.footnote).foregroundStyle(StatusColor.bad) }
            }.padding(24)
        }
        .background(AmbientBackground()).navigationTitle("Restore from a backup file").navigationBarTitleDisplayMode(.inline)
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.data]) { result in
            error = nil
            guard case .success(let url) = result else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= DeviceMove.maxStream + 4096,
                  let bytes = try? Data(contentsOf: url), DeviceMove.parseFileHeader(bytes) != nil else {
                error = "This isn't a Parano1d backup file."; return
            }
            data = bytes
        }
        .onDisappear { phrase = "" }
    }
    private func open() {
        guard let data else { return }
        working = true; error = nil
        Task {
            do { bundle = try DeviceMoveBundle.parse(try await DeviceMove.openFile(data, passphrase: phrase)); phrase = "" }
            catch { self.error = error.localizedDescription }
            working = false
        }
    }
}
