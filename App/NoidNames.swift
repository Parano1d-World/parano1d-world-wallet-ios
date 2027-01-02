import SwiftUI
import CryptoKit

/// Parano1d Names (@name): a username held as an NFT. This edition only shows names and sends to them; it never sells them.
/// The website's resolver is only a pointer. A name is used only after this phone's own node confirms that the holder
/// really holds that collection, serial and metadata hash at the verified block.
enum NameRules {
    /// `@Neo`, `neo` → `neo`. a–z, 0–9 and `_`, 3–20 characters, no `_` at either end or twice in a row.
    static func normalize(_ input: String) -> String? {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if text.hasPrefix("@") { text.removeFirst() }
        guard (3...20).contains(text.count), !text.hasPrefix("_"), !text.hasSuffix("_"), !text.contains("__"),
              text.allSatisfy({ ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "_" }) else { return nil }
        return text
    }
    /// Text the person typed as a name rather than an address: it starts with @, or it is a plain valid name.
    static func typedName(_ input: String) -> String? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !AddressValidator.valid(text), text.hasPrefix("@") || !text.lowercased().hasPrefix("o1") else { return nil }
        // Build 120: a subname, `pay.alex` or `@pay.alex`.
        if let sub = SubnameRules.split(text) { return sub.label + "." + sub.parent }
        return normalize(text)
    }
    /// The same look-alike folding as the website (rn/m, vv/w, cl/d, 0/o, 1/i/l, 5/s, 8/b, `_`).
    static func fold(_ name: String) -> String {
        var text = name.lowercased()
        for (from, to) in [("rn", "m"), ("vv", "w"), ("cl", "d")] { text = text.replacingOccurrences(of: from, with: to) }
        return String(text.compactMap { ch -> Character? in
            switch ch {
            case "0": return "o"
            case "1", "i": return "l"
            case "5": return "s"
            case "8": return "b"
            case "_": return nil
            default: return ch
            }
        })
    }
    static func tier(_ name: String) -> String {
        switch name.count {
        case 3: return "Legendary"
        case 4: return "Epic"
        case 5...6: return "Rare"
        default: return "Common"
        }
    }
}

/// What the resolver says about a name. Never used on its own: see `NameCheck.verify`.
struct NameRecord: Equatable, Sendable {
    let name: String
    let serial: String
    let holder: String
    let sinceHeight: UInt64
    let metadataHash: String
    let collectionID: String
    let imageHash: String?
    static func hex64(_ s: String) -> Bool { s.count == 64 && s.allSatisfy { $0.isHexDigit } }
    init?(_ body: [String: Any], asked: String) {
        guard let name = body["name"] as? String, name == asked,
              let holder = body["holder"] as? String, AddressValidator.valid(holder),
              let hash = (body["metadata_hash"] as? String)?.lowercased(), Self.hex64(hash),
              let collection = (body["collection_id"] as? String)?.lowercased(), Self.hex64(collection) else { return nil }
        let serial: String
        if let s = body["serial"] as? String, !s.isEmpty, s.allSatisfy(\.isNumber) { serial = s }
        else if let n = body["serial"] as? NSNumber { serial = n.stringValue } else { return nil }
        self.name = name; self.holder = holder; self.metadataHash = hash; self.collectionID = collection; self.serial = serial
        sinceHeight = (body["since_height"] as? NSNumber)?.uint64Value ?? 0
        let image = ((body["image"] as? String) ?? ((body["image"] as? [String: Any])?["hash"] as? String))?.lowercased()
        imageHash = image.flatMap { Self.hex64($0) ? $0 : nil }
    }
}

actor NameResolver {
    static let shared = NameResolver()
    private let session = URLSession(configuration: .ephemeral, delegate: RejectRedirects(), delegateQueue: nil)
    private var images: [String: Data] = [:]
    enum Failure: Error { case notFound, unavailable, blocked }
    /// What a 404 means. The site's second node has no names service and answers "Unknown endpoint" in JSON when the
    /// first is slow (website finding, 27 Dec). That is "ask again", never "no one holds this name".
    static func missing(contentType: String?, body: Data) -> Failure {
        guard (contentType ?? "").lowercased().contains("application/json"),
              let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let error = json["error"] as? String, !error.isEmpty,
              !error.lowercased().contains("unknown endpoint") else { return .unavailable }
        return .notFound
    }
    /// Looks up one name the person typed. Sends only the name, never this wallet's address.
    func lookup(_ name: String) async throws -> NameRecord {
        guard let url = URL(string: "https://parano1dworld.com/api/names/" + name) else { throw Failure.unavailable }
        guard !NodeEndpoints.paranoid, !ParanoidNetwork.blocked(url) else { throw Failure.blocked }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10; request.cachePolicy = .reloadIgnoringLocalCacheData
        guard let (data, response) = try? await session.data(for: request), let http = response as? HTTPURLResponse else { throw Failure.unavailable }
        // A 404 means "not registered" only when the resolver itself answered in JSON. An HTML 404
        // (site outage, 19 Dec) is treated as offline, never as "no one holds this name".
        if http.statusCode == 404 {
            throw Self.missing(contentType: http.value(forHTTPHeaderField: "Content-Type"), body: data)
        }
        guard http.statusCode == 200, data.count < 64 * 1024,
              let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Failure.unavailable }
        guard body["holder"] as? String != nil else { throw Failure.notFound }
        guard let record = NameRecord(body, asked: name) else { throw Failure.unavailable }
        return record
    }
    /// The name's picture, only if its bytes match the hash the chain's metadata points to.
    func image(_ hash: String) async -> Data? {
        guard NameRecord.hex64(hash) else { return nil }
        if let hit = images[hash] { return hit }
        guard !NodeEndpoints.paranoid, let url = URL(string: "https://parano1dworld.com/api/names/media/" + hash), !ParanoidNetwork.blocked(url) else { return nil }
        var request = URLRequest(url: url); request.timeoutInterval = 10
        guard let (data, response) = try? await session.data(for: request), (response as? HTTPURLResponse)?.statusCode == 200,
              data.count < 4 * 1024 * 1024,
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == hash else { return nil }
        if images.count > 24 { images.removeAll() }
        images[hash] = data
        return data
    }
}

/// A name this phone checked against its own verified holdings.
struct VerifiedName: Equatable {
    let record: NameRecord
    let height: UInt64
    var address: String { record.holder }
}

@MainActor
enum NameCheck {
    /// The official Parano1d Names collection (website handoff, 19 Dec). A name from any other collection is refused.
    /// Build 122 (website handoff 20 Dec, "Parano1d Names live"): the new collection. It replaces every earlier ID.
    static let officialCollection: String? = "abf6b83f460d38388ebb04499c82d081aba79f6d6aa97d089eb0ff569449ec23"
    nonisolated static let officialCollectionID = "abf6b83f460d38388ebb04499c82d081aba79f6d6aa97d089eb0ff569449ec23"
    /// Retired collections: never read, shown or paid as names. An NFT from one is a normal NFT, which its holder may burn.
    nonisolated static let retiredCollectionIDs: Set<String> = [
        "9226462e7c871481368f5679458d437514fe67b369ce7f76ab3a2cdec2a5d73c",   // old NOID Names; its names were released
        "212640a5fa1d36102074c4410cbb70017d411ac8337a3fdb06cf84655091849b",   // created by mistake, no names
    ]
    static let migrationKey = "names.collection.migrated.v122"
    /// Once per install: forget names this phone confirmed in the retired collection, so none shows or fills in.
    static func migrateIfNeeded() {
        guard !UserDefaults.standard.bool(forKey: migrationKey) else { return }
        UserDefaults.standard.removeObject(forKey: verifiedKey)
        UserDefaults.standard.removeObject(forKey: collectionKey)
        UserDefaults.standard.set(true, forKey: migrationKey)
    }
    static let collectionKey = "names.collection.v1"
    static let paidKey = "names.paid.v1"          // name → holder this phone last paid
    static let verifiedKey = "names.verified.v1"  // address → name, only names this phone checked itself

    enum Problem: LocalizedError {
        case notFound, unavailable, blocked, noNode, notHeld, otherCollection
        var errorDescription: String? {
            switch self {
            case .notFound: return L10n.t("No one holds this name.")
            case .unavailable: return L10n.t("Names can't be looked up right now. Try again shortly.")
            case .blocked: return L10n.t("Name lookups are off in Parano1d mode. Use the address instead.")
            case .noNode: return L10n.t("This phone needs a verified chain before it can check names. Use the address, or try again after it syncs.")
            case .notHeld: return L10n.t("This name's holder couldn't be confirmed on the chain. Nothing was filled in.")
            case .otherCollection: return L10n.t("This name isn't from the Parano1d Names collection. Nothing was filled in.")
            }
        }
    }

    static func verify(_ name: String, live: LiveData) async throws -> VerifiedName {
        let record: NameRecord
        do { record = try await NameResolver.shared.lookup(name) }
        catch NameResolver.Failure.notFound { throw Problem.notFound }
        catch NameResolver.Failure.blocked { throw Problem.blocked }
        catch { throw Problem.unavailable }
        migrateIfNeeded()
        let pinned = officialCollection ?? UserDefaults.standard.string(forKey: collectionKey)
        if retiredCollectionIDs.contains(record.collectionID) { throw Problem.otherCollection }
        if let pinned, pinned != record.collectionID { throw Problem.otherCollection }
        let holdings: (items: [NativeItem], collections: [NativeItem], height: UInt64, hash: String)
        do { holdings = try await live.localHoldings(owner: record.holder) } catch { throw Problem.noNode }
        guard holdings.items.contains(where: { item in
            item.type == "nft" && item.text("owner") == record.holder && item.collection.lowercased() == record.collectionID &&
            item.text("serial") == record.serial && item.text("metadata_hash").lowercased() == record.metadataHash
        }) else { throw Problem.notHeld }
        if pinned == nil { UserDefaults.standard.set(record.collectionID, forKey: collectionKey) }
        remember(verified: record.name, address: record.holder)
        return VerifiedName(record: record, height: holdings.height)
    }

    // MARK: Local memory (this phone only)
    private static func map(_ key: String) -> [String: String] { UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:] }
    static func remember(verified name: String, address: String) {
        var names = map(verifiedKey)
        for (k, v) in names where v == name && k != address { names[k] = nil }   // the name moved
        names[address] = name
        if names.count > 500 { names = Dictionary(uniqueKeysWithValues: names.prefix(400).map { ($0.key, $0.value) }) }
        UserDefaults.standard.set(names, forKey: verifiedKey)
    }
    /// Build 146 (owner 25 Dec: after a transfer the data must be the new holder's): the names shown for this phone's
    /// own wallets are looked up again, at most every 10 minutes. A name that moved to another address, or no longer
    /// exists, stops showing for the old wallet. No answer keeps what is shown.
    static func recheckOwn(_ addresses: [String]) async {
        let last = UserDefaults.standard.double(forKey: "names.recheckedAt.v1")
        guard Date().timeIntervalSince1970 - last > 600 else { return }
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "names.recheckedAt.v1")
        for address in addresses.prefix(40) {
            guard let name = map(verifiedKey)[address] else { continue }
            do {
                let record = try await NameResolver.shared.lookup(name)
                if stale(cachedFor: address, holder: record.holder) { drop(address: address, name: name) }
            } catch NameResolver.Failure.notFound { drop(address: address, name: name) }
            catch { continue }
        }
    }
    static func stale(cachedFor address: String, holder: String) -> Bool { holder != address }
    static func drop(address: String, name: String) {
        var names = map(verifiedKey)
        if names[address] == name { names[address] = nil; UserDefaults.standard.set(names, forKey: verifiedKey) }
    }
    /// A name this phone itself confirmed for this address. Display only.
    static func name(for address: String) -> String? { migrateIfNeeded(); return map(verifiedKey)[address] }
    /// After this wallet burns a name: it no longer points anywhere.
    static func forget(name: String) {
        var names = map(verifiedKey)
        for (k, v) in names where v == name { names[k] = nil }
        UserDefaults.standard.set(names, forKey: verifiedKey)
    }
    static func rememberPaid(_ name: String, holder: String) {
        var paid = map(paidKey); paid[name] = holder
        UserDefaults.standard.set(paid, forKey: paidKey)
    }
    /// A different name you paid before that reads the same (for example `rn` and `m`).
    static func lookalike(of name: String) -> String? {
        let folded = NameRules.fold(name)
        return map(paidKey).keys.sorted().first { $0 != name && NameRules.fold($0) == folded }
    }
    /// The name now belongs to a different address than the one you last paid.
    static func changedHands(_ record: NameRecord) -> Bool {
        guard let last = map(paidKey)[record.name] else { return false }
        return last != record.holder
    }
}

/// Shown under the recipient box when the person types an @name.
struct NameLookupCard: View {
    let typed: String
    let onUse: (VerifiedName) -> Void
    @EnvironmentObject private var live: LiveData
    @EnvironmentObject private var wallet: WalletState
    @AppStorage("externalMedia") private var artwork = true
    @State private var result: VerifiedName?
    @State private var problem: String?
    @State private var checking = false
    @State private var picture: UIImage?
    @State private var parent: VerifiedName?
    /// Build 124: the name's proved records when they set a team split; paying it then goes through the split.
    @State private var splitRecords: NameRecordSet?
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let name = NameRules.typedName(typed) {
                if let result, result.record.name == name {
                    confirm(result)
                } else if checking {
                    ProgressView("Checking @\(name) on the chain…").font(Theme.caption)
                } else {
                    Button { Task { await check(name) } } label: {
                        Label(L10n.f("Look up %@", name.contains(".") ? name : "@" + name), systemImage: "at.circle.fill")
                    }.font(Theme.headline)
                    Text("Asks parano1dworld.com who holds this name, then this phone checks the chain itself.")
                        .font(Theme.caption).foregroundStyle(Theme.secondary)
                }
                if let problem { Text(problem).font(Theme.caption).foregroundStyle(.orange) }
            }
        }
        .onChange(of: typed) { _, _ in problem = nil }
    }
    @ViewBuilder private func confirm(_ v: VerifiedName) -> some View {
        let look = NameCheck.lookalike(of: v.record.name)
        HStack(spacing: 12) {
            Group {
                if let picture { Image(uiImage: picture).resizable().scaledToFill() }
                else { Image(systemName: "at").font(.title2).foregroundStyle(Theme.mint) }
            }.frame(width: 52, height: 52).background(Theme.panel).clipShape(RoundedRectangle(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text("@" + v.record.name).font(Theme.headline)
                    Image(systemName: "checkmark.seal.fill").foregroundStyle(Theme.mint).accessibilityLabel("Checked on the chain")
                }
                Text(String(v.address.prefix(9)) + "…" + String(v.address.suffix(6))).font(.caption.monospaced()).foregroundStyle(Theme.secondary)
                if let parent { Text(L10n.f("%@ → set by @%@", v.record.name, parent.record.name)).font(Theme.caption).foregroundStyle(Theme.secondary) }
                else { Text(L10n.f("Name held since block %@", v.record.sinceHeight > 0 ? String(v.record.sinceHeight) : "—")).font(Theme.caption).foregroundStyle(Theme.secondary) }
            }
            Spacer()
        }.accessibilityElement(children: .combine)
        NavigationLink { NameProfileView(name: parent?.record.name ?? v.record.name) } label: {
            Label(L10n.f("View @%@'s profile", parent?.record.name ?? v.record.name), systemImage: "person.crop.circle")
        }.font(Theme.caption)
        if let look {
            Label(L10n.f("Careful: this looks like @%@, a name you paid before. Check every letter.", look), systemImage: "exclamationmark.triangle.fill")
                .font(Theme.caption).foregroundStyle(.red)
        }
        if NameCheck.changedHands(v.record) {
            Label("This name changed hands since your last payment to it.", systemImage: "arrow.left.arrow.right.circle.fill")
                .font(Theme.caption).foregroundStyle(.orange)
        }
        if v.address == wallet.address {
            Text("This name belongs to this wallet.").font(Theme.caption).foregroundStyle(.orange)
        } else if let splitRecords, parent == nil {
            Text(L10n.f("@%@ splits payments between %@ subnames, one payment each.", v.record.name, String(splitRecords.splits.count)))
                .font(Theme.caption).foregroundStyle(Theme.secondary)
            NavigationLink { SplitPayView(name: v.record.name, records: splitRecords) } label: { Text("Pay with the split") }
                .buttonStyle(.borderedProminent).tint(look == nil ? Theme.mint : .red)
        } else {
            Button { onUse(v) } label: {
                Text(look == nil ? L10n.f("Send to @%@", v.record.name) : L10n.t("It's the right name, use it"))
            }
                .buttonStyle(.borderedProminent).tint(look == nil ? Theme.mint : .red)
        }
    }
    private func check(_ name: String) async {
        guard !wallet.locked else { return }
        checking = true; problem = nil; picture = nil; parent = nil; splitRecords = nil
        defer { checking = false }
        do {
            let v: VerifiedName
            if name.contains(".") { let found = try await NameCheck.verifySubname(name, live: live); v = found.0; parent = found.parent }
            else { v = try await NameCheck.verify(name, live: live) }
            guard NameRules.typedName(typed) == name else { return }
            if parent == nil, let body = try? await NameResolver.shared.body(name), body["holder"] as? String == v.address {
                let raw = body["records"] as? [String: Any] ?? [:], records = NameRecordSet(raw)
                if !records.splits.isEmpty, await NameRecordsCheck.proved(NameRecordsProof(body["records_proof"]), name: name, records: raw, holder: v.address, verifiedHeight: v.height) {
                    splitRecords = records
                }
            }
            result = v
            if artwork, !wallet.offlineMode, let hash = v.record.imageHash, let data = await NameResolver.shared.image(hash) {
                picture = UIImage(data: data)
            }
        } catch { problem = error.localizedDescription }
    }
}

/// Build 146: tells the names service which wallet this phone's own node found a name NFT in (`POST /api/names/holder-seen`),
/// so a transferred name gets its new holder at once. The service checks the chain itself; this only prompts it.
/// Never in Parano1d mode; at most once every 10 minutes per name and address.
@MainActor enum NameHolderSeen {
    private static var sent: [String: Date] = [:]
    static func due(_ key: String, now: Date = Date()) -> Bool { now.timeIntervalSince(sent[key] ?? .distantPast) > 600 }
    static func report(name: String, address: String) async -> Bool {
        let key = name + "|" + address
        guard NameRules.typedName(name) == name, AddressValidator.valid(address), due(key), !NodeEndpoints.paranoid,
              let url = URL(string: "https://parano1dworld.com/api/names/holder-seen"), !ParanoidNetwork.blocked(url) else { return false }
        sent[key] = Date()
        var request = URLRequest(url: url); request.httpMethod = "POST"; request.timeoutInterval = 10; request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["name": name, "address": address])
        let session = URLSession(configuration: .ephemeral, delegate: RejectRedirects(), delegateQueue: nil)
        guard let (_, response) = try? await session.data(for: request) else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 200
    }
}
