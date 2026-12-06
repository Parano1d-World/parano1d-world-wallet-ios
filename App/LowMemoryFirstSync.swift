import Foundation

/// Build 61/257 (owner: "only do this where needed, I don't want to break what works"): on devices with 3 GB of
/// memory or less (for example iPad 7th generation), the very first chain check is the app's memory peak. Until that
/// first check finishes, the app frees its artwork cache once and waits with the token/NFT refresh, so nothing else
/// competes for memory. Every other device, and every later check, behaves exactly as before.
enum LowMemoryFirstSync {
    static let limitBytes: UInt64 = 3_500_000_000
    static func isLow(_ bytes: UInt64 = ProcessInfo.processInfo.physicalMemory) -> Bool { bytes <= limitBytes }
    /// True only on a low-memory device, while the first chain check is running and nothing is verified yet.
    static func holds(running: Bool, verifiedHeight: UInt64?, memory: UInt64 = ProcessInfo.processInfo.physicalMemory) -> Bool {
        isLow(memory) && running && verifiedHeight == nil
    }
}
