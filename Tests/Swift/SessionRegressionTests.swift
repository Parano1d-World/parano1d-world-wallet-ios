import XCTest
import CryptoKit
@testable import Paranoid

final class SessionRegressionTests:XCTestCase {
    func testWalletsListNeverCountsAnInternalTransferTwice() {
        // Wallet 2 sent 50 (+fee) to Wallet 1; Wallet 1 already shows it, Wallet 2's saved balance is from before the send.
        let found: [String: AccountsView.SavedBalance] = [
            "w1": .init(micro: 56_207_196, amount: "56.207196", height: 371_038),
            "w2": .init(micro: 50_000_000, amount: "50", height: 371_036)]
        let pending: [String: Any] = ["entries": [["owner": "w2", "state": "authorized", "txid": "t1", "local_reserved_total": "50000000"]]]
        let shown = AccountsView.afterSending(found, pending: [pending])
        XCTAssertEqual(shown["w2"]?.micro, 0); XCTAssertEqual(shown["w2"]?.afterSending, true)
        XCTAssertEqual(shown["w1"]?.micro, 56_207_196); XCTAssertEqual(shown["w1"]?.afterSending, false)
        XCTAssertEqual(AccountsView.total(shown.values.map(\.micro)), 56_207_196)
        XCTAssertEqual(AccountsView.afterSending(found, pending: [])["w2"]?.micro, 50_000_000)
    }
    func testHiddenAssetsHideTokenNFTAndWholeCollection() {
        let token = NativeItem(fields: ["type": "token", "asset_id": "aa11"])
        let nft = NativeItem(fields: ["type": "nft", "collection_id": "c1", "serial": "7"])
        let other = NativeItem(fields: ["type": "nft", "collection_id": "c2", "serial": "7"])
        var store = HiddenAssets.Store()
        XCTAssertFalse(HiddenAssets.hides(store, token) || HiddenAssets.hides(store, nft))
        store = HiddenAssets.adding(store, key: HiddenAssets.tokenKey("aa11"), label: "Junk")
        XCTAssertTrue(HiddenAssets.hides(store, token)); XCTAssertFalse(HiddenAssets.hides(store, nft))
        store = HiddenAssets.adding(store, key: HiddenAssets.collectionKey("c1"), label: "Spam")
        XCTAssertTrue(HiddenAssets.hides(store, nft)); XCTAssertFalse(HiddenAssets.hides(store, other))
        XCTAssertEqual(HiddenAssets.decode(HiddenAssets.encode(store)), store)
        XCTAssertEqual(HiddenAssets.decode(Data("not json".utf8)), [:])
    }
    func testGiftCardWrittenInItsOwnLanguage() throws {
        var card = MadeGiftCard(address: "noid1test", micro: "1000000", design: "birthday", to: "Ana", message: "", created: Date(), from: "Sam")
        XCTAssertEqual(GiftCardMessage.subject(card), "Sam sent you a Parano1d gift card")
        card.lang = "en"
        XCTAssertEqual(GiftCardMessage.subject(card), "Sam sent you a Parano1d gift card")
        // The translations ship in the app bundle; a test run without it only checks the English path.
        try XCTSkipIf(Bundle.main.path(forResource: "es", ofType: "lproj") == nil, "no app bundle strings")
        card.lang = "es"
        XCTAssertEqual(GiftCardMessage.subject(card), "Sam te envió una tarjeta de regalo de Parano1d")
        XCTAssertTrue(GiftCardMessage.text(card, link: "https://x").contains("¡Hola, Ana!"))
        XCTAssertEqual(L10n.t("Card language", lang: "zh-Hans"), "卡片语言")
    }
    /// Owner, 6 Dec: "We would need to lock that in". A cold phone can't update without going online, so format 1 must
    /// never change. If this test fails, do NOT edit the expected values: the change belongs in a new format number.
    func testColdQRFormatOneIsFrozen() {
        let body = Data((0..<1000).map { UInt8(($0 * 7 + 3) % 256) })
        let frames = ColdQR.frames(body, session: "0a1b2c3d")
        XCTAssertEqual(frames.count, 3)
        XCTAssertTrue(frames[0].hasPrefix("P1C1/0a1b2c3d/1/3/HpvDjL+GC57DGRiwZfm1JHbFSaeC4OeZC+2M44aNI3"))
        XCTAssertEqual(ColdQR.hex(Data(SHA256.hash(data: Data(frames.joined(separator: "\n").utf8)))), "1d942532ab2bcbb33d013853bab5e7c17bd9f1bb1c929c22c375a9f7e49eeb35")
        // A frame written by any format-1 build, as text, must always read back.
        var reader = ColdQR.Assembler()
        XCTAssertEqual(reader.add("P1C1/11111111/1/1/kH0ykBbfG2NC878oeuy/IAbE3y4BrJ6AIrmL7Wl+dadjb2xkLXYx"), .done(Data("cold-v1".utf8)))
        XCTAssertEqual(ColdQR.tag, "P1C1"); XCTAssertEqual(ColdQR.chunk, 420); XCTAssertEqual(ColdQR.format, 1)
        XCTAssertTrue(ColdQR.speaks.contains(1), "every build must keep speaking format 1")
        // Format-1 messages, exactly as an older phone writes them, with and without fields added later.
        let address = Data(#"{"v":1,"kind":"address","address":"x"}"#.utf8)
        XCTAssertEqual(ColdQR.message(address, kind: "address")?["address"] as? String, "x")
        let later = Data(#"{"v":1,"kind":"address","address":"x","speaks":[1,2],"extra":true}"#.utf8)
        XCTAssertNotNil(ColdQR.message(later, kind: "address"))
        XCTAssertNotNil(ColdQR.message(Data(#"{"v":1,"kind":"signed","session":"0a1b2c3d","txid":"t","intent":"AA=="}"#.utf8), kind: "signed"))
        XCTAssertFalse(ColdQR.newer(address))
        let future = Data(#"{"v":2,"kind":"address","address":"x"}"#.utf8)
        XCTAssertNil(ColdQR.message(future, kind: "address")); XCTAssertTrue(ColdQR.newer(future))
        // Version choice: an older signer announces nothing; an unknown newer format is never chosen.
        XCTAssertEqual(ColdQR.agreed(nil), 1); XCTAssertEqual(ColdQR.agreed([1, 2]), 1); XCTAssertEqual(ColdQR.agreed([2]), 1)
        let shown = ColdWallet.addressMessage("x")
        XCTAssertEqual((shown["v"] as? Int), 1); XCTAssertEqual(shown["speaks"] as? [Int], ColdQR.speaks)
    }
    /// Build 69: a received tap payment is followed to the end; old saved entries still load; only a real refusal ends it.
    /// Build 70: 1 minute online (2 if a send is still running), 3 hours offline, late landing only after a time-out.
    /// Build 70: VPN tunnel interfaces are recognised; ordinary Wi-Fi and cellular are not.
    func testVPNStatusRecognisesTunnels() {
        XCTAssertTrue(VPNStatus.isTunnel("utun3"))
        XCTAssertTrue(VPNStatus.isTunnel("ipsec0"))
        XCTAssertTrue(VPNStatus.isTunnel("ppp0"))
        XCTAssertFalse(VPNStatus.isTunnel("en0"))
        XCTAssertFalse(VPNStatus.isTunnel("pdp_ip0"))
    }
    func testTapPaymentOneMinuteOnlineThreeHoursOffline() {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(TapPay.waitingAction(received: t0, onlineSince: t0, now: t0.addingTimeInterval(59), offline: false, sending: false), "broadcast")
        XCTAssertEqual(TapPay.waitingAction(received: t0, onlineSince: t0, now: t0.addingTimeInterval(60), offline: false, sending: false), "fail")
        XCTAssertEqual(TapPay.waitingAction(received: t0, onlineSince: t0, now: t0.addingTimeInterval(90), offline: false, sending: true), "broadcast")
        XCTAssertEqual(TapPay.waitingAction(received: t0, onlineSince: t0, now: t0.addingTimeInterval(120), offline: false, sending: true), "fail")
        XCTAssertEqual(TapPay.waitingAction(received: t0, onlineSince: nil, now: t0.addingTimeInterval(2 * 3600), offline: true, sending: false), "wait")
        XCTAssertEqual(TapPay.waitingAction(received: t0, onlineSince: nil, now: t0.addingTimeInterval(3 * 3600), offline: true, sending: false), "fail")
        let back = t0.addingTimeInterval(2 * 3600)
        XCTAssertEqual(TapPay.waitingAction(received: t0, onlineSince: back, now: back.addingTimeInterval(30), offline: false, sending: false), "broadcast")
        XCTAssertEqual(TapPay.waitingAction(received: t0, onlineSince: back, now: back.addingTimeInterval(60), offline: false, sending: false), "fail")
        XCTAssertEqual(TapPay.lateAction(failedForTime: true, stage: "included"), "confirm_late")
        XCTAssertEqual(TapPay.lateAction(failedForTime: false, stage: "included"), "none")
        XCTAssertEqual(TapPay.lateAction(failedForTime: true, stage: "unknown"), "none")
    }
    func testTapPaymentFollowThroughStatesAndRefusals() throws {
        let old = Data(#"[{"txid":"\#(String(repeating: "a", count: 64))","intent":"00","amount":"1.5","date":0}]"#.utf8)
        let decoded = try JSONDecoder().decode([TapPay.Incoming].self, from: old)
        XCTAssertEqual(decoded.first?.state, "waiting")
        var item = decoded[0]; item.status = "failed"; item.note = "x"
        let again = try JSONDecoder().decode([TapPay.Incoming].self, from: JSONEncoder().encode([item]))
        XCTAssertEqual(again.first?.state, "failed")
        XCTAssertTrue(TapPay.refused("Input already spent"))
        XCTAssertTrue(TapPay.refused("Transaction rejected: conflict with mempool"))
        XCTAssertFalse(TapPay.refused("The request timed out."))
        XCTAssertFalse(TapPay.refused("Network connection was lost (invalid response)"))
        XCTAssertFalse(KeySeal.asksEveryApproval && !KeySeal.enabled)
    }
    func testAskBeforeEveryApprovalNeedsPassphraseToTurnOff() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "test.everyApproval.\(UUID().uuidString)"))
        var asked = 0
        try await KeySeal.setAsksEveryApproval(true, defaults: defaults) { asked += 1; throw AppFailure("Wrong key passphrase.") }
        XCTAssertTrue(defaults.bool(forKey: KeySeal.everyApprovalKey)); XCTAssertEqual(asked, 0, "turning it on never asks")
        do { try await KeySeal.setAsksEveryApproval(false, defaults: defaults) { asked += 1; throw AppFailure("Wrong key passphrase.") }; XCTFail("a wrong passphrase must not turn it off") } catch {}
        XCTAssertTrue(defaults.bool(forKey: KeySeal.everyApprovalKey), "stays on after a wrong or cancelled passphrase"); XCTAssertEqual(asked, 1)
        try await KeySeal.setAsksEveryApproval(false, defaults: defaults) { asked += 1 }
        XCTAssertFalse(defaults.bool(forKey: KeySeal.everyApprovalKey)); XCTAssertEqual(asked, 2)
    }
    func testTapToPayRequestCodeClosestPhoneAndPaymentCheck() throws {
        let address = "o1hk70wqcqkxjx7stha3xaz8g0mz7akz2wzf49z2dwce3wxmy2jveqqnx9sy"
        let now = Date()
        let made = try XCTUnwrap(TapPay.newRequest(address: address, amount: "5", name: "Ana", now: now))
        XCTAssertLessThanOrEqual(made.bytes.count, 512)
        XCTAssertEqual(try TapPay.parse(made.bytes, now: now), made.request)
        XCTAssertThrowsError(try TapPay.parse(made.bytes, now: now.addingTimeInterval(601)), "a request lasts 10 minutes")
        XCTAssertEqual(TapPay.code(made.bytes).count, 4)
        XCTAssertEqual(TapPay.code(Data("abc".utf8)), String(format: "%04d", UInt32(0xba7816bf) % 10000))
        XCTAssertNil(TapPay.newRequest(address: address, amount: "0", name: ""))
        let a = UUID(), b = UUID()
        XCTAssertEqual(TapPay.closest([a: [-50, -48], b: [-70, -71]]), a)
        XCTAssertNil(TapPay.closest([a: [-50], b: [-80]]), "seen twice first")
        XCTAssertNil(TapPay.closest([a: [-50, -50], b: [-56, -55]]), "8 dB stronger than any other")
        XCTAssertNil(TapPay.closest([a: [-62, -61]]), "-60 or stronger")
        XCTAssertEqual(TapPay.closest([a: [-60, -58]]), a, "build 75: -60 is close enough")
        XCTAssertEqual(TapPay.closest([a: [-55, -75, -50]]), a, "one weak reading averages out")
        XCTAssertNil(TapPay.closest([a: [-50, -52, -51], b: [-56, -57]]), "a second phone nearly as close still blocks")
        let paid: [String: Any] = ["authorized": true, "outputs": [["address": address, "amount_micronoid": "5000000"], ["address": "o1other", "amount_micronoid": "7"]]]
        XCTAssertNil(TapPay.problem(paid, request: made.request))
        let short: [String: Any] = ["authorized": true, "outputs": [["address": address, "amount_micronoid": "4999999"]]]
        XCTAssertNotNil(TapPay.problem(short, request: made.request))
        XCTAssertNotNil(TapPay.problem(["authorized": false], request: made.request))
        // Build 75: an empty amount asks for any amount ("0"); any payment above zero to this address pays it.
        let open = try XCTUnwrap(TapPay.newRequest(address: address, amount: "", name: "Coffee", now: now))
        XCTAssertEqual(open.request.amount, "0"); XCTAssertTrue(TapPay.anyAmount(open.request))
        XCTAssertEqual(try TapPay.parse(open.bytes, now: now), open.request)
        XCTAssertNil(TapPay.problem(short, request: open.request))
        XCTAssertNotNil(TapPay.problem(["authorized": true, "outputs": [["address": "o1other", "amount_micronoid": "5"]]], request: open.request))
        XCTAssertEqual(TapPay.paidMicro(paid, address: address), 5_000_000)
        XCTAssertFalse(TapPay.anyAmount(made.request))
        let message = try XCTUnwrap(TapPay.paymentMessage(requestID: made.request.request_id, intentHex: "ab"))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: message) as? [String: Any])
        XCTAssertEqual(object["type"] as? String, "tap_payment"); XCTAssertEqual(object["intent_hex"] as? String, "ab")
    }
    /// Build 68: the key passphrase seal opens only with the right key, and its header can't be changed.
    func testKeySealRoundTripHeaderAndTamper() async throws {
        let header = KeySeal.newHeader()
        XCTAssertEqual(header.memoryKiB, 65_536); XCTAssertEqual(header.passes, 3); XCTAssertEqual(header.salt.count, 32)
        let key = try await KeySeal.derive("correct horse battery", header: header)
        let plain = Data("{\"wallets\":[]}".utf8)
        let sealed = try KeySeal.seal(plain, key: key, header: header)
        XCTAssertTrue(KeySeal.isSealed(sealed)); XCTAssertFalse(KeySeal.isSealed(plain))
        XCTAssertEqual(try KeySeal.header(sealed), header)
        XCTAssertEqual(try KeySeal.open(sealed, key: key), plain)
        let wrong = try await KeySeal.derive("correct horse battery!", header: header)
        XCTAssertThrowsError(try KeySeal.open(sealed, key: wrong))
        var changed = sealed; changed[9] = 2   // passes in the header
        XCTAssertThrowsError(try KeySeal.open(changed, key: key), "the header is authenticated")
        var flipped = sealed; flipped[flipped.count - 1] ^= 1
        XCTAssertThrowsError(try KeySeal.open(flipped, key: key))
        let again = try await KeySeal.derive("correct horse battery", header: header)
        XCTAssertEqual(again.withUnsafeBytes { Data($0) }, key.withUnsafeBytes { Data($0) }, "same passphrase and salt give the same key")
        do { _ = try await KeySeal.derive("short", header: header); XCTFail("too short") } catch {}
        KeySeal.remember(key, header: header)
        XCTAssertNotNil(KeySeal.current(for: header)); XCTAssertNotNil(KeySeal.sealing())
        KeySeal.forget()
        XCTAssertNil(KeySeal.current(for: header)); XCTAssertNil(KeySeal.sealing()); XCTAssertFalse(KeySeal.recentlyConfirmed)
    }
    /// Build 68: new installs start Private; existing installs keep Fast (or Parano1d) and their own switches.
    func testPrivacyLevelDefaultsAndMigration() throws {
        let fresh = UserDefaults(suiteName: "privacy-new-\(UUID().uuidString)")!
        PrivacyLevel.migrate(fresh)
        XCTAssertEqual(fresh.string(forKey: PrivacyLevel.key), "private")
        XCTAssertEqual(fresh.object(forKey: PrivacyLevel.walletViaNodesKey) as? Bool, false)
        XCTAssertEqual(fresh.object(forKey: PrivacyLevel.serverLookupsKey) as? Bool, false)
        XCTAssertEqual(fresh.object(forKey: "externalMedia") as? Bool, false)
        let old = UserDefaults(suiteName: "privacy-old-\(UUID().uuidString)")!
        old.set("o1example", forKey: "localWalletExpectedAddress.v1"); old.set(false, forKey: "livePrices")
        PrivacyLevel.migrate(old)
        XCTAssertEqual(old.string(forKey: PrivacyLevel.key), "fast")
        XCTAssertEqual(old.object(forKey: PrivacyLevel.walletViaNodesKey) as? Bool, true)
        XCTAssertEqual(old.object(forKey: "livePrices") as? Bool, false, "their own switches are kept")
        old.set("private", forKey: PrivacyLevel.key); PrivacyLevel.migrate(old)
        XCTAssertEqual(old.string(forKey: PrivacyLevel.key), "private", "runs once")
        XCTAssertNotEqual(PrivacyLevel.privateLevel.preset, PrivacyLevel.fast.preset)
        XCTAssertFalse(PrivacyLevel.privateLevel.preset.walletViaNodes); XCTAssertFalse(PrivacyLevel.paranoid.preset.serverLookups)
        XCTAssertNotNil(PrivacyLevel.fast.vpnLine)
    }
    /// Build 68: mesh refresh request, framing and the helper's rate limit.
    func testMeshRefreshRequestFramingAndRateLimit() throws {
        let now = Date()
        let request = MeshRefresh.Request(v: 1, type: "mesh_request", request_id: String(repeating: "a", count: 32),
            owner: "o1hk70wqcqkxjx7stha3xaz8g0mz7akz2wzf49z2dwce3wxmy2jveqqnx9sy", have_height: 322_000,
            have_hash: String(repeating: "b", count: 64), origin_key: String(repeating: "c", count: 64), created_ms: UInt64(now.timeIntervalSince1970 * 1000))
        let bytes = try XCTUnwrap(MeshRefresh.encode(request))
        XCTAssertLessThanOrEqual(bytes.count, 512)
        XCTAssertEqual(try MeshRefresh.parse(bytes, now: now), request)
        XCTAssertThrowsError(try MeshRefresh.parse(bytes, now: now.addingTimeInterval(601)), "a request lasts 10 minutes")
        var bad = request; bad = MeshRefresh.Request(v: 1, type: "mesh_request", request_id: "x", owner: request.owner, have_height: 1, have_hash: request.have_hash, origin_key: "", created_ms: request.created_ms)
        XCTAssertThrowsError(try MeshRefresh.parse(MeshRefresh.encode(bad)!, now: now))
        let body = Data(repeating: 7, count: 100)
        let framed = MeshRefresh.frame(body)
        XCTAssertEqual(framed.count, 104)
        XCTAssertEqual(MeshRefresh.expectedLength(framed), 100)
        XCTAssertNil(MeshRefresh.expectedLength(Data([0, 0])))
        XCTAssertEqual(MeshRefresh.expectedLength(MeshRefresh.frame(Data(count: 5))), -1, "too small to be an update")
        var huge = UInt32(MeshRefresh.maxBytes + 1).bigEndian
        XCTAssertEqual(MeshRefresh.expectedLength(Data(bytes: &huge, count: 4)), -1, "over the limit")
        XCTAssertTrue(MeshRefresh.allowed([now, now], now: now))
        XCTAssertFalse(MeshRefresh.allowed([now, now, now], now: now))
        XCTAssertTrue(MeshRefresh.allowed([now.addingTimeInterval(-700), now.addingTimeInterval(-650), now.addingTimeInterval(-601)], now: now))
        XCTAssertTrue(MeshRefresh.offers("This phone's saved balance is from an earlier payment period, so this payment can't be signed offline yet."))
        XCTAssertFalse(MeshRefresh.offers(nil))
    }
    func testProtectedStoreKeepsDataInACompleteProtectionFile() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("protected-\(UUID().uuidString)", isDirectory: true)
        let file = folder.appendingPathComponent("store.json")
        let store = ProtectedStore(url: file)
        XCTAssertNil(store.data(forKey: "send.recent.v1"))
        store.set(Data("x".utf8), forKey: "a")
        XCTAssertEqual(ProtectedStore(url: file).data(forKey: "a"), Data("x".utf8))
        store.removeObject(forKey: "a")
        XCTAssertNil(ProtectedStore(url: file).data(forKey: "a"))
        DuplicateSend.record(to: "addr1", amount: "5", defaults: store)
        XCTAssertEqual(DuplicateSend.entries(store).first?.to, "addr1")
        // A file that can't be read leaves the store unloaded; nothing is overwritten.
        try Data("not json".utf8).write(to: file)
        let broken = ProtectedStore(url: file)
        broken.set(Data("y".utf8), forKey: "b")
        XCTAssertEqual(try Data(contentsOf: file), Data("not json".utf8))
    }
    func testColdReviewShowsAddressPartsAndTotal() {
        let parts = ColdWallet.addressParts("o1hk70wqcqkxjx7stha3xaz8g0mz7akz2wzf49z2dwce3wxmy2jveqqnx9sy")
        XCTAssertEqual(parts.head, "o1hk70w"); XCTAssertEqual(parts.tail, "nx9sy")
        XCTAssertEqual(parts.head + parts.middle + parts.tail, "o1hk70wqcqkxjx7stha3xaz8g0mz7akz2wzf49z2dwce3wxmy2jveqqnx9sy")
        XCTAssertEqual(ColdWallet.total("1500000", "1000"), "1501000")
        XCTAssertNil(ColdWallet.total(String(UInt64.max), "1"))
        var reader = ColdQR.Assembler()
        let frames = ColdQR.frames(Data(repeating: 9, count: 2000), session: "0a1b2c3d")
        _ = reader.add(frames[2]); _ = reader.add(frames[0])
        XCTAssertEqual(reader.received, [1, 3])
    }
    func testColdQRFramesRoundTripInAnyOrderAndRejectDamage() {
        let body = Data((0..<3000).map { UInt8($0 % 251) })
        let frames = ColdQR.frames(body, session: "0a1b2c3d")
        XCTAssertGreaterThan(frames.count, 5)
        var assembler = ColdQR.Assembler()
        var result: ColdQR.Step = .ignored
        for frame in frames.reversed() + [frames[0]] { result = assembler.add(frame); if case .done = result { break } }
        XCTAssertEqual(result, .done(body))
        XCTAssertEqual(ColdQR.Assembler().have, 0)
        var other = ColdQR.Assembler()
        XCTAssertEqual(other.add("hello"), .ignored)
        XCTAssertEqual(other.add("P1C1/zzzzzzzz/1/1/AAAA"), .failed("This QR code is damaged."))
        // One frame swapped for a frame of another message: the whole-message check fails.
        let wrong = ColdQR.frames(Data(repeating: 7, count: 3000), session: "0a1b2c3d")
        var mixed = ColdQR.Assembler(); var last: ColdQR.Step = .ignored
        for (index, frame) in frames.enumerated() { last = mixed.add(index == 2 ? wrong[2] : frame) }
        XCTAssertEqual(last, .failed("The scan didn't match. Scan again."))
        XCTAssertTrue(ColdQR.frames(body, session: "bad").isEmpty)
        // A new session replaces a half-read one.
        var restart = ColdQR.Assembler(); _ = restart.add(frames[0])
        let single = ColdQR.frames(Data("hi".utf8), session: "11111111")
        XCTAssertEqual(restart.add(single[0]), .done(Data("hi".utf8)))
    }
    func testColdRequestIsBoundToThisWalletAndTheAppsFeeCap() {
        let owner = "o1" + String(repeating: "q", count: 58), other = "o1" + String(repeating: "p", count: 58)
        guard AddressValidator.valid(owner), AddressValidator.valid(other) else { return }   // address format is checked elsewhere
        let message = ColdWallet.requestMessage(session: "0a1b2c3d", owner: owner, to: other, amountRaw: "1500000", feeRaw: "1000",
                                                unsignedHex: "00ff10", reviewID: String(repeating: "a", count: 64), chain: String(repeating: "b", count: 64), sendMax: false, validThrough: 9)
        XCTAssertNotNil(message)
        var tampered = message!; tampered["maximum_fee_micronoid"] = "999999999"
        let request = ColdWallet.reviewRequest(tampered, owner: owner)
        XCTAssertEqual(request?["maximum_fee_micronoid"] as? String, ColdWallet.feeCap)
        XCTAssertEqual(request?["unsigned_intent"] as? String, "00ff10")
        XCTAssertEqual(request?["owner"] as? String, owner)
        XCTAssertNil(ColdWallet.reviewRequest(message!, owner: other), "a request for another wallet is refused")
        var bad = message!; bad["amount"] = "1.5"
        XCTAssertNil(ColdWallet.reviewRequest(bad, owner: owner))
    }
    func testLowMemoryHoldOnlyOnSmallDevicesDuringFirstCheck() {
        let small: UInt64 = 3_000_000_000, large: UInt64 = 8_000_000_000
        XCTAssertTrue(LowMemoryFirstSync.holds(running: true, verifiedHeight: nil, memory: small))
        XCTAssertFalse(LowMemoryFirstSync.holds(running: true, verifiedHeight: 5, memory: small))
        XCTAssertFalse(LowMemoryFirstSync.holds(running: false, verifiedHeight: nil, memory: small))
        XCTAssertFalse(LowMemoryFirstSync.holds(running: true, verifiedHeight: nil, memory: large))
    }
    @MainActor func testNearbyBridgeHandsEachPacketOverOnce() {
        let packets: [(id: String, expires: UInt64)] = [("a", 2_000), ("b", 2_000), ("old", 500), ("c", 2_000), ("d", 2_000), ("e", 2_000), ("f", 2_000)]
        XCTAssertEqual(NearbyBridge.pending(packets, done: ["a"], attempts: ["b": 3], nowMS: 1_000), ["c", "d", "e", "f"])
        XCTAssertEqual(NearbyBridge.pending(packets, done: ["a", "c", "d", "e", "f"], attempts: ["b": 2], nowMS: 1_000), ["b"])
        XCTAssertTrue(NearbyBridge.pending([], done: [], attempts: [:], nowMS: 0).isEmpty)
    }
    func testParano1dModeKeepsWalletDataOffServers() {
        let key = NodeEndpoints.paranoidKey
        let before = UserDefaults.standard.object(forKey: key)
        defer { if let before { UserDefaults.standard.set(before, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) } }
        let revealing = ["https://tradedata.parano1d.org/history/aa/1.json", "https://tradedata.parano1d.org/m/abc.png",
                         "https://parano1d-scan.com/api/address/o1x", "https://parano1dworld.com/api/explorer/address?id=o1x",
                         "https://parano1dworld.com/api/explorer/tx?id=ab"].map { URL(string: $0)! }
        let harmless = ["https://parano1dworld.com/api/explorer/price", "https://parano1dworld.com/api/explorer/status",
                        "https://parano1dworld.com/push/v1/ping", "https://parano1dworld.com/#Explorer/tx/ab"].map { URL(string: $0)! }
        UserDefaults.standard.set(true, forKey: key)
        for url in revealing { XCTAssertTrue(ParanoidNetwork.blocked(url), url.absoluteString) }
        for url in harmless { XCTAssertFalse(ParanoidNetwork.blocked(url), url.absoluteString) }
        XCTAssertNil(GatewayConfiguration.saved)
        UserDefaults.standard.set(false, forKey: key)
        for url in revealing { XCTAssertFalse(ParanoidNetwork.blocked(url), url.absoluteString) }
    }
    @MainActor func testUnreadBubbleCapsAt99() {
        XCTAssertEqual(ChatUnread.label(3), "3")
        XCTAssertEqual(ChatUnread.label(99), "99")
        XCTAssertEqual(ChatUnread.label(150), "99+")
    }
    @MainActor func testAutoLockIsAtLeastOneMinute() {
        let prior=UserDefaults.standard.object(forKey:"autoLockSeconds")
        defer { if let prior {UserDefaults.standard.set(prior,forKey:"autoLockSeconds")} else {UserDefaults.standard.removeObject(forKey:"autoLockSeconds")} }
        UserDefaults.standard.set(30,forKey:"autoLockSeconds")
        XCTAssertEqual(WalletState().autoLockSeconds,60)
        UserDefaults.standard.set(300,forKey:"autoLockSeconds")
        XCTAssertEqual(WalletState().autoLockSeconds,300)
    }

    func testBiometricOfferIsOneTime() {
        BiometricOffer.pending=true
        XCTAssertTrue(BiometricOffer.pending)
        BiometricOffer.pending=false
        XCTAssertFalse(BiometricOffer.pending)
        XCTAssertNil(UserDefaults.standard.object(forKey:"biometricOfferPending.v1"))
    }
    @MainActor func testBriefBackgroundIntervalDoesNotLockButDeadlineDoes() {
        let prior=UserDefaults.standard.object(forKey:"autoLockSeconds")
        defer { if let prior {UserDefaults.standard.set(prior,forKey:"autoLockSeconds")} else {UserDefaults.standard.removeObject(forKey:"autoLockSeconds")} }
        let wallet=WalletState()
        wallet.autoLockSeconds=60
        wallet.locked=false
        let start=ContinuousClock().now
        wallet.touch(now:start)
        wallet.tick(now:start.advanced(by:.seconds(5)))
        XCTAssertFalse(wallet.locked)
        wallet.tick(now:start.advanced(by:.seconds(59)))
        XCTAssertFalse(wallet.locked)
        wallet.tick(now:start.advanced(by:.seconds(60)))
        XCTAssertTrue(wallet.locked)
    }
    @MainActor func testActivityRenewsDeadline() {
        let prior=UserDefaults.standard.object(forKey:"autoLockSeconds")
        defer { if let prior {UserDefaults.standard.set(prior,forKey:"autoLockSeconds")} else {UserDefaults.standard.removeObject(forKey:"autoLockSeconds")} }
        let wallet=WalletState();wallet.autoLockSeconds=30;wallet.locked=false
        let start=ContinuousClock().now
        wallet.touch(now:start)
        wallet.touch(now:start.advanced(by:.seconds(25)))
        wallet.tick(now:start.advanced(by:.seconds(35)))
        XCTAssertFalse(wallet.locked)
        wallet.tick(now:start.advanced(by:.seconds(55)))
        XCTAssertTrue(wallet.locked)
    }
    func testPriceTimestampAllowsFractionalSeconds() {
        XCTAssertNotNil(PriceFeed.quoteDate("2026-11-15T00:00:00.123Z"))
        XCTAssertNotNil(PriceFeed.quoteDate("2026-11-15T00:00:00Z"))
        XCTAssertNil(PriceFeed.quoteDate("not a timestamp"))
    }
    func testYouCannotReportOrBlockYourself() {
        XCTAssertTrue(CommunitySelf.isOwn("abc123", own: "ABC123"))
        XCTAssertFalse(CommunitySelf.isOwn("abc123", own: "def456"))
        XCTAssertFalse(CommunitySelf.isOwn("abc123", own: nil))
        XCTAssertFalse(CommunitySelf.isOwn("abc123", own: ""))
    }
    func testFakeNOIDTokensAreMarkedAndHiddenCharactersShown() {
        for fake in ["NOID", "N0ID", "n o i d", "ＮＯＩＤ", "NОID", "Noid Coin", "wNOID", "Parano1d", "PARANOID", "N\u{200B}OID"] {
            XCTAssertTrue(TokenSafety.imitatesNOID(fake), fake)
            XCTAssertTrue(TokenSafety.displayName(fake).hasSuffix("· Not NOID"), fake)
        }
        for real in ["Noidcat", "Moon Dog", "NOID Gang Pass", "Void"] { XCTAssertFalse(TokenSafety.imitatesNOID(real), real) }
        XCTAssertEqual(TokenSafety.displayName("Moon\u{202E}Dog"), "MoonDog · hidden characters removed")
        XCTAssertEqual(TokenSafety.displayName("Moon Dog"), "Moon Dog")
        // An emoji family or profession keeps its joiners and isn't marked; a joiner hidden inside letters still is.
        XCTAssertEqual(TokenSafety.displayName("Fam \u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}"), "Fam \u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}")
        XCTAssertEqual(TokenSafety.displayName("Moon\u{200D}Dog"), "MoonDog · hidden characters removed")
        XCTAssertTrue(TokenSafety.displayName("N\u{200D}OID").hasSuffix("· hidden characters removed · Not NOID"))
    }
    func testDuplicateSendAsksOnlyWithinTenMinutes() {
        let defaults = UserDefaults(suiteName: "dup-\(UUID().uuidString)")!
        let now = Date()
        DuplicateSend.record(to: "addr1", amount: "1500000", at: now.addingTimeInterval(-120), defaults: defaults)
        let list = DuplicateSend.entries(defaults)
        XCTAssertEqual(DuplicateSend.match(to: "addr1", amount: "1500000", now: now, in: list)?.minutes, 2)
        XCTAssertNil(DuplicateSend.match(to: "addr1", amount: "1500001", now: now, in: list))
        XCTAssertNil(DuplicateSend.match(to: "addr2", amount: "1500000", now: now, in: list))
        XCTAssertNil(DuplicateSend.match(to: "addr1", amount: nil, now: now, in: list))
        XCTAssertNil(DuplicateSend.match(to: "addr1", amount: "1500000", now: now.addingTimeInterval(601), in: list))
        // Expired entries are dropped from storage when read.
        XCTAssertTrue(DuplicateSend.entries(defaults, now: now.addingTimeInterval(700)).isEmpty)
        XCTAssertNil(defaults.data(forKey: DuplicateSend.storageKey))
    }
}
