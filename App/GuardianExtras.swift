import SwiftUI
import LocalAuthentication
import UserNotifications
#if canImport(ActivityKit) && !targetEnvironment(macCatalyst)
import ActivityKit
#endif

/// Guardian extras (build 163): the tripwire, "Claw back all", the practice run, the vault check and the Lock Screen countdown.

// MARK: tripwire

/// A little NOID in an account its owner promises not to use. If it ever leaves, somebody else has the wallet's key.
/// Holds public facts only, and compares balances this phone has proved itself.
struct GuardianTripwire: Codable, Equatable {
    let address: String, name: String, amount: UInt64, set: Date
    var height: UInt64
    var tripped: Date?
    static let key = "guardian.tripwire.v1", smallest: UInt64 = 1_000_000
    static func load(_ store: UserDefaults = .standard) -> GuardianTripwire? { store.data(forKey: key).flatMap { try? JSONDecoder().decode(GuardianTripwire.self, from: $0) } }
    static func save(_ wire: GuardianTripwire?, _ store: UserDefaults = .standard) {
        if let wire, let data = try? JSONEncoder().encode(wire) { store.set(data, forKey: key) } else { store.removeObject(forKey: key) }
        NotificationCenter.default.post(name: changed, object: nil)
    }
    static let changed = Notification.Name("guardian.tripwire.changed")
    /// What a newer proven balance means. Older blocks are ignored, and more NOID arriving is not an alarm.
    func seeing(_ balance: UInt64, at block: UInt64, now: Date = Date()) -> GuardianTripwire {
        guard tripped == nil, block > height else { return self }
        var next = self; next.height = block; if balance < amount { next.tripped = now }
        return next
    }
    @MainActor static func check(node: DeviceNode) async {
        guard let wire = load(), wire.tripped == nil, let (balance, block) = await node.provenBalance(of: wire.address) else { return }
        let next = wire.seeing(balance, at: block)
        // Changed or taken down while the balance was being read: what the owner did stands.
        guard next != wire, load() == wire else { return }
        save(next)
        guard next.tripped != nil else { return }
        let content = UNMutableNotificationContent(); content.title = L10n.t("Your tripwire was touched"); content.body = L10n.t("NOID you left untouched has moved. If it wasn't you, someone has your wallet's key. Open the app and claw back your vaults.")
        content.sound = .default; content.threadIdentifier = "guardian"; content.interruptionLevel = .timeSensitive; content.userInfo = ["route": "vault"]
        try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "guardian-tripwire", content: content, trigger: nil))
    }
}
struct GuardianTripwirePanel: View {
    @EnvironmentObject private var wallet: WalletState
    @EnvironmentObject private var node: DeviceNode
    @State private var wire = GuardianTripwire.load()
    @State private var choosing = false
    @State private var after = false
    @State private var error: String?
    let clawBackAll: (() -> Void)?
    var body: some View {
        Group {
            if let wire, wire.tripped != nil {
                Panel {
                    Label("Your tripwire was touched", systemImage: "exclamationmark.triangle.fill").font(Theme.headline).foregroundStyle(Theme.theft)
                    Text(L10n.f("NOID left %@. If you didn't send it, someone has your wallet's key. Claw back your vaults, then move the rest of your NOID to a new wallet.", wire.name)).font(Theme.subheadline)
                    if let clawBackAll { Button { clawBackAll() } label: { Label("Claw back all", systemImage: "arrow.uturn.backward") }.buttonStyle(MintButtonStyle()) }
                    Button { after = true } label: { Label("What to do now", systemImage: "list.number") }.buttonStyle(ThemedButtonStyle())
                    Button("It was me") { confirm("Confirm that you moved this NOID") }.buttonStyle(ThemedButtonStyle())
                }
            } else {
                Panel {
                    HStack { Label("Tripwire", systemImage: "waveform.path").font(Theme.headline); Spacer(); Text(L10n.t(wire == nil ? "Off" : "Watching")).font(Theme.subheadline).foregroundStyle(wire == nil ? Theme.secondary : Theme.mint) }
                    if let wire {
                        Text(L10n.f("Don't send from %@. If any of its NOID leaves, this phone warns you that your key was copied.", wire.name)).font(Theme.footnote).foregroundStyle(Theme.secondary)
                        Button("Take the tripwire down") { confirm("Take the tripwire down") }.buttonStyle(ThemedButtonStyle())
                    } else {
                        Text("Leave a little NOID in an account you never use. A thief who copies your key may take it before anything else, and then you get a warning.").font(Theme.footnote).foregroundStyle(Theme.secondary)
                        Button("Set a tripwire") { choosing = true }.buttonStyle(ThemedButtonStyle())
                    }
                }
            }
            if let error { Text(error).font(Theme.footnote).foregroundStyle(Theme.theft) }
        }
        .onReceive(NotificationCenter.default.publisher(for: GuardianTripwire.changed)) { _ in wire = GuardianTripwire.load() }
        .sheet(isPresented: $choosing) { NavigationStack { GuardianTripwireSetup().sheetDone() } }
        .sheet(isPresented: $after) { NavigationStack { GuardianAfterView().sheetDone() } }
    }
    /// A thief holding this phone must not be able to silence it.
    private func confirm(_ reason: String) {
        Task { do { _ = try await wallet.requireAuthentication(L10n.t(reason), fresh: true); GuardianTripwire.save(nil); error = nil } catch is CancellationError {} catch { self.error = L10n.t(error.localizedDescription) } }
    }
}
struct GuardianTripwireSetup: View {
    @EnvironmentObject private var wallet: WalletState
    @EnvironmentObject private var node: DeviceNode
    @Environment(\.dismiss) private var dismiss
    @State private var checking: String?
    @State private var error: String?
    private var accounts: [WalletAccount] { (wallet.localWallet?.accounts ?? []).filter { $0.address != wallet.address } }
    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                Panel {
                    Text("Choose an account you won't use").font(Theme.headline)
                    Text("It needs at least 1 NOID in it, and not the account you have open now. You can take the NOID back any time: take the tripwire down first.").font(Theme.subheadline).foregroundStyle(Theme.secondary)
                }
                if accounts.isEmpty { Text("This wallet has one account. Add another, send it a little NOID, then come back.").font(Theme.subheadline).multilineTextAlignment(.center) }
                ForEach(accounts) { a in
                    Button { choose(a) } label: {
                        HStack { VStack(alignment: .leading, spacing: 3) { Text(a.name).font(Theme.subheadline.weight(.semibold)); Text(String(a.address.prefix(8)) + "…" + String(a.address.suffix(5))).font(Theme.caption).foregroundStyle(Theme.secondary) }; Spacer(); if checking == a.address { ProgressView() } else { Image(systemName: "chevron.right").foregroundStyle(Theme.secondary) } }
                            .padding(16).contentShape(Rectangle()).themedCard(16)
                    }.buttonStyle(.plain).disabled(checking != nil)
                }
                if let error { Text(error).font(Theme.footnote).foregroundStyle(Theme.theft).frame(maxWidth: .infinity, alignment: .leading) }
                Text("This phone looks when the app is open and from time to time when it's closed, so a warning can take a while. It can't look in Offline mode or Paranoid mode.").font(Theme.footnote).foregroundStyle(Theme.secondary)
            }.padding(20).frame(maxWidth: 620).frame(maxWidth: .infinity)
        }.background(AmbientBackground()).navigationTitle("Tripwire").navigationBarTitleDisplayMode(.inline)
    }
    private func choose(_ a: WalletAccount) {
        checking = a.address; error = nil
        Task {
            defer { checking = nil }
            guard let (balance, block) = await node.provenBalance(of: a.address) else { error = L10n.t("This phone couldn't check that account's balance. Try again in a moment."); return }
            guard balance >= GuardianTripwire.smallest else { error = L10n.t("That account needs at least 1 NOID. Send it a little first."); return }
            _ = await WalletActivityNotifications.authorize()
            GuardianTripwire.save(GuardianTripwire(address: a.address, name: a.name, amount: balance, set: Date(), height: block)); dismiss()
        }
    }
}

// MARK: claw back all

struct GuardianAllView: View {
    enum Step: Equatable { case waiting, working, sent, failed(String) }
    @EnvironmentObject private var wallet: WalletState
    @EnvironmentObject private var node: DeviceNode
    @ObservedObject private var store = GuardianStore.shared
    @State private var steps: [String: Step] = [:]
    @State private var list: [GuardianRecord] = []
    @State private var running = false
    @State private var error: String?
    /// Vaults this phone can bring home by itself now.
    static func ready(_ vaults: [GuardianRecord], code: (GuardianRecord) -> Bool = { $0.lock == .wallet || GuardianCode.load($0.id) != nil }) -> [GuardianRecord] {
        vaults.filter { $0.root != nil && $0.funded && !$0.closed && !$0.pastDeadline && $0.pending?.action != "claw_back" && code($0) }
    }
    private var others: [GuardianRecord] { store.vaults.filter { v in v.funded && !v.closed && v.pending?.action != "claw_back" && !list.contains { $0.id == v.id } } }
    private var done: Bool { !steps.isEmpty && !running }
    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                Panel {
                    Text("Every vault goes to its own safe").font(Theme.headline)
                    Text("You approve once. Each vault then closes and sends everything in it to the safe you chose for it. Nothing can go anywhere else.").font(Theme.subheadline).foregroundStyle(Theme.secondary)
                }
                ForEach(list) { v in
                    Panel {
                        HStack { Text(v.name).font(Theme.subheadline.weight(.semibold)); Spacer(); Text(word(steps[v.id])).font(Theme.subheadline).foregroundStyle(tint(steps[v.id])) }
                        Text("Your safe").font(Theme.caption).foregroundStyle(Theme.secondary); GuardianAddress(address: v.safe)
                        if case .failed(let why) = steps[v.id] { Text(why).font(Theme.footnote).foregroundStyle(Theme.theft) }
                    }
                }
                if list.isEmpty { Text("There is no vault to claw back from this phone.").font(Theme.subheadline) }
                if !others.isEmpty { Text(L10n.f("Not included: %@. Open each one to see what it needs.", others.map(\.name).joined(separator: ", "))).font(Theme.footnote).foregroundStyle(Theme.caution) }
                if let error { Text(error).font(Theme.footnote).foregroundStyle(Theme.theft) }
                if !list.isEmpty {
                    if running { ProgressView() } else if !done || steps.values.contains(where: { if case .failed = $0 { return true }; return false }) {
                        Button { run() } label: { Label(L10n.t(done ? "Try the rest again" : "Claw back all"), systemImage: "arrow.uturn.backward") }.buttonStyle(MintButtonStyle())
                    } else { Text("All sent. They usually land within a few minutes.").font(Theme.headline).multilineTextAlignment(.center) }
                }
            }.padding(20).frame(maxWidth: 620).frame(maxWidth: .infinity)
        }.background(AmbientBackground()).navigationTitle("Claw back all").navigationBarTitleDisplayMode(.inline).interactiveDismissDisabled(running)
        .onAppear { if list.isEmpty { list = Self.ready(store.vaults).sorted { ($0.alarm != nil ? 0 : 1, $1.balance) < ($1.alarm != nil ? 0 : 1, $0.balance) } } }
    }
    private func word(_ s: Step?) -> String { switch s { case nil: return ""; case .waiting: return L10n.t("Waiting"); case .working: return L10n.t("Signing…"); case .sent: return L10n.t("Sent"); case .failed: return L10n.t("Not sent") } }
    private func tint(_ s: Step?) -> Color { switch s { case .sent: return Theme.mint; case .failed: return Theme.theft; default: return Theme.secondary } }
    /// The vault someone is robbing goes first, then the largest. One failure never stops the others.
    private func run() {
        running = true; error = nil
        Task {
            defer { running = false }
            do {
                let context = try await wallet.requireAuthentication(L10n.t("Send everything in your vaults to their safes"), fresh: true)
                let todo = list.filter { steps[$0.id] != .sent }; for v in todo { steps[v.id] = .waiting }
                for v in todo {
                    steps[v.id] = .working
                    do {
                        let r = try await store.review(v.id, action: ["action": "claw_back"], node: node)
                        guard r.action == "claw_back", r.to == v.safe else { throw AppFailure("The vault call couldn't be prepared.") }
                        try await store.approve(r, wallet: wallet, node: node, approved: context); steps[v.id] = .sent
                    } catch { steps[v.id] = store.vault(v.id)?.pending?.action == "claw_back" ? .sent : .failed(L10n.t(error.localizedDescription)) }
                }
            } catch is CancellationError {} catch { self.error = L10n.t(error.localizedDescription) }
        }
    }
}

// MARK: practice run

/// A rehearsal of a theft. It opens no connection, reads no vault and signs nothing.
struct GuardianDrillView: View {
    enum Stage { case intro, waiting, theft, done }
    static let lastKey = "guardian.drill.last.v1", note = "guardian-practice"
    @AppStorage(GuardianDrillView.lastKey) private var last = 0.0
    @State private var stage: Stage
    @State private var began = Date()
    @State private var took = 0.0
    init(stage: Stage = .intro) { _stage = State(initialValue: stage) }
    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                Text("PRACTICE").font(Theme.caption.weight(.bold)).kerning(2).foregroundStyle(Theme.caution).padding(.horizontal, 14).padding(.vertical, 6).overlay(Capsule().stroke(Theme.caution, lineWidth: 1))
                switch stage {
                case .intro:
                    Panel {
                        Text("See a theft before one happens").font(Theme.headline)
                        GuardianLine(icon: "bell.badge", title: "You get a practice alert", text: "Lock your phone if you like. The alert comes in about 10 seconds.")
                        GuardianLine(icon: "arrow.uturn.backward", title: "You claw it back", text: "The screen looks like the real one. We time you.")
                        GuardianLine(icon: "checkmark.shield", title: "Nothing real happens", text: "No vault is touched and nothing is sent.")
                    }
                    if last > 0 { Text(L10n.f("Last practice: %@", Date(timeIntervalSince1970: last).formatted(date: .abbreviated, time: .omitted))).font(Theme.footnote).foregroundStyle(Theme.secondary) }
                    Button("Start the practice") { start() }.buttonStyle(MintButtonStyle())
                case .waiting:
                    ProgressView().padding(.top, 60); Text("Your practice alert is on its way").font(Theme.headline).multilineTextAlignment(.center)
                    Button("Skip the wait") { appear() }.buttonStyle(ThemedButtonStyle())
                case .theft:
                    GuardianDial(progress: 0.97, tint: Theme.theft) { VStack(spacing: 4) { Text("Time left").font(Theme.caption).foregroundStyle(Theme.secondary); Text(GuardianRules.time(blocks: 2800)).font(.system(size: 24, weight: .bold, design: .rounded)).multilineTextAlignment(.center) }.padding(.horizontal, 40) }.frame(width: 250, height: 250)
                    Text("Someone started a withdrawal").font(.title2.weight(.bold)).foregroundStyle(Theme.theft).multilineTextAlignment(.center)
                    Text("This phone didn't start it. Nothing more can leave until the countdown ends.").font(Theme.subheadline).multilineTextAlignment(.center)
                    Button { finish() } label: { Label("Claw back", systemImage: "arrow.uturn.backward").font(Theme.headline).frame(maxWidth: .infinity).padding(.vertical, 18).foregroundStyle(Color(hex: 0x1A0A04)).background(Theme.theft, in: RoundedRectangle(cornerRadius: 16)) }.buttonStyle(.plain)
                case .done:
                    GuardianDial(progress: 1, tint: Theme.mint) { Image(systemName: "checkmark").font(.system(size: 54, weight: .light)).foregroundStyle(Theme.mint) }.frame(width: 190, height: 190)
                    Text(L10n.f("You clawed back in %@ seconds", String(Int(took.rounded(.up))))).font(.title2.weight(.bold)).multilineTextAlignment(.center)
                    Panel {
                        Text("In a real theft").font(Theme.headline)
                        Text("Open the vault, tap Claw back and approve it. It lands a few blocks later, often within a few minutes. Then find out how your key got out before you use that wallet again.").font(Theme.subheadline).foregroundStyle(Theme.secondary)
                    }
                    Button("Practice again") { stage = .intro }.buttonStyle(ThemedButtonStyle())
                }
            }.padding(20).frame(maxWidth: 620).frame(maxWidth: .infinity)
        }.background(AmbientBackground()).navigationTitle("Practice run").navigationBarTitleDisplayMode(.inline)
        .onDisappear { UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [Self.note]) }
        .task(id: stage) { guard stage == .waiting else { return }; while !Task.isCancelled { if Date().timeIntervalSince(began) >= 10 { appear(); return }; try? await Task.sleep(for: .milliseconds(300)) } }
    }
    private func start() {
        Task {
            _ = await WalletActivityNotifications.authorize(); began = Date(); stage = .waiting
            let content = UNMutableNotificationContent(); content.title = L10n.t("Practice: a withdrawal started"); content.body = L10n.t("This is only a practice. Open the app and claw it back."); content.sound = .default; content.threadIdentifier = "guardian"
            try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: Self.note, content: content, trigger: UNTimeIntervalNotificationTrigger(timeInterval: 10, repeats: false)))
        }
    }
    private func appear() { began = Date(); stage = .theft }
    private func finish() { took = Date().timeIntervalSince(began); last = Date().timeIntervalSince1970; stage = .done }
}

// MARK: after a theft

/// What to do once a key is known to be out. A stolen key can't be changed, so everything moves to a new one.
struct GuardianAfterView: View {
    private let steps: [(icon: String, title: String, text: String)] = [
        ("arrow.uturn.backward", "Claw back every vault", "A thief who has this wallet's key can keep starting withdrawals. Bring your other vaults home too."),
        ("plus.circle", "Make a new wallet", "Write its key on new paper and confirm the backup. Never use the old key again."),
        ("arrow.right", "Move everything else", "Send your NOID, tokens and NFTs from the old wallet to the new one. Your @names are NFTs, so they move too."),
        ("lock.shield", "Make new vaults", "Make them while the new wallet is open, with a new vault code. Your safe can stay the same if nobody has seen its key."),
        ("magnifyingglass", "Find out how it happened", "Look for a photo of your key, a site or person you gave it to, or an app you don't know."),
    ]
    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                Panel { Text("Treat the old key as stolen for good").font(Theme.headline); Text("A key can't be changed. Work through these in order.").font(Theme.subheadline).foregroundStyle(Theme.secondary) }
                ForEach(Array(steps.enumerated()), id: \.offset) { n, s in Panel { GuardianLine(icon: s.icon, title: "\(n + 1). " + L10n.t(s.title), text: s.text) } }
            }.padding(20).frame(maxWidth: 620).frame(maxWidth: .infinity)
        }.background(AmbientBackground()).navigationTitle("What to do now").navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: practice for the person who may open a vault

/// A rehearsal for an heir. It uses no vault, sends nothing and asks for no key.
struct GuardianHeirPractice: View {
    enum Stage: Int { case card, wait, open, done }
    @State private var stage: Stage
    init(stage: Stage = .card) { _stage = State(initialValue: stage) }
    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                Text("PRACTICE").font(Theme.caption.weight(.bold)).kerning(2).foregroundStyle(Theme.caution).padding(.horizontal, 14).padding(.vertical, 6).overlay(Capsule().stroke(Theme.caution, lineWidth: 1))
                switch stage {
                case .card:
                    Panel {
                        Text("You have the vault card").font(Theme.headline)
                        Text("In real life you scan the card they gave you, or open its file. Then this phone watches the vault.").font(Theme.subheadline).foregroundStyle(Theme.secondary)
                    }
                    Button { stage = .wait } label: { Label("Scan the practice card", systemImage: "qrcode.viewfinder") }.buttonStyle(MintButtonStyle())
                case .wait:
                    dial(0.4, "lock.shield", Theme.caution)
                    Text("Not yet").font(.title2.weight(.bold)).foregroundStyle(Theme.caution)
                    Text("Before the check-in date the network refuses you. If they are well, they make a new vault before then and give you a new card.").font(Theme.subheadline).multilineTextAlignment(.center)
                    Button("Pretend the date has passed") { stage = .open }.buttonStyle(MintButtonStyle())
                case .open:
                    dial(1, "lock.open", Theme.mint)
                    Text("Now you can open it").font(.title2.weight(.bold)).multilineTextAlignment(.center)
                    Text("Your phone tells you when the date has passed. One tap sends the vault's NOID to your own wallet.").font(Theme.subheadline).multilineTextAlignment(.center)
                    Button { stage = .done } label: { Label("Open this vault", systemImage: "lock.open") }.buttonStyle(MintButtonStyle())
                case .done:
                    dial(1, "checkmark", Theme.mint)
                    Text("You're ready").font(.title2.weight(.bold))
                    Panel {
                        Text("Keep these in mind").font(Theme.headline)
                        GuardianLine(icon: "key", title: "Your own wallet's key on paper", text: "Without it you can't open the vault, and nobody can help.")
                        GuardianLine(icon: "doc.text", title: "The vault card", text: "Ask for a new one if they make a new vault.")
                        GuardianLine(icon: "calendar", title: "The check-in date", text: "Anyone who asks you for a payment or your key to open it sooner is trying to rob you.")
                    }
                    Button("Practice again") { stage = .card }.buttonStyle(ThemedButtonStyle())
                }
                Text("Nothing here is real. No vault is touched and nothing is sent.").font(Theme.footnote).foregroundStyle(Theme.secondary).multilineTextAlignment(.center)
            }.padding(20).frame(maxWidth: 620).frame(maxWidth: .infinity)
        }.background(AmbientBackground()).navigationTitle("Practice opening a vault").navigationBarTitleDisplayMode(.inline)
    }
    private func dial(_ progress: Double, _ icon: String, _ tint: Color) -> some View { GuardianDial(progress: progress, tint: tint) { Image(systemName: icon).font(.system(size: 50, weight: .light)).foregroundStyle(tint) }.frame(width: 190, height: 190) }
}

// MARK: vault check

/// Reads a vault card and proves what it says, without adding the vault or needing any key.
struct GuardianCheckView: View {
    struct Facts: Equatable { let address: String, safe: String, heir: String?, cap: String, pocket: String; let delay: UInt64, deadline: UInt64, tip: UInt64, coins: [GuardianCoin] }
    @EnvironmentObject private var wallet: WalletState
    @EnvironmentObject private var node: DeviceNode
    @State private var text = ""
    @State private var facts: Facts?
    @State private var working = false
    @State private var error: String?
    init(facts: Facts? = nil) { _facts = State(initialValue: facts) }
    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                Panel {
                    Text("Is this vault real?").font(Theme.headline)
                    Text("Paste the text of a vault card. This phone works out the vault's rules from it and proves the NOID on the chain. Nothing is added to your list.").font(Theme.subheadline).foregroundStyle(Theme.secondary)
                    TextField("Vault card text", text: $text, axis: .vertical).lineLimit(2...4).autocorrectionDisabled().textInputAutocapitalization(.never).padding(12).themedCard(12)
                    PasteButton(payloadType: String.self) { found in Task { @MainActor in text = found.first ?? "" } }
                }
                Button(L10n.t(working ? "Checking…" : "Check it")) { check() }.buttonStyle(MintButtonStyle()).disabled(working || text.isEmpty)
                if let error { Text(error).font(Theme.footnote).foregroundStyle(Theme.theft).frame(maxWidth: .infinity, alignment: .leading) }
                if let f = facts { result(f) }
            }.padding(20).frame(maxWidth: 620).frame(maxWidth: .infinity)
        }.background(AmbientBackground()).navigationTitle("Check a vault").navigationBarTitleDisplayMode(.inline)
    }
    @ViewBuilder private func result(_ f: Facts) -> some View {
        let total = f.coins.reduce(UInt64(0)) { $0 &+ (UInt64($1.amount) ?? 0) }, mine = Set((wallet.localWallet?.accounts ?? []).map(\.address))
        Panel(accent: !f.coins.isEmpty) {
            if f.coins.isEmpty {
                Label("Real vault rules, but no NOID here now", systemImage: "questionmark.circle").font(Theme.headline).foregroundStyle(Theme.caution)
                Text("It may be empty, or NOID left it after this card was made. Ask for a new card.").font(Theme.subheadline).foregroundStyle(Theme.secondary)
            } else {
                Label("A real Guardian vault", systemImage: "checkmark.shield").font(Theme.headline).foregroundStyle(Theme.mint)
                Text(GuardianWords.noid(String(total))).font(.title2.weight(.bold)); Text(L10n.f("Proved by this phone at block %@", String(f.tip))).font(Theme.footnote).foregroundStyle(Theme.secondary)
            }
        }
        Panel {
            Text("This vault's rules").font(Theme.headline)
            if f.cap == "0" { row("Most per withdrawal", L10n.t("Nothing. Claw back only")) } else { row("Countdown", GuardianRules.time(blocks: f.delay)); row("Most per withdrawal", GuardianWords.noid(f.cap)) }
            row("No-wait payments", f.pocket == "0" ? L10n.t("Off") : GuardianWords.noid(f.pocket))
            row("Check-in date", GuardianRules.date(block: f.deadline, tip: max(f.tip, 1)).formatted(date: .abbreviated, time: .omitted))
            Text("Who can open it after that").font(Theme.caption).foregroundStyle(Theme.secondary); GuardianAddress(address: f.heir ?? f.safe)
            if mine.contains(f.heir ?? f.safe) { Label("That's you", systemImage: "person.crop.circle.badge.checkmark").font(Theme.subheadline).foregroundStyle(Theme.mint) }
            Text("The network enforces these. This check can't tell you who owns the vault.").font(Theme.footnote).foregroundStyle(Theme.secondary)
        }
    }
    private func row(_ name: String, _ value: String) -> some View { HStack(alignment: .firstTextBaseline) { Text(L10n.t(name)).foregroundStyle(Theme.secondary); Spacer(); Text(value).multilineTextAlignment(.trailing) }.font(Theme.subheadline).accessibilityElement(children: .combine) }
    private func check() {
        working = true; error = nil; facts = nil
        Task { defer { working = false }; do { facts = try await Self.facts(text, node: node) } catch is CancellationError {} catch { self.error = L10n.t(error.localizedDescription) } }
    }
    static func rules(_ card: GuardianRules.Card, tip: UInt64, coins: [GuardianCoin]) async throws -> Facts {
        let look = try await NativeCore.shared.call(["op": "guardian_inspect", "opening": card.opening, "tip": max(tip, 1)])
        guard let address = look["vault"] as? String, let safe = look["safe"] as? String, let cap = look["max_payout"] as? String, let pocket = look["pocket"] as? String,
              let delay = (look["delay_blocks"] as? NSNumber)?.uint64Value, let deadline = (look["deadline"] as? NSNumber)?.uint64Value else { throw AppFailure("This vault card is damaged.") }
        return Facts(address: address, safe: safe, heir: look["heir"] as? String, cap: cap, pocket: pocket, delay: delay, deadline: deadline, tip: tip, coins: coins)
    }
    @MainActor static func facts(_ text: String, node: DeviceNode) async throws -> Facts {
        guard let card = GuardianRules.read(card: text) else { throw AppFailure("This isn't a Guardian vault card.") }
        let first = try await rules(card, tip: 1, coins: [])
        let chain = try await node.paymentOperation(["op": "guardian_chain", "owner": first.address])
        return try await rules(card, tip: (chain["tip"] as? NSNumber)?.uint64Value ?? 1, coins: GuardianStore.coins(chain))
    }
}

// MARK: Lock Screen countdown

@MainActor enum GuardianCountdown {
    struct Plan: Equatable { let title: String, detail: String, end: Date, theft: Bool }
    /// What the Lock Screen should say about a vault now; nil when there is nothing to count down.
    nonisolated static func plan(_ v: GuardianRecord, now: Date = Date()) -> Plan? {
        guard !v.closed, v.funded, v.state == "countdown", let unlock = v.unlock, v.tip > 0 else { return nil }
        let end = GuardianRules.date(block: unlock, tip: v.tip, now: v.checked ?? now); guard end > now else { return nil }
        if v.pending?.action == "claw_back" { return nil }
        if v.alarm != nil { return Plan(title: L10n.t("Someone started a withdrawal"), detail: L10n.t("Tap to see it and claw it back"), end: end, theft: true) }
        return Plan(title: L10n.t("Vault withdrawal"), detail: L10n.t("The countdown is running"), end: end, theft: false)
    }
    /// iOS lets an app start one only while it is open, and takes it off the Lock Screen after some hours.
    static func show(_ v: GuardianRecord) {
        #if canImport(ActivityKit) && !targetEnvironment(macCatalyst)
        let running = Activity<GuardianCountdownAttributes>.activities.filter { $0.attributes.vault == v.id }
        guard let p = plan(v), ActivityAuthorizationInfo().areActivitiesEnabled else { Task { for a in running { await a.end(nil, dismissalPolicy: .immediate) } }; return }
        let state = GuardianCountdownAttributes.ContentState(title: p.title, detail: p.detail, start: Date(), end: p.end, theft: p.theft), content = ActivityContent(state: state, staleDate: p.end)
        if let a = running.first { Task { await a.update(content) } }
        else if UIApplication.shared.applicationState == .active { _ = try? Activity.request(attributes: GuardianCountdownAttributes(vault: v.id), content: content) }
        #endif
    }
}

/// Opens the vaults from the Lock Screen countdown or an alert, once the app is unlocked: their tab, or a sheet.
struct GuardianOpener: ViewModifier {
    static let asked = Notification.Name("guardian.open")
    @MainActor private static var waiting = false
    @MainActor static func ask() { waiting = true; NotificationCenter.default.post(name: asked, object: nil) }
    @EnvironmentObject private var wallet: WalletState
    @State private var showing = false
    let toTab: () -> Bool
    init(_ toTab: @escaping () -> Bool) { self.toTab = toTab }
    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: Self.asked)) { _ in go() }
            .onChange(of: wallet.locked) { _, locked in if locked { showing = false } else { go() } }
            .sheet(isPresented: $showing) { NavigationStack { GuardianView().sheetDone() } }
    }
    private func go() { guard Self.waiting, !wallet.locked else { return }; Self.waiting = false; if !toTab() { showing = true } }
}
