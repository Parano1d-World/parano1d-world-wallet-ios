import SwiftUI
import UIKit

/// Build 126 (handoff-all-1220-social-share-card-image, owner 20 Dec: "It never sends what i want to share only links"):
/// Share opens the phone's own share sheet with a rendered 1200×628 stats card and the text already in it. The person
/// picks X (or anywhere) and posts. The app never posts and sends nothing to X itself.
enum SocialCardKind {
    case influencer(SocialVoice, pct: Double)
    case rank(SocialVoice, rank: Int, of: Int, pct: Double)
    case post(SocialPost)
    case matchup(SocialVoice, SocialVoice)
    case top3([SocialVoice])

    /// Accounts whose pictures the card shows. Only valid handles are ever drawn or fetched.
    var people: [(handle: String, has: Bool)] {
        switch self {
        case .influencer(let v, _), .rank(let v, _, _, _): return [(v.handle, v.hasAvatar)]
        case .post(let p): return [(p.handle, p.hasAvatar)]
        case .matchup(let a, let b): return [(a.handle, a.hasAvatar), (b.handle, b.hasAvatar)]
        case .top3(let list): return list.map { ($0.handle, $0.hasAvatar) }
        }
    }
    var valid: Bool { !people.isEmpty && people.allSatisfy { SocialShare.ok($0.handle) } }
}

enum SocialCard {
    static let size = CGSize(width: 1200, height: 628)
    static let background = Color(red: 8 / 255, green: 12 / 255, blue: 10 / 255)
    static let ring = Color(red: 0x54 / 255, green: 0xE8 / 255, blue: 0x78 / 255)
    static let gold = Color(red: 0xF5 / 255, green: 0xB4 / 255, blue: 0x40 / 255)
    static let muted = Color(red: 0x96 / 255, green: 0xAA / 255, blue: 0xA0 / 255)

    static func windowLabel(_ window: String) -> String {
        switch window { case "1d": return "24 HOURS"; case "30d": return "30 DAYS"; case "90d": return "90 DAYS"; case "all": return "ALL TIME"; default: return "7 DAYS" }
    }
    static func pill(_ kind: SocialCardKind, window: String) -> String {
        let w = windowLabel(window)
        switch kind {
        case .influencer: return "#1 INFLUENCER · " + w
        case .post: return "TOP POST · " + w
        case .rank(_, let rank, let count, _): return "#\(rank) OF \(count) · " + w
        case .matchup: return "HEAD TO HEAD · " + w
        case .top3: return "TOP 3 · " + w
        }
    }
    /// The first ~120 characters of a post, cut at a word.
    static func excerpt(_ text: String) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        guard flat.count > 120 else { return flat }
        let head = String(flat.prefix(120))
        let cut = head.range(of: " ", options: .backwards).map { String(head[..<$0.lowerBound]) } ?? head
        return cut + "…"
    }
    /// Renders the card. Pictures come from the same avatar cache Social already uses; none means the initial.
    @MainActor static func render(_ kind: SocialCardKind, window: String) async -> UIImage? {
        guard kind.valid else { return nil }
        var pictures: [String: UIImage] = [:]
        for person in kind.people where pictures[person.handle] == nil {
            if let picture = await SocialAvatar.picture(handle: person.handle, has: person.has) { pictures[person.handle] = picture }
        }
        let renderer = ImageRenderer(content: SocialCardView(kind: kind, window: window, pictures: pictures)
            .frame(width: size.width, height: size.height).environment(\.colorScheme, .dark))
        renderer.scale = 1
        renderer.proposedSize = ProposedViewSize(size)
        return renderer.uiImage
    }
    /// The system share sheet with [image, text], from whatever is on screen (a sheet included).
    @MainActor static func present(_ items: [Any]) {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive }) ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
              var top = scene.windows.first(where: \.isKeyWindow)?.rootViewController ?? scene.windows.first?.rootViewController else { return }
        while let next = top.presentedViewController { top = next }
        let sheet = UIActivityViewController(activityItems: items, applicationActivities: nil)
        if let popover = sheet.popoverPresentationController {
            popover.sourceView = top.view
            popover.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.midY, width: 1, height: 1)
            popover.permittedArrowDirections = []
        }
        top.present(sheet, animated: true)
    }
}

/// The card itself (the approved X-Share-Card-Influencer look, used for all five kinds).
struct SocialCardView: View {
    let kind: SocialCardKind
    let window: String
    let pictures: [String: UIImage]

    var body: some View {
        ZStack {
            SocialCard.background
            RadialGradient(colors: [SocialCard.ring.opacity(0.22), .clear], center: .topLeading, startRadius: 0, endRadius: 620)
            RadialGradient(colors: [Color(red: 0.1, green: 0.75, blue: 0.7).opacity(0.10), .clear], center: .center, startRadius: 0, endRadius: 520)
            VStack(alignment: .leading, spacing: 0) {
                header
                Spacer(minLength: 12)
                middle
                Spacer(minLength: 12)
                footer
            }.padding(.horizontal, 52).padding(.vertical, 40)
        }
        .frame(width: SocialCard.size.width, height: SocialCard.size.height)
    }

    private var header: some View {
        HStack(alignment: .top) {
            HStack(spacing: 16) {
                Image("Brand").resizable().scaledToFit().frame(width: 56, height: 56)
                    .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: "PARANO1D WORLD").font(.system(size: 26, weight: .heavy)).tracking(1.5).foregroundStyle(.white)
                    Text(verbatim: "Social Pulse · $NOID on X").font(.system(size: 20, weight: .medium)).foregroundStyle(SocialCard.muted)
                }
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 10) {
                Text(verbatim: SocialCard.pill(kind, window: window))
                    .font(.system(size: 20, weight: .heavy)).tracking(1.2).foregroundStyle(SocialCard.gold)
                    .padding(.horizontal, 18).padding(.vertical, 8)
                    .overlay(Capsule().stroke(SocialCard.gold, lineWidth: 2.5))
                if let days = sparkline, days.count > 1 {
                    PulseSparkline(values: days, color: Pulse.pink).frame(width: 230, height: 54)
                    Text(verbatim: "posts per day").font(.system(size: 16, weight: .medium)).foregroundStyle(SocialCard.muted)
                }
            }
        }
    }
    private var sparkline: [Int]? {
        switch kind {
        case .influencer(let v, _), .rank(let v, _, _, _): return v.days
        default: return nil
        }
    }

    @ViewBuilder private var middle: some View {
        switch kind {
        case .influencer(let v, let pct), .rank(let v, _, _, let pct):
            HStack(alignment: .center, spacing: 40) {
                avatar(v.handle, v.name, 160)
                VStack(alignment: .leading, spacing: 6) {
                    names(v.name, v.handle)
                    HStack(alignment: .firstTextBaseline, spacing: 16) {
                        Text(verbatim: v.influence.formatted()).font(.system(size: 96, weight: .heavy).monospacedDigit()).foregroundStyle(SocialCard.ring)
                        Text(verbatim: "influence · " + pct.formatted(.number.precision(.fractionLength(1))) + "% of all $NOID talk")
                            .font(.system(size: 26, weight: .medium)).foregroundStyle(SocialCard.muted).lineLimit(1).minimumScaleFactor(0.6)
                    }
                    chips([("likes", v.likes, Pulse.purple), ("reposts", v.reposts, Pulse.blue), ("replies", v.replies, Pulse.orange),
                           ("quotes", v.quotes, Pulse.green), ("posts", v.posts, Pulse.pink)])
                }
            }
        case .post(let p):
            HStack(alignment: .center, spacing: 36) {
                avatar(p.handle, p.name, 150)
                VStack(alignment: .leading, spacing: 8) {
                    names(p.name, p.handle, nameSize: 48)
                    HStack(alignment: .firstTextBaseline, spacing: 16) {
                        Text(verbatim: p.interactions.formatted()).font(.system(size: 88, weight: .heavy).monospacedDigit()).foregroundStyle(SocialCard.ring)
                        Text(verbatim: "interactions").font(.system(size: 26, weight: .medium)).foregroundStyle(SocialCard.muted)
                    }
                    Text(verbatim: "“" + SocialCard.excerpt(p.text) + "”").font(.system(size: 24, weight: .regular)).foregroundStyle(.white.opacity(0.86))
                        .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    chips([("likes", p.likes, Pulse.purple), ("reposts", p.reposts, Pulse.blue), ("replies", p.replies, Pulse.orange), ("quotes", p.quotes, Pulse.green)])
                }
            }
        case .matchup(let a, let b):
            HStack(alignment: .center, spacing: 0) {
                side(a, leader: a.influence >= b.influence)
                Text(verbatim: "vs").font(.system(size: 56, weight: .black)).italic().foregroundStyle(.white.opacity(0.9)).frame(width: 120)
                side(b, leader: b.influence > a.influence)
            }.frame(maxWidth: .infinity)
        case .top3(let list):
            VStack(spacing: 14) {
                ForEach(Array(list.prefix(3).enumerated()), id: \.offset) { index, v in
                    HStack(spacing: 22) {
                        Text(verbatim: "\(index + 1)").font(.system(size: 30, weight: .black)).foregroundStyle(SocialCard.background)
                            .frame(width: 52, height: 52).background([Pulse.gold, Pulse.silver, Pulse.bronze][index], in: Circle())
                        avatar(v.handle, v.name, 76, ring: 3)
                        Text(verbatim: "@" + v.handle).font(.system(size: 36, weight: .bold)).foregroundStyle(.white).lineLimit(1)
                        Spacer()
                        Text(verbatim: v.influence.formatted()).font(.system(size: 46, weight: .heavy).monospacedDigit()).foregroundStyle(index == 0 ? SocialCard.ring : .white)
                        Text(verbatim: "influence").font(.system(size: 22, weight: .medium)).foregroundStyle(SocialCard.muted)
                    }
                }
            }
        }
    }

    private var footer: some View {
        HStack {
            Text(verbatim: "parano1dworld.com/social").font(.system(size: 22, weight: .semibold)).foregroundStyle(SocialCard.ring)
            Spacer()
            Text(verbatim: "Public X data · not financial advice").font(.system(size: 20, weight: .medium)).foregroundStyle(SocialCard.muted)
        }
    }

    private func names(_ name: String, _ handle: String, nameSize: CGFloat = 64) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: name).font(.system(size: nameSize, weight: .heavy)).foregroundStyle(.white).lineLimit(1).minimumScaleFactor(0.5)
            Text(verbatim: "@" + handle).font(.system(size: 30, weight: .medium)).foregroundStyle(SocialCard.muted)
        }
    }
    private func side(_ v: SocialVoice, leader: Bool) -> some View {
        VStack(spacing: 10) {
            avatar(v.handle, v.name, 150)
            Text(verbatim: "@" + v.handle).font(.system(size: 30, weight: .bold)).foregroundStyle(.white).lineLimit(1).minimumScaleFactor(0.6)
            Text(verbatim: v.influence.formatted()).font(.system(size: 84, weight: .heavy).monospacedDigit()).foregroundStyle(leader ? SocialCard.ring : .white)
            Text(verbatim: "influence").font(.system(size: 22, weight: .medium)).foregroundStyle(SocialCard.muted)
        }.frame(maxWidth: .infinity)
    }
    private func avatar(_ handle: String, _ name: String, _ size: CGFloat, ring: CGFloat = 5) -> some View {
        Group {
            if let picture = pictures[handle] { Image(uiImage: picture).resizable().scaledToFill() }
            else {
                Color(red: 0.06, green: 0.24, blue: 0.14)
                    .overlay(Text(verbatim: String(name.prefix(1)).uppercased()).font(.system(size: size * 0.42, weight: .bold)).foregroundStyle(SocialCard.ring))
            }
        }
        .frame(width: size, height: size).clipShape(Circle())
        .overlay(Circle().stroke(SocialCard.ring, lineWidth: ring))
    }
    private func chips(_ items: [(String, Int, Color)]) -> some View {
        HStack(spacing: 12) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                Text(verbatim: item.1.formatted() + " " + item.0)
                    .font(.system(size: 21, weight: .semibold).monospacedDigit()).foregroundStyle(item.2)
                    .padding(.horizontal, 14).padding(.vertical, 7)
                    .overlay(Capsule().stroke(item.2, lineWidth: 2))
                    .lineLimit(1)
            }
        }.padding(.top, 6)
    }
}
