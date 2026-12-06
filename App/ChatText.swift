import SwiftUI

/// Build 42/241 (owner, 3 Dec: "make sure our chat reads all needed formats and properly translates them within our
/// app"). The room carries plain text. Different Parano1d apps write replies and reactions into that text in their
/// own way; this turns the known ways into one shape the app can draw, and leaves anything else exactly as written.
///
/// Read, never trusted: a quote is whatever the sender typed, so it is always shown as "quoted by the sender", and
/// a `paramo1d://message/…` link is only used to label the quote. Nothing here opens a link.
enum ChatText {
    struct Parts: Equatable {
        /// Who the sender says they are quoting, if the text names one.
        var quoteAuthor: String?
        /// The message the sender points at (64 lowercase hex), if the text links one.
        var quotedMessageID: String?
        /// The quoted text, cleaned of quote marks.
        var quote: String?
        /// A reaction (an emoji or a few characters) when the message is only a reaction.
        var reaction: String?
        /// What the sender wrote themselves.
        var body: String
        /// The message in plain words, for Copy, Translate and a reply's quote.
        var plain: String {
            if let reaction { return "Reacted " + reaction + (quoteAuthor.map { " to " + $0 } ?? "") }
            return body
        }
        var isPlain: Bool { quote == nil && reaction == nil && quoteAuthor == nil }
    }

    /// Build 57/253 (owner: "In chat if i click on a reply it should take me to that message"): an earlier message a
    /// reply can point at. `words` is its own text, whitespace collapsed.
    struct QuoteCandidate { let id: String; let author: String; let words: String }
    static func quoteCandidate(id: String, author: String, text: String) -> QuoteCandidate {
        QuoteCandidate(id: id, author: author, words: collapsed(parse(text).plain))
    }
    static func collapsed(_ text: String) -> String { text.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
    /// The message `text` replies to, among `earlier` (oldest first): the linked id when the reply carries one,
    /// otherwise the newest earlier message from the quoted author whose words match the quote. nil when it isn't shown.
    static func quotedTarget(of text: String, in earlier: ArraySlice<QuoteCandidate>) -> String? {
        let parts = parse(text)
        if let id = parts.quotedMessageID, earlier.contains(where: { $0.id == id }) { return id }
        guard let quote = parts.quote.map(collapsed), !quote.isEmpty else { return nil }
        let core = quote.hasSuffix("…") ? String(quote.dropLast()).trimmingCharacters(in: .whitespaces) : quote
        guard !core.isEmpty else { return nil }
        for candidate in earlier.reversed() {
            if let author = parts.quoteAuthor, author != candidate.author { continue }
            if candidate.words == quote || candidate.words.hasPrefix(core) { return candidate.id }
        }
        return nil
    }
    static func parse(_ text: String) -> Parts {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // 1. This app's own replies: "↪ Name:\nquoted\n\nreply".
        if trimmed.hasPrefix("↪ ") || trimmed.hasPrefix("↪️ ") {
            let afterArrow = String(trimmed.drop { $0 != " " }.dropFirst())
            guard let gap = afterArrow.range(of: "\n\n") else { return Parts(body: trimmed) }
            let quoted = String(afterArrow[..<gap.lowerBound])
            let body = String(afterArrow[gap.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            let (author, rest) = splitAuthor(quoted)
            return finish(author: author, id: nil, quote: rest, body: body)
        }
        // 2. Quote blocks from other Parano1d apps: leading lines that start with ">".
        guard trimmed.hasPrefix(">") else { return Parts(body: unlink(trimmed)) }
        var quotedLines: [String] = []
        var rest: [Substring] = []
        var inQuote = true
        for line in trimmed.split(separator: "\n", omittingEmptySubsequences: false) {
            if inQuote, line.hasPrefix(">") {
                var content = line.dropFirst()
                if content.hasPrefix(" ") { content = content.dropFirst() }
                quotedLines.append(String(content))
            } else { inQuote = false; rest.append(line) }
        }
        var author: String?
        var id: String?
        if let first = quotedLines.first, let link = messageLink(first) {
            author = link.label; id = link.id; quotedLines.removeFirst()
        }
        var quote = quotedLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        // A quote of one of this app's replies starts with its arrow; drop the arrow, keep the words.
        for arrow in ["↪️ ", "↪ "] where quote.hasPrefix(arrow) { quote = String(quote.dropFirst(arrow.count)) }
        let body = rest.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return finish(author: author, id: id, quote: quote, body: body)
    }

    private static func finish(author: String?, id: String?, quote: String, body: String) -> Parts {
        let cleanQuote = unlink(quote)
        var parts = Parts(quoteAuthor: author, quotedMessageID: id, quote: cleanQuote.isEmpty ? nil : cleanQuote, reaction: nil, body: unlink(body))
        if let reaction = reactionOnly(body) { parts.reaction = reaction; parts.body = "" }
        return parts
    }

    /// "Reaction: ❤️" on its own (a short mark, never a sentence).
    static func reactionOnly(_ body: String) -> String? {
        let prefix = "Reaction:"
        guard body.hasPrefix(prefix) else { return nil }
        let mark = body.dropFirst(prefix.count).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !mark.isEmpty, mark.count <= 8, !mark.contains("\n"), !mark.contains(" ") else { return nil }
        return mark
    }

    /// "Name:\nwords" → ("Name", "words"). A first line that isn't a short name stays part of the quote.
    private static func splitAuthor(_ quoted: String) -> (String?, String) {
        guard let end = quoted.range(of: ":\n") else { return (nil, quoted) }
        let name = String(quoted[..<end.lowerBound])
        guard !name.isEmpty, name.count <= 64, !name.contains("\n") else { return (nil, quoted) }
        return (name, String(quoted[end.upperBound...]))
    }

    /// "[Label](paramo1d://message/<64 hex>)" as a whole line.
    static func messageLink(_ line: String) -> (label: String, id: String)? {
        let text = line.trimmingCharacters(in: .whitespaces)
        let marker = "](paramo1d://message/"
        guard text.hasPrefix("["), text.hasSuffix(")"), let middle = text.range(of: marker) else { return nil }
        let label = String(text[text.index(after: text.startIndex)..<middle.lowerBound])
        let id = String(text[middle.upperBound..<text.index(before: text.endIndex)])
        guard !label.isEmpty, label.count <= 64, !label.contains("]"), id.count == 64,
              id.allSatisfy({ $0.isASCII && ($0.isNumber || ("a"..."f").contains($0)) }) else { return nil }
        return (label, id)
    }

    /// Message links inside a sentence are shown as their label. Every other link stays exactly as written.
    static func unlink(_ text: String) -> String {
        let marker = "](paramo1d://message/"
        var out = ""
        var rest = Substring(text)
        // Walk the text once; whatever isn't a well-formed message link is copied through unchanged.
        while let middle = rest.range(of: marker) {
            guard let open = rest[..<middle.lowerBound].lastIndex(of: "["),
                  let close = rest[middle.upperBound...].firstIndex(of: ")") else { break }
            if let link = messageLink(String(rest[open...close])) {
                out += rest[..<open]; out += link.label
            } else {
                out += rest[...close]
            }
            rest = rest[rest.index(after: close)...]
        }
        return out + rest
    }
}

/// Draws a chat message's text: a quote the sender included, a reaction, and their own words.
struct ChatTextView: View {
    let text: String
    /// On-device translation of the message body (build 52/248). nil shows the original only.
    var translation: String? = nil
    /// Sent by this person (a request card reads "sent").
    var outgoing: Bool = false
    /// On-device translation of the quoted text in a reply (build 58/254, owner: "the reply still shows untranslated").
    var quoteTranslation: String? = nil
    /// Tapping the quote shows the message it replies to (build 57/253). nil when that message isn't shown.
    var openQuote: (() -> Void)? = nil
    @State private var showOriginal = false
    var body: some View {
        // Build 58/254: private chat requests and acceptances show as a card, never as the raw invitation link.
        if let request = ChatRequest.parse(text) { ChatRequestCard(parsed: request, outgoing: outgoing) }
        else { message }
    }
    @ViewBuilder private var message: some View {
        let parts: ChatText.Parts = ChatText.parse(text)
        let reactedLine: String = Self.reactedLine(parts)
        let quoteLabel: String = Self.quoteLabel(parts)
        let showsQuote: Bool = parts.quote != nil || (parts.quoteAuthor != nil && parts.reaction == nil)
        let replyAuthor: String? = parts.reaction == nil ? parts.quoteAuthor : nil
        VStack(alignment: .leading, spacing: 8) {
            if let reaction = parts.reaction {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(reaction).font(.title2)
                    Text(reactedLine).font(Theme.subheadline).foregroundStyle(Theme.secondary)
                }
            }
            if showsQuote {
                VStack(alignment: .leading, spacing: 2) {
                    if let author = replyAuthor {
                        Text("Replying to " + author).font(Theme.caption2).foregroundStyle(Theme.mint)
                    }
                    if let quote = parts.quote {
                        Text(Self.shown(quote, translation: quoteTranslation, original: showOriginal)).font(Theme.caption).foregroundStyle(Theme.secondary).lineLimit(4).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, 10).padding(.vertical, 6).frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.secondary.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .contentShape(Rectangle())
                .onTapGesture { openQuote?() }
                .accessibilityLabel(quoteLabel)
                .accessibilityAddTraits(openQuote == nil ? [] : .isButton)
                .accessibilityHint(openQuote == nil ? "" : "Shows the message this replies to")
            }
            if !parts.body.isEmpty {
                Text(Self.shown(parts.body, translation: translation, original: showOriginal)).font(Theme.body).lineSpacing(4).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            if translation != nil || quoteTranslation != nil {
                // Build 57/253 (owner: "hard to hit its tiny"): a full-height, full-width tap area.
                Button { showOriginal.toggle() } label: {
                    Label(showOriginal ? "Show translation" : "Translated · Show original", systemImage: "translate")
                        .padding(.vertical, 10).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
                }.font(Theme.caption).foregroundStyle(Theme.secondary).buttonStyle(.plain)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    // Built outside the view body so the compiler checks each line quickly.
    static func shown(_ body: String, translation: String?, original: Bool) -> String {
        guard let translation, !original else { return body }
        return translation
    }
    static func reactedLine(_ parts: ChatText.Parts) -> String {
        if let author = parts.quoteAuthor { return "Reacted to " + author }
        return "Reacted"
    }
    static func quoteLabel(_ parts: ChatText.Parts) -> String {
        var label: String = "Quoted by the sender"
        if let author = parts.quoteAuthor { label += ", from " + author }
        if let quote = parts.quote { label += ": " + quote }
        return label
    }
}
