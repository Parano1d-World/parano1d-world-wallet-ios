import XCTest
@testable import Paranoid

/// Owner, 8 Dec (17:04): one-tap connect, as convenient as possible without loosening anything. "Back to site" only for
/// a page on exactly the linked origin.
final class WalletLinkConvenienceTests: XCTestCase {
    func testReturnPageMustBeOnTheLinkedOrigin() {
        let origin = "https://parano1dworld.com"
        XCTAssertEqual(WalletLinkProtocol.returnPage("https://parano1dworld.com/markets.html", origin: origin)?.absoluteString, "https://parano1dworld.com/markets.html")
        XCTAssertNil(WalletLinkProtocol.returnPage("https://parano1dworld.com.evil.example/x", origin: origin))
        XCTAssertNil(WalletLinkProtocol.returnPage("https://example-dex.com/", origin: origin))
        XCTAssertNil(WalletLinkProtocol.returnPage("http://parano1dworld.com/", origin: origin), "https only")
        XCTAssertNil(WalletLinkProtocol.returnPage("https://user:pw@parano1dworld.com/", origin: origin))
        XCTAssertNil(WalletLinkProtocol.returnPage("https://parano1dworld.com/" + String(repeating: "a", count: 600), origin: origin))
        XCTAssertNil(WalletLinkProtocol.returnPage(42, origin: origin))
        XCTAssertNil(WalletLinkProtocol.returnPage(nil, origin: origin))
    }

    /// Remembered links (owner 8 Dec): one Keychain item that round-trips and clears.
    func testRememberedLinksRoundTripAndClear() {
        WalletLinkStore.clear()
        XCTAssertTrue(WalletLinkStore.load().isEmpty)
        let saved = WalletLinkStore.Saved(sid: "AAECAwQFBgcICQoLDA0ODw", origin: "https://parano1dworld.com", code: "258999", linkedAt: Date(),
                                          lastActivity: Date(), returnURL: nil, s2w: Data(repeating: 1, count: 32), w2s: Data(repeating: 2, count: 32),
                                          sent: 4, seen: 7, cursor: 9)
        WalletLinkStore.save([saved])
        let back = WalletLinkStore.load()
        XCTAssertEqual(back.count, 1); XCTAssertEqual(back.first?.seen, 7); XCTAssertEqual(back.first?.cursor, 9)
        WalletLinkStore.save([])
        XCTAssertTrue(WalletLinkStore.load().isEmpty, "saving nothing clears the item")
        XCTAssertGreaterThanOrEqual(WalletLinkStore.skipAhead, 1_000_000)
    }
}
