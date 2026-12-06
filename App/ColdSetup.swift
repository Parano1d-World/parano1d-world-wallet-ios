import SwiftUI
import LocalAuthentication

/// Cold wallet setup, one step at a time (owner, 6 Dec 14:33: "a cold wallet setup menu by menu with active reading of
/// detected settings… a beautiful visual menu step by step, not an ugly long page of words"). Each step reads the
/// phone's real state live (internet, Bluetooth, passcode, wallet, paper backup, key passphrase) and lights its checks
/// as they pass; Continue unlocks only when the step's checks are green. Nothing here signs or changes a key: the last
/// step only sets this phone's role, exactly as the old screen did.
struct ColdSetupFlow: View {
    @AppStorage(ColdWallet.roleKey) private var role = ""
    @AppStorage(KeySeal.enabledKey) private var sealed = false
    @EnvironmentObject private var wallet: WalletState
    @StateObject private var connection = ColdConnection()
    @State private var path: Path? = nil
    @State private var step = 0
    @State private var passcode = false
    @State private var understood = false
    /// signer: this iPhone holds the key. watcher: this iPhone is the everyday phone. graphene / android: another phone
    /// holds the key; this iPhone shows its setup steps, then becomes the everyday phone.
    enum Path { case signer, watcher, graphene, android }
    @State private var confirmed = Set<String>()
    /// Names this device the way the person sees it: "This iPhone" on an iPhone, "This iPad" on an iPad.
    private static let pad = UIDevice.current.userInterfaceIdiom == .pad

    private var usedOnline: Bool {
        let base = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
        return base.map { FileManager.default.fileExists(atPath: $0.appendingPathComponent("VerifiedNode/accepted.json").path) } ?? false
    }
    private var hasWallet: Bool { wallet.localWallet != nil }
    private var backedUp: Bool { wallet.localWallet?.recoveryVerified == true }

    struct Check: Identifiable { let id: String; let title: String; let detail: String; let ok: Bool; var warn = false; var info: Int? = nil }
    struct Step { let icon: String; let title: String; let lead: String; let checks: [Check]; let ready: Bool; var action: AnyView? = nil }

    private var signerSteps: [Step] {
        [
            // Owner, 6 Dec 14:42: the app has to be downloaded online, so step 1 explains the ideal setup and the risk,
            // and lets the person continue once they've read it, even on a phone that has been online.
            Step(icon: "iphone.gen3", title: "Recommended setup", lead: "On iPhone, use a spare one kept only for this. It needs the internet once, to download this app; the key is made later, after the phone is offline, and never touches the internet.",
                 checks: [Check(id: "i1", title: "Erase the phone and update iOS", detail: "Settings, General, Transfer or Reset. Install the latest iOS while still online.", ok: true, info: 1),
                          Check(id: "i2", title: "Install only this app", detail: "Download it from the App Store. Add nothing else.", ok: true, info: 2),
                          Check(id: "i3", title: "Go offline before opening it", detail: "Turn on Airplane Mode and turn off Wi-Fi and Bluetooth, then open the app and create the wallet.", ok: true, info: 3),
                          Check(id: "used", title: usedOnline ? "This phone has checked the chain online with this app" : "No online use of the wallet found", detail: usedOnline ? "If its wallet was created while online, the key may have been exposed. Best: erase and start again offline." : "Good. Keep it offline from now on.", ok: !usedOnline, warn: usedOnline)],
                 ready: understood,
                 action: AnyView(Toggle(isOn: $understood) { VStack(alignment: .leading, spacing: 2) {
                        Text(Device.say("I understand")).font(Theme.body)
                        Text(Device.say(usedOnline ? "I accept the risk of using a phone that has been online." : "A phone's radios are switched off, not removed. Below a dedicated hardware wallet, but the strongest option for NOID.")).font(Theme.caption).foregroundStyle(usedOnline ? .orange : Theme.secondary)
                    } }.tint(Theme.mint).padding(14).themedCard(16).themedOutline(16, understood ? Theme.mint.opacity(0.45) : Theme.line, 1))),
            Step(icon: "airplane", title: "Go fully offline", lead: "Turn on Airplane Mode, then turn off Wi-Fi and Bluetooth in Control Center.",
                 checks: [Check(id: "net", title: "Internet", detail: connection.networkUp ? "On. Turn on Airplane Mode and turn off Wi-Fi." : "Off", ok: !connection.networkUp),
                          Check(id: "bt", title: "Bluetooth", detail: connection.bluetoothLabel, ok: connection.bluetooth == "off")],
                 ready: connection.offline),
            Step(icon: "lock.iphone", title: "Device passcode", lead: "The key can only be stored while the phone has a passcode.",
                 checks: [Check(id: "code", title: "Passcode", detail: passcode ? "Set" : "Not set. Add one in iPhone Settings, Face ID and Passcode.", ok: passcode)],
                 ready: passcode),
            Step(icon: "key.horizontal", title: "Wallet and paper backup", lead: "Create a new wallet here while offline, or restore one from its master key, from any Parano1d World wallet. Then confirm the paper backup.",
                 checks: [Check(id: "wallet", title: "Wallet on this phone", detail: hasWallet ? "On this phone" : "Create or restore it from the start screen while offline.", ok: hasWallet),
                          Check(id: "paper", title: "Paper backup confirmed", detail: backedUp ? "Confirmed" : "Open the backup and confirm the words.", ok: backedUp)],
                 ready: hasWallet && backedUp,
                 action: hasWallet && !backedUp ? AnyView(NavigationLink { WalletSetupView() } label: { Label("Open backup", systemImage: "doc.text") }.buttonStyle(ThemedButtonStyle())) : nil),
            Step(icon: "lock.shield", title: "Key passphrase", lead: "Required on a cold phone. It seals the key a second time; you type it to unlock and before every signature.",
                 checks: [Check(id: "seal", title: "Key passphrase", detail: sealed ? "On" : "Not set yet", ok: sealed)],
                 ready: sealed,
                 action: sealed ? nil : AnyView(NavigationLink { KeyPassphraseView() } label: { Label("Set key passphrase", systemImage: "lock.shield") }.buttonStyle(ThemedButtonStyle()))),
            Step(icon: "snowflake", title: "Ready to go cold", lead: "This phone will show only cold signing and stay in Offline mode. You can leave cold mode later while offline.",
                 checks: [Check(id: "s1", title: "Offline", detail: "", ok: connection.offline), Check(id: "s2", title: "Passcode", detail: "", ok: passcode),
                          Check(id: "s3", title: "Paper backup", detail: "", ok: backedUp), Check(id: "s4", title: "Key passphrase", detail: "", ok: sealed)],
                 ready: connection.offline && passcode && backedUp && sealed),
        ]
    }
    private var watcherSteps: [Step] {
        [
            Step(icon: "iphone.radiowaves.left.and.right", title: "Your everyday phone", lead: "This phone stays online. It prepares payments and sends what the cold phone signs. It never holds the cold key.",
                 checks: [Check(id: "online", title: "Internet", detail: connection.networkUp ? "On" : "Off. Needed to send payments.", ok: connection.networkUp)], ready: connection.networkUp),
            Step(icon: "qrcode.viewfinder", title: "Link the cold phone", lead: "On the cold phone, open Cold wallet: it shows its address as a moving code. You'll scan it next.",
                 checks: [Check(id: "cam", title: "Camera", detail: "Asked when you scan", ok: true)], ready: true),
        ]
    }
    private func done(_ id: String) -> AnyView {
        AnyView(Toggle(isOn: Binding(get: { confirmed.contains(id) }, set: { if $0 { confirmed.insert(id) } else { confirmed.remove(id) } })) {
            Text(Device.say("I've done this")).font(Theme.body)
        }.tint(Theme.mint).padding(14).themedCard(16).themedOutline(16, confirmed.contains(id) ? Theme.mint.opacity(0.45) : Theme.line, 1))
    }
    /// The public Android app download (signed APK + SHA256SUMS) on GitHub.
    static let androidDownload = URL(string: "https://github.com/Parano1d-World/parano1d-world-wallet-android/releases/latest")!
    private func guideStep(_ id: String, icon: String, title: String, lead: String, _ rows: [(String, String)], link: URL? = nil) -> Step {
        let confirm = done(id)
        let action: AnyView
        if let link {
            action = AnyView(VStack(spacing: 10) {
                Link(destination: link) { Label(Device.say("Open the download page"), systemImage: "arrow.down.circle").frame(maxWidth: .infinity) }.buttonStyle(ThemedButtonStyle())
                Text(link.absoluteString).font(Theme.caption.monospaced()).foregroundStyle(Theme.secondary).textSelection(.enabled).multilineTextAlignment(.center)
                confirm
            })
        } else { action = confirm }
        return Step(icon: icon, title: title, lead: lead,
             checks: rows.enumerated().map { Check(id: "\(id)\($0.offset)", title: $0.element.0, detail: $0.element.1, ok: true, info: $0.offset + 1) },
             ready: confirmed.contains(id), action: action)
    }
    private var linkStep: Step {
        Step(icon: "qrcode.viewfinder", title: Self.pad ? "Link it to this iPad" : "Link it to this iPhone", lead: Self.pad ? "This iPad becomes the everyday device. On the cold phone, open Cold wallet: it shows its address as a moving code. You'll scan it next." : "This iPhone becomes the everyday phone. On the cold phone, open Cold wallet: it shows its address as a moving code. You'll scan it next.",
             checks: [Check(id: "online", title: "Internet", detail: connection.networkUp ? "On" : "Off. Needed to send payments.", ok: connection.networkUp)], ready: connection.networkUp)
    }
    private var grapheneSteps: [Step] {
        [
            // Checked against grapheneos.org's web install guide (6 Dec 2026): a new Pixel must be online once before
            // OEM unlocking can be turned on. That happens on the stock system, before any key exists.
            guideStep("g1", icon: "iphone.gen3", title: "A supported Google Pixel", lead: "Use a Pixel that GrapheneOS supports, bought unlocked (not locked to a carrier). Keep it only for this.",
                      [("Check it's supported", "The list is on grapheneos.org. Carrier-locked Pixels can't be unlocked."),
                       ("No SIM card", "Leave the SIM tray empty, now and later.")]),
            guideStep("g2", icon: "lock.open", title: "Turn on OEM unlocking", lead: "Done once on the Pixel's original system, before GrapheneOS and before any key exists.",
                      [("Connect to Wi-Fi once", "A new Pixel needs the internet once before OEM unlocking can be turned on."),
                       ("Turn on Developer options", "Settings, About phone: tap Build number until it says you're a developer."),
                       ("Turn on OEM unlocking", "Settings, System, Developer options, OEM unlocking.")]),
            guideStep("g3", icon: "desktopcomputer", title: "Install GrapheneOS", lead: "On a computer, use GrapheneOS's official web installer with the Pixel connected by USB cable.",
                      [("Open grapheneos.org/install/web", "In a supported browser on the computer. Not private or incognito mode."),
                       ("Follow every step there", "Unlock the bootloader, flash GrapheneOS, then lock the bootloader again."),
                       ("Turn OEM unlocking off again", "When the installer's last steps tell you to.")]),
            guideStep("g4", icon: "wifi.slash", title: "First start: stay offline", lead: "From here on, the Pixel never goes online.",
                      [("Skip Wi-Fi in setup", "Don't join any network."),
                       ("Keep Wi-Fi and Bluetooth off", "Airplane Mode on. No SIM.")]),
            guideStep("g5", icon: "cable.connector", title: "Install the app by USB", lead: "The app comes from your computer over the cable. The Pixel stays offline.",
                      [("Download on your computer", "The Parano1d World Android app and its SHA256SUMS file, from the releases page of github.com/Parano1d-World/parano1d-world-wallet-android."),
                       ("Check the hash", "The file's SHA-256 must match the published one exactly. If it doesn't, stop."),
                       ("Install over USB", "Turn on USB debugging on the Pixel, run adb install on the computer, then turn USB debugging off again.")], link: Self.androidDownload),
            guideStep("g6", icon: "snowflake", title: "Set up cold mode on the Pixel", lead: "Open the app on the Pixel and follow its cold wallet setup, step by step.",
                      [("Create or restore the wallet offline", "Write the master key on paper and confirm it."),
                       ("Set the key passphrase", "Required on a cold phone."),
                       ("Choose \"This is the cold phone\"", "The Pixel then shows only cold signing.")]),
            linkStep,
        ]
    }
    private var androidSteps: [Step] {
        [
            guideStep("a1", icon: "iphone.gen3", title: "A spare Android phone", lead: "Use a phone kept only for this. It needs the internet once, to install the app.",
                      [("Reset it and update Android", "Install the latest update while still online."),
                       ("Install only the Parano1d World app", "From its releases page: github.com/Parano1d-World/parano1d-world-wallet-android. Add nothing else.")], link: Self.androidDownload),
            guideStep("a2", icon: "airplane", title: "Go offline before opening it", lead: "Turn on Airplane Mode and turn off Wi-Fi and Bluetooth. Keep it that way.",
                      [("Airplane Mode on", "Then Wi-Fi off and Bluetooth off in Quick Settings."),
                       ("Never connect it again", "Updates only for a security fix, with the paper backup at hand.")]),
            guideStep("a3", icon: "snowflake", title: "Set up cold mode on that phone", lead: "Open the app there and follow its cold wallet setup, step by step.",
                      [("Create or restore the wallet offline", "Write the master key on paper and confirm it."),
                       ("Set the key passphrase", "Required on a cold phone."),
                       ("Choose \"This is the cold phone\"", "It then shows only cold signing.")]),
            linkStep,
        ]
    }
    private var steps: [Step] {
        switch path { case .watcher?: return watcherSteps; case .graphene?: return grapheneSteps; case .android?: return androidSteps; default: return signerSteps }
    }
    /// The first earlier step that is no longer green (for example Bluetooth switched back on), if any.
    private var regressed: Int? { steps.prefix(step).firstIndex { !$0.ready } }
    private var canContinue: Bool { regressed == nil && steps[min(step, steps.count - 1)].ready }

    var body: some View {
        ZStack {
            AmbientBackground()
            if let path {
                let current = steps[min(step, steps.count - 1)]
                VStack(spacing: 0) {
                    progress.padding(.horizontal, 24).padding(.top, 12)
                    ScrollView {
                        VStack(spacing: 22) {
                            hero(current.icon, done: current.ready && step == steps.count - 1).padding(.top, 24)
                            VStack(spacing: 8) {
                                Text(Device.say(current.title)).font(Theme.editorial(28)).multilineTextAlignment(.center)
                                Text(Device.say(current.lead)).font(Theme.subheadline).foregroundStyle(Theme.secondary).multilineTextAlignment(.center)
                            }.padding(.horizontal, 28)
                            VStack(spacing: 10) { ForEach(current.checks) { checkRow($0) } }.padding(.horizontal, 20)
                            if let action = current.action { action.padding(.horizontal, 20) }
                            if let back = regressed {
                                Button { withAnimation(.spring) { step = back } } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(L10n.f("Step %@ is no longer complete", String(back + 1))).font(Theme.subheadline.weight(.semibold)).foregroundStyle(Theme.text)
                                            Text(Device.say(steps[back].title)).font(Theme.caption).foregroundStyle(.orange)
                                        }
                                        Spacer(minLength: 0)
                                        Text("Fix").font(Theme.caption.weight(.semibold)).foregroundStyle(Theme.mint)
                                    }.padding(14).themedCard(16).themedOutline(16, Color.orange.opacity(0.6), 1)
                                }.buttonStyle(.plain).padding(.horizontal, 20)
                            } else if !current.ready {
                                Label(Device.say("Continue unlocks when every check is green."), systemImage: "lock").font(Theme.caption).foregroundStyle(Theme.secondary)
                            }
                        }.padding(.bottom, 24).id(step)
                        .transition(.asymmetric(insertion: .move(edge: .trailing).combined(with: .opacity), removal: .move(edge: .leading).combined(with: .opacity)))
                    }
                    footer(current, path: path).padding(20)
                }
            } else { chooser }
        }
        .navigationTitle("Cold wallet").navigationBarTitleDisplayMode(.inline)
        .onAppear { connection.start(); refreshPasscode() }.onDisappear { connection.stop() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in refreshPasscode() }
    }

    private func refreshPasscode() { passcode = LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) }

    private var chooser: some View {
        ScrollView {
            VStack(spacing: 18) {
                hero("snowflake", done: false).padding(.top, 30)
                Text("Cold wallet").font(Theme.editorial(30))
                Text("Savings on a spare phone that never goes online. It signs by QR code; your everyday phone sends.")
                    .font(Theme.subheadline).foregroundStyle(Theme.secondary).multilineTextAlignment(.center).padding(.horizontal, 30)
                sectionTitle("Which phone will hold the key?")
                roleCard(icon: "lock.shield", title: "Pixel with GrapheneOS", detail: "Online once before GrapheneOS goes on, never after. The app arrives by USB.", badge: "Recommended") { begin(.graphene) }
                roleCard(icon: Self.pad ? "ipad" : "iphone.gen3", title: Self.pad ? "This iPad" : "This iPhone", detail: Self.pad ? "A spare iPad kept only for this. Online once to download the app." : "A spare iPhone kept only for this. Online once to download the app.") { begin(.signer) }
                roleCard(icon: "smartphone", title: "An Android phone", detail: "A spare Android phone kept only for this. Online once to install the app.") { begin(.android) }
                sectionTitle("Already have a cold phone?")
                roleCard(icon: "iphone.radiowaves.left.and.right", title: "This is my everyday phone", detail: "Watches the cold wallet and sends what it signs.") { begin(.watcher) }
                Text("A phone's radios are switched off, not removed, so this is below a dedicated hardware wallet. It is the strongest option available for NOID.")
                    .font(Theme.caption).foregroundStyle(Theme.secondary).multilineTextAlignment(.center).padding(.horizontal, 30).padding(.top, 6)
            }.padding(.bottom, 30)
        }
    }

    private func begin(_ next: Path) { confirmed = []; understood = false; withAnimation(.spring) { path = next; step = 0 } }
    private func sectionTitle(_ text: String) -> some View {
        SettingsSectionTitle(title: text).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 26).padding(.top, 8)
    }
    private func roleCard(icon: String, title: String, detail: String, badge: String? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 16) {
                SettingsIcon(systemName: icon, tint: Theme.mint, size: 46, filled: true)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(Device.say(title)).font(Theme.headline).foregroundStyle(Theme.text)
                        if let badge { Text(Device.say(badge)).font(Theme.caption2.weight(.semibold)).foregroundStyle(Theme.mint)
                            .padding(.horizontal, 7).padding(.vertical, 2).overlay(Capsule().strokeBorder(Theme.mint.opacity(0.5), lineWidth: 1)) }
                    }
                    Text(Device.say(detail)).font(Theme.caption).foregroundStyle(Theme.secondary)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").foregroundStyle(Theme.mint)
            }.padding(18).frame(maxWidth: .infinity)
            .themedCard(20).themedOutline(20, Theme.mint.opacity(0.35), 1)
        }.buttonStyle(.plain).padding(.horizontal, 20)
    }

    private var progress: some View {
        HStack(spacing: 6) {
            ForEach(0..<steps.count, id: \.self) { index in
                Capsule().fill(index <= step ? Theme.mint : Theme.line).frame(height: 4)
                    .shadow(color: index == step ? Theme.mint.opacity(0.6) : .clear, radius: 4)
            }
        }.animation(.easeInOut, value: step).accessibilityElement().accessibilityLabel(L10n.f("Step %@ of %@", String(step + 1), String(steps.count)))
    }

    private func hero(_ icon: String, done: Bool) -> some View {
        ZStack {
            Circle().stroke(Theme.mint.opacity(0.18), lineWidth: 14).frame(width: 132, height: 132)
            Circle().stroke(Theme.mint, lineWidth: 3).frame(width: 132, height: 132).shadow(color: Theme.mint.opacity(0.7), radius: 10)
            Circle().fill(Theme.mint.opacity(0.10)).frame(width: 112, height: 112)
            Image(systemName: done ? "checkmark" : icon).font(.system(size: 46, weight: .regular)).foregroundStyle(Theme.mint)
                .contentTransition(.symbolEffect(.replace))
        }.accessibilityHidden(true)
    }

    private func checkRow(_ check: Check) -> some View {
        HStack(spacing: 14) {
            // Instructions show their number; only real readings of the phone show a check mark.
            Image(systemName: check.info.map { $0 == 0 ? "star.circle" : "\($0).circle" } ?? (check.ok ? "checkmark.circle.fill" : (check.warn ? "exclamationmark.triangle.fill" : "circle.dashed")))
                .font(.title2).foregroundStyle(check.info != nil ? Theme.mint : (check.ok ? Theme.mint : (check.warn ? .orange : Theme.secondary)))
                .contentTransition(.symbolEffect(.replace))
            VStack(alignment: .leading, spacing: 2) {
                Text(Device.say(check.title)).font(Theme.body).foregroundStyle(Theme.text)
                if !check.detail.isEmpty { Text(Device.say(check.detail)).font(Theme.caption).foregroundStyle(check.ok ? Theme.secondary : (check.warn ? .orange : Theme.secondary)) }
            }
            Spacer(minLength: 0)
        }.padding(14).themedCard(16).themedOutline(16, check.info == nil && check.ok ? Theme.mint.opacity(0.45) : Theme.line, 1)
        .animation(.spring(response: 0.35), value: check.ok)
        .accessibilityElement(children: .combine).accessibilityValue(check.info != nil ? "" : Device.say(check.ok ? "Done" : "Not yet"))
    }

    private func footer(_ current: Step, path: Path) -> some View {
        HStack(spacing: 12) {
            Button { withAnimation(.spring) { if step == 0 { self.path = nil } else { step -= 1 } } } label: { Image(systemName: "chevron.left").frame(width: 48, height: 48) }
                .buttonStyle(ThemedButtonStyle()).accessibilityLabel("Back")
            Button {
                if step < steps.count - 1 { if canContinue { withAnimation(.spring) { step += 1 } } }
                else if canContinue { UINotificationFeedbackGenerator().notificationOccurred(.success); role = path == .signer ? "signer" : "watch" }  // other phones: this iPhone watches
            } label: {
                Text(Device.say(step < steps.count - 1 ? "Continue" : (path == .signer ? "Make this the cold phone" : "Start watching"))).frame(maxWidth: .infinity)
            }.buttonStyle(MintButtonStyle()).disabled(!canContinue)
        }
    }
}

/// Cold signer's top card: a glowing ring that is mint when the phone is fully offline and orange when it isn't, with the
/// two live readings under it.
struct ColdStatusHero: View {
    let offline: Bool
    let internetOff: Bool
    let bluetoothOff: Bool
    let bluetoothLabel: String
    var body: some View {
        let tint: Color = offline ? Theme.mint : .orange
        VStack(spacing: 14) {
            ZStack {
                Circle().stroke(tint.opacity(0.18), lineWidth: 12).frame(width: 104, height: 104)
                Circle().stroke(tint, lineWidth: 3).frame(width: 104, height: 104).shadow(color: tint.opacity(0.7), radius: 9)
                Image(systemName: offline ? "snowflake" : "wifi.exclamationmark").font(.system(size: 40)).foregroundStyle(tint)
                    .contentTransition(.symbolEffect(.replace))
            }
            Text(Device.say(offline ? "Offline. Ready to sign." : "Not offline. Signing is off.")).font(Theme.headline).foregroundStyle(tint)
            HStack(spacing: 10) {
                pill("Internet", internetOff ? Device.say("Off") : Device.say("On"), internetOff)
                pill("Bluetooth", bluetoothLabel, bluetoothOff)
            }
        }.frame(maxWidth: .infinity).padding(.vertical, 10)
        .animation(.spring(response: 0.4), value: offline)
        .accessibilityElement(children: .combine)
    }
    private func pill(_ title: String, _ value: String, _ ok: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.circle.fill").foregroundStyle(ok ? Theme.mint : .orange)
            Text(Device.say(title)).font(Theme.caption).foregroundStyle(Theme.secondary)
            Text(value).font(Theme.caption.weight(.semibold)).foregroundStyle(Theme.text).lineLimit(1)
        }.padding(.horizontal, 12).padding(.vertical, 7)
        .background(Theme.panel, in: Capsule()).overlay(Capsule().strokeBorder((ok ? Theme.mint : Color.orange).opacity(0.4), lineWidth: 1))
    }
}

/// Everyday phone's cold wallet card: the verified balance large, with the block it was checked at.
struct ColdBalanceCard: View {
    let address: String
    let amount: String?
    let height: UInt64?
    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            ZStack {
                Circle().stroke(Theme.mint, lineWidth: 2.5).frame(width: 56, height: 56).shadow(color: Theme.mint.opacity(0.6), radius: 6)
                Image(systemName: "snowflake").font(.system(size: 24)).foregroundStyle(Theme.mint)
            }.accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text("Cold wallet").font(Theme.caption).foregroundStyle(Theme.secondary)
                Text(amount ?? "—").font(.system(size: 30, weight: .semibold, design: .rounded)).minimumScaleFactor(0.5).lineLimit(1).privacySensitive()
                if let height { Text(L10n.f("Verified · block %@", height.formatted())).font(Theme.caption).foregroundStyle(Theme.mint) }
                else { Text("Tap Check balance").font(Theme.caption).foregroundStyle(Theme.secondary) }
                Text(address.count > 18 ? String(address.prefix(10)) + "…" + String(address.suffix(6)) : address).font(.caption.monospaced()).foregroundStyle(Theme.secondary)
            }
            Spacer(minLength: 0)
        }.padding(.vertical, 8).accessibilityElement(children: .combine)
    }
}
