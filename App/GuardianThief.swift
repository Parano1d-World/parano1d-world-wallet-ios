import SwiftUI
import AppIntents

// Build 166 (owner's list, 15 and 17 Dec): play the thief, a theft report, and a spoken way to the claw back.

/// A practice robbery. The vault and its keys are made on the spot and forgotten on closing; no wallet, key or money of
/// the owner is touched. Every attack is judged by the vault rules the network itself runs (`guardian_try`), which give
/// back a verdict only, never a transaction.
@MainActor final class GuardianHeist: ObservableObject {
    enum Move: String, CaseIterable, Identifiable {
        case all, piece, redirect, start, early, another, wait
        var id: String { rawValue }
        var title: String { switch self {
            case .all: "Take everything"; case .piece: "Take a smaller piece"; case .redirect: "Send the claw back to me"; case .start: "Start a withdrawal to my address"
            case .early: "Take it before time is up"; case .another: "Switch it to another address"; case .wait: "Wait for the countdown to end" } }
        var icon: String { switch self { case .all: "banknote"; case .piece: "scissors"; case .redirect: "arrow.uturn.backward"; case .start: "hourglass"; case .early: "hare"; case .another: "arrow.triangle.branch"; case .wait: "clock" } }
        var refusal: String { switch self {
            case .all: "No withdrawal was started, and it's far above this vault's limit."
            case .piece: "Even a small amount needs a countdown first."
            case .redirect: "A claw back can only go to the owner's safe. That address is fixed in the vault."
            case .early: "The countdown isn't over. Your stolen key doesn't shorten it."
            case .another: "The countdown belongs to the address you started it for. Nobody can change it."
            case .start, .wait: "" } }
    }
    enum Stage { case loading, idle, counting, caught, broken }
    @Published private(set) var stage = Stage.loading
    @Published private(set) var refused: [Move] = []
    @Published private(set) var busy = false
    private(set) var taken: UInt64 = 0, kept: UInt64 = 0, unlock: UInt64 = 0
    /// What one unanswered countdown would have given the thief.
    private(set) var limit: UInt64 = 0
    static let amount: UInt64 = 1_000_000_000, tip: UInt64 = 450_000, fee: UInt64 = 20_000, hours: UInt64 = 24
    private var opening = "", left = GuardianHeist.amount, maxFee: UInt64 = 0, me = "", second = ""
    var moves: [Move] { stage == .idle ? [.all, .piece, .redirect, .start] : stage == .counting ? [.early, .another, .wait] : [] }

    func begin() async {
        do {
            stage = .loading; refused = []; taken = 0; kept = 0; left = Self.amount
            func key() throws -> Data { var b = Data(count: 32); guard b.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }) == errSecSuccess else { throw AppFailure("Secure random generation failed.") }; return b }
            let owner = try await NativeCore.shared.call(["op": "guardian_key", "vault_index": 0], master: key())["address"] as? String ?? "", safe = try await NativeCore.shared.address(master: key())
            me = try await NativeCore.shared.address(master: key()); second = try await NativeCore.shared.address(master: key())
            let l = try GuardianRules.limits(amount: Self.amount, tip: Self.tip, hours: Self.hours, capPercent: 10, pocket: 0, checkInDays: 365).get()
            limit = l.cap; maxFee = l.fee
            let made = try await NativeCore.shared.call(["op": "guardian_create", "terms": ["vault_key": owner, "safe": safe, "now": Self.tip, "deadline": l.deadline, "delay_blocks": l.delay, "pocket": "0", "max_payout": String(l.cap), "max_fee": String(l.fee)]])
            guard let o = made["opening"] as? String else { throw AppFailure("The vault call couldn't be prepared.") }
            opening = o; stage = .idle
        } catch { stage = .broken }
    }
    private func chain(_ tip: UInt64) -> [String: Any] { ["tip": tip, "epoch_anchor": String(repeating: "03", count: 32), "slot": 5, "amount": String(left), "creation_id": "9", "free_slots": [6, 7], "fee": String(Self.fee)] }
    private func allowed(_ kind: String, to: String, amount: UInt64, tip: UInt64) async throws -> Bool {
        guard let ok = try await NativeCore.shared.call(["op": "guardian_try", "opening": opening, "chain": chain(tip), "kind": kind, "to": to, "amount": String(amount)])["allowed"] as? Bool else { throw AppFailure("The vault call couldn't be prepared.") }
        return ok
    }
    /// Runs one attack. If the rules ever let one through, the screen says something is wrong instead of a made-up refusal.
    func run(_ move: Move) async {
        guard !busy, moves.contains(move) else { return }
        busy = true; defer { busy = false }
        do {
            var through = false
            switch move {
            case .all: through = try await allowed("pay", to: me, amount: left - Self.fee - maxFee, tip: Self.tip + 10)
            case .piece: through = try await allowed("pay", to: me, amount: limit / 10, tip: Self.tip + 10)
            case .redirect: through = try await allowed("redirect", to: me, amount: 0, tip: Self.tip + 10)
            case .early: through = try await allowed("pay", to: me, amount: limit, tip: unlock - 2)
            case .another: through = try await allowed("pay", to: second, amount: limit, tip: unlock)
            case .start:
                let made = try await NativeCore.shared.call(["op": "guardian_plan", "opening": opening, "chain": chain(Self.tip + 10), "do": ["action": "announce", "to": me]])
                guard let r = made["review"] as? [String: Any], let next = r["next_opening"] as? String, let u = (r["unlock"] as? NSNumber)?.uint64Value, let out = (r["amount"] as? String).flatMap(UInt64.init), let rest = (r["left_in_vault"] as? String).flatMap(UInt64.init) else { throw AppFailure("The vault call couldn't be prepared.") }
                opening = next; unlock = u; taken = out; left = rest; refused = []; stage = .counting; return
            case .wait:
                // The owner answers: the same call the real Claw back button makes.
                let made = try await NativeCore.shared.call(["op": "guardian_plan", "opening": opening, "chain": chain(unlock - 100), "do": ["action": "claw_back"]])
                guard let home = ((made["review"] as? [String: Any])?["amount"] as? String).flatMap(UInt64.init), try await allowed("pay", to: me, amount: limit, tip: unlock) else { throw AppFailure("The vault call couldn't be prepared.") }
                kept = home; stage = .caught; return
            }
            if through { stage = .broken } else if !refused.contains(move) { refused.append(move) }
        } catch { stage = .broken }
    }
}

struct GuardianThiefView: View {
    @StateObject private var heist: GuardianHeist
    init(_ heist: GuardianHeist? = nil) { _heist = StateObject(wrappedValue: heist ?? GuardianHeist()) }
    private func noid(_ v: UInt64) -> String { GuardianWords.noid(String(v)) }
    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                Text("PRACTICE").font(Theme.caption.weight(.bold)).kerning(2).foregroundStyle(Theme.caution).padding(.horizontal, 14).padding(.vertical, 6).overlay(Capsule().stroke(Theme.caution, lineWidth: 1))
                switch heist.stage {
                case .loading: ProgressView().padding(.top, 80)
                case .broken:
                    Text("This practice couldn't run. Your own vaults aren't affected.").font(Theme.headline).multilineTextAlignment(.center).padding(.top, 40)
                    Button("Practice again") { Task { await heist.begin() } }.buttonStyle(ThemedButtonStyle())
                case .idle:
                    dial(1, Theme.mint, "lock.shield", noid(GuardianHeist.amount))
                    Text("You're the thief, and you have the key").font(.title2.weight(.bold)).multilineTextAlignment(.center)
                    Text("Try to empty this practice vault. Your phone checks every try with the same rules the network uses.").font(Theme.subheadline).multilineTextAlignment(.center)
                    moves
                case .counting:
                    dial(0.97, Theme.theft, "hourglass", GuardianRules.time(blocks: GuardianHeist.hours * 120))
                    Text("The countdown started, and the owner knows").font(.title2.weight(.bold)).foregroundStyle(Theme.theft).multilineTextAlignment(.center)
                    Text(L10n.f("Starting it sent you %@. At the end you could take up to %@.", noid(heist.taken), noid(heist.limit))).font(Theme.subheadline).multilineTextAlignment(.center)
                    moves
                case .caught:
                    dial(1, Theme.mint, "arrow.uturn.backward", noid(heist.kept))
                    Text("The owner clawed it back").font(.title2.weight(.bold)).multilineTextAlignment(.center)
                    Panel { fact("You got", noid(heist.taken)); fact("Home in the owner's safe", noid(heist.kept)) }
                    Panel {
                        Text("What if the owner does nothing?").font(Theme.headline)
                        Text(L10n.f("Then you could take %@ when the countdown ends, and the next piece needs a new countdown. That's why alerts matter.", noid(heist.limit))).font(Theme.subheadline).foregroundStyle(Theme.secondary)
                    }
                    Button("Practice again") { Task { await heist.begin() } }.buttonStyle(ThemedButtonStyle())
                }
                Text("Nothing here is real. No vault is touched and nothing is sent.").font(Theme.footnote).foregroundStyle(Theme.secondary).multilineTextAlignment(.center)
            }.padding(20).frame(maxWidth: 620).frame(maxWidth: .infinity)
        }.background(AmbientBackground()).navigationTitle("Play the thief").navigationBarTitleDisplayMode(.inline)
        .task { if heist.stage == .loading { await heist.begin() } }
    }
    private var moves: some View {
        ForEach(heist.moves) { m in
            let no = heist.refused.contains(m)
            Button { Task { await heist.run(m) } } label: {
                Panel {
                    HStack(alignment: .top, spacing: 14) {
                        Image(systemName: no ? "xmark.shield" : m.icon).font(.title3).foregroundStyle(no ? Theme.theft : Theme.mint).frame(width: 28)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(L10n.t(m.title)).font(Theme.headline)
                            if no { Text("Refused").font(Theme.subheadline.weight(.bold)).foregroundStyle(Theme.theft); Text(L10n.t(m.refusal)).font(Theme.subheadline).foregroundStyle(Theme.secondary) }
                        }.multilineTextAlignment(.leading)
                        Spacer(minLength: 0)
                        if !no { Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Theme.secondary) }
                    }
                }
            }.buttonStyle(.plain).disabled(heist.busy && !no).allowsHitTesting(!no).accessibilityElement(children: .combine)
        }
    }
    private func dial(_ progress: Double, _ tint: Color, _ icon: String, _ text: String) -> some View {
        GuardianDial(progress: progress, tint: tint) { VStack(spacing: 6) { Image(systemName: icon).font(.system(size: 30, weight: .light)).foregroundStyle(tint); Text(text).font(.system(size: 20, weight: .bold, design: .rounded)).minimumScaleFactor(0.5).lineLimit(1) }.padding(.horizontal, 30) }.frame(width: 210, height: 210).accessibilityElement(children: .combine)
    }
    private func fact(_ name: String, _ value: String) -> some View { HStack(alignment: .firstTextBaseline) { Text(L10n.t(name)).foregroundStyle(Theme.secondary); Spacer(); Text(value).font(Theme.subheadline.weight(.semibold)) }.font(Theme.subheadline).accessibilityElement(children: .combine) }
}

/// What a theft left on the chain, as one page for the police or an exchange. It names no person, and leaves the owner's
/// safe out on purpose.
enum GuardianReport {
    struct Facts: Equatable { let thief: [String], lost: UInt64, calls: [GuardianEvent], saved: GuardianEvent? }
    /// Only countdowns this phone didn't start and the owner never claimed, and what left to the addresses they named.
    static func facts(_ v: GuardianRecord) -> Facts? {
        let starts = v.events.filter { $0.action == "announce" && !$0.mine && !v.confirmed.contains($0.txid) }; guard !starts.isEmpty else { return nil }
        var thief: [String] = []; for s in starts where !thief.contains(s.to) { thief.append(s.to) }
        let calls = v.events.filter { e in starts.contains(e) || (e.action == "withdraw" && !e.mine && thief.contains(e.to)) }
        return Facts(thief: thief, lost: calls.reduce(0) { $0 + (UInt64($1.amount) ?? 0) }, calls: calls, saved: v.events.last { $0.action == "claw_back" })
    }
    static func pdf(_ v: GuardianRecord) throws -> URL {
        guard let f = facts(v) else { throw AppFailure("There is no theft in this vault's history.") }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("GuardianReport", isDirectory: true); try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("Theft-report.pdf"), page = CGRect(x: 0, y: 0, width: 612, height: 792)
        func write(_ s: String, _ r: CGRect, _ size: CGFloat, bold: Bool = false, color: UIColor = .black, mono: Bool = false) { (s as NSString).draw(in: r, withAttributes: [.font: mono ? UIFont.monospacedSystemFont(ofSize: size, weight: .regular) : UIFont.systemFont(ofSize: size, weight: bold ? .bold : .regular), .foregroundColor: color]) }
        func when(_ e: GuardianEvent) -> String { L10n.f("about %@ · block %@", GuardianRules.date(block: e.height, tip: max(v.tip, 1), now: v.checked ?? Date()).formatted(date: .abbreviated, time: .shortened), String(e.height)) }
        try UIGraphicsPDFRenderer(bounds: page).writePDF(to: url) { pdf in
            var y: CGFloat = 0
            func head() {
                pdf.beginPage(); UIColor(red: 0.02, green: 0.05, blue: 0.035, alpha: 1).setFill(); pdf.fill(CGRect(x: 0, y: 0, width: 612, height: 92))
                write(L10n.t("Theft report"), CGRect(x: 44, y: 22, width: 524, height: 32), 24, bold: true, color: .white); write(L10n.t("Parano1d network · Guardian Vault"), CGRect(x: 44, y: 56, width: 524, height: 22), 13, color: UIColor(white: 0.85, alpha: 1)); y = 112
                write(L10n.t("Made on this phone from calls it checked on the chain. Dates are worked out from block numbers. Anyone can look up these transactions in a Parano1d explorer."), CGRect(x: 44, y: 744, width: 524, height: 34), 9, color: .darkGray)
            }
            func room(_ h: CGFloat) { if y + h > 734 { head() } }
            func label(_ s: String) { room(44); write(L10n.t(s), CGRect(x: 44, y: y, width: 524, height: 18), 13, bold: true); y += 22 }
            head()
            write(L10n.t("Someone who wasn't the owner used the owner's key to start taking NOID out of this vault."), CGRect(x: 44, y: y, width: 524, height: 36), 12); y += 44
            label(f.thief.count == 1 ? "Address the NOID was meant for" : "Addresses the NOID was meant for"); for a in f.thief { room(16); write(a, CGRect(x: 44, y: y, width: 524, height: 14), 10, mono: true); y += 16 }; y += 12
            label("Amount that reached it"); write((Amounts.format(String(f.lost)) ?? "0") + " NOID", CGRect(x: 44, y: y, width: 524, height: 18), 13); y += 32
            label("The vault"); write(v.id, CGRect(x: 44, y: y, width: 524, height: 14), 10, mono: true); y += 28
            label("What happened")
            for e in f.calls + [f.saved].compactMap({ $0 }) {
                room(50); write(L10n.t(e.action == "announce" ? "A withdrawal was started" : e.action == "withdraw" ? "NOID was taken" : "The owner sent the rest to safety"), CGRect(x: 44, y: y, width: 250, height: 16), 11, bold: true); write(when(e), CGRect(x: 300, y: y, width: 268, height: 16), 10)
                write((Amounts.format(e.amount) ?? "0") + " NOID", CGRect(x: 44, y: y + 15, width: 524, height: 14), 10); write(e.txid, CGRect(x: 44, y: y + 29, width: 524, height: 14), 8, color: .darkGray, mono: true); y += 50
            }
        }
        return url
    }
}

/// "Claw back my Parano1d vault", by voice, the Action button or Shortcuts. It only opens the vaults: the app still
/// asks for its own unlock, and the claw back still needs the owner's approval.
struct OpenVaultsIntent: AppIntent {
    static let title: LocalizedStringResource = "Claw back"
    static let description = IntentDescription("Opens your Guardian vaults, where you can claw back. Nothing is sent until you approve it in the app.")
    static let openAppWhenRun = true
    @MainActor func perform() async throws -> some IntentResult { GuardianOpener.ask(); return .result() }
}
