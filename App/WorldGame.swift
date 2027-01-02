import SwiftUI
import WebKit

/// Parano1d World (owner, 1 Jan 2027): our web game, played inside the app: as a main tab, or full screen from More.
///
/// The game runs in its own web view. It gets nothing from the wallet: no address, balance or key is in its address, and
/// no code of ours is offered to the page. The one thing it can ask for is a Wallet Link, which opens the same review
/// screen as a link from any browser. It can't leave its own site: any other page is refused or opens outside the app.
@MainActor final class WorldGame: NSObject, ObservableObject {
    static let shared = WorldGame()
    /// `app=ios` switches on the World's in-app rules (no staking, swapping or market). It must never be dropped.
    static let address = URL(string: "https://world.parano1dworld.com/?app=ios")!
    nonisolated static let host = "world.parano1dworld.com", site = "parano1dworld.com"
    enum Step: Equatable { case allow, refuse, restart, link(String), outside(URL) }
    /// What a page load may do. Tested: every line here is a door.
    nonisolated static func step(_ url: URL?, mainFrame: Bool, tapped: Bool) -> Step {
        guard let url else { return .refuse }
        if WalletLinkProtocol.parse(url.absoluteString) != nil { return .link(url.absoluteString) }
        let host = url.host?.lowercased() ?? "", secure = url.scheme?.lowercased() == "https" && url.user == nil && (url.port == nil || url.port == 443)
        if !mainFrame { return (secure && (host == Self.host || host == Self.site)) || url.absoluteString == "about:blank" || url.absoluteString == "about:srcdoc" ? .allow : .refuse }
        if secure, host == Self.host {
            let app = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.filter { $0.name == "app" }.map { $0.value ?? "" } ?? []
            return app == ["ios"] ? .allow : .restart
        }
        return secure && tapped ? .outside(url) : .refuse
    }

    @Published private(set) var loading = false
    @Published private(set) var failed = false
    @Published fileprivate(set) var fullScreen = false
    /// The game's tab is the one on screen.
    @Published fileprivate(set) var inTab = false
    var isOpen: Bool { fullScreen || inTab }
    private var window: UIWindow?
    private weak var before: UIWindow?
    private var aside = false
    private var started = false
    static let free = Notification.Name("WorldGameFree")

    /// One web view for the whole app, so the game goes on where it was between the tab and full screen.
    private(set) lazy var web: WKWebView = {
        let c = WKWebViewConfiguration()
        c.websiteDataStore = .default(); c.allowsInlineMediaPlayback = true; c.mediaTypesRequiringUserActionForPlayback = []
        c.applicationNameForUserAgent = "Version/18.0 Mobile/15E148 Safari/604.1"
        c.preferences.javaScriptCanOpenWindowsAutomatically = false
        let w = WKWebView(frame: .zero, configuration: c)
        w.navigationDelegate = self; w.uiDelegate = self
        w.isOpaque = false; w.backgroundColor = .black; w.scrollView.backgroundColor = .black
        w.scrollView.contentInsetAdjustmentBehavior = .never; w.scrollView.bounces = false; w.allowsBackForwardNavigationGestures = false; w.allowsLinkPreview = false
        return w
    }()
    func start() { guard !started || failed else { return }; started = true; reload() }
    func reload() { failed = false; loading = true; web.load(URLRequest(url: Self.address, timeoutInterval: 30)) }

    /// Full screen, above the app. The wallet can lock behind it without throwing the player out.
    func open() {
        #if targetEnvironment(macCatalyst)
        UIApplication.shared.open(Self.address)
        #else
        guard window == nil else { bringBack(); return }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first else { return }
        ForegroundScene.closeKeyboard()
        before = scene.windows.first(where: \.isKeyWindow)
        fullScreen = true; aside = false
        let window = UIWindow(windowScene: scene)
        window.windowLevel = .normal + 1; window.overrideUserInterfaceStyle = .dark
        window.rootViewController = UIHostingController(rootView: WorldScreen(fullScreen: true)); window.makeKeyAndVisible()
        self.window = window
        #endif
    }
    /// Something in the app needs the screen for good: a payment link, a gift card, a tapped notification, or Close.
    func close() {
        guard let window else { return }
        self.window = nil; fullScreen = false; aside = false
        web.removeFromSuperview()
        window.isHidden = true; window.rootViewController = nil
        (before ?? window.windowScene?.windows.first)?.makeKeyAndVisible(); before = nil
        NotificationCenter.default.post(name: Self.free, object: nil)
    }
    /// A linked page asks for something while the wallet is locked: show the lock screen, and come back to the game once
    /// it is unlocked and answered. Unlocked, the question is shown over the game and nothing moves.
    func makeRoom(locked: Bool, waiting: Bool) {
        guard let window else { return }
        if locked, waiting, !aside { aside = true; window.isHidden = true; before?.makeKeyAndVisible() }
        else if aside, !locked, !waiting { bringBack() }
    }
    private func bringBack() { aside = false; window?.isHidden = false; window?.makeKey() }
}

extension WorldGame: WKNavigationDelegate, WKUIDelegate {
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        // A page that opens a new window is handled below, never here.
        guard let frame = action.targetFrame else { decisionHandler(.allow); return }
        switch Self.step(action.request.url, mainFrame: frame.isMainFrame, tapped: action.navigationType == .linkActivated) {
        case .allow: decisionHandler(.allow)
        case .refuse: decisionHandler(.cancel)
        case .restart: decisionHandler(.cancel); reload()
        case .link(let text): decisionHandler(.cancel); ask(link: text)
        case .outside(let url): decisionHandler(.cancel); UIApplication.shared.open(url)
        }
    }
    /// Only the game the player is looking at may ask the wallet for something.
    private func ask(link: String) { if web.window != nil, isOpen { WalletLinkCenter.shared.open(link) } }
    /// No second window ever opens inside the app. A Wallet Link is taken, a tapped web page opens in the browser.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        switch Self.step(action.request.url, mainFrame: true, tapped: action.navigationType == .linkActivated) {
        case .link(let text): ask(link: text)
        case .outside(let url): UIApplication.shared.open(url)
        case .allow, .refuse, .restart: break
        }
        return nil
    }
    /// The page shows its own progress from here on.
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { loading = false; failed = false }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loading = false; failed = false }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { stopped(error) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { stopped(error) }
    private func stopped(_ error: Error) { let e = error as NSError; if e.code == NSURLErrorCancelled || e.code == 102 { return }; loading = false; failed = true }
    /// iOS ended the page to free memory: start it again instead of leaving a black screen.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { reload() }
    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType, decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void) { decisionHandler(.deny) }
    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor () -> Void) {
        guard ask(message, cancel: false, { _ in completionHandler() }) else { completionHandler(); return }
    }
    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (Bool) -> Void) {
        guard ask(message, cancel: true, completionHandler) else { completionHandler(false); return }
    }
    /// The page's own question, always under the game's name so it can't pass for one of the wallet's.
    private func ask(_ message: String, cancel: Bool, _ done: @escaping @MainActor (Bool) -> Void) -> Bool {
        guard let top = WalletLinkPresenter.top(), web.window != nil else { return false }
        let box = UIAlertController(title: "Parano1d World", message: String(message.prefix(300)), preferredStyle: .alert)
        if cancel { box.addAction(UIAlertAction(title: L10n.t("Cancel"), style: .cancel) { _ in done(false) }) }
        box.addAction(UIAlertAction(title: L10n.t("OK"), style: .default) { _ in done(true) })
        top.present(box, animated: true); return true
    }
}

/// Holds the one web view while it is the place to play. Off screen it lets go, so the game rests and uses no battery.
private struct WorldHolder: UIViewRepresentable {
    let active: Bool
    final class Box: UIView {
        var active = false { didSet { sync() } }
        private var token: NSObjectProtocol?
        func watch() { token = NotificationCenter.default.addObserver(forName: WorldGame.free, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.sync() } } }
        override func didMoveToWindow() { super.didMoveToWindow(); sync() }
        override func layoutSubviews() { super.layoutSubviews(); if WorldGame.shared.web.superview === self { WorldGame.shared.web.frame = bounds } }
        func sync() {
            let web = WorldGame.shared.web
            if active, window != nil { if web.superview !== self { web.removeFromSuperview(); addSubview(web); web.frame = bounds } }
            else if web.superview === self { web.removeFromSuperview() }
        }
        deinit { if let token { NotificationCenter.default.removeObserver(token) } }
    }
    func makeUIView(context: Context) -> Box { let b = Box(); b.backgroundColor = .black; b.watch(); b.active = active; return b }
    func updateUIView(_ view: Box, context: Context) { if view.active != active { view.active = active } else { view.sync() } }
}

/// The game with one slim bar: reload, and full screen or Close.
struct WorldScreen: View {
    var fullScreen = false
    @ObservedObject private var game = WorldGame.shared
    @Environment(\.walletTabActive) private var tabActive
    @AppStorage("offlineMode") private var offline = false
    private var active: Bool { !offline && (fullScreen ? game.fullScreen : tabActive && !game.fullScreen) }
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 18) {
                Text("Parano1d World").font(Theme.subheadline.weight(.semibold)).foregroundStyle(.white)
                Spacer()
                Button { game.reload() } label: { Image(systemName: "arrow.clockwise").frame(width: 44, height: 40) }.accessibilityLabel("Reload the game").disabled(offline)
                if fullScreen { Button { game.close() } label: { Text("Close").fontWeight(.semibold).frame(minWidth: 44, minHeight: 40) } }
                else if !AppSidebar.enabled { Button { game.open() } label: { Image(systemName: "arrow.up.left.and.arrow.down.right").frame(width: 44, height: 40) }.accessibilityLabel("Full screen").disabled(offline) }
            }.font(.system(size: 16, weight: .medium)).buttonStyle(.plain).foregroundStyle(Theme.mint).padding(.horizontal, 14).frame(height: 42).background(Color.black)
            ZStack {
                Color.black
                if offline { message("Turn off Offline mode to play", button: nil) }
                else {
                    WorldHolder(active: active).opacity(game.failed ? 0 : 1)
                    if game.failed { message("The game couldn't load. Check your connection.", button: "Try again") }
                    else if game.loading { ProgressView().tint(Theme.mint) }
                }
            }.ignoresSafeArea(edges: fullScreen ? .bottom : [])
        }
        .background(Color.black.ignoresSafeArea()).toolbar(.hidden, for: .navigationBar)
        // The game is dark in both of the app's appearances, and so is its bar.
        .environment(\.colorScheme, .dark)
        // In its own window the app can't see touches, so playing would count as being away.
        .background { if fullScreen { WindowActivityObserver { WalletLinkCenter.shared.wallet?.touch() }.frame(width: 0, height: 0) } }
        .onAppear { if active { game.start() }; if !fullScreen { game.inTab = tabActive } }
        .onChange(of: active) { _, on in if on { game.start() } }
        .onChange(of: tabActive) { _, on in if !fullScreen { game.inTab = on } }
        .onDisappear { if !fullScreen { game.inTab = false } }
    }
    private func message(_ text: String, button: String?) -> some View {
        VStack(spacing: 16) { Text(L10n.t(text)).font(Theme.headline).foregroundStyle(.white).multilineTextAlignment(.center); if let button { Button(L10n.t(button)) { game.reload() }.buttonStyle(MintButtonStyle()).frame(maxWidth: 260) } }.padding(30)
    }
}

/// The row in More.
struct WorldRow: View {
    @EnvironmentObject private var wallet: WalletState
    var body: some View {
        Button { WorldGame.shared.open() } label: {
            SettingsLabel(title: "Parano1d World", subtitle: wallet.offlineMode ? "Turn off Offline mode to play" : "Our game: explore the town, drive and fish · 18+", icon: "map", tint: SettingsTint.color("nft"))
        }.disabled(wallet.offlineMode)
    }
}
