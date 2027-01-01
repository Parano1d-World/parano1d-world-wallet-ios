import SwiftUI

/// Setting up a Guardian vault. A preset goes straight to "Your limits", already filled in; "Set my own" asks one
/// question per page with nothing chosen for the person. Both end on the same page, and nothing is made before it.
struct GuardianSetupView: View {
    enum Step: Int { case preset, wait, cap, checkIn, amount, lock, code, safe, paper, heir, limits, done }
    @AppStorage(DisplayStyle.storageKey) private var appDisplayStyle = "system"
    @EnvironmentObject private var wallet: WalletState
    @EnvironmentObject private var node: DeviceNode
    @ObservedObject private var store = GuardianStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var path: [Step] = [.preset]
    @State private var preset: GuardianRules.Preset?
    @State private var hours: UInt64?
    @State private var cap: UInt64?
    @State private var days: Int?
    @State private var amount = ""
    @State private var name = ""
    @State private var safe = ""
    @State private var safeProven = false
    @State private var wantsNoWait: Bool?
    @State private var approved = ""
    @State private var pocket = ""
    @State private var wantsHeir: Bool?
    @State private var heir = ""
    @State private var custom: Custom?
    @State private var customText = ""
    @State private var error: String?
    @State private var working = false
    @State private var editing = false
    @State private var made: String?
    @State private var groups: [String] = []
    @State private var typed = ""
    @State private var lock: GuardianLock?
    @State private var code: String?
    @State private var codeProven = false
    @State private var written = false
    @State private var scan: Scan?
    @State private var invite = false
    /// Build 165: the key was typed back correctly; the owner may now print a copy locked with a password.
    @State private var paperProven = false
    @State private var password = ""
    @State private var again = ""
    @State private var printed = false
    /// Build 165: another vault with the same rules and safe, for another person ("several heirs", one vault each).
    private let like: GuardianRecord?
    init(like: GuardianRecord? = nil) {
        self.like = like
        guard let like else { return }
        _path = State(initialValue: [.preset, .amount]); _preset = State(initialValue: GuardianRules.presets.first { $0.id == "custom" })
        _hours = State(initialValue: max(1, like.delay * GuardianRules.blockSeconds / 3600)); _cap = State(initialValue: Self.percent(like))
        _days = State(initialValue: Self.daysLeft(like)); _wantsNoWait = State(initialValue: false); _wantsHeir = State(initialValue: true)
        _safe = State(initialValue: like.safe); _safeProven = State(initialValue: true)
    }
    /// The cap as a whole percentage of what was planned, never more generous than the vault it copies.
    static func percent(_ v: GuardianRecord) -> UInt64 {
        guard !v.sealed, let cap = UInt64(v.cap), let of = UInt64(v.planned ?? ""), of > 0 else { return 0 }
        return min(100, UInt64((Double(cap) / Double(of) * 100 + 0.001).rounded(.down)))
    }
    static func daysLeft(_ v: GuardianRecord) -> Int { min(1825, max(30, Int((v.deadline > v.tip ? v.deadline - v.tip : 0) * GuardianRules.blockSeconds / 86_400))) }
    enum Custom: String, Identifiable { case hours, cap, days; var id: String { rawValue } }
    enum Scan: String, Identifiable { case safe, heir, approved; var id: String { rawValue } }
    private var step: Step { path.last ?? .preset }
    private var micro: UInt64 { UInt64(Amounts.parse(amount) ?? "") ?? 0 }
    @Environment(\.scenePhase) private var phase
    @State private var captured = UIScreen.main.isCaptured
    /// Keys are on screen only while the app is in front and nothing is recording or mirroring the screen.
    private var showsKeys: Bool { phase == .active && !captured }
    var body: some View {
        // The container keeps its identity from page to page, so "disappeared" means the whole set-up was closed.
        ZStack { ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                page
                if let error { Text(error).font(Theme.footnote).foregroundStyle(Theme.theft) }
            }.padding(20).frame(maxWidth: 620).frame(maxWidth: .infinity)
        }.id(step)
        .scrollDismissesKeyboard(.interactively) }
        .background(AmbientBackground()).navigationTitle("New vault").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                if step == .done { EmptyView() } else if path.count > 1 { Button { back() } label: { Label("Back", systemImage: "chevron.left") } } else { Button("Cancel") { dismiss() } }
            }
        }
        .interactiveDismissDisabled(path.count > 1)
        .onChange(of: wallet.locked) { _, locked in if locked { forgetPaper(); forgetCode(); dismiss() } }
        .onDisappear { forgetPaper(); forgetCode() }
        .onReceive(NotificationCenter.default.publisher(for: UIScreen.capturedDidChangeNotification)) { _ in captured = UIScreen.main.isCaptured }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.userDidTakeScreenshotNotification)) { _ in
            if step == .code, !codeProven { forgetCode(); path.removeLast(); error = L10n.t("That screenshot may show the vault code, so this code was thrown away. Delete the picture and make a new one.") }
            if step == .paper, !groups.isEmpty { forgetPaper(); safe = ""; error = L10n.t("That screenshot may show your safe's key, so this key was thrown away. Delete the picture and make a new one.") }
        }
        .sheet(item: $scan) { target in AddressScanner { found in switch target { case .safe: safe = found; safeProven = false; case .heir: heir = found; case .approved: approved = found } } }
        .sheet(isPresented: $invite) { NavigationStack { GuardianInviteView().sheetDone() } }
        .alert(customTitle, isPresented: Binding(get: { custom != nil }, set: { if !$0 { custom = nil } })) {
            TextField("Number", text: $customText).keyboardType(.numberPad)
            Button("OK") { useCustom() }; Button("Cancel", role: .cancel) {}
        }
    }
    private func forgetPaper() { groups = []; typed = ""; written = false; paperProven = false; password = ""; again = ""; printed = false }
    private func forgetCode() { code = nil; codeProven = false; typed = ""; written = false }
    private func go(_ next: Step) { error = nil; path.append(next) }
    private func back() { error = nil; if step == .paper { forgetPaper() }; if step == .code { forgetCode() }; if path.count > 1 { path.removeLast() }; if step == .limits { editing = false } }
    /// The next page of the chosen path. When one line of "Your limits" is being changed, straight back to it.
    private func advance(_ next: Step) { if next == .safe, like != nil, safeProven, !editing { afterSafe(); return }; if editing { error = nil; editing = false; while let last = path.last, last != .limits { path.removeLast() }; if path.isEmpty { path = [.preset, .limits] } } else { go(next) } }
    private func edit(_ at: Step) { editing = true; go(at) }

    @ViewBuilder private var page: some View {
        switch step {
        case .preset:
            heading("How should it protect you?", "You can change any part of it before the vault is made.")
            ForEach(GuardianRules.presets) { p in
                Button { choose(p) } label: {
                    Panel { HStack { VStack(alignment: .leading, spacing: 4) { Text(L10n.t(p.title)).font(Theme.headline); Text(L10n.t(p.detail)).font(Theme.footnote).foregroundStyle(Theme.secondary) }; Spacer(minLength: 0); Image(systemName: "chevron.right").foregroundStyle(Theme.secondary) } }
                }.buttonStyle(.plain)
            }
        case .wait:
            heading("How long should withdrawals wait?", "This is how long you have to notice a thief and claw back.")
            choices([1, 12, 24, 72, 168, 720, 1440, 4320, 8760], selected: hours, label: { $0 == 8760 ? L10n.t("1 year") : $0 == 1 ? L10n.t("1 hour") : $0 < 48 ? L10n.f("%@ hours", String($0)) : L10n.f("%@ days", String($0 / 24)) }, pick: { hours = $0 }, custom: .hours, customLabel: hours.map { L10n.f("%@ hours", String($0)) })
            if let hours, hours < 24 { warn(L10n.f("You'd need to answer an alert within %@ hours, even asleep or travelling.", String(hours))) }
            next(hours != nil) { advance(.cap) }
        case .cap:
            heading("The most that can leave at once", "If you miss an alert, this is the most a thief gets each time.")
            choices([0, 5, 10, 20, 50], selected: cap, label: { $0 == 0 ? L10n.t("Nothing. Claw back only") : "\($0)%" }, pick: { cap = $0 }, custom: .cap, customLabel: cap.map { "\($0)%" })
            if let cap, cap > 25 { warn(L10n.f("One missed alert could lose %@% of the vault.", String(cap))) }
            next(cap != nil) { advance(.checkIn) }
        case .checkIn:
            heading("When should it open without you?", "Until this date only this phone's key works. After it, the person you choose can open the vault, or your safe if you choose nobody. Before it, claw back and make a new vault to start the time again.")
            choices([30, 90, 180, 365, 730], selected: days.map { UInt64($0) }, label: checkInName, pick: { days = Int($0) }, custom: .days, customLabel: days.map { L10n.f("%@ days", String($0)) })
            next(days != nil) { advance(.amount) }
        case .amount:
            heading("How much goes in?", "One deposit per vault. Keep what you spend day to day in your wallet.")
            Panel {
                HStack { TextField("0", text: $amount).keyboardType(.decimalPad).font(.system(size: 32, weight: .bold, design: .rounded)); Text("NOID").foregroundStyle(Theme.secondary) }
                if let spendable = node.balanceOwner == wallet.address ? node.balanceMicronoid : nil { Text(L10n.f("In this wallet: %@", GuardianWords.noid(spendable))).font(Theme.footnote).foregroundStyle(Theme.secondary) }
            }
            Panel { Text("Name").font(Theme.subheadline.weight(.semibold)); TextField("My vault", text: $name).onChange(of: name) { _, n in if n.count > 32 { name = String(n.prefix(32)) } } }
            next(micro > 0) { if case .failure(let why) = limits() { error = L10n.t(why.message) } else { advance(.lock) } }
        case .lock: lockPage
        case .code: codePage
        case .safe: safePage
        case .paper: paperPage
        case .heir: heirPage
        case .limits: limitsPage
        case .done: donePage
        }
    }
    private func choose(_ p: GuardianRules.Preset) {
        preset = p; wantsNoWait = p.id == "trader"; wantsHeir = p.needsHeir ? true : nil
        if p.id == "custom" { hours = nil; cap = nil; days = nil; wantsNoWait = nil; go(.wait) }
        else { hours = p.hours; cap = p.cap; days = p.checkIn; go(.amount) }
    }
    private func limits() -> Result<GuardianRules.Limits, AppFailure> {
        GuardianRules.limits(amount: micro, tip: node.verifiedHeight ?? 0, hours: hours ?? 0, capPercent: cap ?? 0, pocket: wantsNoWait == true ? UInt64(Amounts.parse(pocket) ?? "") ?? 0 : 0, checkInDays: days ?? 0)
    }
    // MARK: what it takes to open it
    @ViewBuilder private var lockPage: some View {
        heading("What should it take to open this vault?", "Your safe has its own key either way. This is about starting a withdrawal.")
        ForEach([GuardianLock.code, .typed, .wallet], id: \.self) { kind in
            Button { choose(kind) } label: {
                Panel(accent: lock == kind) { HStack { VStack(alignment: .leading, spacing: 4) { Text(L10n.t(kind.title)).font(Theme.headline)
                    if kind == .code { Text("Best for most people").font(Theme.caption).foregroundStyle(Theme.mint) }
                    Text(L10n.t(kind.detail)).font(Theme.footnote).foregroundStyle(Theme.secondary) }; Spacer(minLength: 0); Image(systemName: "chevron.right").foregroundStyle(Theme.secondary) } }
            }.buttonStyle(.plain)
        }
    }
    private func choose(_ kind: GuardianLock) {
        lock = kind; forgetCode()
        if kind == .wallet { advance(.safe); return }
        do { code = try GuardianCode.make(); go(.code) } catch { self.error = L10n.t(error.localizedDescription) }
    }
    @ViewBuilder private var codePage: some View {
        if !written {
            heading("Write down the vault code", "On paper, by hand. Keep it apart from your wallet's key and your safe's key, so one thief can't find them all.")
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                ForEach(Array(GuardianCode.groups(code ?? "").enumerated()), id: \.offset) { at, group in
                    HStack(spacing: 10) { Text(String(at + 1)).font(.caption.monospacedDigit()).foregroundStyle(Theme.secondary).frame(width: 22, alignment: .trailing); Text(showsKeys ? group : "••••").font(.title3.monospaced()); Spacer(minLength: 0) }
                        .padding(.vertical, 12).padding(.horizontal, 8).background(Theme.panel, in: RoundedRectangle(cornerRadius: 9))
                }
            }.privacySensitive()
            if captured { warn(L10n.t("Your screen is being recorded or shared, so the key is hidden. Stop that first.")) }
            Text(lock == .typed ? "You will type it for every claw back. If you lose it, the vault stays shut until the check-in date." : "You need it if you lose this phone. Without it, a new phone can't open the vault until the check-in date.").font(Theme.footnote).foregroundStyle(Theme.secondary)
            next(code != nil && !captured, "I wrote it down") { typed = ""; written = true }
        } else {
            heading("Now type it from the paper", "This proves the paper is right.")
            Panel { TextField("8 groups", text: $typed, axis: .vertical).textInputAutocapitalization(.never).autocorrectionDisabled().font(.body.monospaced()).privacySensitive() }
            Button("Show the code again") { written = false }.buttonStyle(ThemedButtonStyle())
            next(GuardianCode.clean(typed) != nil) {
                guard GuardianCode.clean(typed) == code else { error = L10n.t("That doesn't match. Compare each group with your paper."); return }
                codeProven = true; typed = ""; written = false; path.removeLast(); advance(.safe)
            }
        }
    }
    // MARK: your safe
    @ViewBuilder private var safePage: some View {
        heading("Where should clawed back NOID go?", "Your safe's key must not be on this phone. A thief who has this phone must not get both.")
        Button { Task { await makePaper() } } label: { Panel(accent: true) { GuardianLine(icon: "doc.text", title: "Paper safe (best for most people)", text: "This phone makes a new key, you write it down, and it is never saved here.") } }.buttonStyle(.plain).disabled(working)
        Panel {
            Text("Use an address I already have").font(Theme.subheadline.weight(.semibold))
            Text("From another device or a cold wallet.").font(Theme.footnote).foregroundStyle(Theme.secondary)
            Text("It must be your own key, never an exchange's deposit address. Everything you claw back goes there, and nobody can change it later.").font(Theme.footnote).foregroundStyle(Theme.caution)
            addressField("o1… address", text: $safe, target: .safe).onChange(of: safe) { _, _ in safeProven = false }
        }
        next(AddressValidator.valid(safe) && !working, working ? "Checking…" : "Check this safe") { Task { await proveSafe() } }
    }
    /// An address from elsewhere passes only when the chain shows it has sent NOID: then somebody holds its key.
    private func proveSafe() async {
        let address = AddressValidator.cleaned(safe); safe = address
        if let why = onThisPhone(address) { error = why; return }
        working = true; error = nil; defer { working = false }
        do {
            let rows = (try await ExplorerClient.shared.address(address, maxAge: 0)["activity"] as? [String: Any])?["transactions"] as? [[String: Any]] ?? []
            guard rows.contains(where: { ($0["address_spent_micronoid"] as? String ?? "0") != "0" }) else {
                error = L10n.t("This address has never sent NOID, so nobody can tell if its key works. Send 0.1 NOID to it, send a little of that back, then check again."); return
            }
            safeProven = true; afterSafe()
        } catch { self.error = L10n.t(error.localizedDescription) }
    }
    private func onThisPhone(_ address: String) -> String? {
        let all = (wallet.localWallet?.accounts ?? []).map(\.address) + (wallet.localWallet?.profiles ?? []).flatMap { [$0.address] + $0.accounts.map(\.address) } + [wallet.address]
        return all.contains(address) ? L10n.t("This address is in this app. Choose one whose key isn't on this phone.") : nil
    }
    private func afterSafe() { if editing { advance(.limits) } else if preset?.needsHeir == true || preset?.id == "custom" { go(.heir) } else { go(.limits) } }
    private func makePaper() async {
        working = true; error = nil; defer { working = false }
        do { let paper = try await PaperSafe.make(); groups = paper.groups; safe = paper.address; safeProven = false; typed = ""; written = false; go(.paper) } catch { self.error = L10n.t(error.localizedDescription) }
    }
    @ViewBuilder private var lockedCopy: some View {
        heading("Print a locked copy too?", "Your handwritten page is right. You can also print the key as a code that only opens with a password.")
        Panel {
            SecureField("Password, at least 10 characters", text: $password).textContentType(.newPassword)
            SecureField("Type it again", text: $again).textContentType(.newPassword)
            Text("Keep the password away from the print. Anyone with both can take what's in your safe. Without the password the print is useless, also to you.").font(Theme.footnote).foregroundStyle(Theme.caution)
        }
        Button { Task { await printLocked() } } label: { Label(L10n.t(working ? "Getting it ready…" : printed ? "Print it again" : "Print the locked copy"), systemImage: "printer") }.buttonStyle(MintButtonStyle()).disabled(working || captured || password.count < 10 || password != again)
        Button(L10n.t(printed ? "Continue" : "Skip, my page is enough")) { forgetPaper(); safeProven = true; path.removeLast(); afterSafe() }.buttonStyle(ThemedButtonStyle())
    }
    /// The print opens with Claim in this app. It is opened once here with the same password before any paper comes out.
    private func printLocked() async {
        guard var key = Data(hex: groups.joined()), key.count == 32 else { return }
        working = true; error = nil; defer { working = false; key.resetBytes(in: 0..<key.count) }
        let secret = key, pass = password, address = safe
        do {
            let text = try await Task.detached(priority: .userInitiated) { () throws -> String in
                let t = try PaperWalletCodec.encrypt(key: secret, password: pass)
                guard try PaperWalletCodec.decrypt(t, password: pass) == secret else { throw AppFailure("The locked copy didn't open again. Nothing was printed.") }
                return t
            }.value
            guard let picture = GuardianCardFile.qr(text) else { throw AppFailure("The locked copy couldn't be drawn.") }
            GiftCardPrinting.print(GuardianLockedPage(picture: picture, text: text, address: address), name: "Guardian safe, locked copy"); printed = true
        } catch { self.error = L10n.t(error.localizedDescription) }
    }
    @ViewBuilder private var paperPage: some View {
        if paperProven { lockedCopy } else if !written {
            heading("Write this down", "On paper, by hand, in a private place. No photos. It is shown once and never saved on this phone.")
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                ForEach(Array(groups.enumerated()), id: \.offset) { at, group in
                    HStack(spacing: 10) { Text(String(at + 1)).font(.caption.monospacedDigit()).foregroundStyle(Theme.secondary).frame(width: 22, alignment: .trailing); Text(showsKeys ? group : "••••").font(.title3.monospaced()); Spacer(minLength: 0) }
                        .padding(.vertical, 12).padding(.horizontal, 8).background(Theme.panel, in: RoundedRectangle(cornerRadius: 9))
                }
            }.privacySensitive()
            if captured { warn(L10n.t("Your screen is being recorded or shared, so the key is hidden. Stop that first.")) }
            Text("To use the safe later, open this app on another phone and choose Import a wallet.").font(Theme.footnote).foregroundStyle(Theme.secondary)
            next(!groups.isEmpty && !captured, "I wrote it down") { written = true }
        } else {
            heading("Now type it from the paper", "This proves the paper is right. If it were wrong, a claw back would be lost.")
            Panel { TextField("16 groups", text: $typed, axis: .vertical).lineLimit(4...8).textInputAutocapitalization(.never).autocorrectionDisabled().font(.body.monospaced()).privacySensitive() }
            Button("Show the key again") { written = false }.buttonStyle(ThemedButtonStyle())
            next(typed.filter { !$0.isWhitespace && $0 != "-" }.count == 64) {
                Task { do { guard try await PaperSafe.address(typed: typed) == safe else { throw AppFailure("That doesn't match. Compare each group with your paper.") }
                    typed = ""; paperProven = true } catch { self.error = L10n.t(error.localizedDescription) } }
            }
        }
    }
    // MARK: who can open it
    @ViewBuilder private var heirPage: some View {
        heading("Who can open it if you can't?", "They can do nothing until the check-in date has passed. Without anyone, your safe can open it then.")
        if preset?.needsHeir != true {
            Panel { pick("Nobody, just my safe", on: wantsHeir == false) { wantsHeir = false; heir = "" }; pick("Someone I choose", on: wantsHeir == true) { wantsHeir = true } }
        }
        if wantsHeir == true {
            Button { invite = true } label: { Panel(accent: true) { GuardianLine(icon: "person.badge.plus", title: "Invite them", text: "They get a page with simple steps, make their own wallet, and send you their address.") } }.buttonStyle(.plain)
            Panel { Text("Their address").font(Theme.subheadline.weight(.semibold)); addressField("o1… address", text: $heir, target: .heir)
                Text("Check it with them in person or on a call. It can't be changed later without a new vault.").font(Theme.footnote).foregroundStyle(Theme.secondary) }
        }
        next(wantsHeir == false || (wantsHeir == true && AddressValidator.valid(heir))) {
            heir = AddressValidator.cleaned(heir)
            if wantsHeir == true, let why = onThisPhone(heir) { error = why } else if wantsHeir == true, heir == safe { error = L10n.t("That's your safe's address. Choose someone else's.") } else { advance(.limits) }
        }
    }
    // MARK: your limits
    @ViewBuilder private var limitsPage: some View {
        let result = limits()
        heading("Your limits", preset.map { L10n.f("%@. Tap any line to change it.", L10n.t($0.title)) } ?? "")
        Panel {
            line("Going in", GuardianWords.noid(String(micro)), .amount)
            line("It takes", lock.map { L10n.t($0.title) } ?? "", .lock)
            if cap != 0 { line("Countdown", hours.map { GuardianRules.time(blocks: GuardianRules.blocks(hours: $0)) } ?? "", .wait) }
            line("Most per withdrawal", { if cap == 0 { return L10n.t("Nothing. Claw back only") }; if case .success(let l) = result { return GuardianWords.noid(String(l.cap)) }; return cap.map { "\($0)%" } ?? "" }(), .cap)
            line("Check-in date", days.map { Date().addingTimeInterval(Double($0) * 86_400).formatted(date: .abbreviated, time: .omitted) } ?? "", .checkIn)
            line("Who can open it after that", wantsHeir == true && !heir.isEmpty ? String(heir.prefix(8)) + "…" + String(heir.suffix(5)) : L10n.t("Your safe"), .heir)
            line("Your safe", String(safe.prefix(8)) + "…" + String(safe.suffix(5)), .safe)
        }
        Panel {
            Text("No-wait payments").font(Theme.subheadline.weight(.semibold))
            Text("One address that can be paid without a countdown, up to a set amount. It refills after a full withdrawal.").font(Theme.footnote).foregroundStyle(Theme.secondary)
            pick("Off", on: wantsNoWait != true) { wantsNoWait = false; approved = ""; pocket = "" }
            pick("On", on: wantsNoWait == true) { wantsNoWait = true; if pocket.isEmpty, case .success(let l) = limits() { pocket = Amounts.format(String(min(l.cap, max(l.smallest, micro / 100 * max(preset?.pocket ?? 2, 2))))) ?? "" } }
            if wantsNoWait == true {
                addressField("o1… address", text: $approved, target: .approved)
                HStack { Text("Up to"); TextField("0", text: $pocket).keyboardType(.decimalPad); Text("NOID").foregroundStyle(Theme.secondary) }
                Text("A thief with your key and that account could take this much. Someone with your exchange login counts too.").font(Theme.footnote).foregroundStyle(Theme.caution)
            }
        }
        switch result {
        case .failure(let why): Text(L10n.t(why.message)).font(Theme.footnote).foregroundStyle(Theme.theft)
        case .success(let l):
            Panel {
                Text("What a thief could do").font(Theme.subheadline.weight(.semibold))
                if lock != .wallet { Text("With your wallet's key alone: nothing. They need the vault code too.").font(Theme.footnote) }
                if l.cap == 0 {
                    Text(L10n.f("With everything it takes: still nothing for them. They can only send it all to your safe, which costs the vault a network fee of up to %@.", GuardianWords.noid(String(l.fee)))).font(Theme.footnote)
                    Text("Your safe's key is what matters now. Keep it far away from this phone.").font(Theme.footnote).foregroundStyle(Theme.secondary)
                } else {
                Text(L10n.f("With everything it takes: starting a withdrawal uses up to about %@. Then they wait %@ while you claw the rest back. If you never notice, they could take up to %@ and wait again for more.", GuardianWords.noid(String(l.smallest + l.fee)), GuardianRules.time(blocks: l.delay), GuardianWords.noid(String(l.cap)))).font(Theme.footnote)
                Text(L10n.f("The smallest withdrawal is %@. %@ always stays in so you can claw back.", GuardianWords.noid(String(l.smallest)), GuardianWords.noid(String(l.fee)))).font(Theme.footnote).foregroundStyle(Theme.secondary)
                }
            }
        }
        next(canCreate(result), working ? "Making your vault…" : "Create vault") { create() }
        Text("Making it is free. No NOID moves yet.").font(Theme.footnote).foregroundStyle(Theme.secondary)
    }
    private func canCreate(_ r: Result<GuardianRules.Limits, AppFailure>) -> Bool {
        guard case .success = r, safeProven, !working, let lock, lock == .wallet || (codeProven && code != nil), preset?.needsHeir != true || AddressValidator.valid(heir) else { return false }
        return wantsNoWait != true || (AddressValidator.valid(approved) && (UInt64(Amounts.parse(pocket) ?? "") ?? 0) > 0)
    }
    private func create() {
        guard case .success(let l) = limits(), !working else { return }
        working = true; error = nil
        let draft = GuardianStore.Draft(name: name.trimmingCharacters(in: .whitespacesAndNewlines), safe: safe, heir: wantsHeir == true ? heir : nil,
                                        approved: wantsNoWait == true ? AddressValidator.cleaned(approved) : nil, amount: micro, lock: lock ?? .wallet, code: lock == .wallet ? nil : code, limits: l, tip: node.verifiedHeight ?? 0)
        Task { defer { working = false }; do { made = try await store.create(draft, wallet: wallet); forgetCode(); path = [.done] } catch { self.error = L10n.t(error.localizedDescription) } }
    }
    @ViewBuilder private var donePage: some View {
        if let made, let v = store.vault(made) {
            if !v.cardSaved { GuardianCardPage(vault: v) } else {
                heading("Your vault is ready", "Put the NOID in when you like. This is an ordinary payment from your wallet.")
                NavigationLink { GuardianFundView(id: made) } label: { Label("Put NOID in", systemImage: "arrow.down.to.line") }.buttonStyle(MintButtonStyle())
                Button("Later") { dismiss() }.buttonStyle(ThemedButtonStyle())
            }
        }
    }
    // MARK: parts
    private func heading(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 8) { Text(L10n.t(title)).font(.title2.weight(.bold)).accessibilityAddTraits(.isHeader); Text(L10n.t(text)).font(Theme.subheadline).foregroundStyle(Theme.secondary) }
    }
    private func warn(_ text: String) -> some View { Label(text, systemImage: "exclamationmark.triangle").font(Theme.footnote).foregroundStyle(Theme.caution) }
    private func next(_ ready: Bool, _ title: String = "Next", _ action: @escaping () -> Void) -> some View { Button(L10n.t(title), action: action).buttonStyle(MintButtonStyle()).disabled(!ready) }
    private func pick(_ title: String, on: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { HStack { Text(L10n.t(title)); Spacer(); Image(systemName: on ? "checkmark.circle.fill" : "circle").foregroundStyle(on ? Theme.mint : Theme.secondary) }.contentShape(Rectangle()).padding(.vertical, 6) }.buttonStyle(.plain).accessibilityAddTraits(on ? .isSelected : [])
    }
    private func choices(_ values: [UInt64], selected: UInt64?, label: @escaping (UInt64) -> String, pick choose: @escaping (UInt64) -> Void, custom which: Custom, customLabel: String?) -> some View {
        let own = selected.map { !values.contains($0) } ?? false
        return Panel {
            ForEach(values, id: \.self) { v in pick(label(v), on: selected == v) { choose(v) } }
            pick(own ? L10n.f("Custom: %@", customLabel ?? "") : "Custom", on: own) { customText = ""; custom = which }
        }
    }
    private func line(_ name: String, _ value: String, _ at: Step) -> some View {
        Button { edit(at) } label: { HStack(alignment: .firstTextBaseline) { Text(L10n.t(name)).foregroundStyle(Theme.secondary); Spacer(); Text(value).multilineTextAlignment(.trailing); Image(systemName: "chevron.right").font(.caption).foregroundStyle(Theme.secondary) }.font(Theme.subheadline).contentShape(Rectangle()).padding(.vertical, 5) }.buttonStyle(.plain).accessibilityElement(children: .combine)
    }
    private func addressField(_ hint: String, text: Binding<String>, target: Scan) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField(L10n.t(hint), text: text, axis: .vertical).textInputAutocapitalization(.never).autocorrectionDisabled().font(.body.monospaced())
            HStack { PasteButton(payloadType: String.self) { values in Task { @MainActor in if let found = values.first.flatMap(ScannedAddress.parse) { text.wrappedValue = found } } }
                Button { scan = target } label: { Label("Scan", systemImage: "qrcode.viewfinder") }.buttonStyle(ThemedButtonStyle()).fixedSize() }
        }
    }
    private func checkInName(_ n: UInt64) -> String {
        switch n { case 30: return L10n.t("1 month"); case 90: return L10n.t("3 months"); case 180: return L10n.t("6 months"); case 365: return L10n.t("1 year"); case 730: return L10n.t("2 years"); default: return L10n.f("%@ days", String(n)) }
    }
    private var customTitle: String { custom == .hours ? L10n.t("Hours (1 to 8760)") : custom == .cap ? L10n.t("Percent (0 to 100)") : L10n.t("Days (30 to 1825)") }
    private func useCustom() {
        guard let n = UInt64(customText), let which = custom else { return }
        switch which {
        case .hours: if (1...8760).contains(n) { hours = n } else { error = customTitle }
        case .cap: if (0...100).contains(n) { cap = n } else { error = customTitle }
        case .days: if (30...1825).contains(n) { days = Int(n) } else { error = customTitle }
        }
    }
}

/// The printed locked copy of a paper safe. It carries the safe's public address, and the key only in encrypted form.
struct GuardianLockedPage: View {
    let picture: UIImage, text: String, address: String
    var body: some View {
        VStack(spacing: 16) {
            Text("Guardian safe, locked copy").font(.system(size: 24, weight: .heavy)).multilineTextAlignment(.center)
            Image(uiImage: picture).interpolation(.none).resizable().frame(width: 260, height: 260)
            Text(text).font(.system(size: 10, design: .monospaced)).frame(maxWidth: 440)
            Text("This opens only with your password. To use it: open Parano1d World Wallet, choose Gift cards, then Claim, scan this code and type the password.").font(.system(size: 12)).multilineTextAlignment(.center).frame(maxWidth: 440)
            Text("Your safe").font(.system(size: 10, weight: .semibold)); Text(address).font(.system(size: 9, design: .monospaced)).frame(maxWidth: 440)
            Text("Don't write the password on this page.").font(.system(size: 12, weight: .bold))
        }.foregroundStyle(.black).padding(40)
    }
}
/// Adds a vault from its card: on the owner's second phone, or on the phone of the person who may open it later.
struct GuardianAddView: View {
    @EnvironmentObject private var wallet: WalletState
    @EnvironmentObject private var node: DeviceNode
    @Environment(\.dismiss) private var dismiss
    @State private var error: String?
    @State private var scanning = false
    @State private var picking = false
    @State private var working = false
    @State private var waiting: String?
    @State private var code = ""
    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                if let waiting {
                    Panel {
                        Text("This vault has a vault code").font(Theme.headline)
                        Text("Type it from your paper for full control on this phone. Without it, this phone watches the vault and alerts you.").font(Theme.footnote).foregroundStyle(Theme.secondary)
                        TextField("8 groups", text: $code, axis: .vertical).textInputAutocapitalization(.never).autocorrectionDisabled().font(.body.monospaced()).privacySensitive()
                    }
                    Button("Add with full control") { add(waiting, code: code) }.buttonStyle(MintButtonStyle()).disabled(working || GuardianCode.clean(code) == nil)
                    Button("Only watch it") { add(waiting, code: "") }.buttonStyle(ThemedButtonStyle()).disabled(working)
                }
                Panel { GuardianLine(icon: "doc.text", title: "A vault card holds the vault's rules", text: "No key is on it. With the vault's own wallet you get full control here. Otherwise this phone watches it and alerts you.") }
                Button { scanning = true } label: { Label("Scan the card", systemImage: "qrcode.viewfinder") }.buttonStyle(MintButtonStyle()).disabled(working)
                Button { picking = true } label: { Label("Choose the card's file", systemImage: "folder") }.buttonStyle(ThemedButtonStyle()).disabled(working)
                PasteButton(payloadType: String.self) { values in Task { @MainActor in if let text = values.first { add(text) } } }.disabled(working)
                if working { ProgressView() }
                if let error { Text(error).font(Theme.footnote).foregroundStyle(Theme.theft) }
            }.padding(20).frame(maxWidth: 620).frame(maxWidth: .infinity)
        }.background(AmbientBackground()).navigationTitle("Add a vault").navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        .sheet(isPresented: $scanning) { GuardianCardScanner { add($0) } }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.plainText, .text, .data]) { result in
            guard case .success(let url) = result else { return }
            let open = url.startAccessingSecurityScopedResource(); defer { if open { url.stopAccessingSecurityScopedResource() } }
            if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size < 65_536, let text = try? String(contentsOf: url, encoding: .utf8) { add(text) } else { error = L10n.t("This isn't a Guardian vault card.") }
        }
    }
    private func add(_ text: String, code typed: String? = nil) {
        error = nil
        if let card = PayRules.read(card: text) {
            working = true
            Task { defer { working = false }
                do { guard let tip = node.verifiedHeight else { throw AppFailure("Your phone hasn't checked the chain yet. Try again in a moment.") }
                    let id = try await PayStore.shared.importCard(card, wallet: wallet, tip: tip); dismiss(); try? await PayStore.shared.refresh(id, node: node)
                } catch { self.error = L10n.t(error.localizedDescription) } }
            return
        }
        if typed == nil, let card = GuardianRules.read(card: text), card.lock != .wallet, card.index != nil { waiting = text; code = ""; return }
        working = true
        Task { defer { working = false }
            do { guard let tip = node.verifiedHeight else { throw AppFailure("Your phone hasn't checked the chain yet. Try again in a moment.") }
                let id = try await GuardianStore.shared.importCard(text, code: typed?.isEmpty == false ? typed : nil, wallet: wallet, tip: tip); code = ""; dismiss(); try? await GuardianStore.shared.refresh(id, node: node)
            } catch { self.error = L10n.t(error.localizedDescription) } }
    }
}
