import SwiftUI
import UserNotifications

/// Guardian Vault screens (1 Jan 2027): the list, a vault's own page, the theft screen, and every vault payment.
extension Theme {
    static var theft: Color { Color(hex: 0xFF7A45) }
    static var caution: Color { Color(hex: 0xD9A84E) }
}
struct GuardianView: View {
    @AppStorage(DisplayStyle.storageKey) private var appDisplayStyle = "system"
    @AppStorage(GuardianStore.switchKey) private var enabled = false
    @EnvironmentObject private var wallet: WalletState
    @EnvironmentObject private var node: DeviceNode
    @ObservedObject private var store = GuardianStore.shared
    @State private var setup = false
    @State private var adding = false
    @State private var inviting = false
    @State private var checkingCard = false
    @State private var practicing = false
    @State private var robbing = false
    @State private var bringingAll = false
    private var canBringAll: Bool { GuardianAllView.ready(store.vaults).count > 1 }
    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                if !enabled { intro } else {
                    ForEach(store.vaults.filter { $0.alarm != nil }) { v in
                        NavigationLink { GuardianVaultScreen(id: v.id) } label: { GuardianAlarmRow(vault: v) }.buttonStyle(.plain)
                    }
                    if canBringAll { Button { bringingAll = true } label: { Label("Claw back all", systemImage: "arrow.uturn.backward") }.buttonStyle(ThemedButtonStyle()) }
                    if store.vaults.isEmpty { empty }
                    ForEach(store.vaults.filter { $0.alarm == nil }) { v in
                        NavigationLink { GuardianVaultScreen(id: v.id) } label: { GuardianRow(vault: v) }.buttonStyle(.plain)
                    }
                    if !store.vaults.allSatisfy(\.closed) { GuardianAlertsPanel() }
                    Button { setup = true } label: { Label("New vault", systemImage: "plus") }.buttonStyle(MintButtonStyle())
                        .disabled(wallet.localWallet?.recoveryVerified != true)
                    if wallet.localWallet?.recoveryVerified != true {
                        Text("Confirm this wallet's backup before you make a vault. Settings has the steps.").font(Theme.footnote).foregroundStyle(Theme.caution)
                    }
                    Button { adding = true } label: { Label("Add a vault from its card", systemImage: "qrcode.viewfinder") }.buttonStyle(ThemedButtonStyle())
                    Button { inviting = true } label: { Label("Invite someone to open it if you can't", systemImage: "person.badge.plus") }.buttonStyle(ThemedButtonStyle())
                    PaySection()
                    GuardianTripwirePanel(clawBackAll: GuardianAllView.ready(store.vaults).isEmpty ? nil : { bringingAll = true })
                    Button { practicing = true } label: { Label("Practice a claw back", systemImage: "figure.run") }.buttonStyle(ThemedButtonStyle())
                    Button { robbing = true } label: { Label("Play the thief", systemImage: "theatermasks") }.buttonStyle(ThemedButtonStyle())
                    Button { checkingCard = true } label: { Label("Check a vault", systemImage: "checkmark.shield") }.buttonStyle(ThemedButtonStyle())
                }
            }.padding(20).frame(maxWidth: 620).frame(maxWidth: .infinity)
        }
        .background(AmbientBackground()).navigationTitle("Guardian Vault").navigationBarTitleDisplayMode(.inline)
        .refreshable { if enabled { await store.refreshAll(node: node); await PayStore.shared.refreshAll(node: node) } }
        .sheet(isPresented: $setup) { NavigationStack { GuardianSetupView() } }
        .sheet(isPresented: $adding) { NavigationStack { GuardianAddView() } }
        .sheet(isPresented: $inviting) { NavigationStack { GuardianInviteView().sheetDone() } }
        .sheet(isPresented: $checkingCard) { NavigationStack { GuardianCheckView().sheetDone() } }
        .sheet(isPresented: $practicing) { NavigationStack { GuardianDrillView().sheetDone() } }
        .sheet(isPresented: $robbing) { NavigationStack { GuardianThiefView().sheetDone() } }
        .sheet(isPresented: $bringingAll) { NavigationStack { GuardianAllView().sheetDone() } }
        .task(id: enabled) { if enabled { store.reload(); _ = await WalletActivityNotifications.authorize(); await store.refreshAll(node: node); PayStore.shared.reload(); await PayStore.shared.refreshAll(node: node) } }
    }
    private var intro: some View {
        VStack(spacing: 18) {
            GuardianDial(progress: 1, tint: Theme.mint) { Image(systemName: "lock.shield").font(.system(size: 54, weight: .light)).foregroundStyle(Theme.mint) }.frame(width: 190, height: 190).padding(.top, 8)
            Text("If your key is stolen, take your NOID back").font(Theme.headline).multilineTextAlignment(.center)
            Panel {
                GuardianLine(icon: "hourglass", title: "Every withdrawal waits", text: "You choose the countdown, such as 24 hours. The network enforces it.")
                GuardianLine(icon: "bell.badge", title: "This phone tells you", text: "It checks your vault when the app is open, and from time to time when it's closed.")
                GuardianLine(icon: "arrow.uturn.backward", title: "One tap claws it back", text: "Everything goes to the safe you chose. Nobody can send it anywhere else before the countdown ends.")
            }
            Panel {
                Text("This is a test version").font(Theme.subheadline.weight(.semibold)).foregroundStyle(Theme.caution)
                Text("Use small amounts for now.").font(Theme.footnote).foregroundStyle(Theme.secondary)
            }
            Button("Turn on Guardian Vault") { enabled = true }.buttonStyle(MintButtonStyle())
        }
    }
    private var empty: some View {
        Panel {
            Text("No vaults yet").font(Theme.headline)
            Text("A vault holds NOID you don't need every day. Your everyday wallet stays as it is.").font(Theme.subheadline).foregroundStyle(Theme.secondary)
        }
    }
}
struct GuardianLine: View {
    let icon: String, title: String, text: String
    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: icon).font(.system(size: 20)).foregroundStyle(Theme.mint).frame(width: 28).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(L10n.t(title)).font(Theme.subheadline.weight(.semibold))
                Text(L10n.t(text)).font(Theme.footnote).foregroundStyle(Theme.secondary)
            }
        }.accessibilityElement(children: .combine)
    }
}
/// The vault emblem as a live dial: a ring of ticks that empties as a countdown runs.
struct GuardianDial<Center: View>: View {
    let progress: Double
    let tint: Color
    @ViewBuilder var center: Center
    var body: some View {
        ZStack {
            Canvas { context, size in
                let middle = CGPoint(x: size.width / 2, y: size.height / 2), radius = min(size.width, size.height) / 2 - 4
                // Small dials in lists show every other tick, so they stay crisp.
                for tick in stride(from: 0, to: 72, by: radius < 50 ? 2 : 1) {
                    let angle = Double(tick) / 72 * 2 * .pi - .pi / 2, on = Double(tick) / 72 < progress
                    let long = radius * (tick % 6 == 0 ? 0.125 : 0.075)
                    var line = Path()
                    line.move(to: CGPoint(x: middle.x + cos(angle) * radius, y: middle.y + sin(angle) * radius))
                    line.addLine(to: CGPoint(x: middle.x + cos(angle) * (radius - long), y: middle.y + sin(angle) * (radius - long)))
                    context.stroke(line, with: .color(on ? tint : Theme.secondary.opacity(0.25)), lineWidth: max(1, radius * (tick % 6 == 0 ? 0.022 : 0.013)))
                }
                let inner = radius * 0.8
                context.stroke(Path(ellipseIn: CGRect(x: middle.x - inner, y: middle.y - inner, width: inner * 2, height: inner * 2)), with: .color(tint.opacity(0.35)), lineWidth: 1)
            }.accessibilityHidden(true)
            center
        }
    }
}
private struct GuardianRow: View {
    let vault: GuardianRecord
    @AppStorage("hideBalances") private var hidden = false
    var body: some View {
        Panel {
            HStack(spacing: 14) {
                GuardianDial(progress: vault.state == "countdown" ? Double(vault.blocksLeft) / Double(max(vault.delay, 1)) : 1, tint: vault.state == "idle" ? Theme.mint : Theme.caution) {
                    Image(systemName: vault.closed ? "checkmark" : "lock.shield").foregroundStyle(Theme.mint)
                }.frame(width: 64, height: 64)
                VStack(alignment: .leading, spacing: 4) {
                    Text(vault.name).font(Theme.headline).lineLimit(1)
                    Text(hidden ? "••• NOID" : (Amounts.format(String(vault.balance)) ?? "0") + " NOID").font(Theme.subheadline)
                    Text(GuardianWords.state(vault)).font(Theme.caption).foregroundStyle(Theme.secondary)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").foregroundStyle(Theme.secondary).accessibilityHidden(true)
            }
        }
    }
}
private struct GuardianAlarmRow: View {
    let vault: GuardianRecord
    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle.fill").font(.title2)
            VStack(alignment: .leading, spacing: 3) {
                Text(L10n.f("A withdrawal started from %@", vault.name)).font(Theme.headline)
                Text("Tap to see it and claw it back").font(Theme.footnote)
            }
            Spacer(minLength: 0); Image(systemName: "chevron.right")
        }.foregroundStyle(Color(hex: 0x1A0A04)).padding(18).background(Theme.theft, in: RoundedRectangle(cornerRadius: 16))
    }
}
enum GuardianWords {
    static func state(_ v: GuardianRecord) -> String {
        if v.closed { return L10n.t("Closed. Everything was sent out") }
        if v.pending != nil { return L10n.t("Waiting for the next block") }
        if !v.funded { return L10n.t("Empty") }
        if v.pastDeadline { return L10n.t("The check-in date has passed") }
        switch v.state {
        case "countdown": return L10n.f("Countdown: %@ left", GuardianRules.time(blocks: v.blocksLeft))
        case "ready": return L10n.t("The countdown has ended")
        default: return L10n.t("Safe")
        }
    }
    static func title(_ action: String) -> String {
        switch action {
        case "announce": return L10n.t("Countdown started")
        case "withdraw": return L10n.t("Withdrawal")
        case "instant": return L10n.t("No-wait payment")
        case "claw_back": return L10n.t("Clawed back to your safe")
        default: return L10n.t("Vault opened")
        }
    }
    static func noid(_ raw: String) -> String { (Amounts.format(raw) ?? "0") + " NOID" }
}

struct GuardianVaultScreen: View {
    let id: String
    @AppStorage(DisplayStyle.storageKey) private var appDisplayStyle = "system"
    @AppStorage("hideBalances") private var hidden = false
    @EnvironmentObject private var wallet: WalletState
    @EnvironmentObject private var node: DeviceNode
    @ObservedObject private var store = GuardianStore.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var error: String?
    @State private var working = false
    @State private var review: GuardianStore.Review?
    @State private var paying: PayKind?
    @State private var card = false
    @State private var funding = false
    @State private var removing = false
    @State private var alertsOn = true
    @State private var another = false
    @State private var after = false
    @State private var report: URL?
    enum PayKind: String, Identifiable { case withdraw, instant; var id: String { rawValue } }
    var body: some View {
        ScrollView {
            if let v = store.vault(id) {
                VStack(spacing: 18) {
                    if let alarm = v.alarm { theft(v, alarm) } else { home(v) }
                    if let error { Text(error).font(Theme.footnote).foregroundStyle(Theme.theft).frame(maxWidth: .infinity, alignment: .leading) }
                    if let notice = store.notice { Text(L10n.t(notice)).font(Theme.footnote).foregroundStyle(Theme.caution).frame(maxWidth: .infinity, alignment: .leading) }
                    history(v); details(v)
                }.padding(20).frame(maxWidth: 620).frame(maxWidth: .infinity)
            } else { Text("This vault isn't on this phone.").padding(40) }
        }
        .background(AmbientBackground()).navigationTitle(store.vault(id)?.name ?? "").navigationBarTitleDisplayMode(.inline)
        .refreshable { await check() }
        .task { alertsOn = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .authorized
            while !Task.isCancelled { if phase == .active, !working, paying == nil, review == nil { await check() }; try? await Task.sleep(for: .seconds(GuardianStore.pause(waiting: store.vault(id)?.pending != nil))) } }
        .sheet(item: $review) { r in NavigationStack { GuardianReviewView(review: r) } }
        .sheet(item: $paying) { kind in NavigationStack { GuardianPayView(id: id, kind: kind) } }
        .sheet(isPresented: $card) { NavigationStack { GuardianCardView(id: id).sheetDone() } }
        .sheet(isPresented: $funding) { NavigationStack { GuardianFundView(id: id) } }
        .sheet(isPresented: $another) { NavigationStack { GuardianSetupView(like: store.vault(id)) } }
        .sheet(isPresented: $after) { NavigationStack { GuardianAfterView().sheetDone() } }
        .confirmationDialog("Take this empty vault off the list?", isPresented: $removing, titleVisibility: .visible) {
            Button("Remove", role: .destructive) { do { try store.remove(id); dismiss() } catch { self.error = L10n.t(error.localizedDescription) } }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Keep its card if NOID could still arrive at its address.") }
    }
    private func check() async { do { try await store.refresh(id, node: node); error = nil } catch is CancellationError {} catch { self.error = L10n.t(error.localizedDescription) } }
    private func prepare(_ action: [String: Any]) {
        guard !working else { return }
        working = true; error = nil
        Task { defer { working = false }; do { review = try await store.review(id, action: action, node: node) } catch is CancellationError {} catch { self.error = L10n.t(error.localizedDescription) } }
    }
    private func clawBack(_ v: GuardianRecord) -> some View {
        Button { prepare(["action": "claw_back"]) } label: { Label(working ? "Getting it ready…" : "Claw back", systemImage: "arrow.uturn.backward") }
            .disabled(working || store.busy != nil || v.root == nil || v.pastDeadline)
    }
    private func safeIsHere(_ v: GuardianRecord) -> Bool {
        let local = wallet.localWallet
        return ((local?.accounts ?? []).map(\.address) + (local?.profiles ?? []).flatMap { [$0.address] + $0.accounts.map(\.address) }).contains(v.safe)
    }
    @ViewBuilder private func home(_ v: GuardianRecord) -> some View {
        if safeIsHere(v), v.root != nil, !v.closed { Label("Your safe's key is on this phone. A thief with this phone would get both. Keep the safe on another device or on paper only.", systemImage: "exclamationmark.triangle").font(Theme.footnote).foregroundStyle(Theme.caution) }
        let tint = v.closed ? Theme.secondary : v.state == "idle" ? Theme.mint : Theme.caution
        GuardianDial(progress: v.state == "countdown" ? Double(v.blocksLeft) / Double(max(v.delay, 1)) : 1, tint: tint) {
            VStack(spacing: 4) {
                Image(systemName: v.closed ? "checkmark.circle" : "lock.shield").font(.system(size: 30, weight: .light)).foregroundStyle(tint)
                Text(hidden ? "•••" : Amounts.format(String(v.balance)) ?? "0").font(.system(size: 30, weight: .bold, design: .rounded)).minimumScaleFactor(0.5).lineLimit(1)
                Text("NOID").font(Theme.caption).foregroundStyle(Theme.secondary)
            }.padding(.horizontal, 44)
        }.frame(width: 250, height: 250).accessibilityElement(children: .combine)
        Text(GuardianWords.state(v)).font(Theme.headline).foregroundStyle(tint).multilineTextAlignment(.center)
        if let p = v.pending {
            Panel {
                Text(GuardianWords.title(p.action)).font(Theme.subheadline.weight(.semibold))
                Text("Sent. It usually lands within a few minutes.").font(Theme.footnote).foregroundStyle(Theme.secondary)
                Button("Send again") { Task { do { try await store.sendAgain(id, node: node) } catch { self.error = L10n.t(error.localizedDescription) } } }.buttonStyle(ThemedButtonStyle()).disabled(store.busy != nil)
            }
        } else if v.closed {
            if v.events.last?.action == "claw_back" { Text("Everything is home.").font(Theme.subheadline) }
            // A picture to share after stopping a thief. It names no amount, address or person.
            if v.events.last?.action == "claw_back", v.events.contains(where: { $0.action == "announce" && !$0.mine && !v.confirmed.contains($0.txid) }) {
                Image("GuardianSaved").resizable().scaledToFit().clipShape(RoundedRectangle(cornerRadius: 14)).frame(maxWidth: 320).accessibilityLabel("Saved by Guardian. One tap brought everything home")
                ShareLink(item: Image("GuardianSaved"), preview: SharePreview(L10n.t("Saved by Guardian"), image: Image("GuardianSaved"))) { Label("Share that it worked", systemImage: "square.and.arrow.up") }.buttonStyle(ThemedButtonStyle())
                Button { after = true } label: { Label("What to do now", systemImage: "list.number") }.buttonStyle(MintButtonStyle())
            }
            Button("Take off the list") { removing = true }.buttonStyle(ThemedButtonStyle())
        } else if !v.funded {
            if !v.cardSaved { Button { card = true } label: { Label("Save the vault card first", systemImage: "doc.text") }.buttonStyle(MintButtonStyle()) }
            else if v.madeHere == true { Button { funding = true } label: { Label("Put NOID in", systemImage: "arrow.down.to.line") }.buttonStyle(MintButtonStyle()) }
            Button("Take off the list") { removing = true }.buttonStyle(ThemedButtonStyle())
        } else if v.pastDeadline {
            Text("Your phone's vault key no longer works for this vault. The person you chose can open it now, or your safe if you chose nobody.").font(Theme.footnote).foregroundStyle(Theme.secondary)
            Button { prepare(["action": "recover"]) } label: { Label(working ? "Getting it ready…" : "Open this vault", systemImage: "lock.open") }.buttonStyle(MintButtonStyle()).disabled(working || store.busy != nil)
        } else if v.root == nil {
            Text("This phone watches the vault. Use the phone that holds its key to move NOID.").font(Theme.footnote).foregroundStyle(Theme.secondary)
        } else {
            if v.state == "idle" {
                if v.clawBackOnly { Text("This vault is locked. The way out is a claw back to your safe, with no waiting.").font(Theme.subheadline).multilineTextAlignment(.center) }
                else { Button { paying = .withdraw } label: { Label("Withdraw", systemImage: "arrow.up.right") }.buttonStyle(MintButtonStyle()) }
                if v.approved != nil, v.pocketLeft != "0" { Button { paying = .instant } label: { Label("No-wait payment", systemImage: "bolt") }.buttonStyle(ThemedButtonStyle()) }
            } else if let to = v.destination {
                Panel {
                    Text("Going to").font(Theme.caption).foregroundStyle(Theme.secondary)
                    GuardianAddress(address: to)
                    Text("The address can't be changed.").font(Theme.footnote).foregroundStyle(Theme.secondary)
                }
                if v.state == "ready" { Button { paying = .withdraw } label: { Label("Finish the withdrawal", systemImage: "arrow.up.right") }.buttonStyle(MintButtonStyle()) }
            }
            clawBack(v).buttonStyle(ThemedButtonStyle())
        }
        if !v.extras.isEmpty { Text(L10n.f("%@ more deposits are at this vault's address. Claw back and withdrawals use the largest one. Claw back again to bring each of the others home.", String(v.extras.count))).font(Theme.footnote).foregroundStyle(Theme.caution) }
    }
    @ViewBuilder private func theft(_ v: GuardianRecord, _ alarm: GuardianEvent) -> some View {
        GuardianDial(progress: Double(v.blocksLeft) / Double(max(v.delay, 1)), tint: Theme.theft) {
            VStack(spacing: 4) {
                Text("Time left").font(Theme.caption).foregroundStyle(Theme.secondary)
                Text(v.state == "ready" ? L10n.t("Ended") : GuardianRules.time(blocks: v.blocksLeft)).font(.system(size: 24, weight: .bold, design: .rounded)).multilineTextAlignment(.center)
            }.padding(.horizontal, 40)
        }.frame(width: 250, height: 250).accessibilityElement(children: .combine)
        Text("Someone started a withdrawal").font(.title2.weight(.bold)).foregroundStyle(Theme.theft).multilineTextAlignment(.center)
        Text(v.state == "ready" ? "The countdown has ended, so they can take NOID at any moment. Claw back now." : "This phone didn't start it. Nothing more can leave until the countdown ends.").font(Theme.subheadline).multilineTextAlignment(.center)
        if let p = v.pending, p.action == "claw_back" {
            ProgressView(); Text("Your claw back is on its way. It usually lands within a few minutes.").font(Theme.subheadline).multilineTextAlignment(.center)
            Button("Send again") { Task { do { try await store.sendAgain(id, node: node) } catch { self.error = L10n.t(error.localizedDescription) } } }.buttonStyle(ThemedButtonStyle())
        } else if v.root == nil {
            Text("This phone can only watch. Open the phone that holds this vault's key now.").font(Theme.headline)
        } else {
            clawBack(v).font(Theme.headline).frame(maxWidth: .infinity).padding(.vertical, 18).foregroundStyle(Color(hex: 0x1A0A04)).background(Theme.theft, in: RoundedRectangle(cornerRadius: 16))
            Text(L10n.f("Everything goes to your safe, %@.", String(v.safe.prefix(8)) + "…" + String(v.safe.suffix(5)))).font(Theme.footnote).foregroundStyle(Theme.secondary)
        }
        Panel {
            Text("It would go to").font(Theme.caption).foregroundStyle(Theme.secondary)
            GuardianAddress(address: alarm.to)
        }
        Button("It was me, on another phone") {
            Task { do { _ = try await wallet.requireAuthentication(L10n.t("Confirm that you started this withdrawal"), fresh: true); try store.change(id) { $0.confirmed.append(alarm.txid) }; await check() } catch { self.error = L10n.t(error.localizedDescription) } }
        }.buttonStyle(ThemedButtonStyle())
    }
    @ViewBuilder private func history(_ v: GuardianRecord) -> some View {
        if !v.events.isEmpty {
            Panel {
                Text("History").font(Theme.headline)
                ForEach(v.events.reversed()) { e in
                    HStack(alignment: .firstTextBaseline) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(GuardianWords.title(e.action)).font(Theme.subheadline)
                            Text(L10n.f("Block %@", String(e.height))).font(Theme.caption).foregroundStyle(Theme.secondary)
                        }
                        Spacer(); Text(hidden ? "•••" : GuardianWords.noid(e.amount)).font(Theme.subheadline)
                    }.accessibilityElement(children: .combine)
                }
                // For the police or an exchange. Only there when somebody else really started a withdrawal.
                if let report { ShareLink(item: report) { Label("Theft report", systemImage: "doc.richtext") }.buttonStyle(ThemedButtonStyle()) }
            }.task(id: v.events.count + v.confirmed.count) { report = GuardianReport.facts(v) == nil ? nil : try? GuardianReport.pdf(v) }
        }
    }
    @ViewBuilder private func details(_ v: GuardianRecord) -> some View {
        let score = GuardianRules.score(v, alerts: alertsOn)
        if !v.closed {
            Panel {
                HStack { Text("Guardian score").font(Theme.headline); Spacer(); Text("\(score.value) / 100").font(Theme.headline).foregroundStyle(score.value >= 80 ? Theme.mint : Theme.caution) }
                ForEach(score.missing, id: \.self) { Label(L10n.t($0), systemImage: "circle").font(Theme.footnote).foregroundStyle(Theme.secondary) }
            }
        }
        Panel {
            Text("This vault's rules").font(Theme.headline)
            fact("It takes", L10n.t(v.lock.title))
            if v.sealed { fact("Most per withdrawal", L10n.t("Nothing. Claw back only")) }
            else { fact("Countdown", GuardianRules.time(blocks: v.delay)); fact("Most per withdrawal", GuardianWords.noid(v.cap)); fact("Smallest withdrawal", GuardianWords.noid(v.smallest)) }
            fact("No-wait payments", v.pocket == "0" ? L10n.t("Off") : L10n.f("%@ left of %@", GuardianWords.noid(v.pocketLeft), GuardianWords.noid(v.pocket)))
            fact("Always stays in", GuardianWords.noid(v.maxFee))
            fact("Check-in date", GuardianRules.date(block: v.deadline, tip: max(v.tip, 1)).formatted(date: .abbreviated, time: .omitted))
            fact("Who can open it after that", v.heir.map { String($0.prefix(8)) + "…" + String($0.suffix(5)) } ?? L10n.t("Your safe"))
            fact("Your safe", String(v.safe.prefix(8)) + "…" + String(v.safe.suffix(5)))
            Text("The network enforces these. To change them, claw back and make a new vault.").font(Theme.footnote).foregroundStyle(Theme.secondary)
        }
        Button { card = true } label: { Label("Vault card", systemImage: "doc.text") }.buttonStyle(ThemedButtonStyle())
        if v.heir != nil, v.madeHere == true, v.root != nil, !v.closed {
            Button { another = true } label: { Label("Make one for another person", systemImage: "person.2") }.buttonStyle(ThemedButtonStyle())
            Text("Each vault opens for one person. Another vault with the same rules and safe can be for someone else.").font(Theme.footnote).foregroundStyle(Theme.secondary)
        }
    }
    private func fact(_ name: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) { Text(L10n.t(name)).foregroundStyle(Theme.secondary); Spacer(); Text(value).multilineTextAlignment(.trailing) }.font(Theme.subheadline).accessibilityElement(children: .combine)
    }
}

/// One payment out of the vault. A withdrawal first sends a small payment that starts the countdown.
struct GuardianPayView: View {
    let id: String, kind: GuardianVaultScreen.PayKind
    @EnvironmentObject private var node: DeviceNode
    @ObservedObject private var store = GuardianStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var to = ""
    @State private var amount = ""
    @State private var error: String?
    @State private var working = false
    @State private var scanning = false
    @State private var review: GuardianStore.Review?
    var body: some View {
        ScrollView {
            if let v = store.vault(id) {
                let starting = kind == .withdraw && v.state == "idle"
                VStack(spacing: 18) {
                    if starting {
                        Panel {
                            Text("Send to").font(Theme.headline)
                            TextField("o1… address", text: $to, axis: .vertical).textInputAutocapitalization(.never).autocorrectionDisabled().font(.body.monospaced())
                            HStack { PasteButton(payloadType: String.self) { values in Task { @MainActor in if let found = values.first.flatMap(ScannedAddress.parse) { to = found } } }
                                Button { scanning = true } label: { Label("Scan", systemImage: "qrcode.viewfinder") }.buttonStyle(ThemedButtonStyle()) }
                        }
                        Panel {
                            Text("What happens next").font(Theme.headline)
                            Text(L10n.f("1. About %@ goes to this address now. It starts the countdown.", GuardianWords.noid(v.smallest))).font(Theme.subheadline)
                            Text(L10n.f("2. You wait %@. The address can't be changed.", GuardianRules.time(blocks: v.delay))).font(Theme.subheadline)
                            Text(L10n.f("3. You come back and send up to %@ there.", GuardianWords.noid(v.cap))).font(Theme.subheadline)
                        }
                    } else {
                        Panel {
                            Text("Going to").font(Theme.caption).foregroundStyle(Theme.secondary)
                            GuardianAddress(address: kind == .instant ? v.approved ?? "" : v.destination ?? "")
                        }
                        Panel {
                            Text("Amount").font(Theme.headline)
                            HStack { TextField("0", text: $amount).keyboardType(.decimalPad).font(.title2.weight(.semibold)); Text("NOID").foregroundStyle(Theme.secondary); Button("Most") { amount = Amounts.format(String(most(v))) ?? "" }.buttonStyle(ThemedButtonStyle()).fixedSize() }
                            Text(L10n.f("Between %@ and %@.", GuardianWords.noid(v.smallest), GuardianWords.noid(String(most(v))))).font(Theme.footnote).foregroundStyle(Theme.secondary)
                        }
                    }
                    if let error { Text(error).font(Theme.footnote).foregroundStyle(Theme.theft) }
                    Button(working ? "Getting it ready…" : "Review") { go(v, starting) }.buttonStyle(MintButtonStyle()).disabled(working || (starting ? !AddressValidator.valid(AddressValidator.cleaned(to)) : Amounts.parse(amount) == nil))
                }.padding(20).frame(maxWidth: 620).frame(maxWidth: .infinity)
            }
        }.background(AmbientBackground()).navigationTitle(kind == .instant ? "No-wait payment" : "Withdraw").navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        .sheet(isPresented: $scanning) { AddressScanner { to = $0 } }
        .sheet(item: $review, onDismiss: { if store.vault(id)?.pending != nil { dismiss() } }) { r in NavigationStack { GuardianReviewView(review: r) } }
    }
    /// The fee and the amount that must stay in are left out, so "Most" always goes through.
    private func most(_ v: GuardianRecord) -> UInt64 {
        let keep = (UInt64(v.maxFee) ?? 0) * 2
        let room = v.balance > keep ? v.balance - keep : 0
        return min(kind == .instant ? UInt64(v.pocketLeft) ?? 0 : UInt64(v.cap) ?? 0, UInt64(v.cap) ?? 0, room)
    }
    private func go(_ v: GuardianRecord, _ starting: Bool) {
        working = true; error = nil
        var action: [String: Any] = ["action": starting ? "announce" : kind == .instant ? "instant" : "withdraw"]
        if starting { action["to"] = AddressValidator.cleaned(to) } else { action["amount"] = Amounts.parse(amount) ?? "0"; if kind == .withdraw { action["to"] = v.destination ?? "" } }
        let asked = action
        Task { defer { working = false }; do { review = try await store.review(id, action: asked, node: node) } catch { self.error = L10n.t(error.localizedDescription) } }
    }
}

struct GuardianReviewView: View {
    let review: GuardianStore.Review
    @EnvironmentObject private var wallet: WalletState
    @EnvironmentObject private var node: DeviceNode
    @ObservedObject private var store = GuardianStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var error: String?
    @State private var code = ""
    private var asks: Bool { store.needsCode(review) }
    private var title: String { review.action == "claw_back" ? "Claw back" : review.action == "announce" ? "Start the countdown" : review.action == "recover" ? "Open this vault" : "Approve payment" }
    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                Text(GuardianWords.noid(review.amount)).font(.system(size: 34, weight: .bold, design: .rounded)).minimumScaleFactor(0.5).lineLimit(1).padding(.top, 10)
                Panel {
                    Text(review.action == "claw_back" ? "To your safe" : "To").font(Theme.caption).foregroundStyle(Theme.secondary)
                    GuardianAddress(address: review.to)
                    Divider()
                    HStack { Text("Network fee").foregroundStyle(Theme.secondary); Spacer(); Text(GuardianWords.noid(review.fee)) }.font(Theme.subheadline)
                    HStack { Text("Left in the vault").foregroundStyle(Theme.secondary); Spacer(); Text(GuardianWords.noid(review.left)) }.font(Theme.subheadline)
                }
                if review.action == "announce" { Text("You can still claw everything else back until the withdrawal lands. This first payment can't come back.").font(Theme.footnote).foregroundStyle(Theme.secondary) }
                if review.action == "claw_back" { Text("This closes the vault.").font(Theme.footnote).foregroundStyle(Theme.secondary) }
                if asks {
                    Panel {
                        Text("Vault code").font(Theme.subheadline.weight(.semibold))
                        TextField("8 groups from your paper", text: $code, axis: .vertical).textInputAutocapitalization(.never).autocorrectionDisabled().font(.body.monospaced()).privacySensitive()
                    }
                }
                if let error { Text(error).font(Theme.footnote).foregroundStyle(Theme.theft) }
                if let busy = store.busy { ProgressView(L10n.t(busy)) }
                Button(L10n.t(title)) { approve() }.buttonStyle(MintButtonStyle()).disabled(store.busy != nil || store.vault(review.vault)?.pending?.txid == review.id || (asks && GuardianCode.clean(code) == nil))
            }.padding(20).frame(maxWidth: 620).frame(maxWidth: .infinity)
        }.background(AmbientBackground()).navigationTitle(L10n.t(title)).navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button(store.vault(review.vault)?.pending?.txid == review.id ? "Close" : "Cancel") { dismiss() }.disabled(store.busy != nil) } }
        .interactiveDismissDisabled(store.busy != nil)
    }
    private func approve() {
        error = nil
        Task { do { try await store.approve(review, code: asks ? code : nil, wallet: wallet, node: node); code = ""; dismiss() } catch is CancellationError {} catch { self.error = L10n.t(error.localizedDescription) } }
    }
}

/// Funding is an ordinary payment from this wallet, with the vault's address and the amount locked.
struct GuardianFundView: View {
    let id: String
    @ObservedObject private var store = GuardianStore.shared
    @State private var proven = false
    @State private var error: String?
    var body: some View {
        if !proven {
            VStack(spacing: 14) { if let error { Text(error).font(Theme.subheadline).foregroundStyle(Theme.theft).multilineTextAlignment(.center) } else { ProgressView() } }
                .padding(30).frame(maxWidth: .infinity, maxHeight: .infinity).background(AmbientBackground()).sheetDone()
                .task { do { try await store.proveBeforeFunding(id); proven = true } catch { self.error = L10n.t(error.localizedDescription) } }
        } else if let v = store.vault(id) { SendView(initialRecipient: v.address, initialAmount: Amounts.format(v.planned ?? "") ?? "", returnsHome: false, fixedAmount: true, fixedRecipient: true).sheetDone() }
    }
}

/// A whole address in groups of four, so a line break can never look like a character of it. Hold to copy it exactly.
struct GuardianAddress: View {
    let address: String
    static func grouped(_ a: String) -> String { let c = Array(a); return stride(from: 0, to: c.count, by: 4).map { String(c[$0..<min($0 + 4, c.count)]) }.joined(separator: " ") }
    var body: some View {
        Text(verbatim: Self.grouped(address)).font(.footnote.monospaced()).lineSpacing(3).accessibilityLabel(Text(verbatim: address))
            .contextMenu { Button { UIPasteboard.general.string = address } label: { Label("Copy", systemImage: "doc.on.doc") } }
    }
}
