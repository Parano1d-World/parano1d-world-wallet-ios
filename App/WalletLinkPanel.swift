import SwiftUI
import UIKit

// Build 89 / 287 (owner's screen recordings, 13 Dec 01:34–01:39 CT): every Wallet Link screen (the link review, the
// address question, a site's request, "back to the site" and any message) is shown on one panel that opens above
// whatever is already on screen. A link opened from a browser while Settings or another sheet was open used to be
// dropped without a word, because a second sheet can't open from the app's root while one is showing.

/// Shows the Wallet Link panel above the top-most screen, and closes it when nothing is waiting.
@MainActor final class WalletLinkPresenter: NSObject, UIAdaptivePresentationControllerDelegate {
    static let shared = WalletLinkPresenter()
    /// The panel with the app's shared objects, set by the root view once it has them.
    var content: (() -> AnyView)?
    private weak var host: UIViewController?
    private var shownKind: WalletLinkCenter.PanelKind?
    private var retrying = false
    private var closing = false

    func sync() {
        let center = WalletLinkCenter.shared
        WorldGame.shared.makeRoom(locked: center.wallet?.locked ?? true, waiting: center.panelKind != nil)
        // Nothing shows over the lock screen: the panel waits for unlock.
        guard let wallet = center.wallet, !wallet.locked, let kind = center.panelKind else { closeSoon(); return }
        if let host, host.presentingViewController != nil, !host.isBeingDismissed {
            if kind != shownKind { shownKind = kind; style(host, kind) }
            return
        }
        guard let content, UIApplication.shared.applicationState != .background,
              let top = Self.top(), top.transitionCoordinator == nil, !top.isBeingDismissed else { retry(); return }
        let controller = UIHostingController(rootView: content())
        style(controller, kind)
        controller.presentationController?.delegate = self
        host = controller; shownKind = kind
        ForegroundScene.closeKeyboard() // Build 93/291: never move a live keyboard into a new sheet (iPad crash)
        top.present(controller, animated: true)
    }

    /// Closes the panel a moment later if nothing is waiting by then, so going from a request to "back to the site"
    /// switches the panel's content instead of closing and reopening it.
    private func closeSoon() {
        guard host != nil, !closing else { return }
        closing = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 300_000_000)
            closing = false
            let center = WalletLinkCenter.shared
            if let wallet = center.wallet, !wallet.locked, center.panelKind != nil { sync(); return }
            guard let host else { return }
            self.host = nil; shownKind = nil
            if !host.isBeingDismissed { host.presentingViewController?.dismiss(animated: true) }
        }
    }

    private func retry() {
        guard !retrying else { return }
        retrying = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 400_000_000)
            retrying = false
            sync()
        }
    }

    private func style(_ controller: UIViewController, _ kind: WalletLinkCenter.PanelKind) {
        let small = kind == .address || kind == .checking || kind == .message || kind == .back || kind == .payAsk || kind == .device
        // The link review and the address question are answered with a button, never by swiping the panel away.
        controller.isModalInPresentation = kind == .link || kind == .address
        guard let sheet = controller.sheetPresentationController else { return }
        let apply = { sheet.detents = small ? [.medium(), .large()] : [.large()]; sheet.selectedDetentIdentifier = small ? .medium : .large }
        if controller.presentingViewController == nil { apply() } else { sheet.animateChanges(apply) }
    }

    /// Swiped closed by the person: closing a request rejects it, as before.
    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        let kind = shownKind
        host = nil; shownKind = nil
        WalletLinkCenter.shared.closedByPerson(kind)
    }

    static func top() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let windows = (scenes.filter { $0.activationState == .foregroundActive } + scenes).flatMap(\.windows)
        var top = (windows.first(where: \.isKeyWindow) ?? windows.first)?.rootViewController
        while let next = top?.presentedViewController, !next.isBeingDismissed { top = next }
        return top
    }
}

/// The one Wallet Link panel: whichever item is waiting, most urgent first.
struct WalletLinkPanel: View {
    @ObservedObject private var center = WalletLinkCenter.shared
    var body: some View {
        switch center.panelKind {
        case .request:
            if let item = center.pending { SiteNativeReview(item: item).id(item.id) }
        case .payAsk:
            if let ask = center.paymentAsk { PaymentAskView(ask: ask).padding(28).id(ask.id) }
        case .device:
            if let ask = center.deviceAsk {
                if let details = ask.details { NameDetailsAskView(ask: ask, details: details).padding(28).id(ask.id) } else { DeviceAskView(ask: ask).padding(28).id(ask.id) }
            }
        case .link:
            if let offer = center.offer { NavigationStack { WalletLinkOfferView(offer: offer) }.id(offer.id) }
        case .address:
            if let origin = center.asking { WalletLinkAddressQuestion(origin: origin).padding(28) }
        case .checking:
            WalletLinkCheckingView()
        case .message:
            WalletLinkMessageView(text: center.notice ?? "")
        case .back:
            if let url = center.backTo { WalletLinkBackView(url: url) }
        case nil:
            Color.clear
        }
    }
}

/// The site asks to see the address (p1w_requestAccounts). Same question as before, shown on the panel.
struct WalletLinkAddressQuestion: View {
    let origin: String
    @EnvironmentObject private var wallet: WalletState
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("Connect wallet?").font(.title.bold())
                Text(origin).font(Theme.headline).textSelection(.enabled)
                Text("Share your public address with this site for this session. It can't spend anything: every request it makes opens this app's own review and needs Face ID or your app code.")
                Text(wallet.address).font(.footnote.monospaced()).textSelection(.enabled)
                Button { wallet.answerSitePrompt(origin, true) } label: { Text("Connect").frame(maxWidth: .infinity) }.buttonStyle(MintButtonStyle())
                Button("Cancel", role: .cancel) { wallet.answerSitePrompt(origin, false) }.frame(maxWidth: .infinity)
            }
        }
    }
}

/// Build 119: "Allow payment requests from <site>?" asked in the moment, with the amount and recipient. Allowing only
/// turns the switch on; the payment still opens the normal locked Send review with Face ID or the app code.
struct PaymentAskView: View {
    let ask: WalletLinkCenter.PaymentAsk
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(L10n.f("Allow payment requests from %@?", WalletLinkProtocol.displayName(ask.origin))).font(.title2.bold())
                if WalletLinkProtocol.appName(ask.origin) != nil {
                    Label("A desktop app names itself; this wallet can't check that name.", systemImage: "desktopcomputer").font(Theme.caption).foregroundStyle(.orange)
                }
                VStack(alignment: .leading, spacing: 6) {
                    LabeledContent("Amount", value: (Amounts.format(ask.micro) ?? ask.micro) + " NOID")
                    Text("To").font(Theme.caption).foregroundStyle(Theme.secondary)
                    Text(ask.recipient).font(.footnote.monospaced()).textSelection(.enabled)
                }
                .padding(12).background(Theme.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                Text("Allowing lets this site ask for payments. Each one still opens this app's own Send review, and nothing is sent without Face ID or your app code. You can turn it off under Connected sites.")
                    .font(Theme.caption).foregroundStyle(Theme.secondary)
                Button { WalletLinkCenter.shared.answerPaymentAsk(true) } label: { Text("Allow and review").frame(maxWidth: .infinity) }.buttonStyle(MintButtonStyle())
                Button("Not now", role: .cancel) { WalletLinkCenter.shared.answerPaymentAsk(false) }.frame(maxWidth: .infinity)
            }
        }
    }
}

/// Build 153: shown the moment a site's link opens the app, until the site's name and code are ready to check.
struct WalletLinkCheckingView: View {
    var body: some View {
        VStack(spacing: 18) {
            ProgressView().controlSize(.large)
            Text("Connecting…").font(.title3.bold())
            Text("Reading the site's code. If the site is slow, this app keeps trying for you.")
                .font(Theme.subheadline).foregroundStyle(Theme.secondary).multilineTextAlignment(.center)
            Button("Cancel", role: .cancel) { WalletLinkCenter.shared.cancelCheck() }.frame(maxWidth: .infinity)
        }
        .padding(28).frame(maxHeight: .infinity, alignment: .top)
    }
}

/// Build 155: approve the browser's own key for the @name profile, once.
struct DeviceAskView: View {
    let ask: WalletLinkCenter.DeviceAsk
    @EnvironmentObject private var wallet: WalletState
    @State private var working = false
    @State private var problem: String?
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Approve this browser?").font(.title2.bold())
                Text(ask.origin).font(Theme.headline).textSelection(.enabled)
                Label("It can save what your @name profile shows and make your share pictures, without a payment each time. It can also send your offer messages.", systemImage: "checkmark")
                Label("It can't move money, see your key or change where payments go.", systemImage: "xmark")
                Text(ask.address).font(.footnote.monospaced()).foregroundStyle(Theme.secondary).textSelection(.enabled)
                Text("Only approve if you asked for this in your own browser, just now. Nothing is sent to the chain.").font(Theme.caption).foregroundStyle(Theme.secondary)
                if let problem { Text(L10n.t(problem)).font(Theme.caption).foregroundStyle(.orange) }
                Button { Task { await approve() } } label: {
                    if working { ProgressView().frame(maxWidth: .infinity) } else { Text("Approve").frame(maxWidth: .infinity) }
                }.buttonStyle(MintButtonStyle()).disabled(working)
                Button("Not now", role: .cancel) { WalletLinkCenter.shared.answerDeviceAsk(false) }.frame(maxWidth: .infinity).disabled(working)
            }
        }
    }
    private func approve() async {
        guard !working else { return }
        working = true; problem = nil
        WalletLinkCenter.authorizing = true
        defer { working = false; WalletLinkCenter.authorizing = false }
        do {
            let context = try await wallet.requireAuthentication(L10n.t("Approve this browser for your profile. Nothing is sent."), fresh: true)
            guard wallet.address == ask.address else { throw AppFailure("Selected wallet changed; review again.") }
            let proof = try await NameDisplay.approval(address: ask.address, device: ask.key, context: context)
            // Taken back on the site meanwhile: nothing leaves this phone.
            guard WalletLinkCenter.shared.deviceAsk?.id == ask.id else { return }
            // Saved first, then answered. If the service can't be reached the question stays, so Approve can be tapped again.
            try await NameDisplay.register(address: ask.address, device: ask.key, proof: proof)
            guard WalletLinkCenter.shared.deviceAsk?.id == ask.id else { return }
            WalletLinkCenter.shared.answerDeviceAsk(true)
        } catch is CancellationError { return }
        catch { problem = error.localizedDescription }
    }
}

/// Build 169: our site asks this wallet to sign an @name's payment details, free.
struct NameDetailsAskView: View {
    let ask: WalletLinkCenter.DeviceAsk
    let details: NameDetailsProof.Ask
    @EnvironmentObject private var wallet: WalletState
    @State private var working = false
    @State private var problem: String?
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(L10n.f("Sign the payment details of @%@?", details.name)).font(.title2.bold())
                Text(ask.origin).font(Theme.headline).textSelection(.enabled)
                NameDetailsRows(rows: details.rows)
                Text("Check every address: this is where payments to this name go. Only sign if you asked for this yourself, just now. Nothing is sent to the chain.").font(Theme.caption).foregroundStyle(Theme.secondary)
                if let problem { Text(L10n.t(problem)).font(Theme.caption).foregroundStyle(.orange) }
                Button { Task { await sign() } } label: {
                    if working { ProgressView().frame(maxWidth: .infinity) } else { Text("Sign · free").frame(maxWidth: .infinity) }
                }.buttonStyle(MintButtonStyle()).disabled(working)
                Button("Not now", role: .cancel) { WalletLinkCenter.shared.answerDeviceAsk(false) }.frame(maxWidth: .infinity).disabled(working)
            }
        }
    }
    private func sign() async {
        guard !working else { return }
        working = true; problem = nil
        WalletLinkCenter.authorizing = true
        defer { working = false; WalletLinkCenter.authorizing = false }
        do {
            switch try await NameDetailsProof.sign(details, wallet: wallet) {
            case .saved: if WalletLinkCenter.shared.deviceAsk?.id == ask.id { WalletLinkCenter.shared.answerDeviceAsk(true) }
            case .payInstead: problem = "The names service can't take a signature right now. Nothing was saved."
            case .failed(let text): problem = text
            }
        } catch is CancellationError { return }
        catch { problem = error.localizedDescription }
    }
}

/// A message about a link (expired, already used, ended, no connection), shown on the panel instead of an alert that
/// could not appear over an open sheet.
struct WalletLinkMessageView: View {
    let text: String
    @ObservedObject private var center = WalletLinkCenter.shared
    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "link.badge.plus").font(.system(size: 40)).foregroundStyle(Theme.mint)
            Text("Wallet Link").font(.title3.bold())
            Text(L10n.t(text)).font(Theme.body).multilineTextAlignment(.center)
            if center.retryText != nil {
                Button { center.tryAgain() } label: { Text("Try again").frame(maxWidth: .infinity) }.buttonStyle(MintButtonStyle())
                Button("Cancel", role: .cancel) { center.notice = nil }.frame(maxWidth: .infinity)
            } else {
                Button { center.notice = nil } label: { Text("OK").frame(maxWidth: .infinity) }.buttonStyle(MintButtonStyle())
            }
        }
        .padding(28).frame(maxHeight: .infinity, alignment: .top)
    }
}

/// Build 154: the way back. Only the phone's own ◀ returns to the page the person came from; an app can't do it, and
/// opening the site's address makes a second tab (the owner landed on the site's home page that way). So ◀ is the
/// instruction, and a new tab is the small second choice.
struct BackToBrowserView: View {
    let url: URL
    let close: () -> Void
    var body: some View {
        VStack(spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "arrow.up.left").font(.system(size: 26, weight: .bold)).foregroundStyle(Theme.mint)
                Text("Tap ◀ at the top left of the screen to go back to your page.").font(Theme.headline)
            }
            .padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.mint.opacity(0.10), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            Button(action: close) { Text("Done").frame(maxWidth: .infinity) }.buttonStyle(MintButtonStyle())
            Button { close(); UIApplication.shared.open(url) } label: { Text("No ◀ there? Open the site in a new tab").font(Theme.footnote) }
                .foregroundStyle(Theme.secondary)
        }
    }
}

/// After a request: back to the site.
struct WalletLinkBackView: View {
    let url: URL
    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "checkmark.circle.fill").font(.system(size: 40)).foregroundStyle(Theme.mint)
            Text(L10n.f("Back to %@", url.host ?? "")).font(.title3.bold())
            // The World is already open right behind this panel, so closing it is the way back.
            if WorldGame.shared.isOpen { Button { WalletLinkCenter.shared.backTo = nil } label: { Text("Back to the game").frame(maxWidth: .infinity) }.buttonStyle(MintButtonStyle()) }
            else { BackToBrowserView(url: url) { WalletLinkCenter.shared.backTo = nil } }
        }
        .padding(28).frame(maxHeight: .infinity, alignment: .top)
    }
}

/// A request or question from a linked site that is still waiting, shown at the top of every screen, Home included.
struct WalletLinkWaitingBanner: View {
    @ObservedObject private var center = WalletLinkCenter.shared
    @EnvironmentObject private var wallet: WalletState
    var body: some View {
        if !wallet.locked, let origin = center.pending?.origin ?? center.paymentAsk?.origin ?? center.deviceAsk?.origin ?? center.asking {
            Button { WalletLinkPresenter.shared.sync() } label: {
                Label(L10n.f("%@ is waiting for you · Review", URL(string: origin)?.host ?? origin), systemImage: "bell.badge.fill")
                    .font(Theme.caption.weight(.semibold)).lineLimit(1)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(Capsule().fill(Theme.mint)).foregroundStyle(.black)
            }
            .buttonStyle(.plain).padding(.top, 4)
        }
    }
}
