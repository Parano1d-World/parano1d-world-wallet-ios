import SwiftUI

/// iOS 107 (owner, 16 Dec: Combine coins needs "a live map" that shows available space, not only what is taken).
/// The network's coin table and this wallet's coins. Slots taken and the table size come from the verified block
/// header the plan used. The section grid comes from this phone's own installed State and is shown only when it
/// adds up to that header's count (checked in the node engine). Nothing here can sign or move anything.
enum CoinSpace {
    struct Coin: Identifiable {
        let id: Int
        let amount: Double
        let text: String
        let segment: Int
        let state: String
    }
    /// `confirming`: coin slots this wallet's own pending transfers hold (from the saved payment records). They show as
    /// confirming even when the last plan was made before that transfer was sent (owner's screenshot, 16 Dec 09:39).
    static func coins(_ plan: [String: Any]?, confirming: Set<UInt64> = []) -> [Coin] {
        ((plan?["coins"] as? [[String: Any]]) ?? []).enumerated().compactMap { index, coin in
            guard let text = coin["amount"] as? String, let value = Double(text) else { return nil }
            let slot = (coin["slot"] as? NSNumber)?.intValue ?? index
            let held = slot >= 0 && confirming.contains(UInt64(slot))
            return Coin(id: slot, amount: value, text: text,
                        segment: (coin["segment"] as? NSNumber)?.intValue ?? 0,
                        state: held ? "confirming" : coin["state"] as? String ?? "not_used")
        }
    }
    /// "Your 12 coins are in sections 7, 9 and 148." Each section holds 65,536 slots, so many coins can share one square.
    static func sectionsLine(_ coins: [Coin]) -> String {
        let sections = Array(Set(coins.map(\.segment))).sorted().map(String.init)
        guard !sections.isEmpty else { return "" }
        let list = sections.count == 1 ? sections[0] : sections.dropLast().joined(separator: ", ") + " " + L10n.t("and") + " " + sections.last!
        return L10n.f(sections.count == 1 ? "Your %@ coins are in section %@." : "Your %@ coins are in sections %@.", String(coins.count), list)
    }
    /// Section fullness from 0 to 1, folded into at most 256 cells so the grid keeps its size if the table grows.
    static func cells(_ counts: [UInt64], size: UInt64) -> [Double] {
        guard !counts.isEmpty, size > 0 else { return [] }
        let total = min(counts.count, 256), per = max(1, counts.count / total)
        return (0..<total).map { cell in
            let slice = counts[(cell * per)..<min(counts.count, (cell + 1) * per)]
            return min(1, Double(slice.reduce(0, +)) / Double(UInt64(slice.count) * size))
        }
    }
    static func cell(forSegment segment: Int, segments: Int, cells: Int) -> Int {
        guard segments > 0, cells > 0 else { return 0 }
        return min(cells - 1, segment * cells / segments)
    }
    static func count(_ value: UInt64) -> String {
        let formatter = NumberFormatter(); formatter.numberStyle = .decimal
        return formatter.string(from: NSNumber(value: value)) ?? String(value)
    }
    /// The last verified section read, kept for this app session so the map reopens at once (owner, 16 Dec: "as fast as
    /// possible"). It is shown only until the next read; each read is still checked against the verified header.
    @MainActor static var lastState: [String: Any]?
    static func percent(_ bps: Int) -> String {
        bps >= 100 ? String(format: "%.0f%%", Double(bps) / 100) : String(format: "%.2f%%", Double(bps) / 100)
    }
}

struct CoinSpaceMap: View {
    let plan: [String: Any]?
    var confirmingSlots: Set<UInt64> = []
    @State private var state: [String: Any]?
    @State private var stateNote: String?
    @State private var loading = false

    private var coins: [CoinSpace.Coin] { CoinSpace.coins(plan, confirming: confirmingSlots) }
    private var space: [String: Any]? { plan?["space"] as? [String: Any] }
    private var taken: UInt64? { (space?["active_slot_count"] as? NSNumber)?.uint64Value }
    private var capacity: UInt64? { (space?["capacity"] as? String).flatMap { UInt64($0) } }
    private var bps: Int { (space?["occupancy_bps"] as? NSNumber)?.intValue ?? 0 }
    private var segmentCounts: [UInt64] { ((state?["segments"] as? [NSNumber]) ?? []).map(\.uint64Value) }
    private var segmentSize: UInt64 { (state?["segment_size"] as? NSNumber)?.uint64Value ?? 65_536 }
    private var cells: [Double] { CoinSpace.cells(segmentCounts, size: segmentSize) }
    private var mine: Set<Int> {
        Set(coins.map { CoinSpace.cell(forSegment: $0.segment, segments: segmentCounts.count, cells: cells.count) })
    }
    private var used: [CoinSpace.Coin] { coins.filter { $0.state == "used" } }
    private var confirming: Int { coins.filter { $0.state == "confirming" }.count }
    private var later: Int { coins.filter { $0.state == "not_used" }.count }

    var body: some View {
        Panel {
            HStack {
                Label("Network coin space", systemImage: "square.grid.3x3.fill").font(Theme.headline)
                Spacer()
                Text("Live").font(Theme.caption).foregroundStyle(Theme.mint)
            }
            if let taken, let capacity, capacity >= taken {
                Text(L10n.f("%@ of %@ slots taken", CoinSpace.count(taken), CoinSpace.count(capacity)))
                    .font(.title3.weight(.bold)).monospacedDigit()
                Text(L10n.f("%@ available · verified at block %@", CoinSpace.count(capacity - taken),
                            (plan?["height"] as? NSNumber)?.stringValue ?? "—"))
                    .font(Theme.caption).foregroundStyle(Theme.secondary)
                occupancyBar
                Text(L10n.t("New coins cost 2× the growth fee once the table is 50% full, 4× at 75% and 8× at 90%. Combining adds no coins, so it never pays it."))
                    .font(Theme.caption).foregroundStyle(Theme.secondary)
            } else {
                Text("Shown once the wallet has checked its coins.").font(Theme.caption).foregroundStyle(Theme.secondary)
            }
            sectionGrid
            Divider().overlay(Theme.line)
            Text("Your coins").font(Theme.headline)
            coinBubbles
            summary
        }
        .task {
            if state == nil { state = CoinSpace.lastState }
            while !Task.isCancelled {
                await loadState()
                try? await Task.sleep(nanoseconds: 60_000_000_000)
            }
        }
    }

    private var occupancyBar: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 6).fill(Theme.line.opacity(0.6))
                RoundedRectangle(cornerRadius: 6).fill(Theme.mint)
                    .frame(width: max(4, width * min(1, Double(bps) / 10_000)))
                ForEach([5_000, 7_500, 9_000], id: \.self) { mark in
                    Rectangle().fill(mark == 5_000 ? Color.yellow : mark == 7_500 ? Color.orange : Color.red)
                        .frame(width: 2).offset(x: width * Double(mark) / 10_000 - 1)
                }
            }
        }
        .frame(height: 16)
        .accessibilityElement()
        .accessibilityLabel(L10n.f("Network coin table: %@ full", CoinSpace.percent(bps)))
    }

    @ViewBuilder private var sectionGrid: some View {
        if !cells.isEmpty {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 3), count: 16), spacing: 3) {
                ForEach(cells.indices, id: \.self) { index in
                    RoundedRectangle(cornerRadius: 2)
                        .fill(Theme.mint.opacity(0.10 + 0.90 * cells[index]))
                        .aspectRatio(1, contentMode: .fit)
                        .overlay(RoundedRectangle(cornerRadius: 2).stroke(Color.primary, lineWidth: mine.contains(index) ? 1.5 : 0))
                }
            }
            .accessibilityElement()
            .accessibilityLabel(L10n.f("Network coin table: %@ full", CoinSpace.percent(bps)))
            Text(L10n.f("The network's coin table in %@ sections. Darker is fuller; outlined sections hold your coins.", String(segmentCounts.count)))
                .font(Theme.caption).foregroundStyle(Theme.secondary)
            if !coins.isEmpty {
                Text(CoinSpace.sectionsLine(coins) + " " + L10n.f("Each section holds %@ slots.", CoinSpace.count(segmentSize)))
                    .font(Theme.caption).foregroundStyle(Theme.secondary)
            }
        } else if loading {
            HStack { ProgressView(); Text("Checking the sections…").font(Theme.caption).foregroundStyle(Theme.secondary) }
        } else if let stateNote {
            Text(stateNote).font(Theme.caption).foregroundStyle(Theme.secondary)
        }
    }

    @ViewBuilder private var coinBubbles: some View {
        if coins.isEmpty {
            Text("Shown once the wallet has checked its coins.").font(Theme.caption).foregroundStyle(Theme.secondary)
        } else {
            let biggest = coins.map(\.amount).max() ?? 1
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 62), spacing: 8)], spacing: 8) {
                ForEach(coins.prefix(48)) { coin in
                    VStack(spacing: 4) {
                        let side = 18 + 38 * sqrt(max(0, coin.amount) / max(biggest, 0.000001))
                        Circle()
                            .fill(color(coin.state).opacity(0.25))
                            .overlay(Circle().stroke(color(coin.state), lineWidth: 2))
                            .frame(width: side, height: side)
                            .frame(height: 58)
                        Text(coin.text).font(.caption2.monospacedDigit()).lineLimit(1).minimumScaleFactor(0.6)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            if coins.count > 48 {
                Text(L10n.f("+%@ more", String(coins.count - 48))).font(Theme.caption).foregroundStyle(Theme.secondary)
            }
            HStack(spacing: 12) {
                legend("Will combine", "used")
                legend("Confirming", "confirming")
                legend("Next round", "not_used")
            }.font(Theme.caption2)
        }
    }

    @ViewBuilder private var summary: some View {
        if used.count > 1 {
            Label(L10n.f("%@ coins become 1 · frees %@ slots", String(used.count), String(used.count - 1)), systemImage: "arrow.triangle.merge")
                .font(Theme.subheadline).foregroundStyle(Theme.mint)
        }
        if confirming > 0 {
            Text(L10n.f("%@ in a transfer that's still confirming (left out)", String(confirming))).font(Theme.caption).foregroundStyle(.orange)
        }
        if later > 0 {
            Text(L10n.f("%@ wait for the next combine (504 per transfer)", String(later))).font(Theme.caption).foregroundStyle(Theme.secondary)
        }
        if let fee = plan?["fee_micronoid"] as? String, let shown = Amounts.format(fee) {
            Text(L10n.f("Network fee %@ NOID", shown)).font(Theme.caption).foregroundStyle(Theme.secondary)
        }
    }

    private func color(_ state: String) -> Color {
        state == "used" ? Theme.mint : state == "confirming" ? .orange : .gray
    }
    private func legend(_ title: String, _ state: String) -> some View {
        HStack(spacing: 4) { Circle().stroke(color(state), lineWidth: 2).frame(width: 9, height: 9); Text(L10n.t(title)) }
    }

    private func loadState() async {
        guard DeviceNodeBridge.available,
              let artifacts = Bundle.main.url(forResource: "NodeParameters", withExtension: nil),
              let directory = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                           appropriateFor: nil, create: false)
                .appendingPathComponent("VerifiedNode", isDirectory: true) else {
            stateNote = L10n.t("The section map appears once this phone has installed the verified State (Device node).")
            return
        }
        if state == nil { loading = true }
        defer { loading = false }
        let result = await NodeWork.detached(priority: .utility) {
            Result { try DeviceNodeBridge.call(["op": "native_state_space", "artifacts": artifacts.path, "data_dir": directory.path]) }
        }.value
        if let payload = try? result.get(), payload["verified"] as? Bool == true, payload["segments"] is [NSNumber] {
            state = payload
            CoinSpace.lastState = payload
            stateNote = nil
        } else if state == nil {
            stateNote = L10n.t("The section map appears once this phone has installed the verified State (Device node).")
        }
    }
}

/// iOS 108 (owner, 16 Dec: "a better icon for combine coins in tx history"): three small coins flowing into one.
/// Drawn, not a symbol, so it reads at 22–32 pt in every look; the colour follows the row (the look's colour, or
/// orange while pending).
struct CombineCoinsIcon: View {
    var size: CGFloat = 32
    var tint: Color = Theme.mint
    var background = true
    var body: some View {
        Canvas { context, canvas in
            let w = canvas.width, h = canvas.height
            let target = CGPoint(x: w * 0.70, y: h * 0.5)
            let sources = [CGPoint(x: w * 0.24, y: h * 0.26), CGPoint(x: w * 0.20, y: h * 0.5), CGPoint(x: w * 0.24, y: h * 0.74)]
            for source in sources {
                var path = Path()
                path.move(to: source)
                path.addCurve(to: CGPoint(x: target.x - w * 0.12, y: target.y),
                              control1: CGPoint(x: w * 0.42, y: source.y),
                              control2: CGPoint(x: w * 0.44, y: target.y))
                context.stroke(path, with: .color(tint.opacity(0.75)), style: StrokeStyle(lineWidth: max(1.2, w * 0.05), lineCap: .round))
                let r = w * 0.075
                context.fill(Path(ellipseIn: CGRect(x: source.x - r, y: source.y - r, width: r * 2, height: r * 2)), with: .color(tint))
            }
            let big = w * 0.17
            context.fill(Path(ellipseIn: CGRect(x: target.x - big, y: target.y - big, width: big * 2, height: big * 2)), with: .color(tint))
            let ring = big + w * 0.06
            context.stroke(Path(ellipseIn: CGRect(x: target.x - ring, y: target.y - ring, width: ring * 2, height: ring * 2)),
                           with: .color(tint.opacity(0.45)), lineWidth: max(1, w * 0.035))
        }
        .frame(width: size * (background ? 0.72 : 1), height: size * (background ? 0.72 : 1))
        .frame(width: size, height: size)
        .background { if background { Circle().fill(tint.opacity(0.14)) } }
        .accessibilityHidden(true)
    }
    /// A NOID transfer from this wallet to itself: Combine coins.
    static func isCombine(_ row: [String: Any]) -> Bool {
        row["local_kind"] as? String == "NOID transfer" && (row["recipient"] as? String).map { $0 == row["owner"] as? String } == true
    }
}
