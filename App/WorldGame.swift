import SwiftUI
import SafariServices

/// Parano1d World (owner, 1 Jan 2027: "yes do it perfectly"): our web game, opened in the system's own browser page so
/// passkeys and saved sign-ins work. It gets nothing from the wallet: no address, balance or key is in the link.
///
/// It lives in its own window above the app. The wallet's auto-lock can't see touches inside the system browser, so it
/// still locks on time behind the game, but locking no longer throws the player out. Closing the game shows the lock screen.
@MainActor final class WorldGame: NSObject, ObservableObject, SFSafariViewControllerDelegate, UIAdaptivePresentationControllerDelegate {
    static let shared = WorldGame()
    /// `app=ios` switches on the World's in-app rules (no staking, swapping or market). It must never be dropped.
    static let address = URL(string: "https://world.parano1dworld.com/?app=ios")!
    @Published private(set) var isOpen = false
    private var window: UIWindow?
    private weak var before: UIWindow?
    private var aside = false

    func open() {
        #if targetEnvironment(macCatalyst)
        UIApplication.shared.open(Self.address)
        #else
        guard window == nil else { bringBack(); return }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first else { return }
        ForegroundScene.closeKeyboard()
        before = scene.windows.first(where: \.isKeyWindow)
        let base = UIViewController(); base.view.backgroundColor = .black
        let window = UIWindow(windowScene: scene)
        window.windowLevel = .normal + 1; window.rootViewController = base; window.makeKeyAndVisible()
        self.window = window; isOpen = true; aside = false
        let page = SFSafariViewController(url: Self.address)
        page.delegate = self; page.dismissButtonStyle = .close
        page.preferredBarTintColor = .black; page.preferredControlTintColor = UIColor(Theme.mint)
        page.modalPresentationStyle = .fullScreen
        page.presentationController?.delegate = self
        base.present(page, animated: true)
        #endif
    }
    nonisolated func safariViewControllerDidFinish(_ controller: SFSafariViewController) { Task { @MainActor in self.close() } }
    nonisolated func presentationControllerDidDismiss(_ presentationController: UIPresentationController) { Task { @MainActor in self.close() } }

    /// Something in the app needs the screen for good: a payment link, a gift card, a tapped notification.
    func close() {
        guard let window else { return }
        self.window = nil; isOpen = false; aside = false
        window.isHidden = true; window.rootViewController = nil
        (before ?? window.windowScene?.windows.first)?.makeKeyAndVisible(); before = nil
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

/// The row in More.
struct WorldRow: View {
    @EnvironmentObject private var wallet: WalletState
    var body: some View {
        Button { WorldGame.shared.open() } label: {
            SettingsLabel(title: "Parano1d World", subtitle: wallet.offlineMode ? "Turn off Offline mode to play" : "Our game: explore the town, drive and fish · 18+", icon: "map", tint: SettingsTint.color("nft"))
        }.disabled(wallet.offlineMode)
    }
}
