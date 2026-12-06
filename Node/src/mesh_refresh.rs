//! Mesh chain refresh (iOS 68 / 264; owner, 6 Dec 2026: "I do want you to build the mesh upgrade").
//!
//! An offline phone whose saved data is from an earlier payment period gets a newer verified chain point and fresh
//! proofs of its own coins from a nearby online phone over Bluetooth. The nearby phone is only a courier: everything
//! it brings is checked here exactly as if it came from mainnet peers.
//! - Headers: the requester keeps its own saved headers up to a finalized height it names, and appends the courier's
//!   headers after it. The whole chain is then verified by the same verifier as a peer download (header work, fork
//!   certificate, recursive State proof). Headers that don't continue the requester's own chain fail that check.
//! - Coins: each slot proof is checked against the State root of a header in that verified chain, and must be from the
//!   current payment period. A courier can leave coins out (as any node can); it can't add or change one.
//! - Install: built in a staging folder, verified, then made current by one atomic rename of `accepted.json`.
//!   Anything wrong is discarded whole and the old data stays.
//! No keys or secrets are accepted or produced here; the courier file holds public chain data and one public address.
use anyhow::{bail, ensure, Context, Result};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::{fs::{self, File}, io::{Read, Seek, SeekFrom, Write}, path::{Path, PathBuf}};

pub const MAGIC: &[u8; 8] = b"P1MESH1\n";
/// Largest courier file (Bluetooth carries it; about a minute at typical speeds).
pub const MAX_COURIER_BYTES: usize = 6 * 1024 * 1024;
const HEADER_BYTES: u64 = 212;
/// The requester names a header at least this far below its tip, so a short reorganization can't break the overlap.
pub const FINALITY: u64 = 18;
const FILES: [&str; 4] = ["terminal.bin", "origin-key.bin", "origin.bin", "current-origin.bin"];

fn data_dir(args: &Value) -> Result<PathBuf> {
    Ok(PathBuf::from(args["data_dir"].as_str().context("Missing device node directory")?))
}
fn accepted_height(directory: &Path) -> Result<u64> {
    let bytes = paramo1d::artifacts::read_bounded(&directory.join("accepted.json"), 1024 * 1024)?;
    let saved: Value = serde_json::from_slice(&bytes)?;
    saved["verified"]["height"].as_u64().context("This phone has no verified chain yet. Go online once first.")
}
fn sha(bytes: &[u8]) -> String { hex::encode(Sha256::digest(bytes)) }
fn write_atomic(path: &Path, bytes: &[u8]) -> Result<()> {
    let temp = path.with_extension("next");
    let mut file = File::create(&temp)?;
    file.write_all(bytes)?;
    file.sync_all()?;
    fs::rename(&temp, path)?;
    if let Some(parent) = path.parent() { File::open(parent)?.sync_all()?; }
    Ok(())
}

/// Requester: what to ask a nearby phone for (public chain facts only).
pub fn request_info(args: &Value) -> Result<Value> {
    let directory = data_dir(args)?;
    let bundle = paramo1d::courier_api::accepted_bundle(&directory)?;
    let tip = accepted_height(&directory)?;
    ensure!(tip > FINALITY, "This phone has no verified chain yet. Go online once first.");
    let have = tip - FINALITY;
    let mut headers = File::open(bundle.join("headers.bin"))?;
    let header = paramo1d::headers::read_header(&mut headers, have)?;
    let origin_key = fs::read(bundle.join("origin-key.bin")).map(hex::encode).unwrap_or_default();
    Ok(json!({"tip_height":tip,"have_height":have,"have_hash":hex::encode(noid_chain::block_header::block_id(&header)),"origin_key":origin_key}))
}

/// Helper (online phone): packs its own verified chain point after the requester's `have_height`, plus slot proofs of
/// the requester's coins at a height inside that chain. Called only when the helper's owner turned helping on.
pub fn export(args: &Value) -> Result<Value> {
    let owner = args["owner"].as_str().context("Missing wallet address")?;
    let address = noid_poseidon2b::primitives::Address::parse(owner).map_err(|_| anyhow::anyhow!("Invalid wallet address"))?;
    ensure!(address.to_bech32() == owner, "Noncanonical wallet address");
    let have = args["have_height"].as_u64().context("Missing requester height")?;
    let have_hash = args["have_hash"].as_str().context("Missing requester header")?;
    ensure!(have_hash.len() == 64 && have_hash.bytes().all(|b| b.is_ascii_hexdigit()), "Invalid requester header");
    let their_origin = args["origin_key"].as_str().unwrap_or("");
    let out = PathBuf::from(args["out_path"].as_str().context("Missing output path")?);
    let directory = data_dir(args)?;
    let artifacts = args["artifacts"].as_str().context("Missing verification parameters")?;
    let sync_request = serde_json::to_vec(&json!({"op":"sync_once","artifacts":artifacts,"data_dir":directory}))?;
    let mut tries = 0;
    let (bundle, height, proofs) = loop {
        tries += 1;
        let sync = paramo1d::courier_api::execute(&sync_request);
        ensure!(sync["ok"] == true, "This phone couldn't check the chain: {}", sync["error"].as_str().unwrap_or("sync failed"));
        let height = sync["result"]["verified"]["height"].as_u64().context("Missing verified height")?;
        let bundle = paramo1d::courier_api::accepted_bundle(&directory)?;
        let proofs = crate::balance::endpoints().into_iter()
            .find_map(|endpoint| crate::balance::discover_with(&endpoint, owner, true).ok())
            .map(|(_, proofs)| proofs).context("No node answered for that wallet's coins")?;
        let at = proofs.first().map(|p| p.height).context("That wallet has no coins to refresh")?;
        if at <= height { break (bundle, height, proofs); }
        ensure!(tries < 2, "The node is ahead of this phone's verified chain; try again in a moment");
    };
    ensure!(height > have + FINALITY, "This phone isn't ahead of the nearby phone. Nothing to send.");
    let epoch = noid_chain::consensus::tx_epoch_anchor_height_for_child(height + 1);
    ensure!(proofs[0].height >= epoch, "The coin proofs are from an earlier payment period; try again in a moment");
    let mut headers = File::open(bundle.join("headers.bin"))?;
    let shared = paramo1d::headers::read_header(&mut headers, have)?;
    ensure!(hex::encode(noid_chain::block_header::block_id(&shared)) == have_hash,
        "The nearby phone's saved chain differs from this one. It needs to go online to refresh.");
    let first = have + 1;
    let count = height + 1 - first;
    let mut header_bytes = vec![0u8; (count * HEADER_BYTES) as usize];
    headers.seek(SeekFrom::Start(first * HEADER_BYTES))?;
    headers.read_exact(&mut header_bytes)?;
    let mut files = vec![("headers".to_owned(), header_bytes)];
    let origin_key = fs::read(bundle.join("origin-key.bin")).context("Saved chain is missing its origin key")?;
    let same_origin = hex::encode(&origin_key) == their_origin;
    for name in FILES {
        let path = bundle.join(name);
        if !path.is_file() { continue; }
        if same_origin && (name == "origin.bin" || name == "current-origin.bin") { continue; }
        files.push((name.to_owned(), fs::read(&path)?));
    }
    let manifest = json!({"v":1,"type":"mesh_refresh","owner":owner,"height":height,"have_height":have,
        "files":files.iter().map(|(name,bytes)|json!({"name":name,"bytes":bytes.len(),"sha256":sha(bytes)})).collect::<Vec<_>>(),
        "proofs":serde_json::to_value(&proofs)?});
    let manifest = serde_json::to_vec(&manifest)?;
    let total = 12 + manifest.len() + files.iter().map(|(_, b)| b.len()).sum::<usize>();
    ensure!(total <= MAX_COURIER_BYTES, "The update is too large for Bluetooth ({} MB). The other phone needs to go online.", total / (1024 * 1024) + 1);
    let mut container = Vec::with_capacity(total);
    container.extend_from_slice(MAGIC);
    container.extend_from_slice(&(manifest.len() as u32).to_be_bytes());
    container.extend_from_slice(&manifest);
    for (_, bytes) in &files { container.extend_from_slice(bytes); }
    write_atomic(&out, &container)?;
    Ok(json!({"path":out,"bytes":container.len(),"height":height,"sha256":sha(&container)}))
}

pub struct Courier { pub manifest: Value, pub files: Vec<(String, Vec<u8>)> }

/// Parses and checks a courier file's structure and hashes. Nothing here is trusted yet.
pub fn parse(bytes: &[u8]) -> Result<Courier> {
    ensure!(bytes.len() <= MAX_COURIER_BYTES && bytes.len() > 12 && &bytes[..8] == MAGIC, "That isn't a chain update from a Parano1d wallet");
    let length = u32::from_be_bytes(bytes[8..12].try_into().unwrap()) as usize;
    ensure!(length <= 2 * 1024 * 1024 && 12 + length <= bytes.len(), "The chain update is damaged");
    let manifest: Value = serde_json::from_slice(&bytes[12..12 + length]).context("The chain update is damaged")?;
    ensure!(manifest["v"] == 1 && manifest["type"] == "mesh_refresh", "This chain update needs a newer version of the app");
    let list = manifest["files"].as_array().context("The chain update is damaged")?;
    ensure!(!list.is_empty() && list.len() <= 5, "The chain update is damaged");
    let mut offset = 12 + length;
    let mut files: Vec<(String, Vec<u8>)> = Vec::new();
    for entry in list {
        let name = entry["name"].as_str().context("The chain update is damaged")?;
        ensure!(name == "headers" || FILES.contains(&name), "The chain update holds an unexpected file");
        ensure!(files.iter().all(|(n, _)| n != name), "The chain update repeats a file");
        let size = entry["bytes"].as_u64().context("The chain update is damaged")? as usize;
        ensure!(size <= MAX_COURIER_BYTES && offset + size <= bytes.len(), "The chain update is damaged");
        let body = bytes[offset..offset + size].to_vec();
        ensure!(entry["sha256"].as_str() == Some(sha(&body).as_str()), "Part of the chain update was damaged in transfer. Try again.");
        offset += size;
        files.push((name.to_owned(), body));
    }
    ensure!(offset == bytes.len(), "The chain update has extra bytes");
    ensure!(files.iter().any(|(n, _)| n == "headers") && files.iter().any(|(n, _)| n == "terminal.bin") && files.iter().any(|(n, _)| n == "origin-key.bin"),
        "The chain update is incomplete");
    Ok(Courier { manifest, files })
}

/// Requester: verifies a courier file and, only if every check passes, makes it this phone's verified chain point and
/// saved coin data. `owner` must be this phone's own address.
pub fn import(args: &Value) -> Result<Value> {
    let owner = args["owner"].as_str().context("Missing wallet address")?;
    let address = noid_poseidon2b::primitives::Address::parse(owner).map_err(|_| anyhow::anyhow!("Invalid wallet address"))?;
    ensure!(address.to_bech32() == owner, "Noncanonical wallet address");
    let artifacts = args["artifacts"].as_str().context("Missing verification parameters")?;
    let directory = data_dir(args)?;
    let path = PathBuf::from(args["courier_path"].as_str().context("Missing chain update")?);
    let bytes = paramo1d::artifacts::read_bounded(&path, MAX_COURIER_BYTES as u64)?;
    let courier = parse(&bytes)?;
    let m = &courier.manifest;
    ensure!(m["owner"].as_str() == Some(owner), "That chain update is for a different wallet");
    let height = m["height"].as_u64().context("The chain update is damaged")?;
    let have = m["have_height"].as_u64().context("The chain update is damaged")?;
    let previous = paramo1d::courier_api::accepted_bundle(&directory)?;
    let tip = accepted_height(&directory)?;
    ensure!(height > tip, "This phone's chain is already as new as that update");
    ensure!(have + FINALITY <= tip, "That chain update doesn't continue this phone's saved chain");
    let file = |name: &str| courier.files.iter().find(|(n, _)| n == name).map(|(_, b)| b.as_slice());
    let headers = file("headers").context("The chain update is incomplete")?;
    ensure!(headers.len() as u64 == (height - have) * HEADER_BYTES, "The chain update's headers don't match its height");
    // Stage: this phone's own headers up to `have`, then the courier's. Verified as one chain below.
    let stage = directory.join(format!(".mesh-{}", std::process::id()));
    let _ = fs::remove_dir_all(&stage);
    fs::create_dir_all(&stage)?;
    let result = (|| -> Result<Value> {
        let mut own = File::open(previous.join("headers.bin"))?;
        ensure!(own.metadata()?.len() >= (have + 1) * HEADER_BYTES, "This phone's saved chain is shorter than expected");
        let mut out = File::create(stage.join("headers.bin"))?;
        let copied = std::io::copy(&mut std::io::Read::take(&mut own, (have + 1) * HEADER_BYTES), &mut out)?;
        ensure!(copied == (have + 1) * HEADER_BYTES, "This phone's saved chain changed");
        out.write_all(headers)?;
        out.sync_all()?;
        drop(out);
        let origin_key = file("origin-key.bin").context("The chain update is incomplete")?;
        let own_key = fs::read(previous.join("origin-key.bin")).unwrap_or_default();
        for name in FILES {
            if let Some(body) = file(name) { fs::write(stage.join(name), body)?; }
            else if (name == "origin.bin" || name == "current-origin.bin") && own_key == origin_key && previous.join(name).is_file() {
                fs::copy(previous.join(name), stage.join(name))?;
            }
        }
        ensure!(stage.join("origin.bin").is_file(), "The chain update is missing data this phone doesn't have. The other phone needs to go online.");
        let terminal = file("terminal.bin").context("The chain update is incomplete")?;
        let manifest = json!({"schema":1,"network":"mainnet","height":height,"headers":height+1,"header_bytes":(height+1)*HEADER_BYTES,
            "proof_bytes":terminal.len(),"transport":"mesh-courier"});
        fs::write(stage.join("bundle.json"), serde_json::to_vec_pretty(&manifest)?)?;
        let name = format!("candidate-mesh-{}-{}", std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH)?.as_millis(), height);
        let target = directory.join(&name);
        ensure!(!target.exists(), "A chain update is already being installed");
        fs::rename(&stage, &target)?;
        let verified = (|| -> Result<Value> {
            // Same verifier and checks as a download from mainnet peers.
            let state = paramo1d::verify_bundle_reusing(Path::new(artifacts), &target)
                .map_err(|e| anyhow::anyhow!("The chain update failed verification, so it was discarded: {e:#}"))?;
            ensure!(state.height() == height, "The chain update's height doesn't match its proof");
            let mut chain = File::open(target.join("headers.bin"))?;
            let tip_header = paramo1d::headers::read_header(&mut chain, height)?;
            ensure!(hex::encode(noid_chain::block_header::block_id(&tip_header)) == state.block_hash(), "The chain update's tip doesn't match its proof");
            // Coins: every proof checked against a header of this verified chain, from the current payment period.
            let proofs: Vec<crate::balance::Proof> = serde_json::from_value(m["proofs"].clone()).context("The chain update's coin proofs are damaged")?;
            ensure!(!proofs.is_empty() && proofs.len() <= 513, "The chain update has no coin proofs");
            let at = proofs[0].height;
            let epoch = noid_chain::consensus::tx_epoch_anchor_height_for_child(height + 1);
            ensure!(at <= height && at >= epoch, "The coin proofs aren't from the current payment period");
            let header = paramo1d::headers::read_header(&mut chain, at)?;
            let values = crate::balance::checked_values(&header, &proofs)?;
            for value in values.values() {
                ensure!(*value == noid_chain::fri_state::SlotValue::EMPTY || crate::balance::owner_of(*value) == address,
                    "The chain update lists another wallet's coin");
            }
            // Install: chain point first (one atomic rename), then the saved coin data that offline planning reads.
            let record = json!({"transport":"mesh-courier","bundle":name,"verified":state,"native_state":null,"native_state_pending":true});
            write_atomic(&directory.join("accepted.json"), &serde_json::to_vec_pretty(&record)?)?;
            write_atomic(&directory.join(format!("wallet-{owner}.json")), &serde_json::to_vec(&json!({"version":1,"owner":owner,"proofs":proofs}))?)?;
            crate::balance::save_peer_view(&directory, owner, &header, &values)?;
            let balance: u64 = values.values().filter(|v| **v != noid_chain::fri_state::SlotValue::EMPTY && noid_tx::native_assets::native_sequence(v.creation_id()).is_err())
                .map(|v| v.value.0 as u64).fold(0u64, |a, b| a.saturating_add(b));
            Ok(json!({"installed":true,"height":height,"balance_height":at,"balance_micronoid":balance.to_string(),"transport":"mesh-courier"}))
        })();
        match verified {
            Ok(value) => {
                if previous != target { let _ = fs::remove_dir_all(&previous); }
                Ok(value)
            }
            Err(error) => { let _ = fs::remove_dir_all(&target); Err(error) }
        }
    })();
    let _ = fs::remove_dir_all(&stage);
    result
}

/// Owner request id → nothing else is ever read from the courier file name.
pub fn check_request_id(id: &str) -> Result<()> {
    if id.len() == 32 && id.bytes().all(|b| b.is_ascii_hexdigit()) { Ok(()) } else { bail!("Invalid request") }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn container(manifest: Value, parts: &[&[u8]]) -> Vec<u8> {
        let m = serde_json::to_vec(&manifest).unwrap();
        let mut out = MAGIC.to_vec();
        out.extend_from_slice(&(m.len() as u32).to_be_bytes());
        out.extend_from_slice(&m);
        for p in parts { out.extend_from_slice(p); }
        out
    }
    fn entry(name: &str, body: &[u8]) -> Value { json!({"name":name,"bytes":body.len(),"sha256":sha(body)}) }
    fn good() -> (Value, Vec<Vec<u8>>) {
        let parts = vec![vec![1u8; 212], vec![2u8; 40], vec![3u8; 32]];
        (json!({"v":1,"type":"mesh_refresh","owner":"o1x","height":10,"have_height":9,"proofs":[],
            "files":[entry("headers",&parts[0]),entry("terminal.bin",&parts[1]),entry("origin-key.bin",&parts[2])]}), parts)
    }
    #[test] fn parses_a_well_formed_courier() {
        let (m, p) = good();
        let c = parse(&container(m, &[&p[0], &p[1], &p[2]])).unwrap();
        assert_eq!(c.files.len(), 3);
    }
    #[test] fn refuses_a_damaged_part() {
        let (m, mut p) = good();
        p[1][0] ^= 1;
        assert!(parse(&container(m, &[&p[0], &p[1], &p[2]])).is_err());
    }
    #[test] fn refuses_unexpected_names_and_paths() {
        let (mut m, p) = good();
        m["files"][1]["name"] = json!("../accepted.json");
        assert!(parse(&container(m, &[&p[0], &p[1], &p[2]])).is_err());
    }
    #[test] fn refuses_extra_bytes_missing_parts_and_wrong_magic() {
        let (m, p) = good();
        let mut extra = container(m.clone(), &[&p[0], &p[1], &p[2]]);
        extra.push(0);
        assert!(parse(&extra).is_err());
        let mut short = m.clone();
        short["files"] = json!([entry("headers",&p[0])]);
        assert!(parse(&container(short, &[&p[0]])).is_err());
        let mut wrong = container(m, &[&p[0], &p[1], &p[2]]);
        wrong[0] = b'X';
        assert!(parse(&wrong).is_err());
    }
    #[test] fn refuses_oversize() {
        let big = vec![0u8; MAX_COURIER_BYTES + 1];
        assert!(parse(&big).is_err());
    }
    #[test] fn import_refuses_without_a_verified_chain() {
        let dir = std::env::temp_dir().join(format!("mesh-test-{}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        let (m, p) = good();
        let file = dir.join("c.bin");
        fs::write(&file, container(m, &[&p[0], &p[1], &p[2]])).unwrap();
        let address = noid_poseidon2b::primitives::Address([7u8; 32]).to_bech32();
        let result = import(&json!({"owner":address,"artifacts":"/nonexistent","data_dir":dir,"courier_path":file}));
        assert!(result.is_err(), "a courier for another owner or with no saved chain is refused");
        assert!(fs::read_dir(&dir).unwrap().all(|e| !e.unwrap().file_name().to_string_lossy().starts_with("candidate-")), "nothing installed");
        let _ = fs::remove_dir_all(&dir);
    }
}
