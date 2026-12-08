import XCTest
import UIKit
@testable import Paranoid

final class GiftCardsTests: XCTestCase {
    private let vectorKey = Data((0..<32).map { UInt8($0) })
    private let vectorLink = "https://parano1dworld.com/#Claim?v=2&c=oKGio6SlpqeoqaqrrK2urxAREhMUFRYXGBkaG-joXrOFdBlB55f-JDMv-vLwuJUUrrn5zIFOHkAYSHfg8r8lpLv4g_o1EfDjbWi0Gg"

    func testSealMatchesTheSharedVector() throws {
        let blob = try GiftCardMaker.seal(key: vectorKey, code: "K7MQ-2XWP-9HDR", salt: Array(0xa0...0xaf), nonce: Array(0x10...0x1b))
        XCTAssertEqual(GiftCardMaker.claimLink(blob), vectorLink)
    }

    func testMadeCardOpensOnlyWithItsCode() throws {
        let key = try GiftCardMaker.newKey(), code = try GiftCardMaker.newCode()
        let link = GiftCardMaker.claimLink(try GiftCardMaker.seal(key: key, code: code))
        guard case .sealed(let blob)? = GiftCardCodec.parse(link) else { return XCTFail("link did not parse") }
        XCTAssertEqual(try GiftCardCodec.open(blob: blob, code: code), key)
        XCTAssertThrowsError(try GiftCardCodec.open(blob: blob, code: "AAAA-AAAA-AAAA"))
        XCTAssertFalse(link.contains(code))
        XCTAssertFalse(link.lowercased().contains(key.map { String(format: "%02x", $0) }.joined()))
    }

    func testNewCodesUseTheUnambiguousAlphabet() throws {
        for _ in 0..<50 {
            let code = try GiftCardMaker.newCode()
            XCTAssertEqual(code.count, 12)
            XCTAssertNotNil(GiftCardCodec.normalizeCode(code))
            XCTAssertFalse(code.contains { "01OIL".contains($0) })
        }
        XCTAssertEqual(GiftCardMaker.grouped("K7MQ2XWP9HDR"), "K7MQ-2XWP-9HDR")
    }

    func testPaperWalletPasswordLock() throws {
        let key = try GiftCardMaker.newKey()
        let secret = try PaperWalletCodec.encrypt(key: key, password: "correct horse battery")
        XCTAssertTrue(PaperWalletCodec.isEncrypted(secret))
        XCTAssertTrue(secret.hasPrefix("p1wenc1."))
        XCTAssertEqual(try PaperWalletCodec.decrypt(secret, password: "correct horse battery"), key)
        XCTAssertThrowsError(try PaperWalletCodec.decrypt(secret, password: "wrong horse battery"))
        var tampered = Array(secret); tampered[tampered.count - 3] = tampered[tampered.count - 3] == "A" ? "B" : "A"
        XCTAssertThrowsError(try PaperWalletCodec.decrypt(String(tampered), password: "correct horse battery"))
        XCTAssertThrowsError(try PaperWalletCodec.encrypt(key: key, password: "short"))
    }

    func testPaperKeyParsing() throws {
        let key = Data((0..<32).map { UInt8($0) })
        let grouped = PaperWalletCodec.grouped(key)
        XCTAssertEqual(grouped.split(separator: " ").count, 16)
        XCTAssertEqual(PaperWalletCodec.rawKey(grouped), key)
        XCTAssertEqual(PaperWalletCodec.rawKey(grouped.uppercased().replacingOccurrences(of: " ", with: "-")), key)
        XCTAssertNil(PaperWalletCodec.rawKey("1234"))
        XCTAssertNil(PaperWalletCodec.rawKey(vectorLink))
    }

    func testSavedCardsHoldOnlyPublicFacts() throws {
        let card = MadeGiftCard(address: "o1test", micro: "25000000", design: "gold", to: "Sam", message: "Hi", created: Date(timeIntervalSince1970: 0))
        let json = try XCTUnwrap(String(data: JSONEncoder().encode(card), encoding: .utf8))
        for word in ["key", "code", "link", "secret", "hex"] { XCTAssertFalse(json.lowercased().contains("\"\(word)")) }
    }

    func testLockoutEraseClearsTheCardList() {
        GiftCardStore.add(MadeGiftCard(address: "o1x", micro: "1", design: "shield", to: "", message: "", created: Date()))
        GiftCardStore.clear()
        XCTAssertNil(UserDefaults.standard.data(forKey: GiftCardStore.key))
        XCTAssertNil(ProtectedStore.shared.data(forKey: GiftCardStore.key))
    }

    /// Peer review 8 Dec (AF-04): who a card is for, its message and amount live in the protected file, not app settings.
    func testCardListIsKeptInTheProtectedFileAndMovesThereOnce() throws {
        GiftCardStore.clear()
        let old = MadeGiftCard(address: "o1mkkwhlqj7hgaljlacl7lgrs7g7vshrectev6cxw3ccuja0up9flsu9hd7m", micro: "5", design: "shield", to: "Sam", message: "Hi", created: Date(timeIntervalSince1970: 0))
        UserDefaults.standard.set(try JSONEncoder().encode([old]), forKey: GiftCardStore.key)
        XCTAssertEqual(GiftCardStore.all().map(\.to), ["Sam"], "a list saved by an older build is still shown")
        XCTAssertNil(UserDefaults.standard.data(forKey: GiftCardStore.key), "and its old copy in app settings is removed")
        GiftCardStore.add(MadeGiftCard(address: "o1hk70wqcqkxjx7stha3xaz8g0mz7akz2wzf49z2dwce3wxmy2jveqqnx9sy", micro: "1", design: "shield", to: "Ana", message: "", created: Date()))
        XCTAssertNil(UserDefaults.standard.data(forKey: GiftCardStore.key))
        XCTAssertNotNil(ProtectedStore.shared.data(forKey: GiftCardStore.key))
        GiftCardStore.clear()
    }

    // Website kit 0946 themes and display fields

    func testEighteenThemesMatchTheWebsiteAndAllHavePictures() {
        XCTAssertEqual(GiftCardDesign.allCases.count, 18)
        XCTAssertEqual(GiftCardDesign.initial, .christmas)
        XCTAssertEqual(GiftCardDesign.inGroup(.occasions).count, 10)
        XCTAssertEqual(GiftCardDesign.inGroup(.plain).count, 7)
        XCTAssertEqual(GiftCardDesign.inGroup(.game), [.arcade])
        XCTAssertEqual(GiftCardDesign.neon.title, "Cyber")
        XCTAssertEqual(GiftCardDesign.from("unknown"), .shield)
        for d in GiftCardDesign.allCases {
            XCTAssertNotNil(UIImage(named: d.asset), "missing picture for \(d.rawValue)")
            XCTAssertTrue(d.rawValue.range(of: "^[a-z]{3,12}$", options: .regularExpression) != nil)
            if d.group == .occasions { XCTAssertNotNil(d.heading); XCTAssertFalse(d.suggestedMessage.isEmpty) }
        }
        XCTAssertEqual(Set(GiftCardDesign.allCases.filter(\.darkText)), [.gold, .paper, .thanks])
    }

    func testLinkWithDisplayFieldsStillOpensAndShowsTheCard() throws {
        let blob = try GiftCardMaker.seal(key: vectorKey, code: "K7MQ-2XWP-9HDR", salt: Array(0xa0...0xaf), nonce: Array(0x10...0x1b))
        let link = GiftCardMaker.claimLink(blob) + GiftCardMaker.displayParams(design: "birthday", to: "Alex", from: "Jordan & Co", message: "Hope it’s your best one yet.")
        XCTAssertTrue(link.hasPrefix(vectorLink + "&d=birthday&t=Alex&f=Jordan%20%26%20Co&m="))
        guard case .sealed(let parsed)? = GiftCardCodec.parse(link) else { return XCTFail("link with display fields did not parse") }
        XCTAssertEqual(try GiftCardCodec.open(blob: parsed, code: "K7MQ2XWP9HDR"), vectorKey)
        let shown = try XCTUnwrap(GiftCardCodec.display(link))
        XCTAssertEqual(shown, GiftCardCodec.Display(design: "birthday", to: "Alex", from: "Jordan & Co", message: "Hope it’s your best one yet."))
        XCTAssertNil(GiftCardCodec.display(vectorLink))
        XCTAssertEqual(GiftCardCodec.display(vectorLink + "&d=BAD!&t=%3Cb%3EHi")?.design, "")
        XCTAssertEqual(GiftCardCodec.display(vectorLink + "&d=BAD!&t=%3Cb%3EHi")?.to, "bHi")
    }

    func testDollarAmountsRoundUpLikeTheWebsite() {
        // $25 at $0.1157/NOID = 216.07… → 217 NOID (whole NOID from 10 up)
        XCTAssertEqual(GiftAmounts.micro(forUSD: 25, usdPerNoid: Decimal(string: "0.1157")!), 217_000_000)
        // $5 at $1.30 = 3.846… → 3.85 NOID (0.01 below 10)
        XCTAssertEqual(GiftAmounts.micro(forUSD: 5, usdPerNoid: Decimal(string: "1.30")!), 3_850_000)
        XCTAssertNil(GiftAmounts.micro(forUSD: 5, usdPerNoid: 0))
        XCTAssertEqual(GiftAmounts.usd, [5, 10, 15, 25, 50, 75, 100, 150, 200, 250])
    }

    func testMessagesMatchTheWebsiteAndNeverIncludeTheCode() {
        let card = MadeGiftCard(address: "o1x", micro: "216000000", design: "christmas", to: "Alex", message: "Merry!", created: Date(), from: "Jordan", usdCents: 2500)
        let link = "https://parano1dworld.com/#Claim?v=2&c=abc"
        XCTAssertEqual(GiftCardMessage.subject(card), "Jordan sent you a Parano1d gift card")
        let text = GiftCardMessage.text(card, link: link)
        XCTAssertTrue(text.hasPrefix("🎁 Hi Alex! Jordan sent you a Parano1d gift card: 216 NOID (about $25 when sent).\n“Merry!”\nOpen it in the Parano1d app or here: \(link)\nYour claim code comes in a separate message."))
        XCTAssertFalse(GiftCardMessage.email(card, link: link).contains("K7MQ"))
        XCTAssertEqual(GiftCardMessage.codeText(card, code: "K7MQ2XWP9HDR"), "The claim code for your Parano1d gift card from Jordan: K7MQ-2XWP-9HDR")
        XCTAssertEqual(GiftCardMessage.phone("+1 (555) 123-4567"), "+15551234567")
        XCTAssertEqual(GiftCardMessage.phone("12"), "")
        XCTAssertNotNil(GiftCardMessage.mailURL(to: "not an email", subject: "s", body: "b"))
        XCTAssertTrue(GiftCardMessage.mailURL(to: "a@b.co", subject: "s", body: "b")!.absoluteString.hasPrefix("mailto:a%40b.co?subject=s"))
    }

    func testOldSavedCardsStillDecode() throws {
        let old = #"[{"address":"o1x","micro":"1","design":"shield","to":"","message":"","created":0}]"#
        let list = try JSONDecoder().decode([MadeGiftCard].self, from: Data(old.utf8))
        XCTAssertNil(list[0].from); XCTAssertNil(list[0].usdCents)
    }
    // MARK: Take back, One-step, App Store link (build 214)

    func testCardKeysComeFromTheMasterKeyOneWay() {
        let master = Data((0..<32).map { UInt8($0) })
        XCTAssertEqual(WalletVault.giftKey(master: master, index: 0).map { String(format: "%02x", $0) }.joined(), "802ca22f6b76953eeeb37022ea57a54161289a38d3aed30d1edff8e46dd8932b")
        XCTAssertEqual(WalletVault.giftKey(master: master, index: 1).map { String(format: "%02x", $0) }.joined(), "e882016566da645b66e99974aba8fbaa96f38c1d103cc4769223fb6d57a9e132")
        XCTAssertEqual(WalletVault.giftKey(master: master, index: 7).map { String(format: "%02x", $0) }.joined(), "ebd289aee8385ad1331cf2c4219534cb03e51f725d9e4aa56c211228b7a569b3")
        XCTAssertEqual(WalletVault.giftKey(master: master, index: 3), WalletVault.giftKey(master: master, index: 3))
        XCTAssertNotEqual(WalletVault.giftKey(master: master, index: 0), master)
        let other = Data(repeating: 9, count: 32)
        XCTAssertNotEqual(WalletVault.giftKey(master: other, index: 0), WalletVault.giftKey(master: master, index: 0))
    }

    func testTakeBackKeyGivesTheSameCardAddress() async throws {
        guard NativeCore.available else { throw XCTSkip("native core not linked") }
        let master = Data((0..<32).map { UInt8($0) })
        let first = try await NativeCore.shared.address(master: WalletVault.giftKey(master: master, index: 4), index: 0)
        let again = try await NativeCore.shared.address(master: WalletVault.giftKey(master: master, index: 4), index: 0)
        let next = try await NativeCore.shared.address(master: WalletVault.giftKey(master: master, index: 5), index: 0)
        let wallet = try await NativeCore.shared.address(master: master, index: 0)
        XCTAssertTrue(AddressValidator.valid(first))
        XCTAssertEqual(first, again)
        XCTAssertNotEqual(first, next)
        XCTAssertNotEqual(first, wallet)
    }

    func testCardNumbersAreNeverHandedOutTwiceAfterARestore() {
        XCTAssertEqual(GiftCardNumbers.start(afterLastUsed: -1), 20)
        XCTAssertEqual(GiftCardNumbers.start(afterLastUsed: 6), 27)
        // A restore scan always reaches the first card made after a jump.
        XCTAssertGreaterThan(GiftCardNumbers.gap, GiftCardNumbers.jump)
        XCTAssertFalse(GiftCardNumbers.scanDone(lastChecked: 24, lastUsed: 6))
        XCTAssertTrue(GiftCardNumbers.scanDone(lastChecked: 31, lastUsed: 6))
        let root = "test-root-\(UUID().uuidString)"
        XCTAssertNil(GiftCardNumbers.next(root: root))
        GiftCardNumbers.setNext(30, root: root); GiftCardNumbers.setNext(12, root: root)
        XCTAssertEqual(GiftCardNumbers.next(root: root), 30, "the next number never goes backwards")
        GiftCardNumbers.clearAll()
        XCTAssertNil(GiftCardNumbers.next(root: root))
    }

    func testOneStepLinkOpensWithoutACodeAndShowsTheCard() throws {
        let key = Data((0..<32).map { UInt8(255 - $0) })
        let link = GiftCardMaker.oneStepLink(key) + GiftCardMaker.displayParams(design: "birthday", to: "Sam", from: "Al", message: "It's yours!")
        guard case .plain(let back)? = GiftCardCodec.parse(link) else { return XCTFail("one-step link did not parse") }
        XCTAssertEqual(back, key)
        XCTAssertEqual(GiftCardCodec.display(link)?.design, "birthday")
        XCTAssertEqual(GiftCardCodec.display(link)?.message, "It's yours!")
    }

    func testLinksPassTheWebsitesStrictLinkCheck() throws {
        let website = try NSRegularExpression(pattern: "^https://(?:www\\.)?parano1dworld\\.com/?#Claim\\?([A-Za-z0-9_=&%.-]+)$")
        let params = GiftCardMaker.displayParams(design: "thanks", to: "Zoë (mom)", from: "O'Neil", message: "You're the best! ~ *hugs*")
        for link in [GiftCardMaker.claimLink(try GiftCardMaker.seal(key: vectorKey, code: "K7MQ-2XWP-9HDR")) + params,
                     GiftCardMaker.oneStepLink(vectorKey) + params] {
            XCTAssertNotNil(website.firstMatch(in: link, range: NSRange(link.startIndex..., in: link)), link)
            XCTAssertNotNil(GiftCardCodec.parse(link))
            XCTAssertEqual(GiftCardCodec.display(link)?.from, "O'Neil")
        }
    }

    func testOneStepMessagesSayNoCodeAndTwoStepMessagesDo() {
        var card = MadeGiftCard(address: "x", micro: "5000000", design: "gift", to: "Sam", message: "", created: Date(), from: "Al")
        XCTAssertTrue(GiftCardMessage.text(card, link: "L").contains("claim code"))
        card.oneStep = true
        let text = GiftCardMessage.text(card, link: "L"), email = GiftCardMessage.email(card, link: "L")
        XCTAssertFalse(text.contains("claim code")); XCTAssertFalse(email.contains("claim code"))
        XCTAssertTrue(text.contains("No code needed"))
    }

    func testAppStoreLinkOnlyFromApplesLookupForThisApp() {
        let good = #"{"resultCount":1,"results":[{"bundleId":"com.koajent.parano1d.wallet","trackId":123,"trackViewUrl":"https://apps.apple.com/us/app/parano1d-world-wallet/id123?uo=4"}]}"#
        XCTAssertEqual(AppLinks.storeURL(fromLookup: Data(good.utf8)), "https://apps.apple.com/us/app/parano1d-world-wallet/id123")
        let none = #"{"resultCount":0,"results":[]}"#
        XCTAssertNil(AppLinks.storeURL(fromLookup: Data(none.utf8)))
        let otherApp = good.replacingOccurrences(of: "com.koajent.parano1d.wallet", with: "com.example.other")
        XCTAssertNil(AppLinks.storeURL(fromLookup: Data(otherApp.utf8)))
        let otherHost = good.replacingOccurrences(of: "https://apps.apple.com", with: "https://evil.example")
        XCTAssertNil(AppLinks.storeURL(fromLookup: Data(otherHost.utf8)))
    }

    func testCardsSavedBeforeTakeBackStillDecode() throws {
        let old = #"[{"address":"a","micro":"1","design":"gift","to":"","message":"","created":0,"from":"Al","usdCents":500}]"#
        let cards = try JSONDecoder().decode([MadeGiftCard].self, from: Data(old.utf8))
        XCTAssertNil(cards[0].index); XCTAssertNil(cards[0].root); XCTAssertNil(cards[0].oneStep)
    }

    func testGiftCardsIsADefaultTab() {
        XCTAssertTrue(TabLayout.choices.contains(.giftCards))
        XCTAssertEqual(TabLayout.defaults, [.nfts, .giftCards, .chat])
        XCTAssertEqual(WalletTab.giftCards.title, "Gift Cards")
        XCTAssertEqual(TabLayout.replacing(TabLayout.defaults, at: 2, with: .giftCards), [.nfts, .chat, .giftCards])
    }
}
