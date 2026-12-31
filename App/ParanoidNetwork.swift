import Foundation

/// Build 61/257 (owner, 5 Dec: "make sure every feature in Parano1d mode goes peer-to-peer only, with no server use"):
/// in Parano1d mode nothing that would tell a server which wallet, coins, tokens or NFTs are yours is requested.
/// Wallet balance, sending and receipts already go to mainnet peers through the on-device node; this closes the
/// app-side lookups: explorer address history and transaction lookups, NFT artwork and token price history (both
/// name the exact assets you hold), and a custom data gateway. Private chat keeps working (end-to-end encrypted,
/// as in upstream Paramo1d's Paranoid mode); the public room stays paused; the NOID price stays (it names nothing).
enum ParanoidNetwork {
    static var message: String { NodeEndpoints.paranoid ? "Off in Parano1d mode: it would tell a server which wallet or assets are yours." : "Off in your privacy level: it would tell a server which wallet or assets are yours. Turn on Address and asset lookups to use it." }
    /// True when `url` would reveal this wallet or its assets and lookups are off (Private by default, always in Parano1d).
    static func blocked(_ url: URL) -> Bool { !PrivacyLevel.serverLookups && revealsWallet(url) }
    static func revealsWallet(_ url: URL) -> Bool {
        let host = url.host?.lowercased() ?? ""
        let path = url.path
        switch host {
        case "tradedata.parano1d.org": return true
        case "parano1d-scan.com", "www.parano1d-scan.com": return path.hasPrefix("/api")
        case "parano1dworld.com", "www.parano1dworld.com":
            return path.hasPrefix("/api/explorer/") && !["/api/explorer/price", "/api/explorer/status", "/api/explorer/social", "/api/explorer/network", "/api/explorer/blocks", "/api/explorer/txs", "/api/explorer/block"].contains(path) // social: public posts; network, blocks, txs, block: the same public chain pages for everyone
        default: return false
        }
    }
}
