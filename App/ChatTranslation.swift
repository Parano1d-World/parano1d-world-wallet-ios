import SwiftUI
import NaturalLanguage
#if canImport(Translation)
import Translation
#endif

/// Translate a chat message with Apple's on-device translator. The text is translated on this
/// iPhone (iOS downloads each language once); nothing is sent to Parano1d World or another service.
enum ChatTranslation {
    /// Settings → Chat and the chat's ⋯ menu (build 52): translate received messages automatically.
    static let autoKey = "chat.autoTranslate.v1"
    /// Automatic translation needs Apple's on-device translation API (iOS 18 or later).
    static var autoAvailable: Bool {
        #if canImport(Translation) && !targetEnvironment(macCatalyst)
        if #available(iOS 18.0, *) { return true }
        #endif
        return false
    }
    // Build 53: the system translation sheet was removed. It hands text to the phone's
    // default translation app (which can be Google). Chat now translates only with Apple's on-device API.
}

/// Translates received messages with Apple's on-device translator (iOS 18+). Text never leaves this iPhone
/// and doesn't go to the phone's default translation app. iOS asks once before downloading a language.
/// `texts` maps a message id to the text still to translate; each result goes to `done` (nil when the message
/// is already in the person's language or can't be translated, so it isn't tried again).
private struct ChatAutoTranslator: ViewModifier {
    let texts: [String: String]
    let done: (String, String?) -> Void
    let missing: (String) -> Void
    func body(content: Content) -> some View {
        #if canImport(Translation) && !targetEnvironment(macCatalyst)
        if #available(iOS 18.0, *) { content.modifier(ChatAutoTranslatorRunner(texts: texts, done: done, missing: missing)) } else { content }
        #else
        content
        #endif
    }
}

#if canImport(Translation) && !targetEnvironment(macCatalyst)
/// Build 56 (the "language could not be automatically detected" sheet kept popping up):
/// the source language is now worked out on this iPhone first, and the translator is only started with a known
/// language. Messages whose language can't be recognised, or that are already in the phone's language, are left
/// as they are. Chat never shows a translation sheet (no popups): only languages already
/// on the phone are used (iOS Settings → Apps → Translate → Downloaded Languages); others stay as written.
enum ChatLanguageGuess {
    /// The language of `text`, or nil when it is too short or too mixed to be sure.
    static func language(of text: String) -> String? {
        let letters = text.unicodeScalars.filter { CharacterSet.letters.contains($0) }.count
        guard letters >= 2 else { return nil }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        guard let best = recognizer.languageHypotheses(withMaximum: 1).first, best.value >= 0.6,
              best.key != .undetermined else { return nil }
        return best.key.rawValue
    }
    static func base(_ identifier: String) -> String {
        String(identifier.split(whereSeparator: { $0 == "-" || $0 == "_" }).first ?? Substring(identifier)).lowercased()
    }
    /// The phone's own language for the app.
    static var phone: String { Locale.preferredLanguages.first ?? "en" }
}

@available(iOS 18.0, *)
private struct ChatAutoTranslatorRunner: ViewModifier {
    let texts: [String: String]
    let done: (String, String?) -> Void
    /// A language seen in chat that iOS can translate but that isn't downloaded yet (tester feedback, iPad: no
    /// translations and no hint why). Chat shows one quiet row for it; nothing downloads until the person taps.
    let missing: (String) -> Void
    @State private var configuration: TranslationSession.Configuration?
    /// Messages waiting for the current language, and the languages still to do.
    @State private var batch: [(id: String, text: String)] = []
    @State private var queue: [(language: String, items: [(id: String, text: String)])] = []
    @State private var busy = false
    @State private var again = false
    private var keys: [String] { texts.keys.sorted() }
    func body(content: Content) -> some View {
        content
            .onAppear { start() }
            .onChange(of: keys) { _, _ in start() }
            .translationTask(configuration) { session in
                let items = batch
                for item in items {
                    do {
                        let response = try await session.translate(item.text)
                        let out = response.targetText.trimmingCharacters(in: .whitespacesAndNewlines)
                        done(item.id, (out.isEmpty || out == item.text) ? nil : out)
                    } catch {
                        done(item.id, nil)
                    }
                }
                await MainActor.run { next() }
            }
    }
    private func start() {
        guard !texts.isEmpty else { return }
        if busy { again = true; return }
        busy = true
        let work = texts
        Task { @MainActor in
            let phone = ChatLanguageGuess.phone
            let target = Locale.Language(identifier: phone)
            var groups: [String: [(id: String, text: String)]] = [:]
            for (id, text) in work.sorted(by: { $0.key < $1.key }) {
                guard let language = ChatLanguageGuess.language(of: text),
                      ChatLanguageGuess.base(language) != ChatLanguageGuess.base(phone) else { done(id, nil); continue }
                groups[language, default: []].append((id, text))
            }
            var ready: [(language: String, items: [(id: String, text: String)])] = []
            let availability = LanguageAvailability()
            for (language, items) in groups.sorted(by: { $0.key < $1.key }) {
                let status = await availability.status(from: Locale.Language(identifier: language), to: target)
                if status == .installed {
                    ready.append((language, items))
                } else {
                    if status == .supported { missing(ChatLanguageGuess.base(language)) }
                    for item in items { done(item.id, nil) }
                }
            }
            queue = ready
            next()
        }
    }
    @MainActor private func next() {
        guard !queue.isEmpty else {
            batch = []; busy = false
            if again { again = false; start() }
            return
        }
        let group = queue.removeFirst()
        batch = group.items
        let config = TranslationSession.Configuration(source: Locale.Language(identifier: group.language),
                                                      target: Locale.Language(identifier: ChatLanguageGuess.phone))
        if configuration == config { configuration?.invalidate() } else { configuration = config }
    }
}

/// Settings → Chat → Chat languages (build 57, no popups inside chat). Apple's download screen appears
/// only when the person taps Download here; chat itself never shows it.
@available(iOS 18.0, *)
struct ChatLanguagesRunner: View {
    static let choices: [(id: String, name: String)] = [
        ("ja","Japanese"),("zh-Hans","Chinese (Simplified)"),("zh-Hant","Chinese (Traditional)"),("ko","Korean"),
        ("es","Spanish"),("pt","Portuguese"),("fr","French"),("de","German"),("it","Italian"),("ru","Russian"),
        ("ar","Arabic"),("hi","Hindi"),("id","Indonesian"),("vi","Vietnamese"),("th","Thai"),("tr","Turkish"),
        ("en","English"),("nl","Dutch"),("pl","Polish"),("uk","Ukrainian")]
    @State private var status: [String: LanguageAvailability.Status] = [:]
    @State private var configuration: TranslationSession.Configuration?
    private var target: Locale.Language { Locale.Language(identifier: ChatLanguageGuess.phone) }
    var body: some View {
        Form {
            Section {
                ForEach(Self.choices.filter { ChatLanguageGuess.base($0.id) != ChatLanguageGuess.base(ChatLanguageGuess.phone) }, id: \.id) { lang in
                    HStack {
                        Text(lang.name)
                        Spacer()
                        switch status[lang.id] {
                        case .installed?: Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.mint)
                        case .supported?: Button("Download") { configuration = TranslationSession.Configuration(source: Locale.Language(identifier: lang.id), target: target) }
                        case .unsupported?: Text("Not available").font(Theme.caption).foregroundStyle(Theme.secondary)
                        default: ProgressView()
                        }
                    }
                }
            } footer: {
                Text(Device.say("Messages in these languages are translated on this iPhone. Downloaded languages are shared with Apple's Translate app and can be removed in iOS Settings → Apps → Translate."))
            }.themedRow()
        }
        .modifier(WalletSettingsSurface()).navigationTitle("Chat languages")
        .task { await refresh() }
        .translationTask(configuration) { session in
            try? await session.prepareTranslation()
            await refresh()
        }
    }
    private func refresh() async {
        let availability = LanguageAvailability()
        var next: [String: LanguageAvailability.Status] = [:]
        for lang in Self.choices { next[lang.id] = await availability.status(from: Locale.Language(identifier: lang.id), to: target) }
        await MainActor.run { status = next }
    }
}
#endif

struct ChatLanguagesView: View {
    var body: some View {
        #if canImport(Translation) && !targetEnvironment(macCatalyst)
        if #available(iOS 18.0, *) { ChatLanguagesRunner() } else { Text("Needs iOS 18 or later.") }
        #else
        Text("Not available on this device.")
        #endif
    }
}

/// One tap in chat: asks iOS to download the sender's language for chat translation. iOS shows its own download
/// prompt and downloads nothing without the person's OK; translation then runs on this device only.
private struct ChatLanguageDownloader: ViewModifier {
    @Binding var language: String?
    let finished: () -> Void
    func body(content: Content) -> some View {
        #if canImport(Translation) && !targetEnvironment(macCatalyst)
        if #available(iOS 18.0, *) { content.modifier(ChatLanguageDownloadRunner(language: $language, finished: finished)) } else { content }
        #else
        content
        #endif
    }
}

#if canImport(Translation) && !targetEnvironment(macCatalyst)
@available(iOS 18.0, *)
private struct ChatLanguageDownloadRunner: ViewModifier {
    @Binding var language: String?
    let finished: () -> Void
    @State private var configuration: TranslationSession.Configuration?
    func body(content: Content) -> some View {
        content
            .onChange(of: language) { _, lang in
                guard let lang else { return }
                let config = TranslationSession.Configuration(source: Locale.Language(identifier: lang),
                                                              target: Locale.Language(identifier: ChatLanguageGuess.phone))
                if configuration == config { configuration?.invalidate() } else { configuration = config }
            }
            .translationTask(configuration) { session in
                try? await session.prepareTranslation()
                await MainActor.run { language = nil; finished() }
            }
    }
}
#endif

extension View {
    /// Automatic on-device translation of the given messages (does nothing before iOS 18).
    func chatAutoTranslate(_ texts: [String: String], missing: @escaping (String) -> Void = { _ in },
                           done: @escaping (String, String?) -> Void) -> some View {
        modifier(ChatAutoTranslator(texts: texts, done: done, missing: missing))
    }
    /// Starts iOS's one-time download of `language` (a base code such as "en") when it is set; resets it after.
    func chatLanguageDownload(_ language: Binding<String?>, finished: @escaping () -> Void) -> some View {
        modifier(ChatLanguageDownloader(language: language, finished: finished))
    }
}
