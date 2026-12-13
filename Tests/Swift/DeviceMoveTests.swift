import XCTest
import CryptoKit
import LocalAuthentication
@testable import Paranoid

/// Move to another device (P1WMV1, 12 Dec 2026). These vectors come from the shared reference implementation
/// (the shared P1WMV1 specification); Android, Desktop and the website must pass the same ones.
final class DeviceMoveTests: XCTestCase {
    private func hex(_ s: String) -> Data { Data(hex: s)! }
    private let receiverPrivate = "7a57bdc648a4da16e90d247c7332080e9be536cd14888865ff25c36306b0a06f"
    private let senderPrivate = "c82b7d808f143f584537df308bfcc02cab67dbe8c206e10b102d1716b074c29f"
    private let sid = "3ab90d25ca561783d38fed1ff9ef0780"
    private let receiverPublic = "04d000a72dc145ae8cae3e21f920ca3eb6c3d3f6929a98cfe0eaf8d58dc79c0ffeffd0277dad4627f69895f0a97009a1016c31e7047121a7883a054cdadb31a6c0"
    private let senderPublic = "04056cddc1a829035124adc15f18f73492230d1da9954e6761d52a6e76b82ff2e89bd48014dbf8bbb539b6e871a5ace7bdd535e9e5cc91fa854cb3b312272cebdd"
    private let offer = "P1WMV1:O:OrkNJcpWF4PTj-0f-e8HgA:BNAApy3BRa6Mrj4h-SDKPrbD0_aSmpjP4Or41Y3HnA_-_9Anfa1GJ_aYlfCpcAmhAWwx5wRxIaeIOgVM2tsxpsA:qt:ios:192.168.1.20:50123"
    private let hello = "P1WMV1:H:OrkNJcpWF4PTj-0f-e8HgA:BAVs3cGoKQNRJK3BXxj3NJIjDR2plU5nYdUqbna4L_Lom9SAFNv4u7U5tuhxpaznvdU16eXMkfqFTLOzEics690"

    func testKeysAndCodeMatchTheReference() throws {
        let r = try P256.KeyAgreement.PrivateKey(rawRepresentation: hex(receiverPrivate))
        let s = try P256.KeyAgreement.PrivateKey(rawRepresentation: hex(senderPrivate))
        XCTAssertEqual(r.publicKey.x963Representation, hex(receiverPublic))
        XCTAssertEqual(s.publicKey.x963Representation, hex(senderPublic))
        let shared = try DeviceMove.shared(s, theirs: hex(receiverPublic))
        XCTAssertEqual(shared, hex("f9852ea07e18ae6877bb877c03b6ef4950e6624360ade525f464eedbd0b0799a"))
        XCTAssertEqual(try DeviceMove.shared(r, theirs: hex(senderPublic)), shared)
        let keys = DeviceMove.keys(shared: shared, sid: hex(sid), receiverKey: hex(receiverPublic), senderKey: hex(senderPublic))
        XCTAssertEqual(keys.senderToReceiver.withUnsafeBytes { Data($0) }, hex("d146008d209490bb3ad28258d829e1c0219d01b49510d47da1b44f125f8eb742"))
        XCTAssertEqual(keys.receiverToSender.withUnsafeBytes { Data($0) }, hex("5eae32099945a4c061f881c53e0cb2769202e5ee0f4ab9a54feb0534864eb1cb"))
        XCTAssertEqual(keys.code, "062699")
        XCTAssertEqual(keys.senderCode, "831829")
        XCTAssertTrue(DeviceMove.typed("062 699", matches: keys.code)); XCTAssertFalse(DeviceMove.typed("831829", matches: keys.code))
        XCTAssertFalse(DeviceMove.typed("12345", matches: "123456")); XCTAssertFalse(DeviceMove.typed("1234567", matches: "123456"))
        XCTAssertEqual(DeviceMove.spaced(keys.code), "062 699")
    }
    func testOfferAndHelloText() throws {
        let parsed = try XCTUnwrap(DeviceMove.parseOffer(offer))
        XCTAssertEqual(parsed.sid, hex(sid)); XCTAssertEqual(parsed.publicKey, hex(receiverPublic))
        XCTAssertTrue(parsed.canScan); XCTAssertEqual(parsed.platform, .ios); XCTAssertEqual(parsed.endpoints, ["192.168.1.20:50123"])
        XCTAssertEqual(DeviceMove.offerText(parsed), offer)
        XCTAssertEqual(DeviceMove.helloText(sid: hex(sid), publicKey: hex(senderPublic)), hello)
        XCTAssertEqual(DeviceMove.parseHello(hello, sid: hex(sid)), hex(senderPublic))
        XCTAssertNil(DeviceMove.parseHello(hello, sid: Data(count: 16)), "a hello for another session is refused")
    }
    /// `P1WMV1:S`: a desktop shows the QR and this phone scans it (vectors from plans/p1wmv1-vectors.json).
    func testSenderOfferFromADesktop() throws {
        let senderOffer = "P1WMV1:S:OrkNJcpWF4PTj-0f-e8HgA:BAVs3cGoKQNRJK3BXxj3NJIjDR2plU5nYdUqbna4L_Lom9SAFNv4u7U5tuhxpaznvdU16eXMkfqFTLOzEics690:t:desktop:192.168.1.30:50200"
        let parsed = try XCTUnwrap(DeviceMove.parseSenderOffer(senderOffer))
        XCTAssertEqual(parsed.sid, hex(sid)); XCTAssertEqual(parsed.publicKey, hex(senderPublic)); XCTAssertEqual(parsed.endpoints, ["192.168.1.30:50200"])
        XCTAssertEqual(DeviceMove.helloText(sid: parsed.sid, publicKey: hex(receiverPublic)),
                       "P1WMV1:H:OrkNJcpWF4PTj-0f-e8HgA:BNAApy3BRa6Mrj4h-SDKPrbD0_aSmpjP4Or41Y3HnA_-_9Anfa1GJ_aYlfCpcAmhAWwx5wRxIaeIOgVM2tsxpsA")
        // Same keys and both codes as the ordinary direction.
        let r = try P256.KeyAgreement.PrivateKey(rawRepresentation: hex(receiverPrivate))
        let keys = DeviceMove.keys(shared: try DeviceMove.shared(r, theirs: parsed.publicKey), sid: parsed.sid, receiverKey: r.publicKey.x963Representation, senderKey: parsed.publicKey)
        XCTAssertEqual(keys.code, "062699"); XCTAssertEqual(keys.senderCode, "831829")
        let refused = [
            senderOffer.replacingOccurrences(of: ":t:desktop:", with: ":q:desktop:"),
            senderOffer.replacingOccurrences(of: ":t:desktop:", with: ":qt:desktop:"),
            senderOffer.replacingOccurrences(of: "192.168.1.30:50200", with: ""),
            senderOffer.replacingOccurrences(of: ":desktop:", with: ":ios:"),
            senderOffer.replacingOccurrences(of: "192.168.1.30", with: "8.8.8.8"),
            senderOffer.replacingOccurrences(of: "P1WMV1:S", with: "P1WMV1:O"),
            senderOffer + "," + Array(repeating: "10.0.0.1:2000", count: 4).joined(separator: ","),
        ]
        for bad in refused { XCTAssertNil(DeviceMove.parseSenderOffer(bad), bad) }
        XCTAssertNil(DeviceMove.parseOffer(senderOffer), "an S offer is never read as a receiver's offer")
    }
    func testOffersThatPointAnywhereElseAreRefused() {
        let base = offer.replacingOccurrences(of: "192.168.1.20:50123", with: "")  // "...:qt:ios:" with no address
        for bad in [
            offer.replacingOccurrences(of: "192.168.1.20", with: "8.8.8.8"),          // the internet
            offer.replacingOccurrences(of: "192.168.1.20", with: "127.0.0.1"),         // this device
            offer.replacingOccurrences(of: "192.168.1.20", with: "192.168.01.20"),
            offer.replacingOccurrences(of: ":50123", with: ":80"),                     // privileged port
            offer.replacingOccurrences(of: ":50123", with: ":050123"),
            offer.replacingOccurrences(of: ":ios:", with: ":windows:"),
            offer.replacingOccurrences(of: ":qt:", with: ":tq:"),
            offer.replacingOccurrences(of: ":qt:", with: ":qtx:"),
            base,                                                                     // says "t" with no address
            base.replacingOccurrences(of: ":qt:", with: ":q:") + "192.168.1.20:50123", // address without "t"
            offer.replacingOccurrences(of: "P1WMV1:O", with: "P1WMV1:H"),
            offer + "," + Array(repeating: "10.0.0.1:2000", count: 4).joined(separator: ","),
            offer + String(repeating: "A", count: 300),
            "P1WMV1:O:\(DeviceMove.b64u(Data(count: 16))):\(DeviceMove.b64u(Data([4] + [UInt8](repeating: 1, count: 64)))):q:ios:", // not a curve point
        ] { XCTAssertNil(DeviceMove.parseOffer(bad), bad) }
        XCTAssertNotNil(DeviceMove.parseOffer(base.replacingOccurrences(of: ":qt:", with: ":q:")), "camera-only offers are fine")
        for ok in ["10.0.0.5", "172.16.4.1", "172.31.255.255", "192.168.0.1", "169.254.3.3", "100.64.0.9"] { XCTAssertTrue(DeviceMove.privateIPv4(ok), ok) }
        for no in ["172.32.0.1", "11.0.0.1", "100.128.0.1", "1.1.1.1", "192.169.0.1", "0.0.0.0", "255.255.255.255", "10.0.0", "10.0.0.256"] { XCTAssertFalse(DeviceMove.privateIPv4(no), no) }
    }
    func testRecordsMatchTheReferenceAndRefuseTampering() throws {
        let k1 = SymmetricKey(data: hex("d146008d209490bb3ad28258d829e1c0219d01b49510d47da1b44f125f8eb742")), k2 = SymmetricKey(data: hex("5eae32099945a4c061f881c53e0cb2769202e5ee0f4ab9a54feb0534864eb1cb"))
        let payload = Data((0..<300).flatMap { _ in (0...255).map { UInt8($0) } })
        let stream = try DeviceMove.seal(payload, key: k1)
        XCTAssertEqual(stream.count, 76842)
        XCTAssertEqual(Data(SHA256.hash(data: stream)), hex("00b6b93d3ddb3ce139f8672a832995e18405f2e03d3edf557aa1d73b3102781b"))
        XCTAssertEqual(try DeviceMove.open(stream, key: k1), payload)
        XCTAssertEqual(try DeviceMove.record(Data("ready".utf8), key: k2, counter: 0, final: true), hex("000000150145efc058c9697a3aa42e5440b733a59a584791d089"))
        // Arriving in small pieces works the same.
        var opener = DeviceMove.Opener(key: k1); var result: Data?
        for start in stride(from: 0, to: stream.count, by: 997) { result = try opener.add(stream.subdata(in: start..<min(stream.count, start + 997))) ?? result }
        XCTAssertEqual(result, payload)
        // Wrong key, a flipped byte, a cut-off stream, a dropped record and extra bytes after the end are all refused.
        XCTAssertThrowsError(try DeviceMove.open(stream, key: k2))
        var flipped = stream; flipped[100] ^= 1; XCTAssertThrowsError(try DeviceMove.open(flipped, key: k1))
        XCTAssertThrowsError(try DeviceMove.open(stream.prefix(stream.count - 1), key: k1))
        let firstLength = 5 + (Int(stream[0]) << 24 | Int(stream[1]) << 16 | Int(stream[2]) << 8 | Int(stream[3]))
        XCTAssertThrowsError(try DeviceMove.open(stream.prefix(firstLength), key: k1), "missing final record")
        XCTAssertThrowsError(try DeviceMove.open(stream.suffix(stream.count - firstLength), key: k1), "first record dropped")
        XCTAssertThrowsError(try DeviceMove.open(stream + Data([0]), key: k1))
        var unfinal = stream; unfinal[firstLength + 4] = 0; XCTAssertThrowsError(try DeviceMove.open(unfinal, key: k1), "final flag is authenticated")
        XCTAssertThrowsError(try DeviceMove.open(stream, key: k1, start: 1), "counter is authenticated")
        // An empty payload is one empty final record.
        XCTAssertEqual(try DeviceMove.open(try DeviceMove.seal(Data(), key: k1), key: k1), Data())
    }
    func testDeflateMatchesTheReference() throws {
        let bundle = Data(#"{"v":1,"kind":"p1w-bundle","note":"vector"}"#.utf8)
        XCTAssertEqual(try DeviceMove.decompress(hex("ab562a53b232d451cacecc4b51b2522a302cd74d2acd4bc94955d251cacb2f49058a95a52697e41729d50200")), bundle)
        XCTAssertEqual(try DeviceMove.decompress(try DeviceMove.compress(bundle)), bundle)
        let big = Data(repeating: 0x41, count: 2_000_000)
        XCTAssertThrowsError(try DeviceMove.decompress(try DeviceMove.compress(big), limit: 1_000_000), "a bundle that unpacks too large is refused")
    }
    func testQRFramesMatchTheReference() throws {
        let k1 = SymmetricKey(data: hex("d146008d209490bb3ad28258d829e1c0219d01b49510d47da1b44f125f8eb742"))
        let frames = DeviceMove.frames(try DeviceMove.seal(Data("small payload".utf8), key: k1), sid: hex(sid))
        XCTAssertEqual(frames, ["P1M1/3ab90d25/1/1/m9e1sXnGdadlhppxhnrBQxbonBqVwX45HbjZqursZvEAAAAdAVC2Kh8qTiI0foMovQuutVKsaDp1FwCa/B1U9qrV"])
        var assembler = DeviceMove.Assembler(sid: hex(sid))
        guard case .done(let stream) = assembler.add(frames[0]) else { return XCTFail() }
        XCTAssertEqual(try DeviceMove.open(stream, key: k1), Data("small payload".utf8))
        var other = DeviceMove.Assembler(sid: Data(count: 16))
        XCTAssertNotEqual(other.add(frames[0]), .progress, "a frame from another move is refused")
        let many = DeviceMove.frames(Data(repeating: 7, count: 5_000), sid: hex(sid))
        var collect = DeviceMove.Assembler(sid: hex(sid)); var last: DeviceMove.Step = .ignored
        for frame in many.reversed() { last = collect.add(frame) }
        XCTAssertEqual(last, .done(Data(repeating: 7, count: 5_000)), "frames can arrive in any order")
        XCTAssertEqual(DeviceMove.Assembler(sid: hex(sid)).have, 0)
        var bad = DeviceMove.Assembler(sid: hex(sid)); let tampered = many[0].dropLast(4) + "AAAA"
        for frame in [String(tampered)] + many.dropFirst() { last = bad.add(frame) }
        XCTAssertNotEqual(last, .done(Data(repeating: 7, count: 5_000)))
        XCTAssertTrue(DeviceMove.frames(Data(count: DeviceMove.qrLimit + 1), sid: hex(sid)).isEmpty)
    }
    func testEncryptedFileMatchesTheReference() async throws {
        let file = hex("503157420100002000015182c2445dcce0e745669e44a7d66dcc90ec596096d3a4c2840c884b005efa3156b3e5727903443455473ec78e8ce7940000003c017b8d11858419264db9965eac8277ad8344ec59ae5fc0d6ec31e3b1337b453fc5f0d6c4aefce06f2c1ecd3eba5de8d17b6932e5b9523a95f1ff589866")
        let bundle = Data(#"{"v":1,"kind":"p1w-bundle","note":"vector"}"#.utf8)
        let opened = try await DeviceMove.openFile(file, passphrase: "correct horse battery")
        XCTAssertEqual(opened, bundle)
        do { _ = try await DeviceMove.openFile(file, passphrase: "correct horse batterz"); XCTFail("wrong passphrase") } catch {}
        var changed = file; changed[6] ^= 1  // memory setting: the header is bound into the key
        do { _ = try await DeviceMove.openFile(changed, passphrase: "correct horse battery"); XCTFail("changed header") } catch {}
        do { _ = try await DeviceMove.sealFile(bundle: bundle, passphrase: "too short"); XCTFail("short passphrase") } catch {}
    }

    // MARK: What moves

    func testWalletsMoveWithTheirKeysAndNothingIsReplaced() async throws {
        try XCTSkipUnless(NativeCore.available, "Native core required")
        let context = LAContext()
        let source = WalletVault(storage: MemoryWalletStorage(), identity: MemoryWalletIdentity())
        let first = try await source.create(context: context)
        let key = try await source.revealKey(context: context)
        _ = try await source.verify(keyHex: key, context: context)
        _ = try await source.createAdditional(context: context)
        let exported = try await source.movePackage(context: context)
        let package = try XCTUnwrap(exported)
        XCTAssertEqual((package["wallets"] as? [[String: Any]])?.count, 2)
        // As it travels: through JSON.
        let travelled = try XCTUnwrap(try JSONSerialization.jsonObject(with: JSONSerialization.data(withJSONObject: package)) as? [String: Any])
        let store = MemoryWalletStorage(), identity = MemoryWalletIdentity()
        let destination = WalletVault(storage: store, identity: identity)
        let moved = try await destination.importMoved(travelled, context: context)
        XCTAssertEqual(moved.profiles.map(\.address), package["order"] as? [String])
        XCTAssertEqual(identity.expectedAddress, first.address)
        _ = try await destination.selectWallet(first.address, context: context)
        let movedKey = try await destination.revealKey(context: context)
        XCTAssertEqual(movedKey, key)
        // Moving again into the same device adds nothing and replaces nothing.
        let again = try await destination.importMoved(travelled, context: context)
        XCTAssertEqual(again.profiles.count, 2); XCTAssertEqual(store.inserts, 1)
        // A key that doesn't match its address is refused, and nothing is saved.
        var wallets = try XCTUnwrap(travelled["wallets"] as? [[String: Any]])
        wallets[0]["master_hex"] = wallets[1]["master_hex"]
        var bad = travelled; bad["wallets"] = wallets
        let emptyStore = MemoryWalletStorage()
        do { _ = try await WalletVault(storage: emptyStore, identity: MemoryWalletIdentity()).importMoved(bad, context: context); XCTFail("mismatched key") } catch {}
        XCTAssertNil(emptyStore.data)
        // A device that still remembers a different wallet refuses a move.
        let remembering = MemoryWalletIdentity(); remembering.expectedAddress = "o1mkkwhlqj7hgaljlacl7lgrs7g7vshrectev6cxw3ccuja0up9flsu9hd7m"
        do { _ = try await WalletVault(storage: MemoryWalletStorage(), identity: remembering).importMoved(travelled, context: context); XCTFail("other identity") } catch {}
    }
    func testAColdSignerNeverMovesItsKey() async throws {
        try XCTSkipUnless(NativeCore.available, "Native core required")
        let context = LAContext(), vault = WalletVault(storage: MemoryWalletStorage(), identity: MemoryWalletIdentity())
        _ = try await vault.create(context: context)
        let before = UserDefaults.standard.string(forKey: ColdWallet.roleKey)
        UserDefaults.standard.set("signer", forKey: ColdWallet.roleKey)
        defer { UserDefaults.standard.set(before, forKey: ColdWallet.roleKey) }
        do { _ = try await vault.movePackage(context: context); XCTFail("cold signer") } catch {}
    }
    func testChatsMoveAsTheirSignedEnvelopes() async throws {
        let from = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let to = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: from); try? FileManager.default.removeItem(at: to) }
        let identity = String(repeating: "ab", count: 32), friend = String(repeating: "cd", count: 32)
        let source = MessageArchive(directory: from, contacts: [friend])
        for n in 0..<5 {
            try await source.append(.init(id: "m\(n)", contactID: friend, received: n % 2 == 0, date: Date(timeIntervalSince1970: 1_800_000_000 + Double(n)),
                                          envelope: Data("sealed-\(n)".utf8)), identity: identity)
        }
        let chats = try await source.exportPortable()
        XCTAssertEqual(chats.count, 1)
        let travelled = try XCTUnwrap(try JSONSerialization.jsonObject(with: JSONSerialization.data(withJSONObject: chats)) as? [[String: Any]])
        let destination = MessageArchive(directory: to, contacts: [friend])
        try await destination.importPortable(travelled)
        let a = try await source.packets(identity: identity), b = try await destination.packets(identity: identity)
        XCTAssertEqual(a.map(\.id), b.map(\.id)); XCTAssertEqual(a.map(\.envelope), b.map(\.envelope)); XCTAssertEqual(a.map(\.received), b.map(\.received))
        // Importing twice keeps one copy of each message.
        try await destination.importPortable(travelled)
        let twice = try await destination.packets(identity: identity)
        XCTAssertEqual(twice.count, 5)
        // A damaged message is refused.
        var damaged = travelled; var rows = try XCTUnwrap(damaged[0]["packets"] as? [[String: Any]]); rows[0]["envelope"] = "%%%"; damaged[0]["packets"] = rows
        do { try await MessageArchive(directory: to, contacts: []).importPortable(damaged); XCTFail("damaged") } catch {}
    }
    func testBundleOutlineAndFileNames() throws {
        XCTAssertThrowsError(try DeviceMoveBundle.parse(Data(#"{"v":2,"kind":"p1w-bundle"}"#.utf8)))
        XCTAssertThrowsError(try DeviceMoveBundle.parse(Data(#"{"v":1,"kind":"other"}"#.utf8)))
        XCTAssertNoThrow(try DeviceMoveBundle.parse(Data(#"{"v":1,"kind":"p1w-bundle"}"#.utf8)))
        for ok in ["contacts.json", "a1b2.receipt", "sent.json", "x_y-z.txt"] { XCTAssertTrue(DeviceMoveBundle.safeName(ok), ok) }
        for no in ["", ".hidden", "../x", "a/b", "a..b", "name with space", "ü.json", String(repeating: "a", count: 201)] { XCTAssertFalse(DeviceMoveBundle.safeName(no), no) }
        // Nothing device-bound is ever on the list of settings that move.
        for never in ["cold.role.v1", "push.deviceToken.v1", "com.parano1d.walletlink.v1", "mining.rigs.v1", "wallet.keyPassphrase.v1", "localWalletExpectedAddress.v1",
                      "biometricUnlock", "offlineMode", "watchAddress"] { XCTAssertFalse(DeviceMoveBundle.settingKeys.contains(never), never) }
        XCTAssertFalse(DeviceMoveBundle.nativeFolders.contains("Payments"), "payment journals never move")
        XCTAssertFalse(DeviceMoveBundle.nativeFolders.contains("VerifiedNode"))
    }
}
