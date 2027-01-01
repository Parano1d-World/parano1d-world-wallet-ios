#if canImport(ActivityKit) && !targetEnvironment(macCatalyst)
import ActivityKit
import Foundation

/// Lock Screen countdown (build 163). Shared by the app and its widgets. It names no vault, amount or address, because
/// anyone can see a locked phone. The words are sent in the phone's language by the app.
struct GuardianCountdownAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable { let title: String, detail: String, start: Date, end: Date, theft: Bool }
    let vault: String
}
#endif
