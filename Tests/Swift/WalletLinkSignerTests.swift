import XCTest
import CryptoKit
@testable import Paranoid

/// App Store edition, build 77: Wallet Link as a generic signer. Same request shapes and checks as the website expects.
@MainActor final class WalletLinkSignerTests: XCTestCase {
    /// Owner, 8 Dec: the DEX trades on the website and the app only confirms, so a site may ask for a token swap
    /// in exactly the shapes the app's own swap card builds. Anything else about the swap is refused.
    func testWebsitesMayAskForASwapOnlyInTheAppsOwnShapes() {
        let asset = String(repeating: "cd", count: 32)
        let protected = SiteTrades.clean(["action": "trade", "asset_id": asset, "buy": true, "gross_input": 2_500_000, "slippage_bps": 100])
        XCTAssertEqual(protected?["gross_input"] as? String, "2500000", "amounts reach the engine as strings")
        XCTAssertEqual(protected?["slippage_bps"] as? Int, 100)
        XCTAssertEqual(protected?["buy"] as? Bool, true)
        let limit = SiteTrades.clean(["action": "trade", "asset_id": asset, "buy": false, "gross_input": "40", "minimum_output": "1200000", "valid_until": 351_220])
        XCTAssertEqual(limit?["minimum_output"] as? String, "1200000")
        XCTAssertEqual(limit?["valid_until"] as? Int, 351_220)
        XCTAssertNil(SiteTrades.clean(["action": "trade", "asset_id": asset, "buy": true, "gross_input": "5", "slippage_bps": 5000]), "only 0.5, 1 or 3 % protection")
        XCTAssertNil(SiteTrades.clean(["action": "trade", "asset_id": asset, "buy": true, "gross_input": "5"]), "a swap with no protection is refused")
        XCTAssertNil(SiteTrades.clean(["action": "trade", "asset_id": asset, "buy": true, "gross_input": "5", "slippage_bps": 100, "minimum_output": "1"]), "mixed shapes are refused")
        XCTAssertNil(SiteTrades.clean(["action": "trade", "asset_id": asset, "buy": "yes", "gross_input": "5", "slippage_bps": 100]))
        XCTAssertNil(SiteTrades.clean(["action": "trade", "asset_id": asset, "buy": true, "gross_input": "0", "slippage_bps": 100]))
        XCTAssertNil(SiteTrades.clean(["action": "trade", "asset_id": asset, "buy": true, "gross_input": "5", "slippage_bps": 100, "recipient": "x"]), "unknown fields are refused")
    }

    /// Owner 8 Dec (16:37): a swap quote older than 15 s is worked out again before Face ID, and the review says how
    /// fresh the price is. Only the amounts the person sees decide whether the terms changed.
    func testSwapQuoteIsRecheckedBeforeApprovalWhenOld() {
        let now = Date()
        XCTAssertTrue(TokenSwap.needsRecheck(preparedAt: nil, now: now))
        XCTAssertFalse(TokenSwap.needsRecheck(preparedAt: now.addingTimeInterval(-10), now: now))
        XCTAssertTrue(TokenSwap.needsRecheck(preparedAt: now.addingTimeInterval(-16), now: now))
        XCTAssertEqual(TokenSwap.freshnessText(seconds: 0.4), "Price checked on this phone just now")
        XCTAssertEqual(TokenSwap.freshnessText(seconds: 7.9), "Price checked on this phone 7 s ago")
        let a: [String: Any] = ["quoted_output": "120", "minimum_output": "118", "fee_micronoid": "900", "valid_until": 10]
        var b = a; b["quoted_output"] = "119"
        XCTAssertTrue(TokenSwap.sameTerms(a, a))
        XCTAssertFalse(TokenSwap.sameTerms(a, b))
        XCTAssertFalse(TokenSwap.sameTerms(a, nil))
    }

    /// Owner 8 Dec: price impact warns above 5 % and refuses above 15 %, measured against the latest market price.
    func testPriceImpactIsMeasuredAgainstTheMarketPrice() {
        let asset = String(repeating: "cd", count: 32)
        let buy: [String: Any] = ["action": "trade", "asset_id": asset, "buy": true, "gross_input": "1000", "slippage_bps": 100]
        XCTAssertEqual(TokenSwap.impactPercent(request: buy, review: ["quoted_output": "100"], price: 10) ?? -1, 0, accuracy: 0.001)
        XCTAssertEqual(TokenSwap.impactPercent(request: buy, review: ["quoted_output": "80"], price: 10) ?? -1, 20, accuracy: 0.001)
        let sell: [String: Any] = ["action": "trade", "asset_id": asset, "buy": false, "gross_input": "100", "slippage_bps": 100]
        XCTAssertEqual(TokenSwap.impactPercent(request: sell, review: ["quoted_output": "940"], price: 10) ?? -1, 6, accuracy: 0.001)
        XCTAssertEqual(TokenSwap.impactPercent(request: sell, review: ["quoted_output": "1100"], price: 10) ?? -1, 0, accuracy: 0.001, "better than market is 0, never negative")
        XCTAssertNil(TokenSwap.impactPercent(request: buy, review: ["quoted_output": "80"], price: nil))
        XCTAssertNil(TokenSwap.impactPercent(request: ["action": "transfer_token"], review: nil, price: 10))
    }

    func testTokensNamedLikeNOIDOrParano1dAreFlagged() {
        XCTAssertTrue(TokenSwap.lookAlikeWarning(name: "NOID"))
        XCTAssertTrue(TokenSwap.lookAlikeWarning(name: "N0ID Gold"))
        XCTAssertTrue(TokenSwap.lookAlikeWarning(name: "Parano1d World Token"))
        XCTAssertTrue(TokenSwap.lookAlikeWarning(name: "PARANOID"))
        XCTAssertFalse(TokenSwap.lookAlikeWarning(name: "No One"))
        XCTAssertFalse(TokenSwap.lookAlikeWarning(name: nil))
    }

    /// Owner 8 Dec: every swap keeps a receipt (side, NOID and token amounts, the site that asked).
    func testSwapReceiptRecordsBothSidesAndTheSite() {
        let asset = String(repeating: "ab", count: 32)
        let buy = TokenSwap.receipt(request: ["action": "trade", "asset_id": asset, "buy": true, "gross_input": "2000000", "slippage_bps": 100],
                                    review: ["quoted_output": "550"], site: "https://parano1dworld.com")
        XCTAssertEqual(buy, ["swap_side": "buy", "swap_noid_micronoid": "2000000", "swap_token_units": "550", "site_origin": "https://parano1dworld.com",
                             "swap_asset": asset, "swap_gross_input": "2000000", "swap_slippage_bps": "100"])
        let sell = TokenSwap.receipt(request: ["action": "trade", "asset_id": asset, "buy": false, "gross_input": "40", "slippage_bps": 100],
                                     review: ["quoted_output": "900000"], site: nil)
        XCTAssertEqual(sell, ["swap_side": "sell", "swap_noid_micronoid": "900000", "swap_token_units": "40",
                              "swap_asset": asset, "swap_gross_input": "40", "swap_slippage_bps": "100"])
        // A refused swap can be re-quoted: same token, side and amount, price protection, full review again.
        var row: [String: Any] = sell; row["local_kind"] = "Swap"
        let again = TokenSwap.retryRequest(row)
        XCTAssertEqual(again?["buy"] as? Bool, false)
        XCTAssertEqual(again?["gross_input"] as? String, "40")
        XCTAssertEqual(again?["slippage_bps"] as? Int, 100)
        XCTAssertNil(again?["minimum_output"])
        XCTAssertNil(TokenSwap.retryRequest(["local_kind": "NOID transfer"]))
        XCTAssertEqual(TokenSwap.receipt(request: ["action": "transfer_token"], review: nil, site: nil), [:])
        // Build 94/292 (owner 13 Dec): no amount on a swap row unless this phone verified what arrived.
        XCTAssertEqual(HistoryRows.summary(["local_kind": "Swap", "swap_side": "buy", "swap_noid_micronoid": "2000000"]), "Bought token")
        XCTAssertEqual(HistoryRows.summary(["local_kind": "Swap", "swap_side": "sell", "swap_noid_micronoid": "2000000"], hideAmounts: true), "Sold token")
    }

    func testWalletLinkMatchesTheWebsiteProtocol() throws {
        // A site key and a phone key agree on the same code and keys (the website's p1wc1 contract).
        let site = P256.KeyAgreement.PrivateKey(), phone = P256.KeyAgreement.PrivateKey()
        let sid = WalletLinkProtocol.b64u(Data((0..<16).map { UInt8($0) }))
        XCTAssertEqual(sid.count, 22)
        let sitePub = WalletLinkProtocol.b64u(site.publicKey.x963Representation), phonePub = WalletLinkProtocol.b64u(phone.publicKey.x963Representation)
        XCTAssertEqual(sitePub.count, 87)
        let link = try XCTUnwrap(WalletLinkProtocol.parse(WalletLinkProtocol.linkBase + "p1wc1.\(sid).\(sitePub)"))
        XCTAssertEqual(WalletLinkProtocol.parse(WalletLinkProtocol.directLinkBase + "p1wc1.\(sid).\(sitePub)"), link, "one-tap link host")
        XCTAssertEqual(WalletLinkProtocol.parse(WalletLinkProtocol.appLinkBase + "p1wc1.\(sid).\(sitePub)"), link, "the link page's Open the app button")
        XCTAssertNil(WalletLinkProtocol.parse("paramo1d://walletlink.example/p1wc1.\(sid).\(sitePub)"), "only our own link")
        XCTAssertNil(WalletLinkProtocol.parse(WalletLinkProtocol.appLinkBase + "p1wc1.\(sid).\(sitePub)?next=x"), "nothing extra is accepted")
        XCTAssertNil(WalletLinkProtocol.parse("https://go.parano1dworld.com.example.net/walletlink#p1wc1.\(sid).\(sitePub)"), "look-alike host")
        XCTAssertEqual(link, WalletLinkProtocol.parse("p1wc1.\(sid).\(sitePub)"))
        XCTAssertNil(WalletLinkProtocol.parse("p1wc2.\(sid).\(sitePub)"))
        XCTAssertNil(WalletLinkProtocol.parse("p1wc1.\(sid).\(String(sitePub.dropLast()))\(sitePub.hasSuffix("A") ? "Q" : "A")"), "not a curve point")
        let origin = "https://parano1dworld.com"
        let phoneKeys = try WalletLinkProtocol.derive(phone, sitePub: sitePub, sid: sid, origin: origin)
        let siteKeys = try WalletLinkProtocol.derive(site, sitePub: phonePub, sid: sid, origin: origin)
        XCTAssertEqual(phoneKeys.code, siteKeys.code)
        XCTAssertTrue(phoneKeys.code.range(of: #"^\d{3} \d{3}$"#, options: .regularExpression) != nil)
        XCTAssertNotEqual(try WalletLinkProtocol.derive(phone, sitePub: sitePub, sid: sid, origin: "https://other.example").s2w.withUnsafeBytes { Data($0) },
                          phoneKeys.s2w.withUnsafeBytes { Data($0) }, "keys are bound to the site's origin")
        XCTAssertThrowsError(try WalletLinkProtocol.derive(phone, sitePub: sitePub, sid: sid, origin: "http://parano1dworld.com"), "https only")
        // The phone seals with w2s; the site opens it with its own w2s key, nonce 4 zero bytes + 8-byte counter, AAD p1wc1|sid|w2s|n.
        var channel = WalletLinkProtocol.Channel(keys: phoneKeys, sid: sid)
        let box = try channel.seal(["type": "hello", "app": "ios", "name": "", "v": 1])
        XCTAssertTrue(box.hasPrefix("1."))
        let raw = try XCTUnwrap(WalletLinkProtocol.unb64u(String(box.dropFirst(2))))
        let opened = try AES.GCM.open(AES.GCM.SealedBox(nonce: WalletLinkProtocol.nonce(1), ciphertext: raw.dropLast(16), tag: raw.suffix(16)),
                                      using: siteKeys.w2s, authenticating: WalletLinkProtocol.aad(sid, "w2s", 1))
        XCTAssertEqual((try JSONSerialization.jsonObject(with: opened) as? [String: Any])?["app"] as? String, "ios")
        // The site seals a request with s2w; the phone opens it once, and refuses a replay or a tampered box.
        func siteSeal(_ n: UInt64, _ object: [String: Any]) throws -> String {
            let sealed = try AES.GCM.seal(try JSONSerialization.data(withJSONObject: object), using: siteKeys.s2w, nonce: WalletLinkProtocol.nonce(n), authenticating: WalletLinkProtocol.aad(sid, "s2w", n))
            return "\(n)." + WalletLinkProtocol.b64u(sealed.ciphertext + sealed.tag)
        }
        let request = try siteSeal(1, ["id": "r1", "method": "p1w_chainId", "params": []])
        XCTAssertEqual(try channel.open(request)["method"] as? String, "p1w_chainId")
        XCTAssertThrowsError(try channel.open(request), "replayed")
        var tampered = Array(try siteSeal(2, ["id": "r2", "method": "p1w_accounts"])); tampered[tampered.count - 3] = tampered[tampered.count - 3] == "A" ? "B" : "A"
        XCTAssertThrowsError(try channel.open(String(tampered)), "tampered")
        XCTAssertThrowsError(try channel.open(try siteSeal(3, ["id": "x"]).replacingOccurrences(of: "3.", with: "0.")), "counter must be positive")
        XCTAssertEqual(WalletLinkProtocol.warnings("https://parano1dworld.com"), [])
        XCTAssertFalse(WalletLinkProtocol.warnings("https://parano1dworld-swap.com").isEmpty)
        XCTAssertFalse(WalletLinkProtocol.warnings("https://xn--parano1d-abc.com").isEmpty)
    }
    /// Build 114: desktop apps link under their own app id, never as a website; plain NOID payment requests.
    func testDesktopAppIdsAndPaymentRequests() {
        XCTAssertTrue(WalletLinkProtocol.originOK("app:no1dswap"))
        XCTAssertEqual(WalletLinkProtocol.appName("app:no1dswap"), "no1dswap")
        XCTAssertNil(WalletLinkProtocol.appName("https://no1dswap.github.io"))
        for bad in ["app:ab", "app:No1d", "app:no1d.swap", "app:", "app:" + String(repeating: "a", count: 33), "apps:no1dswap"] {
            XCTAssertFalse(WalletLinkProtocol.originOK(bad), bad)
        }
        XCTAssertTrue(WalletLinkProtocol.displayName("app:no1dswap").contains("no1dswap"))
        XCTAssertEqual(WalletLinkProtocol.displayName("https://parano1dworld.com"), "parano1dworld.com")
        XCTAssertFalse(WalletLinkProtocol.warnings("app:no1dswap").isEmpty, "apps are always shown as unverified")
        XCTAssertEqual(WalletLinkProtocol.warnings("app:parano1d-wallet").count, 2)
        XCTAssertNil(WalletLinkProtocol.returnPage("https://no1dswap.github.io/x", origin: "app:no1dswap"))
        let to = "o1mkkwhlqj7hgaljlacl7lgrs7g7vshrectev6cxw3ccuja0up9flsu9hd7m"
        let ok: [String: Any] = ["action": "transfer_noid", "recipient": to, "amount_micronoid": "1500000"]
        XCTAssertTrue(SitePayments.isPayment(ok))
        XCTAssertEqual(SitePayments.parse(ok)?.micro, "1500000")
        XCTAssertEqual(SitePayments.parse(ok)?.recipient, to)
        var extra = ok; extra["fee"] = "1"
        XCTAssertNil(SitePayments.parse(extra), "the site can't set the fee")
        for amount in ["0", "012", "-5", "1.5", "", "123456789012345678901"] {
            var r = ok; r["amount_micronoid"] = amount; XCTAssertNil(SitePayments.parse(r), amount)
        }
        var number = ok; number["amount_micronoid"] = 1500000; XCTAssertNil(SitePayments.parse(number), "amount must be a digits string")
        var badTo = ok; badTo["recipient"] = "o1nope"; XCTAssertNil(SitePayments.parse(badTo))
        XCTAssertNil(SiteTrades.clean(ok), "a payment is never a trade")
        XCTAssertFalse(TradingRules.gated(ok), "a payment is not held by the regional trading switch")
    }
    func testWalletLinkErrorsSayWhatWentWrong() {
        typealias R = WalletLinkRelay
        XCTAssertTrue(R.describe(R.Failure(status: 404, message: "x")).contains("expired"))
        XCTAssertTrue(R.describe(R.Failure(status: 403, message: "Same-origin requests only")).contains("didn't accept this app"))
        XCTAssertTrue(R.describe(R.Failure(status: 502, message: "x")).contains("(502)"))
        XCTAssertTrue(R.describe(R.Failure(status: 200, message: "Wallet Link is not answering.")).contains("can't read"))
        XCTAssertTrue(R.describe(URLError(.timedOut)).contains("didn't reply in time"))
        XCTAssertTrue(R.describe(URLError(.notConnectedToInternet)).contains("No internet"))
        XCTAssertTrue(R.describe(URLError(.serverCertificateUntrusted)).contains("nothing was sent"))
        XCTAssertTrue(R.describe(AppFailure("This link isn't valid.")).contains("couldn't be read"))
        XCTAssertFalse(R.describe(URLError(.cannotFindHost)).contains("not answering"))
    }
    @MainActor func testBuild85LinkHardening() {
        typealias R = WalletLinkRelay
        XCTAssertFalse(R.describe(R.Failure(status: 400, message: "PAY 5 NOID TO FIX")).contains("PAY"), "relay text is never shown")
        XCTAssertTrue(R.describe(R.Failure(status: 429, message: "x")).contains("Too many"))
        let now = Date()
        XCTAssertFalse(WalletLinkCenter.tooManyRejections([now, now], now: now))
        XCTAssertTrue(WalletLinkCenter.tooManyRejections([now, now, now], now: now))
        XCTAssertFalse(WalletLinkCenter.tooManyRejections([now.addingTimeInterval(-300), now, now], now: now), "old rejections don't count")
        XCTAssertNil(SiteTransferCheck.recipientTail(["action": "trade"]))
        XCTAssertEqual(SiteTransferCheck.recipientTail(["action": "transfer_token", "recipient": "o1abcdefgh1234"]), "1234")
        XCTAssertEqual(SiteTransferCheck.recipientTail(["action": "transfer_nft", "recipient": "o1abcdefgh9xyz"]), "9xyz")
        let sell: [String: Any] = ["action": "trade", "buy": false, "gross_input": "40", "minimum_output": "1", "valid_until": 5]
        XCTAssertEqual(TradeLimits.value(request: sell, review: ["quoted_output": "900000000", "minimum_output": "1"]), 900_000_000, "a sale is sized by the quote, not the site's minimum")
        XCTAssertTrue(SiteTradeGuard.minimumTooLow(request: sell, review: ["quoted_output": "900000000"]))
        XCTAssertFalse(SiteTradeGuard.minimumTooLow(request: ["action": "trade", "buy": false, "gross_input": "40", "minimum_output": "880000000"], review: ["quoted_output": "900000000"]))
        XCTAssertFalse(SiteTradeGuard.minimumTooLow(request: ["action": "trade", "buy": true, "gross_input": "40", "slippage_bps": 100], review: ["quoted_output": "900000000"]))
        let lowish: [String: Any] = ["action": "trade", "buy": false, "gross_input": "40", "minimum_output": "800000000"]
        XCTAssertFalse(SiteTradeGuard.minimumTooLow(request: lowish, review: ["quoted_output": "900000000"]), "within the 15 % cap")
        XCTAssertTrue(SiteTradeGuard.minimumTooLow(request: lowish, review: ["quoted_output": "900000000"], floor: SiteTradeGuard.warnFloor), "but warned")
        XCTAssertTrue(TokenSwap.protectionOK(50)); XCTAssertTrue(TokenSwap.protectionOK(750)); XCTAssertTrue(TokenSwap.protectionOK(1500))
        XCTAssertFalse(TokenSwap.protectionOK(1501)); XCTAssertFalse(TokenSwap.protectionOK(0)); XCTAssertFalse(TokenSwap.protectionOK(5000))
        XCTAssertEqual(TokenSwap.customProtection("7"), 700); XCTAssertEqual(TokenSwap.customProtection("2,5%"), 250); XCTAssertEqual(TokenSwap.customProtection("15"), 1500)
        XCTAssertNil(TokenSwap.customProtection("16")); XCTAssertNil(TokenSwap.customProtection("0")); XCTAssertNil(TokenSwap.customProtection("abc")); XCTAssertNil(TokenSwap.customProtection("-3"))
        let hot = SiteTrades.clean(["action": "trade", "asset_id": String(repeating: "a", count: 64), "buy": true, "gross_input": "5", "slippage_bps": 1000])
        XCTAssertEqual(hot?["slippage_bps"] as? Int, 1000)
        XCTAssertTrue(AmountConfirmation.matches("9xyz", amount: "9xyz")); XCTAssertFalse(AmountConfirmation.matches("9xyy", amount: "9xyz"))
    }
}
