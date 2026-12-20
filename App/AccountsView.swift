import SwiftUI

struct AccountsView: View {
    @AppStorage(DisplayStyle.storageKey) private var appDisplayStyle="system"
    @EnvironmentObject private var wallet: WalletState
    @Environment(\.dismiss) private var dismiss
    @State private var working = false
    /// Build 237 (owner's recording: wallets with coins said "No activity yet"): each wallet's last verified balance.
    /// Build 41/240 (owner picked "C's total, B's layout"): each wallet is a balance card, with one total for the key.
    /// Balances are the ones this phone verified and saved; nothing is fetched for this page.
    struct SavedBalance { let micro: UInt64; let amount: String; let height: UInt64; var afterSending = false }
    @State private var savedBalances: [String: SavedBalance] = [:]
    @State private var copiedAddress: String?
    @State private var expandedKeys: Set<String> = []
    @State private var openingOther: String?
    @State private var qrAddress: String?
    private func loadSavedBalances() async {
        var found: [String: SavedBalance] = [:]
        let others: [WalletAccount] = (wallet.localWallet?.profiles ?? []).flatMap { $0.accounts }
        for account in wallet.accounts + others where found[account.address] == nil {
            if let saved = try? await LastBalanceStore.shared.load(for: account.address), let micro = UInt64(saved.micronoid),
               let amount = Amounts.format(saved.micronoid) {
                found[account.address] = SavedBalance(micro: micro, amount: amount, height: saved.height)
            }
        }
        savedBalances = Self.afterSending(found, pending: await pendingByRoot(wallet.accounts + others))
    }
    /// Build 59/255 (owner's screenshots, 5 Dec: Wallet 1 → Wallet 2 showed 106 under the key while 50 was moving):
    /// the receiving wallet's balance had already caught up while the sending wallet's saved balance was from before
    /// the send. Each wallet's card now takes off what its own unsettled payments hold, exactly like Home's
    /// "after sending" line, so a transfer between your own wallets is never counted twice. Display only.
    private func pendingByRoot(_ accounts: [WalletAccount]) async -> [[String: Any]] {
        guard !wallet.locked else { return [] }
        var roots: [String] = []
        if let root = wallet.accounts.first(where: { $0.index == 0 })?.address { roots.append(root) }
        for profile in wallet.localWallet?.profiles ?? [] where !roots.contains(profile.address) { roots.append(profile.address) }
        var results: [[String: Any]] = []
        for root in roots {
            guard let directory = try? PaymentStorage.directory(root: root).path,
                  let result = try? await NativeCore.shared.call(["op": "payment_pending", "journal_directory": directory]) else { continue }
            results.append(result)
        }
        return results
    }
    static func afterSending(_ found: [String: SavedBalance], pending results: [[String: Any]]) -> [String: SavedBalance] {
        guard !results.isEmpty else { return found }
        let confirmed = PendingLedger.savedConfirmedHeights()
        var shown = found
        for (address, saved) in found {
            var held: UInt64 = 0
            for result in results {
                let (sum, overflow) = held.addingReportingOverflow(PendingLedger.total(PendingLedger.outstanding(result, owner: address, balanceHeight: saved.height, confirmed: confirmed)))
                held = overflow ? held : sum
            }
            guard held > 0 else { continue }
            let left = saved.micro >= held ? saved.micro - held : 0
            shown[address] = SavedBalance(micro: left, amount: Amounts.format(String(left)) ?? "0", height: saved.height, afterSending: true)
        }
        return shown
    }
    /// The sum of the verified balances saved for this key's wallets (nil until at least one is known).
    static func total(_ balances: [UInt64]) -> UInt64? {
        guard !balances.isEmpty else { return nil }
        var sum: UInt64 = 0
        for value in balances { let (next, overflow) = sum.addingReportingOverflow(value); if overflow { return nil }; sum = next }
        return sum
    }
    static func short(_ address: String) -> String {
        address.count > 20 ? String(address.prefix(8)) + "…" + String(address.suffix(6)) : address
    }
    private var balanceKey: String {
        let mine: [String] = wallet.accounts.map(\.address)
        let others: [String] = (wallet.localWallet?.profiles ?? []).flatMap { $0.accounts.map(\.address) }
        return (mine + others).joined(separator: ",")
    }
    private var otherProfiles: [WalletProfile] { visibleProfiles.filter { $0.address != wallet.localWallet?.selectedRoot } }
    static func walletCount(_ count: Int) -> String { count == 1 ? "1 wallet" : "\(count) wallets" }
    /// Build 43/242 (owner: "can you just open those wallets as well displaying all with expand collapse"): every other
    /// master key on this phone is listed with its wallets. Tapping one opens it; the key changes underneath after the
    /// usual Face ID check, so there is no separate switch step.
    @ViewBuilder private var otherKeys: some View {
        if !otherProfiles.isEmpty {
            SectionHeading(title: "Other master keys")
            ForEach(otherProfiles) { profile in otherKey(profile) }
        }
    }
    @ViewBuilder private func otherKey(_ profile: WalletProfile) -> some View {
        let known: [UInt64] = profile.accounts.compactMap { savedBalances[$0.address]?.micro }
        let formatted: String? = Self.total(known).flatMap { Amounts.format(String($0)) }
        // No balance saved yet for this key: the line is simply left out, to keep the page quiet.
        let totalText: String? = formatted.map { wallet.amount($0) + " NOID" }
        let open: Binding<Bool> = Binding(get: { expandedKeys.contains(profile.address) },
                                          set: { on in if on { expandedKeys.insert(profile.address) } else { expandedKeys.remove(profile.address) } })
        Panel {
            DisclosureGroup(isExpanded: open) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(profile.accounts) { account in otherAccountRow(profile, account) }
                }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "key").foregroundStyle(Theme.mint)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            levelChip("KEY")
                            Text(profile.name).font(Theme.headline).foregroundStyle(Theme.text)
                            Button { nameDraft = profile.name; editingRoot = profile } label: { Image(systemName: "pencil").font(.caption) }
                                .buttonStyle(.plain).foregroundStyle(Theme.mint).disabled(working).accessibilityLabel(L10n.f("Rename key %@", profile.name))
                        }
                        Text(Self.walletCount(profile.accounts.count)).font(Theme.caption).foregroundStyle(Theme.secondary)
                    }
                    Spacer()
                    if let totalText { Text(totalText).font(Theme.subheadline).foregroundStyle(Theme.secondary) }
                    // Owner, 19 Dec: "imported additional master key but can't switch to that wallet or rename".
                    // Open, rename and default are now right on the key, not only under Organize and manage.
                    Menu {
                        if let first = profile.accounts.first { Button { openOther(root: profile.address, account: first) } label: { Label("Open this key", systemImage: "arrow.right.circle") } }
                        Button { nameDraft = profile.name; editingRoot = profile } label: { Label("Rename key", systemImage: "pencil") }
                        if profile.address != wallet.localWallet?.defaultRoot {
                            Button { setDefault(profile.address) } label: { Label("Open at launch if the last wallet is gone", systemImage: "star") }
                        }
                    } label: { Image(systemName: "ellipsis.circle").font(.title3).foregroundStyle(Theme.mint).padding(.leading, 4) }
                        .disabled(working).accessibilityLabel("Manage " + profile.name)
                }
            }.tint(Theme.mint)
        }
    }
    @ViewBuilder private func otherAccountRow(_ profile: WalletProfile, _ account: WalletAccount) -> some View {
        let saved: SavedBalance? = savedBalances[account.address]
        let opening: Bool = working && openingOther == account.address
        VStack(alignment: .leading, spacing: 4) {
            Button { openOther(root: profile.address, account: account) } label: {
                HStack(spacing: 10) {
                    Text(account.name).foregroundStyle(Theme.text)
                    Spacer()
                    if opening { ProgressView().tint(Theme.mint) }
                    else if let saved { Text(wallet.amount(saved.amount) + " NOID").font(Theme.subheadline).foregroundStyle(Theme.text) }
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(Theme.secondary)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).disabled(working).accessibilityHint("Opens this wallet")
            HStack(spacing: 8) {
                Text(Self.short(account.address)).font(.caption.monospaced()).foregroundStyle(Theme.secondary)
                addressTools(account.address)
                Spacer()
            }
        }.padding(.vertical, 10)
    }
    /// Copy, share and QR for a wallet's public address (never its key). The copied address expires after two minutes.
    @ViewBuilder private func addressTools(_ address: String) -> some View {
        let copied: Bool = copiedAddress == address
        HStack(spacing: 14) {
            Button {
                UIPasteboard.general.setItems([["public.utf8-plain-text": address]], options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(120)])
                copiedAddress = address
            } label: { Image(systemName: copied ? "checkmark" : "doc.on.doc").font(.caption) }
                .buttonStyle(.plain).accessibilityLabel(copied ? "Address copied" : "Copy address")
            ShareLink(item: address) { Image(systemName: "square.and.arrow.up").font(.caption) }
                .buttonStyle(.plain).accessibilityLabel("Share address")
            Button { qrAddress = address } label: { Image(systemName: "qrcode").font(.caption) }
                .buttonStyle(.plain).accessibilityLabel("Show address QR code")
        }.foregroundStyle(Theme.mint)
    }
    /// Opens a wallet that belongs to another master key: one identity check, then the key, then the wallet under it.
    /// If the second step fails the app still follows the key that was opened, so the screen never disagrees with storage.
    private func openOther(root: String, account: WalletAccount) {
        openingOther = account.address
        perform { token in
            let context = try await wallet.requireAuthentication("Open this wallet")
            guard valid(token) else { return }
            var summary: WalletSummary = try await WalletVault.shared.selectWallet(root, context: context)
            guard valid(token) else { return }
            if summary.selectedIndex != account.index {
                do { summary = try await WalletVault.shared.selectAccount(account.index, context: context) }
                catch { wallet.apply(summary); throw error }
                guard valid(token) else { return }
            }
            wallet.apply(summary); dismiss()
        }
    }
    private var visibleProfiles: [WalletProfile] { (wallet.localWallet?.profiles ?? []).filter { !$0.hidden } }
    private var keyLine: String {
        let count: String = wallet.accounts.count == 1 ? "1 wallet" : "\(wallet.accounts.count) wallets"
        guard let name = wallet.localWallet?.profiles.first(where: { $0.address == wallet.localWallet?.selectedRoot })?.name, !name.isEmpty else { return count }
        return name + " · " + count
    }
    /// Everything that adds or manages, below the last wallet: one main button, two small ones, then two rows.
    @ViewBuilder private var bottomActions: some View {
        let verified: Bool = wallet.localWallet?.recoveryVerified == true
        Button { add() } label: { Text("Add wallet under this key").frame(maxWidth: .infinity) }
            .buttonStyle(MintButtonStyle()).disabled(working || !verified)
        HStack(spacing: 10) {
            Button { importing = true } label: { Text("Import key").frame(maxWidth: .infinity) }
                .buttonStyle(ThemedButtonStyle()).disabled(working || !verified).accessibilityLabel("Import a separate master key")
            Button { creatingSeparate = true } label: { Text("New separate key").frame(maxWidth: .infinity) }
                .buttonStyle(ThemedButtonStyle()).disabled(working || !verified).accessibilityLabel("Create a separate wallet with its own master key")
        }
        Text("Finds wallets you already used first, by looking up addresses (never the key) in the explorer.").font(Theme.caption).foregroundStyle(Theme.secondary)
        Panel {
            NavigationLink { WalletSetupView(mode: .manage) } label: {
                HStack(spacing: 10) {
                    Image(systemName: "lock.shield").foregroundStyle(Theme.mint)
                    Text("View master key backup").foregroundStyle(Theme.text)
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(Theme.secondary)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).disabled(working)
            Divider()
            DisclosureGroup(isExpanded: $showManagement) {
                manageKeys
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "slider.horizontal.3").foregroundStyle(Theme.mint)
                    Text("Organize and manage").foregroundStyle(Theme.text)
                }
            }.tint(Theme.mint)
        }
        DisclosureGroup("Find previously used accounts", isExpanded: $showDiscovery) {
            Text("Looks up 20 public addresses in the explorer, never your key. Results can be incomplete.").font(Theme.footnote).foregroundStyle(Theme.secondary)
            Button("Scan wallets \(scanStart + 1)–\(scanStart + 20)") { scan() }.buttonStyle(ThemedButtonStyle()).disabled(working || wallet.offlineMode || !verified || scanStart > 99981)
        }.tint(Theme.mint)
    }
    /// The master keys on this phone, each with its menu (rename, default, hide, remove). Tapping one opens it.
    @ViewBuilder private var manageKeys: some View {
        let hiddenProfiles: [WalletProfile] = (wallet.localWallet?.profiles ?? []).filter { $0.hidden }
        VStack(alignment: .leading, spacing: 12) {
            ForEach(visibleProfiles) { profile in walletRow(profile) }
            if !hiddenProfiles.isEmpty {
                Button(showHidden ? "Collapse hidden wallets" : "Show hidden wallets (\(hiddenProfiles.count))") { showHidden.toggle() }
                    .font(Theme.subheadline).foregroundStyle(Theme.secondary)
                if showHidden { ForEach(hiddenProfiles) { profile in walletRow(profile) } }
            }
            if (wallet.localWallet?.profiles.count ?? 0) > 1 {
                Button { walletOrderDraft = wallet.localWallet?.profiles ?? []; reorderingWallets = true } label: {
                    Label("Reorder master keys", systemImage: "line.3.horizontal").font(Theme.subheadline)
                }.foregroundStyle(Theme.mint).disabled(working)
            }
            Text("Rename, set default, hide or remove each key from its menu.")
                .font(Theme.caption).foregroundStyle(Theme.secondary)
        }.padding(.top, 8)
    }
    @ViewBuilder private var keyTotal: some View {
        let known: [UInt64] = wallet.accounts.compactMap { savedBalances[$0.address]?.micro }
        Panel {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: "key.fill").font(.title3).foregroundStyle(Theme.mint)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) { levelChip("KEY"); Text("Total under this key").font(Theme.headline) }
                    HStack(spacing: 6) {
                        Text(keyLine).font(Theme.caption).foregroundStyle(Theme.secondary)
                        if let profile = wallet.localWallet?.profiles.first(where: { $0.address == wallet.localWallet?.selectedRoot }) {
                            Button { nameDraft = profile.name; editingRoot = profile } label: { Image(systemName: "pencil").font(.caption) }
                                .buttonStyle(.plain).foregroundStyle(Theme.mint).disabled(working).accessibilityLabel(L10n.f("Rename key %@", profile.name))
                        }
                    }
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Text(wallet.amount(Self.total(known).flatMap { Amounts.format(String($0)) } ?? "—")).font(.system(size: 22, weight: .semibold, design: .rounded))
                    Text("NOID").font(Theme.caption).foregroundStyle(Theme.secondary)
                }
            }
            if known.count < wallet.accounts.count {
                Text("Counts the wallets this phone has verified so far. Open a wallet to verify its balance.").font(Theme.caption).foregroundStyle(Theme.secondary)
            }
        }
    }
    /// Build 119 (owner, 19 Dec: "more clear what you are naming"): a small level label, KEY or WALLET.
    @ViewBuilder private func levelChip(_ text: String) -> some View {
        Text(L10n.t(text)).font(.system(size: 9, weight: .bold)).tracking(0.6).padding(.horizontal, 6).padding(.vertical, 2)
            .foregroundStyle(Theme.secondary).overlay(Capsule().stroke(Theme.secondary.opacity(0.5), lineWidth: 1))
            .accessibilityHidden(true)
    }
    /// Names that were never chosen by the person: the key can take its only wallet's name in one tap.
    static func isDefaultKeyName(_ name: String) -> Bool {
        name.range(of: #"^(Wallet \d+|Main wallet|Main)$"#, options: .regularExpression) != nil
    }
    @ViewBuilder private func badge(_ text: String, strong: Bool) -> some View {
        Text(text).font(Theme.caption2.weight(.semibold)).padding(.horizontal, 10).padding(.vertical, 4)
            .foregroundStyle(strong ? Theme.mint : Theme.secondary)
            .background((strong ? Theme.mint : Theme.secondary).opacity(0.14), in: Capsule())
    }
    @State private var message: String?
    @State private var failure: String?
    @State private var switching: UInt32?
    @State private var scanStart: UInt32 = 0
    @State private var task: Task<Void, Never>?
    @State private var generation = UUID()
    @State private var importing = false
    @State private var creatingSeparate = false
    @State private var showHidden = false
    @State private var showManagement = false
    @State private var showDiscovery = false
    @State private var removingRoot: WalletProfile?
    @State private var removingAccount: WalletAccount?
    @State private var editingRoot: WalletProfile?
    /// Build 119: after naming a key's only wallet, offer the same name for a key that still has its default name.
    @State private var keyNameOffer: (root: String, keyName: String, name: String)?
    @State private var editingAccount: WalletAccount?
    @State private var nameDraft = ""
    @State private var orderTick = 0
    @State private var reorderingAccounts = false
    @State private var reorderingWallets = false
    @State private var walletOrderDraft: [WalletProfile] = []
    /// Display order of the accounts under the selected key, saved on this device (public addresses only).
    private var orderKey: String { "accounts.displayOrder.v1." + (wallet.accounts.first(where: { $0.index == 0 })?.address ?? "") }
    private var orderedAccounts: [WalletAccount] {
        _ = orderTick
        let saved = (UserDefaults.standard.string(forKey: orderKey) ?? "").split(separator: ",").compactMap { UInt32($0) }
        return wallet.accounts.enumerated().sorted { a, b in
            let ia = saved.firstIndex(of: a.element.index) ?? (saved.count + a.offset)
            let ib = saved.firstIndex(of: b.element.index) ?? (saved.count + b.offset)
            return ia < ib
        }.map(\.element)
    }
    private func saveAccountOrder(_ accounts: [WalletAccount]) {
        UserDefaults.standard.set(accounts.map { String($0.index) }.joined(separator: ","), forKey: orderKey)
        orderTick += 1
    }
    /// Applies a dragged wallet order with one authentication, one step at a time through the vault.
    private func applyWalletOrder(_ target: [String]) {
        perform { token in
            var current = wallet.localWallet?.profiles.map(\.address) ?? []
            guard current != target, Set(current) == Set(target) else { return }
            let context = try await wallet.requireAuthentication("Reorder wallets")
            guard valid(token) else { return }
            for (position, root) in target.enumerated() {
                while let at = current.firstIndex(of: root), at > position {
                    let summary = try await WalletVault.shared.moveWallet(root, by: -1, context: context)
                    current.swapAt(at, at - 1)
                    guard valid(token) else { return }; wallet.apply(summary)
                }
            }
        }
    }
    private func moveAccount(_ index: UInt32, by offset: Int) {
        var order = orderedAccounts.map(\.index)
        guard let at = order.firstIndex(of: index), order.indices.contains(at + offset) else { return }
        order.swapAt(at, at + offset)
        UserDefaults.standard.set(order.map(String.init).joined(separator: ","), forKey: orderKey)
        withAnimation { orderTick += 1 }
    }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                UnavailableNotice(needs:[.backup])
                Text("Your wallets").font(Theme.editorial(34))
                Text("Tap a wallet to open it. Each separate master key needs its own backup.").font(Theme.subheadline).foregroundStyle(Theme.secondary)
                keyTotal
                ForEach(orderedAccounts) { account in
                    let current: Bool = account.index == wallet.selectedIndex
                    let saved: SavedBalance? = savedBalances[account.address]
                    Panel(accent: current) {
                        // Tapping the card opens the wallet. It is not one big button, so the pencil and copy buttons
                        // inside it work on their own.
                        Group {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(spacing: 8) { levelChip("WALLET"); Text(account.name).font(Theme.headline)
                                    Button { nameDraft = account.name; editingAccount = account } label: { Image(systemName: "pencil").font(.subheadline) }
                                        .buttonStyle(.plain).foregroundStyle(Theme.mint).disabled(working).accessibilityLabel(L10n.f("Rename wallet %@", account.name))
                                    Spacer()
                                    if switching == account.index && working { ProgressView().tint(Theme.mint) }
                                    else if current { badge("Open", strong: true) }
                                    else if account.index == 0 { badge("Default", strong: false) } }
                                if let saved {
                                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                                        Text(wallet.amount(saved.amount)).font(.system(size: 28, weight: .semibold, design: .rounded))
                                        Text("NOID").font(Theme.caption).foregroundStyle(Theme.secondary)
                                    }
                                } else {
                                    Text(account.knownUsed ? "Has activity" : "Balance not checked yet").font(Theme.subheadline).foregroundStyle(Theme.secondary)
                                }
                                HStack(spacing: 8) {
                                    Text(Self.short(account.address)).font(.caption.monospaced()).foregroundStyle(Theme.secondary)
                                    addressTools(account.address)
                                    Spacer()
                                    if let saved {
                                        Label(L10n.f(saved.afterSending ? "After sending · block %@" : "Verified · block %@", saved.height.formatted()), systemImage: saved.afterSending ? "clock.arrow.circlepath" : "checkmark.shield").font(Theme.caption2).foregroundStyle(Theme.secondary)
                                    }
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                            .onTapGesture { if !working { select(account.index) } }
                        }
                        .accessibilityAction(named: current ? "Current wallet" : "Open this wallet") { if !working { select(account.index) } }
                        // The first wallet of a key can't be removed. Removing asks first (see the dialog below).
                        if account.index != 0 {
                            HStack { Spacer()
                                Button { removingAccount = account } label: { Image(systemName: "trash").font(.subheadline) }
                                    .buttonStyle(.plain).foregroundStyle(.red).disabled(working).accessibilityLabel("Remove " + account.name)
                            }
                        }
                    }
                }
                if wallet.accounts.count > 1 {
                    Button { reorderingAccounts = true } label: { Label("Reorder accounts", systemImage: "line.3.horizontal").font(Theme.caption) }
                        .foregroundStyle(Theme.mint).disabled(working)
                }
                otherKeys
                bottomActions
                if working { ProgressView() }
                if let message { Text(L10n.t(message)).font(Theme.footnote).foregroundStyle(Theme.secondary) }
            }.padding(24)
        }.background(AmbientBackground()).navigationTitle("Wallets").navigationBarTitleDisplayMode(.inline)
        .task(id: balanceKey) { await loadSavedBalances() }
        .navigationDestination(isPresented: $importing) { WalletSetupView(mode: .importAdditional) }
        .navigationDestination(isPresented: $creatingSeparate) { WalletSetupView(mode: .createAdditional) }
        .alert("Couldn't finish that", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(failure ?? "") }
        .alert("Rename master key", isPresented: Binding(get: { editingRoot != nil }, set: { if !$0 { editingRoot = nil } })) {
            TextField("Key name", text: $nameDraft)
            Button("Cancel", role: .cancel) { editingRoot = nil }
            Button("Save") { if let profile = editingRoot { renameRoot(profile.address, name: nameDraft) }; editingRoot = nil }
        } message: { Text(editingRoot.map(keyRenameMessage) ?? "") }
        .alert("Rename wallet", isPresented: Binding(get: { editingAccount != nil }, set: { if !$0 { editingAccount = nil } })) {
            TextField("Wallet name", text: $nameDraft)
            Button("Cancel", role: .cancel) { editingAccount = nil }
            Button("Save") { if let account = editingAccount { renameAccount(account.index, name: nameDraft) }; editingAccount = nil }
        } message: { Text(editingAccount.map(walletRenameMessage) ?? "") }
        .confirmationDialog(keyNameOffer.map { L10n.f("Also call the key \u{201C}%@\u{201D}?", $0.name) } ?? "",
                            isPresented: Binding(get: { keyNameOffer != nil }, set: { if !$0 { keyNameOffer = nil } }), titleVisibility: .visible) {
            if let offer = keyNameOffer {
                Button("Yes") { renameRoot(offer.root, name: offer.name); keyNameOffer = nil }
                Button(L10n.f("Keep \u{201C}%@\u{201D}", offer.keyName), role: .cancel) { keyNameOffer = nil }
            }
        } message: { Text("This key holds only this wallet. Names never change addresses, keys or backups.") }
        .sheet(isPresented: $reorderingAccounts) {
            NavigationStack {
                List {
                    ForEach(orderedAccounts) { account in
                        VStack(alignment: .leading, spacing: 2) { Text(account.name); Text(account.address).font(.caption2.monospaced()).lineLimit(1).truncationMode(.middle).foregroundStyle(Theme.secondary) }
                    }.onMove { source, destination in
                        var order = orderedAccounts; order.move(fromOffsets: source, toOffset: destination); saveAccountOrder(order)
                    }
                }
                .environment(\.editMode, .constant(.active))
                .navigationTitle("Reorder accounts").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { reorderingAccounts = false } } }
            }
        }
        .sheet(isPresented: $reorderingWallets) {
            NavigationStack {
                List {
                    ForEach(walletOrderDraft) { profile in
                        VStack(alignment: .leading, spacing: 2) { Text(profile.name); Text(profile.address).font(.caption2.monospaced()).lineLimit(1).truncationMode(.middle).foregroundStyle(Theme.secondary) }
                    }.onMove { walletOrderDraft.move(fromOffsets: $0, toOffset: $1) }
                }
                .environment(\.editMode, .constant(.active))
                .navigationTitle("Reorder wallets").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { reorderingWallets = false } }
                    ToolbarItem(placement: .confirmationAction) { Button("Save") { let order = walletOrderDraft.map(\.address); reorderingWallets = false; applyWalletOrder(order) } }
                }
            }
        }
        .confirmationDialog("Remove local master key?", isPresented: Binding(get: { removingRoot != nil }, set: { if !$0 { removingRoot = nil } }), titleVisibility: .visible) {
            if let profile = removingRoot {
                Button("Remove \(profile.name) from this device", role: .destructive) { removeRoot(profile.address) }
            }
        } message: { Text("This deletes its local secret and saved account list. It does not move or erase on-chain funds. Confirm you have its master key backup. Pending payments block removal.") }
        .confirmationDialog("Remove saved account?", isPresented: Binding(get: { removingAccount != nil }, set: { if !$0 { removingAccount = nil } }), titleVisibility: .visible) {
            if let account = removingAccount {
                Button("Remove \(account.name) from this device", role: .destructive) { removeAccount(account.index) }
            }
        } message: { Text("This removes the account from the list, not its funds or master key. You can derive it again with its account index.") }
        .sheet(isPresented: Binding(get: { qrAddress != nil }, set: { if !$0 { qrAddress = nil } })) {
            if let address = qrAddress { AddressQRSheet(address: address) }
        }
        .onChange(of: wallet.locked) { _, locked in if locked { cancel(); qrAddress = nil } }
        .onChange(of: wallet.offlineMode) { _, offline in if offline { cancel() } }
        .onDisappear { cancel() }
    }
    private func walletRow(_ profile: WalletProfile) -> some View {
        Panel {
            HStack(alignment: .top, spacing: 12) {
                Button { selectRoot(profile.address) } label: {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            levelChip("KEY")
                            Text(profile.name).font(Theme.headline)
                            if profile.address == wallet.localWallet?.selectedRoot { Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.mint) }
                        }
                        Text(profile.address).font(.caption.monospaced()).lineLimit(2).foregroundStyle(Theme.secondary)
                        if profile.address == wallet.localWallet?.defaultRoot { Text("DEFAULT").font(.caption2.weight(.semibold)).foregroundStyle(Theme.mint) }
                        if profile.hidden { Text("HIDDEN FROM MAIN LIST").font(Theme.caption2).foregroundStyle(Theme.secondary) }
                    }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(.plain).disabled(working)
                if showManagement { Menu {
                    Button("Rename key") { nameDraft = profile.name; editingRoot = profile }
                    if profile.address != wallet.localWallet?.defaultRoot && !profile.hidden {
                        Button("Set as default") { setDefault(profile.address) }
                    }
                    if (wallet.localWallet?.profiles.count ?? 0) > 1 {
                        Button("Reorder wallets") { walletOrderDraft = wallet.localWallet?.profiles ?? []; reorderingWallets = true }
                    }
                    Button(profile.hidden ? "Show wallet" : "Hide wallet") { setHidden(profile.address, hidden: !profile.hidden) }
                    Button("Remove from this device", role: .destructive) { removingRoot = profile }
                } label: { Image(systemName: "ellipsis.circle").font(.title3).foregroundStyle(Theme.mint) }
                    .accessibilityLabel("Manage \(profile.name)").disabled(working)
                }
            }
        }
    }
    private func cancel() { generation = UUID(); task?.cancel(); task = nil; working = false }
    private func perform(_ operation: @escaping (UUID) async throws -> Void) {
        guard !working, !wallet.locked else { return }
        working = true; message = nil; generation = UUID(); let token = generation
        task = Task {
            defer { if token == generation { working = false; task = nil } }
            do { try await operation(token) } catch { if valid(token), !(error is CancellationError) { failure = error.localizedDescription } }
        }
    }
    private func valid(_ token: UUID) -> Bool { token == generation && !wallet.locked && !Task.isCancelled }
    private func select(_ index: UInt32) {
        // Build 230: tapping the account you're already on just closes the list.
        guard index != wallet.selectedIndex else { dismiss(); return }
        switching = index
        perform { token in
            let context = try await wallet.sessionOrAuthenticate("Switch wallet account")
            guard valid(token) else { return }
            let summary = try await WalletVault.shared.selectAccount(index, context: context)
            guard valid(token) else { return }; wallet.apply(summary); dismiss()
        }
    }
    private func keyRenameMessage(_ profile: WalletProfile) -> String {
        let wallets = profile.address == wallet.localWallet?.selectedRoot ? wallet.accounts : profile.accounts
        let listed = wallets.prefix(3).map { $0.name + " (" + SaveableAddress.shortened($0.address) + ")" }.joined(separator: ", ")
        let holds = wallets.count == 1 ? L10n.f("This key holds 1 wallet: %@.", listed) : L10n.f("This key holds %@ wallets: %@.", String(wallets.count), listed + (wallets.count > 3 ? "…" : ""))
        return holds + " " + L10n.t("The key's backup is unchanged. Names never change addresses, keys or backups.")
    }
    private func walletRenameMessage(_ account: WalletAccount) -> String {
        let key = wallet.localWallet?.profiles.first(where: { $0.address == wallet.localWallet?.selectedRoot })?.name ?? ""
        return L10n.f("This address: %@, under the key %@.", SaveableAddress.shortened(account.address), key) + " " + L10n.t("Names never change addresses, keys or backups.")
    }
    private func renameRoot(_ root: String, name: String) {
        perform { token in
            let context = try await wallet.requireAuthentication("Rename this wallet")
            guard valid(token) else { return }
            let summary = try await WalletVault.shared.renameWallet(root, to: name, context: context)
            guard valid(token) else { return }; wallet.apply(summary)
        }
    }
    private func setDefault(_ root: String) {
        perform { token in
            let context = try await wallet.requireAuthentication("Set default wallet")
            guard valid(token) else { return }
            let summary = try await WalletVault.shared.setDefaultWallet(root, context: context)
            guard valid(token) else { return }; wallet.apply(summary)
        }
    }
    private func moveRoot(_ root: String, by offset: Int) {
        perform { token in
            let context = try await wallet.requireAuthentication("Reorder wallets")
            guard valid(token) else { return }
            let summary = try await WalletVault.shared.moveWallet(root, by: offset, context: context)
            guard valid(token) else { return }; wallet.apply(summary)
        }
    }
    private func setHidden(_ root: String, hidden: Bool) {
        perform { token in
            let context = try await wallet.requireAuthentication(hidden ? "Hide a wallet from the list" : "Show a hidden wallet")
            guard valid(token) else { return }
            let summary = try await WalletVault.shared.setWalletHidden(root, hidden: hidden, context: context)
            guard valid(token) else { return }; wallet.apply(summary)
        }
    }
    private func renameAccount(_ index: UInt32, name: String) {
        perform { token in
            let context = try await wallet.requireAuthentication("Rename this account")
            guard valid(token) else { return }
            let summary = try await WalletVault.shared.renameAccount(index, to: name, context: context)
            guard valid(token) else { return }; wallet.apply(summary)
            let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if wallet.accounts.count == 1, !clean.isEmpty,
               let key = wallet.localWallet?.profiles.first(where: { $0.address == wallet.localWallet?.selectedRoot }),
               Self.isDefaultKeyName(key.name), key.name != clean {
                keyNameOffer = (key.address, key.name, clean)
            }
        }
    }
    private func selectRoot(_ root: String) {
        perform { token in
            let context = try await wallet.requireAuthentication("Switch master key")
            guard valid(token) else { return }
            let summary = try await WalletVault.shared.selectWallet(root, context: context)
            guard valid(token) else { return }; wallet.apply(summary)
        }
    }
    private func removeRoot(_ root: String) {
        perform { token in
            let context = try await wallet.requireAuthentication("Remove this wallet from this device",fresh:true)
            guard valid(token) else { return }
            let summary = try await WalletVault.shared.removeWallet(root, context: context)
            guard valid(token) else { return }
            if let summary { wallet.apply(summary) } else { wallet.clearLocalWallet(); dismiss() }
        }
    }
    private func removeAccount(_ index: UInt32) {
        perform { token in
            let context = try await wallet.requireAuthentication("Remove this saved account",fresh:true)
            guard valid(token) else { return }
            let summary = try await WalletVault.shared.removeAccount(index, context: context)
            guard valid(token) else { return }; wallet.apply(summary)
        }
    }
    private func add() {
        perform { token in
            let context = try await wallet.requireAuthentication("Add a wallet under this master key")
            guard valid(token) else { return }
            // Build 41/240 (owner: "if you add addresses to key make sure it finds used addresses or ones with balance
            // first"): the next 20 addresses of this key are checked before a new, empty wallet is created. Any that
            // hold a balance or have history are added instead. A lookup that fails counts as "not found", never as used.
            if !wallet.offlineMode {
                message = "Checking for wallets you already used…"
                let start: UInt32 = (wallet.accounts.map(\.index).max() ?? 0) + 1
                let candidates = try await WalletVault.shared.candidates(start: start, context: context)
                var used: [WalletAccount] = []
                for account in candidates {
                    guard valid(token), !wallet.offlineMode else { return }
                    if await Self.isUsed(account.address) { used.append(account) }
                }
                guard valid(token) else { return }
                if !used.isEmpty {
                    let summary = try await WalletVault.shared.rememberUsed(used, context: context)
                    guard valid(token) else { return }; wallet.apply(summary)
                    message = used.count == 1 ? "Found 1 wallet you already used under this key and added it." : "Found \(used.count) wallets you already used under this key and added them."
                    return
                }
            }
            let summary = try await WalletVault.shared.addAccount(context: context)
            guard valid(token) else { return }; wallet.apply(summary)
            message = "Wallet added. Your master key backs it up too."
        }
    }
    /// An address counts as used when the explorer shows a balance, history or mined blocks for it.
    static func isUsed(_ result: [String: Any]) -> Bool {
        let activity = result["activity"] as? [String: Any]
        let archive = result["archive"] as? [String: Any]
        let balance = UInt64(result["balance_micronoid"] as? String ?? "") ?? 0
        return balance > 0 || (activity?["total"] as? Int ?? 0) > 0 || (archive?["tx_count"] as? Int ?? 0) > 0 || (result["blocks_mined"] as? Int ?? 0) > 0
    }
    private static func isUsed(_ address: String) async -> Bool {
        guard let result = try? await ExplorerClient.shared.address(address) else { return false }
        return isUsed(result)
    }
    private func scan() {
        perform { token in
            let context = try await wallet.requireAuthentication("Discover accounts from your master key")
            guard valid(token), !wallet.offlineMode else { return }
            let candidates = try await WalletVault.shared.candidates(start: scanStart, context: context)
            var used: [WalletAccount] = []
            for account in candidates {
                guard valid(token), !wallet.offlineMode else { return }
                let result = try await ExplorerClient.shared.address(account.address)
                let activity = result["activity"] as? [String: Any]
                let archive = result["archive"] as? [String: Any]
                let balance = UInt64(result["balance_micronoid"] as? String ?? "") ?? 0
                if balance > 0 || (activity?["total"] as? Int ?? 0) > 0 || (archive?["tx_count"] as? Int ?? 0) > 0 || (result["blocks_mined"] as? Int ?? 0) > 0 { used.append(account) }
            }
            guard valid(token), !wallet.offlineMode else { return }
            let summary = try await WalletVault.shared.rememberUsed(used, context: context)
            guard valid(token) else { return }; wallet.apply(summary)
            scanStart += 20
            message = "Found \(used.count) used accounts. Scan more to keep looking."
        }
    }
}

/// A wallet's receiving address as a QR code, with the full address and Share. Public address only.
struct AddressQRSheet: View {
    let address: String
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                if let qr = ReceiveView.qr(address) {
                    Image(uiImage: qr).interpolation(.none).resizable().scaledToFit().frame(maxWidth: 240).padding(20)
                        .background(.white, in: RoundedRectangle(cornerRadius: 20)).accessibilityLabel("QR code for this address")
                }
                Text(address).font(.system(size: 14, design: .monospaced)).multilineTextAlignment(.center).textSelection(.enabled)
                ShareLink(item: address) { Label("Share", systemImage: "square.and.arrow.up") }.buttonStyle(MintButtonStyle())
                Text("Check the full address before sharing it.").font(Theme.footnote).foregroundStyle(.orange)
            }.padding(24).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(AmbientBackground()).navigationTitle("Address").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}
