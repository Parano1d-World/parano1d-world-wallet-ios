import SwiftUI

/// Screens for vaults that pay people: the list on the Guardian page, set-up, a vault's own page, and its card.
struct PaySection: View {
    @EnvironmentObject private var wallet: WalletState
    @ObservedObject private var store = PayStore.shared
    @State private var setup = false
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Pay people from a vault").font(Theme.headline).padding(.top, 10).accessibilityAddTraits(.isHeader)
            Text("Allowance, payroll, a family trust or a time capsule. The network keeps the schedule.").font(Theme.footnote).foregroundStyle(Theme.secondary)
            ForEach(store.vaults) { v in NavigationLink { PayVaultScreen(id: v.id) } label: { PayRow(vault: v) }.buttonStyle(.plain) }
            Button { setup = true } label: { Label("New payment vault", systemImage: "person.2") }.buttonStyle(ThemedButtonStyle()).disabled(wallet.localWallet?.recoveryVerified != true)
        }.frame(maxWidth: .infinity, alignment: .leading)
        .sheet(isPresented: $setup) { NavigationStack { PaySetupView() } }
    }
}
private struct PayRow: View {
    let vault: PayRecord
    @AppStorage("hideBalances") private var hidden = false
    var body: some View {
        Panel(accent: PayWords.ready(vault)) {
            HStack(spacing: 14) {
                GuardianDial(progress: PayWords.progress(vault), tint: PayWords.ready(vault) ? Theme.mint : Theme.caution) { Image(systemName: vault.closed ? "checkmark" : vault.kind.icon).foregroundStyle(Theme.caution) }.frame(width: 64, height: 64)
                VStack(alignment: .leading, spacing: 4) {
                    Text(vault.name).font(Theme.headline).lineLimit(1)
                    Text(hidden ? "••• NOID" : GuardianWords.noid(String(vault.balance))).font(Theme.subheadline)
                    Text(PayWords.state(vault)).font(Theme.caption).foregroundStyle(Theme.secondary)
                }
                Spacer(minLength: 0); Image(systemName: "chevron.right").foregroundStyle(Theme.secondary).accessibilityHidden(true)
            }
        }
    }
}
enum PayWords {
    static func day(_ block: UInt64, _ v: PayRecord) -> String { GuardianRules.date(block: block, tip: max(v.tip, 1), now: v.checked ?? Date()).formatted(date: .abbreviated, time: .omitted) }
    /// Something this phone can do right now.
    static func ready(_ v: PayRecord) -> Bool {
        guard v.funded, !v.closed, v.pending == nil else { return false }
        return v.role == .receiver ? v.may == "collect" || (v.kind == .capsule && v.may == "close") : v.role == .funder && v.may == "close" && v.kind != .trust && v.kind != .capsule
    }
    /// A full dial means a payment is ready.
    static func progress(_ v: PayRecord) -> Double {
        guard v.funded, !v.closed else { return v.closed ? 1 : 0 }
        if v.may == "collect" { return 1 }
        let goal = v.kind == .capsule || (v.kind == .trust && !v.past) ? v.date : v.due, start = goal == v.due ? goal - min(goal, v.period) : min(v.tip, goal)
        guard goal > v.tip, goal > start else { return 1 }
        return goal == v.date && v.kind != .allowance && v.kind != .salary ? 0.12 : Double(v.tip - min(v.tip, start)) / Double(goal - start)
    }
    static func state(_ v: PayRecord) -> String {
        if v.closed { return L10n.t("Finished") }
        if v.pending != nil { return L10n.t("Waiting for the next block") }
        if !v.funded { return L10n.t("Empty") }
        switch v.kind {
        case .capsule: return v.past ? L10n.t("Ready to open") : L10n.f("Opens about %@", day(v.date, v))
        case .trust: if !v.past { return L10n.f("Starts paying about %@", day(v.date, v)) }
        default: if v.past { return L10n.t("Ended. What is left goes back") } }
        return v.may == "collect" ? L10n.t("A payment is ready") : L10n.f("Next payment about %@", day(v.due, v))
    }
}
struct PayVaultScreen: View {
    let id: String
    @AppStorage(DisplayStyle.storageKey) private var appDisplayStyle = "system"
    @AppStorage("hideBalances") private var hidden = false
    @EnvironmentObject private var wallet: WalletState
    @EnvironmentObject private var node: DeviceNode
    @ObservedObject private var store = PayStore.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var error: String?
    @State private var working = false
    @State private var review: PayStore.Review?
    @State private var card = false
    @State private var funding = false
    @State private var removing = false
    @State private var again = false
    @State private var record: URL?
    var body: some View {
        ScrollView {
            if let v = store.vault(id) {
                VStack(spacing: 18) {
                    GuardianDial(progress: PayWords.progress(v), tint: v.closed ? Theme.secondary : PayWords.ready(v) ? Theme.mint : Theme.caution) {
                        VStack(spacing: 4) {
                            Image(systemName: v.closed ? "checkmark.circle" : v.kind.icon).font(.system(size: 30, weight: .light)).foregroundStyle(Theme.caution)
                            Text(hidden ? "•••" : Amounts.format(String(v.balance)) ?? "0").font(.system(size: 30, weight: .bold, design: .rounded)).minimumScaleFactor(0.5).lineLimit(1)
                            Text("NOID").font(Theme.caption).foregroundStyle(Theme.secondary)
                        }.padding(.horizontal, 44)
                    }.frame(width: 250, height: 250).accessibilityElement(children: .combine)
                    Text(PayWords.state(v)).font(Theme.headline).multilineTextAlignment(.center)
                    actions(v)
                    if let error { Text(error).font(Theme.footnote).foregroundStyle(Theme.theft).frame(maxWidth: .infinity, alignment: .leading) }
                    if let notice = store.notice { Text(L10n.t(notice)).font(Theme.footnote).foregroundStyle(Theme.caution).frame(maxWidth: .infinity, alignment: .leading) }
                    history(v); rules(v)
                }.padding(20).frame(maxWidth: 620).frame(maxWidth: .infinity)
            } else { Text("This vault isn't on this phone.").padding(40) }
        }
        .background(AmbientBackground()).navigationTitle(store.vault(id)?.name ?? "").navigationBarTitleDisplayMode(.inline)
        .refreshable { await check() }
        .task { while !Task.isCancelled { if phase == .active, !working, review == nil { await check() }; try? await Task.sleep(for: .seconds(GuardianStore.pause(waiting: store.vault(id)?.pending != nil))) } }
        .sheet(item: $review) { r in NavigationStack { PayReviewView(review: r) } }
        .sheet(isPresented: $card) { NavigationStack { PayCardView(id: id).sheetDone() } }
        .sheet(isPresented: $funding) { NavigationStack { PayFundView(id: id) } }
        .sheet(isPresented: $again) { NavigationStack { PaySetupView(like: store.vault(id)) } }
        .confirmationDialog("Take this empty vault off the list?", isPresented: $removing, titleVisibility: .visible) {
            Button("Remove", role: .destructive) { do { try store.remove(id); dismiss() } catch { self.error = L10n.t(error.localizedDescription) } }
            Button("Cancel", role: .cancel) {}
        }
    }
    private func check() async { do { try await store.refresh(id, node: node); error = nil } catch is CancellationError {} catch { self.error = L10n.t(error.localizedDescription) } }
    private func prepare(close: Bool) {
        guard !working else { return }; working = true; error = nil
        Task { defer { working = false }; do { review = try await store.review(id, close: close, node: node) } catch is CancellationError {} catch { self.error = L10n.t(error.localizedDescription) } }
    }
    private func main(_ title: String, icon: String, close: Bool) -> some View {
        Button { prepare(close: close) } label: { Label(working ? L10n.t("Getting it ready…") : title, systemImage: icon) }.buttonStyle(MintButtonStyle()).disabled(working || store.busy != nil)
    }
    @ViewBuilder private func actions(_ v: PayRecord) -> some View {
        if v.pending != nil {
            Panel { Text("Sent. It usually lands within a few minutes.").font(Theme.footnote).foregroundStyle(Theme.secondary)
                Button("Send again") { Task { do { try await store.sendAgain(id, node: node) } catch { self.error = L10n.t(error.localizedDescription) } } }.buttonStyle(ThemedButtonStyle()).disabled(store.busy != nil) }
        } else if v.closed {
            if v.role == .funder { Button { again = true } label: { Label("Set it up again", systemImage: "arrow.clockwise") }.buttonStyle(MintButtonStyle()) }
            Button("Take off the list") { removing = true }.buttonStyle(ThemedButtonStyle())
        } else if !v.funded {
            if v.madeHere {
                if !v.cardSent { Button { card = true } label: { Label("Send them the card first", systemImage: "square.and.arrow.up") }.buttonStyle(MintButtonStyle()) }
                else if v.events.isEmpty { Button { funding = true } label: { Label("Put NOID in", systemImage: "arrow.down.to.line") }.buttonStyle(MintButtonStyle()) }
            } else { Text("Nothing has arrived in this vault yet.").font(Theme.footnote).foregroundStyle(Theme.secondary) }
            Button("Take off the list") { removing = true }.buttonStyle(ThemedButtonStyle())
        } else {
            switch v.role {
            case .receiver:
                if v.may == "collect" {
                    if v.isLastPiece { main(L10n.t("Collect the last piece"), icon: "checkmark.seal", close: true) }
                    else if v.paymentsLeft > 0 || v.kind == .trust { main(L10n.f("Collect %@", GuardianWords.noid(v.payment)), icon: "arrow.down.circle", close: false) }
                    else { Text("There isn't enough left for another whole payment.").font(Theme.footnote).foregroundStyle(Theme.secondary) }
                } else if v.kind == .capsule, v.may == "close" { main(L10n.t("Open the time capsule"), icon: "gift", close: true) }
                if v.kind == .salary, !v.past { Text(L10n.f("Collect everything before about %@. After that, what is left goes back.", PayWords.day(v.date, v))).font(Theme.footnote).foregroundStyle(Theme.caution).multilineTextAlignment(.center) }
            case .funder:
                if v.kind == .trust, v.may == "close" {
                    main(L10n.t("Take it all back to your safe"), icon: "arrow.uturn.backward", close: true)
                    Text(L10n.f("You can do this until about %@. To start the time again, take it back and make a new one.", PayWords.day(v.date, v))).font(Theme.footnote).foregroundStyle(Theme.secondary).multilineTextAlignment(.center)
                } else if v.kind != .trust, v.kind != .capsule, v.may == "close" {
                    main(L10n.t("Take back what is left"), icon: "arrow.uturn.backward", close: true)
                    Button { again = true } label: { Label("Set it up again", systemImage: "arrow.clockwise") }.buttonStyle(ThemedButtonStyle())
                } else if v.kind != .capsule { Text("They collect each payment from their own phone.").font(Theme.footnote).foregroundStyle(Theme.secondary) }
            case .watch: Text("This phone only watches this vault.").font(Theme.footnote).foregroundStyle(Theme.secondary)
            }
        }
    }
    @ViewBuilder private func history(_ v: PayRecord) -> some View {
        if !v.events.isEmpty {
            Panel {
                Text("History").font(Theme.headline)
                ForEach(v.events.reversed()) { e in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack { Text(e.to == v.receiver ? "Paid" : "Returned").font(Theme.subheadline.weight(.semibold)); Spacer(); Text(hidden ? "•••" : GuardianWords.noid(e.amount)).font(Theme.subheadline) }
                        Text(L10n.f("about %@ · block %@", PayWords.day(e.height, v), String(e.height))).font(Theme.caption).foregroundStyle(Theme.secondary)
                    }.accessibilityElement(children: .combine)
                }
                if let record { ShareLink(item: record) { Label("Payment record (PDF)", systemImage: "doc.text") }.buttonStyle(ThemedButtonStyle()) }
            }.task(id: v.events.count) { record = try? PayStatement.pdf(v) }
        }
    }
    private func fact(_ name: String, _ value: String) -> some View { HStack(alignment: .firstTextBaseline) { Text(L10n.t(name)).foregroundStyle(Theme.secondary); Spacer(); Text(value).multilineTextAlignment(.trailing) }.font(Theme.subheadline).accessibilityElement(children: .combine) }
    @ViewBuilder private func rules(_ v: PayRecord) -> some View {
        Panel {
            Text("This vault's rules").font(Theme.headline)
            if v.kind != .capsule {
                fact("Each payment", hidden ? "•••" : GuardianWords.noid(v.payment)); fact("How often", PayRules.every(v.period)); fact("Paid so far", String(v.paid))
                if v.funded { fact("Payments left", L10n.f("about %@", String(v.paymentsLeft))) }
            }
            fact(v.kind == .trust ? "Starts paying" : v.kind == .capsule ? "Opens" : "Ends", L10n.f("about %@", PayWords.day(v.date, v)))
            Text("Only they can be paid").font(Theme.caption).foregroundStyle(Theme.secondary); GuardianAddress(address: v.receiver)
            if v.kind != .capsule { Text(v.kind == .trust ? "If you take it back, it goes to" : "At the end, what is left goes to").font(Theme.caption).foregroundStyle(Theme.secondary); GuardianAddress(address: v.back) }
            Text("The network enforces these. Nobody can change them, not even us.").font(Theme.footnote).foregroundStyle(Theme.secondary)
        }
        Button { card = true } label: { Label("Vault card", systemImage: "doc.text") }.buttonStyle(ThemedButtonStyle())
    }
}
struct PayReviewView: View {
    let review: PayStore.Review
    @EnvironmentObject private var wallet: WalletState
    @EnvironmentObject private var node: DeviceNode
    @ObservedObject private var store = PayStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var error: String?
    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                Text(GuardianWords.noid(review.amount)).font(.system(size: 34, weight: .bold, design: .rounded)).minimumScaleFactor(0.5).lineLimit(1).padding(.top, 10)
                Panel {
                    Text("To").font(Theme.caption).foregroundStyle(Theme.secondary); GuardianAddress(address: review.to); Divider()
                    HStack { Text("Network fee").foregroundStyle(Theme.secondary); Spacer(); Text(GuardianWords.noid(review.fee)) }.font(Theme.subheadline)
                    HStack { Text("Left in the vault").foregroundStyle(Theme.secondary); Spacer(); Text(GuardianWords.noid(review.left)) }.font(Theme.subheadline)
                }
                Text(review.close ? "This closes the vault." : "The vault pays the network fee.").font(Theme.footnote).foregroundStyle(Theme.secondary)
                if let error { Text(error).font(Theme.footnote).foregroundStyle(Theme.theft) }
                if let busy = store.busy { ProgressView(L10n.t(busy)) }
                Button("Approve") { error = nil; Task { do { try await store.approve(review, wallet: wallet, node: node); dismiss() } catch is CancellationError {} catch { self.error = L10n.t(error.localizedDescription) } } }
                    .buttonStyle(MintButtonStyle()).disabled(store.busy != nil || store.vault(review.vault)?.pending?.txid == review.id)
            }.padding(20).frame(maxWidth: 620).frame(maxWidth: .infinity)
        }.background(AmbientBackground()).navigationTitle("Review").navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button(store.vault(review.vault)?.pending?.txid == review.id ? "Close" : "Cancel") { dismiss() }.disabled(store.busy != nil) } }
        .interactiveDismissDisabled(store.busy != nil)
    }
}
struct PayFundView: View {
    let id: String
    @ObservedObject private var store = PayStore.shared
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
struct PayCardView: View {
    let id: String
    @ObservedObject private var store = PayStore.shared
    @State private var file: URL?
    @State private var error: String?
    var body: some View {
        ScrollView {
            if let v = store.vault(id) {
                VStack(spacing: 18) {
                    Panel(accent: true) { HStack(spacing: 14) { Image(systemName: v.kind.icon).font(.title2).foregroundStyle(Theme.caution); VStack(alignment: .leading, spacing: 3) { Text(v.name).font(Theme.headline); Text(L10n.t(v.kind.title)).font(Theme.footnote).foregroundStyle(Theme.secondary) } } }
                    if let picture = GuardianCardFile.qr(PayRules.card(v)) { Image(uiImage: picture).interpolation(.none).resizable().scaledToFit().padding(16).background(Color.white, in: RoundedRectangle(cornerRadius: 16)).frame(maxWidth: 320).accessibilityLabel("Vault card QR code") }
                    Text("They need this card to collect").font(Theme.headline).multilineTextAlignment(.center)
                    Text("In Parano1d World Wallet they choose Guardian Vault, then Add a vault from its card. No key is on it. Keep a copy yourself too.").font(Theme.subheadline).foregroundStyle(Theme.secondary).multilineTextAlignment(.center)
                    if let file { ShareLink(item: file) { Label("Send the card", systemImage: "square.and.arrow.up") }.buttonStyle(MintButtonStyle()) }
                    if let error { Text(error).font(Theme.footnote).foregroundStyle(Theme.theft) }
                    if !v.cardSent { Button("They have it, and so do I") { do { try store.change(v.id) { $0.cardSent = true } } catch { self.error = L10n.t(error.localizedDescription) } }.buttonStyle(ThemedButtonStyle()) }
                }.padding(20).frame(maxWidth: 620).frame(maxWidth: .infinity)
                .task(id: v.opening) {
                    let url = FileManager.default.temporaryDirectory.appendingPathComponent("Payment-vault-card.txt")
                    do { try (L10n.t("Payment vault card. In Parano1d World Wallet choose Guardian Vault, then Add a vault from its card.") + "\n" + PayRules.card(v) + "\n").write(to: url, atomically: true, encoding: .utf8); file = url } catch { self.error = L10n.t(error.localizedDescription) }
                }
            }
        }.background(AmbientBackground()).navigationTitle("Vault card").navigationBarTitleDisplayMode(.inline)
    }
}
/// One page per question, then a page that says plainly what can and can't happen. Nothing is made before it.
struct PaySetupView: View {
    enum Step { case kind, who, pay, date, safe, review, done }
    var like: PayRecord? = nil
    @AppStorage(DisplayStyle.storageKey) private var appDisplayStyle = "system"
    @EnvironmentObject private var wallet: WalletState
    @EnvironmentObject private var node: DeviceNode
    @ObservedObject private var store = PayStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var path: [Step] = [.kind]
    @State private var d = PayRules.Draft()
    @State private var amount = ""
    @State private var count = "12"
    @State private var error: String?
    @State private var working = false
    @State private var scanning: Target?
    @State private var made: String?
    enum Target: String, Identifiable { case receiver, back; var id: String { rawValue } }
    private var step: Step { path.last ?? .kind }
    private var draft: PayRules.Draft { var x = d; x.payment = UInt64(Amounts.parse(amount) ?? "") ?? 0; x.count = UInt64(count) ?? 0; x.receiver = AddressValidator.cleaned(d.receiver); x.back = AddressValidator.cleaned(d.back); x.name = d.name.trimmingCharacters(in: .whitespacesAndNewlines); return x }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) { page; if let error { Text(error).font(Theme.footnote).foregroundStyle(Theme.theft) } }.padding(20).frame(maxWidth: 620).frame(maxWidth: .infinity)
        }.id(step).scrollDismissesKeyboard(.interactively)
        .background(AmbientBackground()).navigationTitle("New payment vault").navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .cancellationAction) { if step == .done { EmptyView() } else if path.count > 1 { Button { error = nil; path.removeLast() } label: { Label("Back", systemImage: "chevron.left") } } else { Button("Cancel") { dismiss() } } } }
        .interactiveDismissDisabled(path.count > 1)
        .onChange(of: wallet.locked) { _, locked in if locked { dismiss() } }
        .sheet(item: $scanning) { t in AddressScanner { if t == .receiver { d.receiver = $0 } else { d.back = $0 } } }
        .onAppear { if let like, d.receiver.isEmpty { d.kind = like.kind; d.name = like.name; d.receiver = like.receiver; if like.kind == .trust { d.back = like.back }; amount = Amounts.format(like.payment) ?? ""; d.periodDays = max(1, like.period * GuardianRules.blockSeconds / 86_400) } }
    }
    private func go(_ s: Step) { error = nil; path.append(s) }
    private func heading(_ a: String, _ b: String) -> some View { VStack(alignment: .leading, spacing: 8) { Text(L10n.t(a)).font(.title2.weight(.bold)).accessibilityAddTraits(.isHeader); Text(L10n.t(b)).font(Theme.subheadline).foregroundStyle(Theme.secondary) } }
    private func next(_ ready: Bool, _ title: String = "Next", _ act: @escaping () -> Void) -> some View { Button(L10n.t(title), action: act).buttonStyle(MintButtonStyle()).disabled(!ready) }
    private func pick(_ title: String, on: Bool, _ act: @escaping () -> Void) -> some View { Button(action: act) { HStack { Text(title); Spacer(); Image(systemName: on ? "checkmark.circle.fill" : "circle").foregroundStyle(on ? Theme.mint : Theme.secondary) }.contentShape(Rectangle()).padding(.vertical, 6) }.buttonStyle(.plain).accessibilityAddTraits(on ? .isSelected : []) }
    private func address(_ text: Binding<String>, _ target: Target) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("o1… address", text: text, axis: .vertical).textInputAutocapitalization(.never).autocorrectionDisabled().font(.body.monospaced())
            HStack { PasteButton(payloadType: String.self) { v in Task { @MainActor in if let found = v.first.flatMap(ScannedAddress.parse) { text.wrappedValue = found } } }
                Button { scanning = target } label: { Label("Scan", systemImage: "qrcode.viewfinder") }.buttonStyle(ThemedButtonStyle()).fixedSize() }
        }
    }
    private func can(_ icon: String, _ title: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 14) { Image(systemName: icon).font(.system(size: 20)).foregroundStyle(icon == "xmark.circle" ? Theme.caution : Theme.mint).frame(width: 28).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) { Text(title).font(Theme.subheadline.weight(.semibold)); Text(text).font(Theme.footnote).foregroundStyle(Theme.secondary) } }.accessibilityElement(children: .combine)
    }
    @ViewBuilder private var page: some View {
        switch step {
        case .kind:
            heading("Who do you want to take care of?", "Each vault pays one person. Make one for each person you pay.")
            ForEach(PayKind.allCases) { k in Button { d.kind = k; if k == .salary { d.now = false }; go(.who) } label: {
                Panel(accent: like?.kind == k) { HStack(spacing: 14) { Image(systemName: k.icon).font(.title2).foregroundStyle(Theme.caution).frame(width: 34); VStack(alignment: .leading, spacing: 4) { Text(L10n.t(k.title)).font(Theme.headline); Text(L10n.t(k.detail)).font(Theme.footnote).foregroundStyle(Theme.secondary) }; Spacer(minLength: 0); Image(systemName: "chevron.right").foregroundStyle(Theme.secondary) } }
            }.buttonStyle(.plain) }
        case .who:
            heading("Who gets paid?", "They collect with their own wallet. Check the address with them in person or on a call.")
            Panel { TextField("Name for this vault", text: $d.name); Divider(); address($d.receiver, .receiver) }
            Label("Use an address from their own wallet, never an exchange. An exchange can't collect from a vault.", systemImage: "exclamationmark.triangle").font(Theme.footnote).foregroundStyle(Theme.caution)
            next(AddressValidator.valid(draft.receiver) && !draft.name.isEmpty) { if PayRules.mine(wallet).contains(draft.receiver) { error = L10n.t("That address is in this wallet. Choose someone else's.") } else { go(d.kind == .capsule ? .date : .pay) } }
        case .pay:
            heading("How much, and how often?", "Every payment is exactly this amount.")
            Panel { HStack { TextField("0", text: $amount).keyboardType(.decimalPad).font(.system(size: 32, weight: .bold, design: .rounded)); Text("NOID").foregroundStyle(Theme.secondary) } }
            Panel { ForEach([UInt64(7), 14, 30], id: \.self) { n in pick(n == 7 ? L10n.t("Every week") : n == 14 ? L10n.t("Every 2 weeks") : L10n.t("Every 30 days"), on: d.periodDays == n) { d.periodDays = n } } }
            Panel { HStack { Text("How many payments"); Spacer(); TextField("12", text: $count).keyboardType(.numberPad).multilineTextAlignment(.trailing).frame(width: 90) } }
            if d.kind != .trust { Panel { Text("First payment").font(Theme.subheadline.weight(.semibold)); pick(L10n.t("As soon as the NOID is in"), on: d.now) { d.now = true }; pick(L10n.t("After one full period"), on: !d.now) { d.now = false } } }
            next(draft.payment > 0 && draft.count > 0) { if d.kind != .trust, case .failure(let e) = PayRules.terms(draft, tip: node.verifiedHeight ?? 0) { error = L10n.t(e.message) } else { go(d.kind == .trust ? .date : .review) } }
        case .date:
            heading(d.kind == .trust ? "When should it start paying them?" : "When should it open?", d.kind == .trust ? "Until this date you can take everything back. To keep putting it off, take it back and make a new one before then." : "Nobody can open it before this date. You can't take it back.")
            Panel { DatePicker("Date", selection: $d.date, in: Date().addingTimeInterval(86_400 * 1.5)...Date().addingTimeInterval(86_400 * 366 * 29), displayedComponents: .date).datePickerStyle(.graphical) }
            if d.kind == .capsule { Panel { Text("How much goes in?").font(Theme.subheadline.weight(.semibold)); HStack { TextField("0", text: $amount).keyboardType(.decimalPad).font(.system(size: 32, weight: .bold, design: .rounded)); Text("NOID").foregroundStyle(Theme.secondary) } } }
            Text("The network counts blocks, not days, so the real day can be earlier or later. The further away it is, the more it can drift.").font(Theme.footnote).foregroundStyle(Theme.secondary)
            next(draft.payment > 0) { if case .failure(let e) = PayRules.terms(draft, tip: node.verifiedHeight ?? 0) { error = L10n.t(e.message) } else { go(d.kind == .trust ? .safe : .review) } }
        case .safe:
            heading("Where should it go if you take it back?", "Use an address whose key is not on this phone, such as your paper safe. Then a thief with this phone gets nothing.")
            Panel { address($d.back, .back) }
            next(AddressValidator.valid(draft.back)) { if PayRules.mine(wallet).contains(draft.back) { error = L10n.t("That address is on this phone. Choose one whose key is kept somewhere else.") } else if draft.back == draft.receiver { error = L10n.t("That is the person you are paying. Choose your own safe.") } else { go(.review) } }
        case .review: reviewPage
        case .done:
            if let made, let v = store.vault(made) {
                heading("Your vault is ready", "Two steps left: send them the card, then put the NOID in.")
                NavigationLink { PayCardView(id: made) } label: { Label(v.cardSent ? "Card sent" : "1. Send them the card", systemImage: v.cardSent ? "checkmark.circle.fill" : "square.and.arrow.up") }.buttonStyle(MintButtonStyle())
                NavigationLink { PayFundView(id: made) } label: { Label("2. Put NOID in", systemImage: "arrow.down.to.line") }.buttonStyle(ThemedButtonStyle()).disabled(!v.cardSent)
                Button("Later") { dismiss() }.buttonStyle(ThemedButtonStyle())
            }
        }
    }
    @ViewBuilder private var reviewPage: some View {
        let x = draft, pay = GuardianWords.noid(String(x.payment)), result = PayRules.terms(x, tip: node.verifiedHeight ?? 0)
        heading("What can happen", "Read this once. The network enforces it, and nobody can change it later.")
        switch result {
        case .failure(let e): Text(L10n.t(e.message)).font(Theme.footnote).foregroundStyle(Theme.theft)
        case .success(let t):
            let end = GuardianRules.date(block: t.date, tip: node.verifiedHeight ?? 1).formatted(date: .long, time: .omitted), lock = x.kind == .capsule ? x.payment : t.count * (t.payment + PayRules.maxFee) + PayRules.maxFee
            Panel(accent: true) {
                Text(x.name).font(Theme.headline)
                Text(x.kind == .capsule ? L10n.f("%@, opens about %@", pay, end) : L10n.f("%@ %@, %@ payments", pay, PayRules.every(t.period), String(t.count))).font(Theme.subheadline)
                Divider(); HStack { Text("Goes in now"); Spacer(); Text(GuardianWords.noid(String(lock))).fontWeight(.semibold) }.font(Theme.subheadline)
                if x.kind != .capsule { Text("This includes room for every network fee. What the fees don't use isn't lost.").font(Theme.footnote).foregroundStyle(Theme.secondary) }
                GuardianAddress(address: x.receiver)
            }
            Panel {
                switch x.kind {
                case .allowance:
                    can("checkmark.circle", L10n.t("They collect each payment"), L10n.t("Only they can, and only to that address. A late payment moves the next one later."))
                    can("arrow.uturn.backward", L10n.t("The rest comes back to you"), L10n.f("From about %@ you can take back what is left.", end))
                    can("xmark.circle", L10n.t("You can't stop it early"), L10n.f("Until about %@ you can't pause it or take it back. Use fewer payments if you're not sure.", end))
                case .salary:
                    can("checkmark.circle", L10n.t("They collect each payday"), L10n.t("Missed pay stays owed. They can collect it one payment at a time."))
                    can("arrow.uturn.backward", L10n.t("The rest comes back to you"), L10n.f("From about %@, 30 days after the last payday, you can take back what wasn't collected.", end))
                    can("xmark.circle", L10n.t("You can't stop it early"), L10n.f("Until about %@ you can't pause it or take it back. Use fewer payments if you're not sure.", end))
                case .trust:
                    can("arrow.uturn.backward", L10n.t("You can take it all back"), L10n.f("Any time until about %@. It goes to your safe and nowhere else.", end))
                    can("checkmark.circle", L10n.t("Then it pays them on schedule"), L10n.t("They collect one payment at a time, never the whole amount."))
                    can("xmark.circle", L10n.t("After the date it is theirs"), L10n.t("You can't take it back once it starts paying."))
                case .capsule:
                    can("checkmark.circle", L10n.t("They open it on the date"), L10n.t("Everything goes to that one address."))
                    can("xmark.circle", L10n.t("It can't be undone"), L10n.t("You can't open it, move it or take it back. If they lose their wallet's key, the NOID is gone."))
                }
                can("key", L10n.t("Stolen keys can't redirect it"), L10n.t("The vault can't pay any other address, whoever signs."))
            }
            next(!working, working ? "Making your vault…" : "Create vault") {
                working = true; error = nil
                Task { defer { working = false }; do { let id = try await store.create(x, wallet: wallet, tip: node.verifiedHeight ?? 0); made = id; path = [.done] } catch is CancellationError {} catch { self.error = L10n.t(error.localizedDescription) } }
            }
            Text("Making it is free. No NOID moves yet.").font(Theme.footnote).foregroundStyle(Theme.secondary)
        }
    }
}
