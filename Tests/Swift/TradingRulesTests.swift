import XCTest
import CryptoKit
@testable import Paranoid

/// Remote trading switch (11 Dec 2026): the phone only obeys a rules file signed by a pinned key, an older file never
/// replaces a newer one, and the switch covers trades only. The key below is a test-only key made from a public label.
final class TradingRulesTests: XCTestCase {
    private let key = "008558d36abf7c4e429f7dc36cd714156a0039730d1a0bbd6d3e74a300dd79ae"
    private let good = "{\"v\":1,\"issued\":\"2026-12-11T00:00:00Z\",\"expires\":\"2027-01-11T00:00:00Z\",\"trading\":{\"global\":\"on\",\"off_countries\":[\"CN\",\"DZ\"],\"off_us_states\":[\"NY\"]},\"sig\":\"8cdadfe014d90f6f1f98ff4460624dff8c87640f29f57fad21d936c2bdfeb4817ae68d66df771d32ef5db0fa9be714352eb4fbd55810b354e141769c3379b50e\"}"
    private let newerOff = "{\"v\":1,\"issued\":\"2026-12-12T00:00:00Z\",\"expires\":\"2027-01-12T00:00:00Z\",\"trading\":{\"global\":\"off\",\"off_countries\":[],\"off_us_states\":[]},\"sig\":\"d73516910a941332f56899fbda407adecc0ba4d5811b6d91e273c52c28b2de19be5e4114962e47d355993e786e326625402b91a51287db69ae5b67c3c41d860a\"}"
    private let older = "{\"v\":1,\"issued\":\"2026-12-01T00:00:00Z\",\"expires\":\"2027-01-01T00:00:00Z\",\"trading\":{\"global\":\"on\",\"off_countries\":[],\"off_us_states\":[]},\"sig\":\"5d5765f8ff4b9865febde211920d49db0056d1b83009645f388e7083f8cf099868e362dc233a5ca4142a4a3cbc9da7b7b2ae1094eea36ffdfea007ca424fc705\"}"
    private let day = ISO8601DateFormatter().date(from: "2026-12-11T12:00:00Z")!
    private func parse(_ text: String, keys: [String]? = nil, now: Date? = nil) -> TradingRules.Rules? {
        TradingRules.parse(Data(text.utf8), keys: keys ?? [key], now: now ?? day)
    }

    func testSignedTextIsExactlyTheSharedFormat() {
        XCTAssertEqual(TradingRules.canonical(issued: "2026-12-11T00:00:00Z", expires: "2027-01-11T00:00:00Z", global: "on", countries: ["CN", "DZ"], states: ["NY"]),
                       "{\"expires\":\"2027-01-11T00:00:00Z\",\"issued\":\"2026-12-11T00:00:00Z\",\"trading\":{\"global\":\"on\",\"off_countries\":[\"CN\",\"DZ\"],\"off_us_states\":[\"NY\"]},\"v\":1}")
    }
    func testAGoodFileIsRead() throws {
        let rules = try XCTUnwrap(parse(good))
        XCTAssertTrue(rules.globalOn)
        XCTAssertEqual(rules.countries, ["CN", "DZ"]); XCTAssertEqual(rules.states, ["NY"])
        XCTAssertLessThan(rules.issued, rules.expires)
    }
    func testOnlyAPinnedKeyCounts() {
        XCTAssertNil(parse(good, keys: []), "no pinned key: nothing is accepted")
        XCTAssertNil(parse(good, keys: [String(repeating: "0", count: 64)]))
        XCTAssertNil(parse(good, keys: ["not hex"]))
        XCTAssertNotNil(parse(good, keys: [String(repeating: "1", count: 64), key]), "any pinned key may sign")
    }
    func testAnyChangeBreaksTheSignature() {
        XCTAssertNil(parse(good.replacingOccurrences(of: "\"global\":\"on\"", with: "\"global\":\"off\"")))
        XCTAssertNil(parse(good.replacingOccurrences(of: "[\"CN\",\"DZ\"]", with: "[\"DZ\",\"CN\"]")), "order is signed too")
        XCTAssertNil(parse(good.replacingOccurrences(of: "[\"CN\",\"DZ\"]", with: "[]")))
        XCTAssertNil(parse(good.replacingOccurrences(of: "2027-01-11", with: "2028-01-11")))
        let sig = String(good.suffix(130).prefix(128)); var flipped = Array(sig); flipped[0] = flipped[0] == "0" ? "1" : "0"
        XCTAssertNil(parse(good.replacingOccurrences(of: sig, with: String(flipped))))
        XCTAssertNil(parse(good.replacingOccurrences(of: sig, with: sig.uppercased())), "the signature must be lowercase hex")
    }
    func testOnlyTheExactShapeIsAccepted() {
        XCTAssertNil(parse(good.replacingOccurrences(of: "{\"v\":1,", with: "{\"v\":1,\"extra\":1,")))
        XCTAssertNil(parse(good.replacingOccurrences(of: "\"global\":\"on\",", with: "\"global\":\"on\",\"more\":[],")))
        XCTAssertNil(parse(good.replacingOccurrences(of: "{\"v\":1,", with: "{\"v\":2,")))
        XCTAssertNil(parse(good.replacingOccurrences(of: "{\"v\":1,", with: "{\"v\":true,")))
        XCTAssertNil(parse(good.replacingOccurrences(of: "\"CN\"", with: "\"cn\"")))
        XCTAssertNil(parse(good.replacingOccurrences(of: "\"CN\"", with: "\"CHN\"")))
        XCTAssertNil(parse(good.replacingOccurrences(of: "\"CN\"", with: "\"DZ\"")), "no repeats")
        XCTAssertNil(parse(good.replacingOccurrences(of: "2026-12-11T00:00:00Z", with: "2026-12-11 00:00:00")))
        XCTAssertNil(parse(good.replacingOccurrences(of: "2027-01-11T00:00:00Z", with: "2026-12-11T00:00:00Z")), "expires must be after issued")
        XCTAssertNil(parse("[]")); XCTAssertNil(parse("")); XCTAssertNil(parse("{}"))
        XCTAssertNil(parse(good + String(repeating: " ", count: TradingRules.maxBytes)), "at most 8 KB")
    }
    func testDatesAreChecked() {
        let early = ISO8601DateFormatter().date(from: "2026-12-09T00:00:00Z")!
        XCTAssertNil(parse(good, now: early), "issued more than a day ahead is refused")
        XCTAssertNotNil(parse(good, now: ISO8601DateFormatter().date(from: "2026-12-10T12:00:00Z")!))
        let late = ISO8601DateFormatter().date(from: "2029-01-01T00:00:00Z")!
        let expired = parse(good, now: late)
        XCTAssertNotNil(expired, "an expired file keeps its lists; it never turns trading back on")
        XCTAssertTrue(TradingRules.off(expired, countries: ["CN"]))
    }
    func testAnOlderFileNeverReplacesANewerOne() throws {
        let current = try XCTUnwrap(parse(good)), old = try XCTUnwrap(parse(older)), new = try XCTUnwrap(parse(newerOff, now: day.addingTimeInterval(86_400)))
        XCTAssertFalse(TradingRules.replaces(old, current: current))
        XCTAssertTrue(TradingRules.replaces(new, current: current))
        XCTAssertTrue(TradingRules.replaces(current, current: current))
        XCTAssertTrue(TradingRules.replaces(old, current: nil))
    }
    func testWhoIsSwitchedOff() throws {
        // No file yet: the built-in lists.
        XCTAssertTrue(TradingRules.off(nil, countries: ["CN"])); XCTAssertTrue(TradingRules.off(nil, countries: ["IR"]))
        XCTAssertFalse(TradingRules.off(nil, countries: ["US"])); XCTAssertFalse(TradingRules.off(nil, countries: []))
        // A file: its list decides, except the always-off countries.
        let rules = try XCTUnwrap(parse(good))
        XCTAssertTrue(TradingRules.off(rules, countries: ["DZ"])); XCTAssertFalse(TradingRules.off(rules, countries: ["EG"]))
        XCTAssertFalse(TradingRules.off(rules, countries: ["US"]))
        XCTAssertTrue(TradingRules.off(rules, countries: ["US", "CN"]), "either the device region or the store country is enough")
        for always in ["CU", "IR", "KP", "SY"] { XCTAssertTrue(TradingRules.off(rules, countries: [always])) }
        // The emergency switch.
        let everywhere = try XCTUnwrap(parse(newerOff, now: day.addingTimeInterval(86_400)))
        XCTAssertFalse(everywhere.globalOn); XCTAssertTrue(TradingRules.off(everywhere, countries: ["US"])); XCTAssertTrue(TradingRules.off(everywhere, countries: []))
    }
    func testTheSwitchCoversTradesNeverTransfers() {
        XCTAssertTrue(TradingRules.gated(["action": "trade"])); XCTAssertTrue(TradingRules.gated(["action": "buy_nft"]))
        XCTAssertTrue(TradingRules.gated([:])); XCTAssertTrue(TradingRules.gated(["action": 7]))
        XCTAssertFalse(TradingRules.gated(["action": "transfer_token"])); XCTAssertFalse(TradingRules.gated(["action": "transfer_nft"]))
        // Getting your own assets back out is never switched off.
        for action in ["cancel", "cancel_listing", "withdraw_liquidity", "remove_liquidity", "claim_refund"] { XCTAssertFalse(TradingRules.gated(["action": action])) }
        XCTAssertTrue(TradingRules.gated(["action": "cancelled_trade_retry"]), "only a whole first word counts")
        XCTAssertEqual(TradingRules.message, "Trading isn't available in your region right now. Your wallet, sending and receiving still work.")
    }
    func testStoreCountryCodes() {
        XCTAssertEqual(TradingRules.alpha2("USA"), "US"); XCTAssertEqual(TradingRules.alpha2("CHN"), "CN"); XCTAssertEqual(TradingRules.alpha2("IRN"), "IR")
        XCTAssertEqual(TradingRules.alpha2("PRK"), "KP"); XCTAssertEqual(TradingRules.alpha2("gbr"), "GB"); XCTAssertEqual(TradingRules.alpha2("DZA"), "DZ")
        XCTAssertNil(TradingRules.alpha2("XXX")); XCTAssertNil(TradingRules.alpha2("US")); XCTAssertNil(TradingRules.alpha2(""))
    }
    func testTheOwnersKeyIsPinned() {
        XCTAssertEqual(TradingRules.pinnedKeys, ["08ecdfba93da254899c2e45e5b873b71139fe9a764f12a9bd3320cc5eeb1dec2"])
        XCTAssertNotNil(try? Curve25519.Signing.PublicKey(rawRepresentation: Data((0..<32).map { i in
            UInt8(TradingRules.pinnedKeys[0].dropFirst(i * 2).prefix(2), radix: 16)! })))
        for pinned in TradingRules.pinnedKeys { XCTAssertEqual(pinned.count, 64); XCTAssertTrue(pinned.allSatisfy { "0123456789abcdef".contains($0) }) }
        XCTAssertFalse(TradingRules.pinnedKeys.contains(key), "the test key must never be pinned")
    }
}
