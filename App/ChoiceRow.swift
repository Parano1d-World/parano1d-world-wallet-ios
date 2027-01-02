import SwiftUI

// Build 168 (owner's recording, 1 Jan 13:19: the tab menu jumped and drew its rows over each other while he scrolled).
// Cause: a system menu is rebuilt whenever the screen behind it refreshes, and this app refreshes often (chain, price,
// chat). A rebuilt menu loses its place. Short menus hide it; any menu long enough to scroll shows it.
// So a long list of choices is never a system menu in this app. It is this list, which keeps its place by design:
// its choices are read once when it opens and nothing behind it can change them.

struct Choice<Value: Hashable>: Identifiable {
    let value: Value, title: String
    /// An SF Symbol, or "pickaxe".
    var symbol: String?
    var id: Value { value }
}
struct ChoiceGroup<Value: Hashable>: Identifiable {
    let title: String, choices: [Choice<Value>]
    var id: String { title }
}

/// A settings row that shows the current choice and opens the list.
struct ChoiceRow<Value: Hashable>: View {
    let title: String
    @Binding var selection: Value
    let groups: [ChoiceGroup<Value>]
    /// What the row shows when the saved value isn't in the list.
    var fallback = ""
    /// Only the value and the arrows, where the title already stands beside it.
    var compact = false
    @State private var open: Open?
    private struct Open: Identifiable { let id = UUID(); let groups: [ChoiceGroup<Value>] }
    private var current: Choice<Value>? { groups.lazy.flatMap(\.choices).first { $0.value == selection } }
    var body: some View {
        Button { open = Open(groups: groups) } label: {
            HStack(spacing: 8) {
                if !compact { Text(L10n.t(title)).foregroundStyle(Theme.text); Spacer(minLength: 8) }
                HStack(spacing: 5) {
                    if let symbol = current?.symbol { TabSymbol(name: symbol, size: 17) }
                    Text(L10n.t(current?.title ?? fallback)).lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down").font(.caption2.weight(.semibold))
                }.foregroundStyle(Theme.mint)
            }.contentShape(Rectangle())
        }.buttonStyle(.plain)
        .accessibilityElement(children: .ignore).accessibilityLabel(L10n.t(title)).accessibilityValue(L10n.t(current?.title ?? fallback)).accessibilityAddTraits(.isButton)
        .sheet(item: $open) { o in ChoiceList(title: title, groups: o.groups, selected: selection) { selection = $0; open = nil } cancel: { open = nil } }
    }
}

/// The list itself. Everything it shows was handed to it when it opened.
struct ChoiceList<Value: Hashable>: View {
    let title: String, groups: [ChoiceGroup<Value>], selected: Value
    let pick: (Value) -> Void, cancel: () -> Void
    var body: some View {
        NavigationStack {
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        ForEach(groups) { group in
                            VStack(alignment: .leading, spacing: 8) {
                                if !group.title.isEmpty { Text(L10n.t(group.title)).font(Theme.caption).foregroundStyle(Theme.secondary).padding(.leading, 6).accessibilityAddTraits(.isHeader) }
                                VStack(spacing: 0) {
                                    ForEach(Array(group.choices.enumerated()), id: \.element.id) { n, c in
                                        if n > 0 { Divider().overlay(Theme.line) }
                                        Button { pick(c.value) } label: {
                                            HStack(spacing: 14) {
                                                if let symbol = c.symbol { TabSymbol(name: symbol, size: 19).foregroundStyle(Theme.mint).frame(width: 28) }
                                                Text(L10n.t(c.title)).foregroundStyle(Theme.text).multilineTextAlignment(.leading)
                                                Spacer(minLength: 8)
                                                if c.value == selected { Image(systemName: "checkmark").font(.body.weight(.semibold)).foregroundStyle(Theme.mint) }
                                            }.padding(.horizontal, 16).frame(minHeight: 50).contentShape(Rectangle())
                                        }.buttonStyle(.plain).id(c.value).accessibilityAddTraits(c.value == selected ? [.isButton, .isSelected] : .isButton)
                                    }
                                }.background(Theme.panel, in: RoundedRectangle(cornerRadius: 16))
                            }
                        }
                    }.padding(20).frame(maxWidth: 620).frame(maxWidth: .infinity)
                }.onAppear { scroll.scrollTo(selected, anchor: .center) }
            }
            .background(AmbientBackground()).navigationTitle(L10n.t(title)).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { cancel() } } }
        }
    }
}
