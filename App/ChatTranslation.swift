import SwiftUI
#if canImport(Translation)
import Translation
#endif

/// Translate a chat message with Apple's on-device translator. The text is translated on this
/// iPhone (iOS downloads each language once); nothing is sent to Parano1d World or another service.
enum ChatTranslation {
    /// Settings → Chat and the chat's ⋯ menu (build 52/248, owner 4 Dec): translate received messages automatically.
    static let autoKey = "chat.autoTranslate.v1"
    /// Automatic translation needs Apple's on-device translation API (iOS 18 or later).
    static var autoAvailable: Bool {
        #if canImport(Translation) && !targetEnvironment(macCatalyst)
        if #available(iOS 18.0, *) { return true }
        #endif
        return false
    }
    // Build 53/249 (owner 4 Dec): the system translation sheet was removed. It hands text to the phone's
    // default translation app (which can be Google). Chat now translates only with Apple's on-device API.
}

/// Translates received messages with Apple's on-device translator (iOS 18+). Text never leaves this iPhone
/// and doesn't go to the phone's default translation app. iOS asks once before downloading a language.
/// `texts` maps a message id to the text still to translate; each result goes to `done` (nil when the message
/// is already in the person's language or can't be translated, so it isn't tried again).
private struct ChatAutoTranslator: ViewModifier {
    let texts: [String: String]
    let done: (String, String?) -> Void
    func body(content: Content) -> some View {
        #if canImport(Translation) && !targetEnvironment(macCatalyst)
        if #available(iOS 18.0, *) { content.modifier(ChatAutoTranslatorRunner(texts: texts, done: done)) } else { content }
        #else
        content
        #endif
    }
}

#if canImport(Translation) && !targetEnvironment(macCatalyst)
@available(iOS 18.0, *)
private struct ChatAutoTranslatorRunner: ViewModifier {
    let texts: [String: String]
    let done: (String, String?) -> Void
    @State private var configuration: TranslationSession.Configuration?
    private var keys: [String] { texts.keys.sorted() }
    func body(content: Content) -> some View {
        content
            .onAppear { start() }
            .onChange(of: keys) { _, _ in start() }
            .translationTask(configuration) { session in
                // One message at a time, so each is detected on its own; any failure only skips that message.
                for (id, text) in texts.sorted(by: { $0.key < $1.key }) {
                    do {
                        let response = try await session.translate(text)
                        let out = response.targetText.trimmingCharacters(in: .whitespacesAndNewlines)
                        let same = response.sourceLanguage.minimalIdentifier == response.targetLanguage.minimalIdentifier
                        done(id, (same || out.isEmpty || out == text) ? nil : out)
                    } catch {
                        done(id, nil)
                    }
                }
            }
    }
    private func start() {
        guard !texts.isEmpty else { return }
        if configuration == nil { configuration = TranslationSession.Configuration() } else { configuration?.invalidate() }
    }
}
#endif

extension View {
    /// Automatic on-device translation of the given messages (does nothing before iOS 18).
    func chatAutoTranslate(_ texts: [String: String], done: @escaping (String, String?) -> Void) -> some View {
        modifier(ChatAutoTranslator(texts: texts, done: done))
    }
}
