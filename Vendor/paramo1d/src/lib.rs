pub mod api;
pub mod artifacts;
pub mod collector;
pub mod courier_api;
pub mod headers;
pub mod matrix_store;
pub mod mobile;
mod mobile_state;
mod mobile_control;
mod mobile_wallet;
mod network_route;
mod peer_wallet;
mod peer_wallet_view;
mod qr;
pub mod rpc;
mod verifier_session;
pub mod verify;
mod wallet_checkpoint;

pub use artifacts::MatrixMode;
pub use verify::{verify_bundle, VerifiedState, Verifier};

/// iOS 237: supplies (or clears) the key for sealed verification records (see `verifier_session`). Without a key
/// no record is written or accepted, and every launch verifies its saved proof in full as before.
pub fn set_verified_seal_key(key: Option<[u8; 32]>) {
    verifier_session::set_seal_key(key);
}
/// iOS 239 (owner: token and NFT reads waited 5 to 37 s for a chain check to finish): the installed asset State
/// database may be open only once in this process. Every place that opens it holds this guard for exactly as long as
/// the database is open, so a chain check and a token/NFT read take turns per database use instead of per whole
/// operation. Taking it again on the same thread is a no-op (never a deadlock). Never hold it across an `.await`.
pub struct NativeStateGuard(Option<std::sync::MutexGuard<'static, ()>>);
static NATIVE_STATE: std::sync::Mutex<()> = std::sync::Mutex::new(());
thread_local! { static NATIVE_STATE_HELD: std::cell::Cell<u32> = const { std::cell::Cell::new(0) }; }
pub fn native_state_guard() -> NativeStateGuard {
    let depth = NATIVE_STATE_HELD.with(|held| { let depth = held.get(); held.set(depth + 1); depth });
    NativeStateGuard(if depth > 0 { None } else { Some(NATIVE_STATE.lock().unwrap_or_else(|e| e.into_inner())) })
}
impl Drop for NativeStateGuard {
    fn drop(&mut self) {
        NATIVE_STATE_HELD.with(|held| held.set(held.get().saturating_sub(1)));
    }
}
/// iOS 236: the verified state for `bundle` when these exact bytes (SHA-512 over headers, terminal and origin) were
/// already fully verified in this process. Never runs a verification; `None` means "verify in the usual way".
pub fn verified_in_process(bundle: &std::path::Path) -> Option<VerifiedState> {
    verifier_session::shared_verified(bundle).ok().flatten()
}
/// The same checks as [`verify_bundle`], but reusing this thread's open verifier (and its result
/// for a bundle whose bytes haven't changed) instead of reopening the verifier for every call.
/// On the phone's node worker this turns a repeat check of the accepted boundary into a hash of
/// its files. If the session can't be used (busy, or a different chain history), it falls back
/// to a full fresh verification, so the answer is never weaker than `verify_bundle`'s.
pub fn verify_bundle_reusing(
    artifact_directory: &std::path::Path,
    bundle: &std::path::Path,
) -> anyhow::Result<VerifiedState> {
    if let Ok(Some(state)) = verifier_session::shared_verified(bundle) {
        return Ok(state);
    }
    verifier_session::verify(artifact_directory, bundle)
        .or_else(|_| verify_bundle(artifact_directory, bundle, MatrixMode::Streaming))
}

pub fn ensure_verification_hardware() -> anyhow::Result<()> {
    #[cfg(all(target_os = "android", target_arch = "aarch64"))]
    {
        // Read the OS capabilities even when target-feature makes Rust's
        // feature-detection macros assume the static compilation contract.
        unsafe extern "C" {
            fn getauxval(kind: usize) -> usize;
        }
        const REQUIRED: usize = (1 << 1) | (1 << 3) | (1 << 4);
        let capabilities = unsafe { getauxval(16) };
        anyhow::ensure!(
            capabilities & REQUIRED == REQUIRED,
            "This device needs ARM NEON, AES and PMULL for Paramo1d verification"
        );
    }
    noid_core::cpu::ensure_production_hardware()?;
    Ok(())
}

pub fn available_workers() -> usize {
    std::thread::available_parallelism().map_or(1, usize::from)
}

pub fn resolve_workers(requested: Option<usize>) -> anyhow::Result<usize> {
    let available = available_workers();
    let workers = requested.unwrap_or(available);
    anyhow::ensure!(
        workers > 0 && workers <= available,
        "verification worker count must be 1 through {available}"
    );
    Ok(workers)
}

/// iOS: direct submission of identical signed bytes to mainnet peers
/// (upstream's Paranoid-mode broadcast). A peer delivery is a relay hint only.
pub fn peer_broadcast(artifact_directory: &std::path::Path, intent: Vec<u8>, txid: &str) -> anyhow::Result<serde_json::Value> {
    let args = serde_json::json!({"artifacts": artifact_directory.to_string_lossy()});
    peer_wallet::broadcast(&args, intent, txid)
}

/// iOS: pending-transaction claims and an estimated relay fee floor from peers.
pub fn peer_mempool_snapshot(artifact_directory: &std::path::Path) -> anyhow::Result<serde_json::Value> {
    let args = serde_json::json!({"artifacts": artifact_directory.to_string_lossy()});
    peer_wallet::mempool_snapshot(&args)
}

/// iOS Paranoid mode: the wallet's slots and the header they were proven at,
/// fetched and verified over mainnet P2P with zero RPC (upstream `fetch_wallet`).
/// `args` needs `artifacts` and `data_dir`; runs a device node sync first.
pub fn peer_wallet_slots(
    args: &serde_json::Value,
    address: noid_poseidon2b::primitives::Address,
) -> anyhow::Result<(noid_chain::BlockHeader, std::collections::BTreeMap<u32, noid_chain::fri_state::SlotValue>)> {
    peer_wallet::with_policy(true, || {
        let view = peer_wallet::fetch_wallet(args, address)?;
        Ok((view.header, view.slots))
    })
}

#[cfg(test)]
mod native_state_guard_tests {
    /// iOS 239: one database user at a time across threads; taking the guard again on the same thread never blocks.
    #[test]
    fn native_state_guard_takes_turns_across_threads_and_nests_on_one() {
        use std::sync::atomic::{AtomicBool, Ordering};
        static INSIDE: AtomicBool = AtomicBool::new(false);
        let outer = super::native_state_guard();
        let inner = super::native_state_guard();
        drop(inner);
        INSIDE.store(true, Ordering::SeqCst);
        let other = std::thread::spawn(|| {
            let _guard = super::native_state_guard();
            assert!(!INSIDE.load(Ordering::SeqCst), "second thread entered while the first held the guard");
        });
        std::thread::sleep(std::time::Duration::from_millis(150));
        INSIDE.store(false, Ordering::SeqCst);
        drop(outer);
        other.join().expect("guard thread");
        let _again = super::native_state_guard();
    }
}
