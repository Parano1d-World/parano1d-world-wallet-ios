//! Reuse verified material on the wallet worker while binding every cache hit to bytes.
use crate::{artifacts, MatrixMode, VerifiedState, Verifier};
use anyhow::{ensure, Context, Result};
use sha2::{Digest, Sha512};
use std::{
    cell::RefCell,
    fs::File,
    io::Read,
    ops::{Deref, DerefMut},
    path::{Path, PathBuf},
    time::Instant,
};

type Fingerprint = [u8; 64];
fn add_file(hash: &mut Sha512, path: &Path, cap: u64, optional: bool) -> Result<()> {
    let file = match File::open(path) {
        Ok(file) => file,
        Err(e) if optional && e.kind() == std::io::ErrorKind::NotFound => {
            hash.update([0]);
            return Ok(());
        }
        Err(e) => return Err(e).with_context(|| format!("open {}", path.display())),
    };
    let length = file.metadata()?.len();
    ensure!(length <= cap, "Verification input exceeds cache byte limit");
    hash.update([1]);
    hash.update(length.to_le_bytes());
    let mut reader = file.take(cap + 1);
    let mut buffer = [0u8; 65536];
    let mut seen = 0u64;
    loop {
        crate::mobile_control::check()?;
        let count = reader.read(&mut buffer)?;
        if count == 0 {
            break;
        };
        seen += count as u64;
        ensure!(seen <= cap, "Verification input grew beyond cache limit");
        hash.update(&buffer[..count]);
    }
    ensure!(seen == length, "Verification input changed while reading");
    Ok(())
}
fn bundle_fingerprint(directory: &Path) -> Result<Fingerprint> {
    let mut hash = Sha512::new();
    hash.update(b"Paramo1d/verified-boundary/1\0");
    for (name, cap, optional) in [
        ("headers.bin", 8 * 1024 * 1024 * 1024, false),
        ("terminal.bin", 1_100_000, false),
        ("origin.bin", artifacts::MAX_ORIGIN_BYTES, false),
        ("current-origin.bin", artifacts::MAX_ORIGIN_BYTES, true),
    ] {
        hash.update((name.len() as u64).to_le_bytes());
        hash.update(name.as_bytes());
        add_file(&mut hash, &directory.join(name), cap, optional)?;
    }
    Ok(hash.finalize().into())
}
/// iOS 231: the last bundle any thread fully verified, bound to the SHA-512 of its exact bytes. Payment review runs
/// off the chain-check thread at times; a hit here re-hashes the files instead of re-verifying the whole proof again.
static SHARED: std::sync::Mutex<Option<(PathBuf, Fingerprint, VerifiedState)>> = std::sync::Mutex::new(None);
/// The verified state for `bundle` if these exact bytes were already fully verified in this process.
pub(crate) fn shared_verified(bundle: &Path) -> Result<Option<VerifiedState>> {
    let start = Instant::now();
    let path = bundle.canonicalize()?;
    let known = SHARED.lock().unwrap_or_else(|e| e.into_inner()).clone();
    if let Some((known_path, digest, state)) = known {
        if known_path == path {
            if bundle_fingerprint(&path)? != digest { return Ok(None); }
            return Ok(Some(state.reused(start.elapsed().as_millis())));
        }
    }
    // iOS 237: not verified in this process yet. If this phone sealed a completed verification of these exact bytes
    // earlier (see `write_seal`), and the seal checks out, the result stands without verifying the same proof again.
    if let Some((digest, state)) = read_seal(&path) {
        if bundle_fingerprint(&path)? == digest {
            *SHARED.lock().unwrap_or_else(|e| e.into_inner()) = Some((path, digest, state.clone()));
            return Ok(Some(state.reused(start.elapsed().as_millis())));
        }
    }
    Ok(None)
}

// MARK: Sealed record of a completed verification (iOS 237)
//
// Owner, 2 Dec: "it seems like that data is short saved; if it syncs it should be reused… speed but not at the cost of
// security, reliability or privacy." After the app is closed, the fact that this phone already verified its saved chain
// proof was lost, so the first step that needed it verified the same saved proof again (about 15 s).
//
// After every completed full verification a small record is written next to the verified files: the SHA-512 of those
// exact files, the verified result, and an HMAC-SHA256 over both. The HMAC key never touches the disk here: the app
// keeps it in the device Keychain (this device only) and derives a different key for every app build, so a record
// written by an older build is never accepted by a newer one. On a later launch the record is accepted only when
//   1. a key was supplied, 2. the HMAC is valid, and 3. the files on disk still hash to the sealed fingerprint.
// Anything else (no key, no record, a changed byte anywhere, another build) verifies in full exactly as before.
// No proof is skipped that this phone did not itself complete; nothing is sent anywhere.
const SEAL_FILE: &str = "verified.seal";
const SEAL_DOMAIN: &[u8] = b"Paramo1d/verified-seal/1\0";
static SEAL_KEY: std::sync::Mutex<Option<[u8; 32]>> = std::sync::Mutex::new(None);
/// Supplies (or clears) the key for sealed verification records. Without a key no record is written or accepted.
pub(crate) fn set_seal_key(key: Option<[u8; 32]>) {
    *SEAL_KEY.lock().unwrap_or_else(|e| e.into_inner()) = key;
}
fn seal_key() -> Option<[u8; 32]> {
    *SEAL_KEY.lock().unwrap_or_else(|e| e.into_inner())
}
fn seal_mac(key: &[u8; 32], digest: &Fingerprint, state: &[u8]) -> Option<hmac::Hmac<sha2::Sha256>> {
    use hmac::Mac;
    let mut mac = <hmac::Hmac<sha2::Sha256> as Mac>::new_from_slice(key).ok()?;
    mac.update(SEAL_DOMAIN);
    mac.update(digest);
    mac.update(&(state.len() as u64).to_le_bytes());
    mac.update(state);
    Some(mac)
}
/// Best effort: a record that can't be written only means the next launch verifies in full.
fn write_seal(directory: &Path, digest: &Fingerprint, state: &VerifiedState) {
    use hmac::Mac;
    let Some(key) = seal_key() else { return };
    let Ok(encoded) = serde_json::to_vec(state) else { return };
    let Some(mac) = seal_mac(&key, digest, &encoded) else { return };
    let record = serde_json::json!({"version":1,"fingerprint":hex::encode(digest),
        "state":hex::encode(&encoded),"mac":hex::encode(mac.finalize().into_bytes())});
    let Ok(bytes) = serde_json::to_vec(&record) else { return };
    let temporary = directory.join("verified.seal.next");
    let written = (|| -> std::io::Result<()> {
        use std::io::Write;
        let mut file = File::create(&temporary)?;
        file.write_all(&bytes)?;
        file.sync_all()?;
        std::fs::rename(&temporary, directory.join(SEAL_FILE))
    })();
    if written.is_err() { let _ = std::fs::remove_file(&temporary); }
}
fn read_seal(directory: &Path) -> Option<(Fingerprint, VerifiedState)> {
    use hmac::Mac;
    let key = seal_key()?;
    let bytes = artifacts::read_bounded(&directory.join(SEAL_FILE), 64 * 1024).ok()?;
    let record: serde_json::Value = serde_json::from_slice(&bytes).ok()?;
    if record["version"] != 1 { return None; }
    let digest: Fingerprint = hex::decode(record["fingerprint"].as_str()?).ok()?.try_into().ok()?;
    let encoded = hex::decode(record["state"].as_str()?).ok()?;
    let tag = hex::decode(record["mac"].as_str()?).ok()?;
    // Constant-time comparison; a record with a wrong or missing tag is ignored.
    seal_mac(&key, &digest, &encoded)?.verify_slice(&tag).ok()?;
    let state: VerifiedState = serde_json::from_slice(&encoded).ok()?;
    Some((digest, state))
}
struct Cached {
    path: PathBuf,
    digest: Fingerprint,
    state: VerifiedState,
}
pub(crate) struct Session {
    artifacts: PathBuf,
    verifier: Verifier,
    last: Option<Cached>,
}
impl Deref for Session {
    type Target = Verifier;
    fn deref(&self) -> &Verifier {
        &self.verifier
    }
}
impl DerefMut for Session {
    fn deref_mut(&mut self) -> &mut Verifier {
        &mut self.verifier
    }
}
impl Session {
    fn cached_bundle(&self, bundle: &Path) -> Result<Option<VerifiedState>> {
        let start = Instant::now();
        if let Some(cached) = &self.last {
            let path = bundle.canonicalize()?;
            if cached.path == path
                && self.verifier.cached_state_is_current(&cached.state)
                && cached.digest == bundle_fingerprint(&path)?
            {
                return Ok(Some(
                    cached.state.clone().reused(start.elapsed().as_millis()),
                ));
            }
        }
        Ok(None)
    }
    pub fn prepare_resume(&mut self, bundle: &Path) -> Result<(u64, Option<VerifiedState>)> {
        if let Some(state) = self.cached_bundle(bundle)? {
            return Ok((state.height(), Some(state)));
        }
        if let Some(headers) = self.verifier.prepare_resume_headers(bundle)? {
            self.last = None;
            return Ok((headers.height, None));
        }
        let state = self.verify_bundle(bundle)?;
        Ok((state.height(), Some(state)))
    }
    /// See `Verifier::verify_independent`. The session's cached result is left as it was.
    pub(crate) fn verify_independent(&mut self, bundle: &Path) -> Result<(VerifiedState, crate::headers::CheckedHeaders)> {
        self.verifier.verify_independent(bundle)
    }
    pub fn discard_resume_headers(&mut self) -> bool {
        let discarded = self.verifier.discard_resume_headers();
        if discarded {
            self.last = None;
        }
        discarded
    }
    pub fn verify_bundle(&mut self, bundle: &Path) -> Result<VerifiedState> {
        let start = Instant::now();
        let path = bundle.canonicalize()?;
        let digest = bundle_fingerprint(&path)?;
        if let Some(cached) = &self.last {
            if cached.path == path
                && self.verifier.cached_state_is_current(&cached.state)
                && cached.digest == digest
            {
                return Ok(cached.state.clone().reused(start.elapsed().as_millis()));
            }
        }
        // Runtime metadata was authenticated against the compiled release pins
        // when this session opened. MatrixSource authenticates every consumed
        // span against that runtime, including spans read after a file changes.
        let state = self.verifier.verify_bundle(&path)?;
        ensure!(
            bundle_fingerprint(&path)? == digest,
            "Verification bundle changed during verification"
        );
        *SHARED.lock().unwrap_or_else(|e| e.into_inner()) = Some((path.clone(), digest, state.clone()));
        write_seal(&path, &digest, &state);
        self.last = Some(Cached {
            path,
            digest,
            state: state.clone(),
        });
        Ok(state)
    }
}
thread_local! {static SESSION:RefCell<Option<Session>>=const{RefCell::new(None)};}
pub(crate) fn with<T>(artifacts: &Path, work: impl FnOnce(&mut Session) -> Result<T>) -> Result<T> {
    let path = artifacts.canonicalize()?;
    SESSION.with(|slot| {
        let mut slot = slot
            .try_borrow_mut()
            .map_err(|_| anyhow::anyhow!("Verification is already in progress"))?;
        if !slot.as_ref().is_some_and(|s| s.artifacts == path) {
            *slot = None;
            *slot = Some(Session {
                verifier: Verifier::open(&path, MatrixMode::Streaming)?,
                artifacts: path,
                last: None,
            });
        }
        work(slot.as_mut().expect("initialized verification session"))
    })
}
pub(crate) fn verify(artifacts: &Path, bundle: &Path) -> Result<VerifiedState> {
    with(artifacts, |s| s.verify_bundle(bundle))
}
pub(crate) fn header(
    artifacts: &Path,
    bundle: &Path,
    height: u64,
) -> Result<noid_chain::BlockHeader> {
    // iOS 236 (owner: "NFT sync is pretty slow"): token/NFT, market, collection and listing reads each run on their own
    // short-lived thread, so each one opened a new verifier and re-verified the whole chain proof before reading one
    // header. When these exact bundle bytes (SHA-512 over headers, terminal and origin) were already fully verified in
    // this process, read the header from that same verified file instead, and confirm the bytes are still unchanged
    // after the read. Anything else (no match, height past the verified tip, a changed file) verifies in full as before.
    if let Ok(Some(state)) = shared_verified(bundle) {
        if height <= state.height() {
            let mut file = std::fs::File::open(bundle.join("headers.bin"))?;
            let tip = crate::headers::read_header(&mut file, state.height())?;
            let header = crate::headers::read_header(&mut file, height)?;
            if hex::encode(noid_chain::block_header::block_id(&tip)) == state.block_hash().to_string()
                && shared_verified(bundle)?.is_some()
            {
                return Ok(header);
            }
        }
    }
    with(artifacts, |s| {
        s.verify_bundle(bundle)?;
        s.checked_header(height)
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    /// One test, because the seal key and the shared cache are process-wide.
    #[test]
    fn sealed_verification_is_accepted_only_for_the_same_bytes_and_key() {
        let make = || {
            let dir = tempfile::tempdir().unwrap();
            for name in ["headers.bin", "terminal.bin", "origin.bin"] {
                std::fs::write(dir.path().join(name), [1, 2, 3]).unwrap();
            }
            dir
        };
        let state = VerifiedState::for_tests(7);
        // No key: nothing is written and nothing is accepted.
        set_seal_key(None);
        let dir = make();
        let path = dir.path().canonicalize().unwrap();
        let digest = bundle_fingerprint(&path).unwrap();
        write_seal(&path, &digest, &state);
        assert!(!path.join(SEAL_FILE).exists());
        assert!(shared_verified(&path).unwrap().is_none());
        // With a key: written, and accepted for the same bytes.
        set_seal_key(Some([9; 32]));
        write_seal(&path, &digest, &state);
        assert!(path.join(SEAL_FILE).exists());
        let restored = shared_verified(&path).unwrap().expect("sealed result");
        assert_eq!(restored.height(), 7);
        assert!(restored.reused_verification());
        // Another key (another app build or another phone): ignored.
        let dir = make();
        let path = dir.path().canonicalize().unwrap();
        let digest = bundle_fingerprint(&path).unwrap();
        write_seal(&path, &digest, &state);
        set_seal_key(Some([8; 32]));
        assert!(shared_verified(&path).unwrap().is_none());
        set_seal_key(Some([9; 32]));
        // A changed verified file: ignored, even with a valid seal.
        std::fs::write(path.join("terminal.bin"), [1, 2, 4]).unwrap();
        assert!(shared_verified(&path).unwrap().is_none());
        std::fs::write(path.join("terminal.bin"), [1, 2, 3]).unwrap();
        // A changed record (height 7 -> 8 inside the sealed state): ignored.
        let text = std::fs::read_to_string(path.join(SEAL_FILE)).unwrap();
        let mut record: serde_json::Value = serde_json::from_str(&text).unwrap();
        let mut inner = hex::decode(record["state"].as_str().unwrap()).unwrap();
        let at = inner.windows(10).position(|w| w == b"\"height\":7").unwrap();
        inner[at + 9] = b'8';
        record["state"] = serde_json::json!(hex::encode(&inner));
        std::fs::write(path.join(SEAL_FILE), serde_json::to_vec(&record).unwrap()).unwrap();
        assert!(shared_verified(&path).unwrap().is_none());
        // An unreadable record: ignored.
        std::fs::write(path.join(SEAL_FILE), b"not json").unwrap();
        assert!(shared_verified(&path).unwrap().is_none());
        set_seal_key(None);
    }
    #[test]
    fn cache_identity_changes_when_proof_inputs_change() {
        let dir = tempfile::tempdir().unwrap();
        for name in ["headers.bin", "terminal.bin", "origin.bin"] {
            std::fs::write(dir.path().join(name), [1, 2, 3]).unwrap();
        }
        let before = bundle_fingerprint(dir.path()).unwrap();
        std::fs::write(dir.path().join("terminal.bin"), [1, 2, 4]).unwrap();
        assert_ne!(before, bundle_fingerprint(dir.path()).unwrap());
        std::fs::write(dir.path().join("terminal.bin"), [1, 2, 3]).unwrap();
        assert_eq!(before, bundle_fingerprint(dir.path()).unwrap());
        std::fs::write(dir.path().join("current-origin.bin"), [1]).unwrap();
        assert_ne!(before, bundle_fingerprint(dir.path()).unwrap());
    }
    #[test]
    #[ignore = "requires a prepared public artifact directory and verified mainnet bundle"]
    fn a_modified_real_bundle_cannot_reuse_the_verified_result() {
        let artifacts = PathBuf::from(std::env::var("PARAMO1D_TEST_ARTIFACTS").unwrap());
        let source = PathBuf::from(std::env::var("PARAMO1D_TEST_BUNDLE").unwrap());
        let dir = tempfile::tempdir().unwrap();
        for item in std::fs::read_dir(source).unwrap() {
            let item = item.unwrap();
            if item.file_type().unwrap().is_file() {
                std::fs::copy(item.path(), dir.path().join(item.file_name())).unwrap();
            }
        }
        let first = verify(&artifacts, dir.path()).unwrap();
        let second = verify(&artifacts, dir.path()).unwrap();
        assert_eq!(first.height(), second.height());
        assert!(second.reused_verification());
        let path = dir.path().join("terminal.bin");
        let mut bytes = std::fs::read(&path).unwrap();
        bytes[0] ^= 1;
        std::fs::write(&path, bytes).unwrap();
        assert!(verify(&artifacts, dir.path()).is_err());
    }
    #[test]
    #[ignore = "requires two public mainnet bundles and prepared verification parameters"]
    fn a_fresh_proof_replaces_an_unusable_saved_terminal() {
        let artifacts = PathBuf::from(std::env::var("PARAMO1D_TEST_ARTIFACTS").unwrap());
        let old_source = PathBuf::from(std::env::var("PARAMO1D_TEST_PREVIOUS_BUNDLE").unwrap());
        let source = PathBuf::from(std::env::var("PARAMO1D_TEST_BUNDLE").unwrap());
        let reference: serde_json::Value = serde_json::from_slice(
            &std::fs::read(std::env::var("PARAMO1D_TEST_REFERENCE").unwrap()).unwrap(),
        )
        .unwrap();
        let directory = tempfile::tempdir().unwrap();
        let old = directory.path().join("old");
        let changed = directory.path().join("changed");
        for (input, output) in [(&old_source, &old), (&source, &changed)] {
            std::fs::create_dir(output).unwrap();
            for name in [
                "headers.bin",
                "terminal.bin",
                "origin.bin",
                "current-origin.bin",
            ] {
                if input.join(name).is_file() {
                    std::fs::copy(input.join(name), output.join(name)).unwrap();
                }
            }
            let path = output.join("terminal.bin");
            let mut bytes = std::fs::read(&path).unwrap();
            bytes[0] ^= 1;
            std::fs::write(path, bytes).unwrap();
        }
        let mut session = Session {
            artifacts: artifacts.canonicalize().unwrap(),
            verifier: Verifier::open(&artifacts, MatrixMode::Streaming).unwrap(),
            last: None,
        };
        let (old_height, state) = session.prepare_resume(&old).unwrap();
        assert!(state.is_none());
        assert!(session.verify_bundle(&old).is_err());
        assert!(session.verify_bundle(&changed).is_err());
        assert!(session.discard_resume_headers());
        assert!(!session.discard_resume_headers());
        assert!(session.prepare_resume(&old).unwrap().1.is_none());
        let fresh = session.verify_bundle(&source).unwrap();
        assert!(fresh.height() > old_height);
        assert_eq!(
            fresh.height(),
            reference["verified"]["height"].as_u64().unwrap()
        );
        assert_eq!(
            fresh.block_hash(),
            reference["verified"]["block_hash"].as_str().unwrap()
        );
        assert_eq!(
            fresh.state_root(),
            reference["verified"]["state_root"].as_str().unwrap()
        );
        assert!(!session.discard_resume_headers());
        let cached = session.prepare_resume(&source).unwrap().1.unwrap();
        assert!(cached.reused_verification());
    }
}
