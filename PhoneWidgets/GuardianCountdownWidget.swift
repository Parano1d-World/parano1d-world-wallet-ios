#if canImport(ActivityKit)
import ActivityKit
import SwiftUI
import WidgetKit

/// A vault's countdown on the Lock Screen and in the Dynamic Island. Tapping it opens the vaults in the app; nothing can be
/// approved from here.
struct GuardianCountdownWidget: Widget {
    private static let orange = Color(red: 1, green: 0x7A / 255, blue: 0x45 / 255), mint = Color(red: 0x30 / 255, green: 0xE3 / 255, blue: 0x74 / 255)
    private func tint(_ s: GuardianCountdownAttributes.ContentState) -> Color { s.theft ? Self.orange : Self.mint }
    private func clock(_ s: GuardianCountdownAttributes.ContentState) -> some View { Text(timerInterval: s.start...max(s.end, s.start), countsDown: true).monospacedDigit() }
    private func icon(_ s: GuardianCountdownAttributes.ContentState) -> some View { Image(systemName: s.theft ? "exclamationmark.triangle.fill" : "lock.shield").foregroundStyle(tint(s)) }
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: GuardianCountdownAttributes.self) { context in
            HStack(spacing: 14) {
                icon(context.state).font(.title2).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(context.state.title).font(.headline).foregroundStyle(.white)
                    Text(context.state.detail).font(.footnote).foregroundStyle(.white.opacity(0.75))
                }
                Spacer(minLength: 8)
                clock(context.state).font(.title2.weight(.bold)).foregroundStyle(tint(context.state)).multilineTextAlignment(.trailing).frame(maxWidth: 96)
            }
            .padding(16).activityBackgroundTint(Color(red: 0x05 / 255, green: 0x0B / 255, blue: 0x09 / 255)).widgetURL(URL(string: "paramo1d://vault"))
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) { icon(context.state).font(.title2) }
                DynamicIslandExpandedRegion(.trailing) { clock(context.state).font(.title3.weight(.bold)).foregroundStyle(tint(context.state)).multilineTextAlignment(.trailing).frame(maxWidth: 90) }
                DynamicIslandExpandedRegion(.bottom) { VStack(alignment: .leading, spacing: 2) { Text(context.state.title).font(.headline); Text(context.state.detail).font(.footnote).foregroundStyle(.secondary) }.frame(maxWidth: .infinity, alignment: .leading) }
            } compactLeading: { icon(context.state) } compactTrailing: { clock(context.state).foregroundStyle(tint(context.state)).frame(maxWidth: 56) } minimal: { icon(context.state) }
            .widgetURL(URL(string: "paramo1d://vault")).keylineTint(tint(context.state))
        }
    }
}
#endif
