//! Tokens received in a confirmed transaction: a byte-for-byte port of the shared engine's section
//! (website engine-src/src/lib.rs, SHA-256 fab41a40d5d31cfc3a50047655e22fe8c7d8c96e5f3d26bec7a9e370e041dbc4,
//! shared with the other wallets). Build 94/292, owner 13 Dec: "It must be verified … one of those methods should be
//! provable." Checked against the shared vector in the tests below (its cases unchanged; only the note in its "about"
//! line was shortened for publishing).
use noid_poseidon2b::primitives::Address;
use noid_tx::native_assets::{wire::NativeIntent, NativeOpening, AssetId};
use serde_json::{json, Value};

type R<T> = Result<T, String>;
fn s<'a>(v: &'a Value, k: &str) -> R<&'a str> { v[k].as_str().ok_or_else(|| format!("Missing {k}")) }
fn hash32(t: &str) -> R<[u8; 32]> { let mut b = [0u8; 32]; if t.len() != 64 { return Err("Invalid 32-byte identity".into()); } hex::decode_to_slice(t, &mut b).map_err(|_| "Invalid identity")?; Ok(b) }

// ---- Tokens received in a confirmed transaction (13 Dec 2026) ----
// A native output in a transaction is only the Poseidon2b root of its opening, so the amount is read from the openings
// this wallet holds: each one that hashes to an output root of that transaction, is a token balance of `asset_id` and is
// owned by `owner`. Pure: no network, no clock. The proof (receipt + those openings) re-checks anywhere.

fn hex_root(t: &str) -> R<[u8; 32]> { if t.len() != 64 || t.bytes().any(|c| !matches!(c, b'0'..=b'9' | b'a'..=b'f')) { return Err("Invalid output root".into()); } hash32(t) }
fn canonical_owner(t: &str) -> R<Address> { let a = Address::parse(t).map_err(|_| "Invalid owner address")?; if a.to_string() != t { return Err("Owner address is not canonical".into()); } Ok(a) }

fn received(owner_text: &str, asset_hex: &str, roots: &[String], openings: &[String]) -> R<Value> {
    let owner = canonical_owner(owner_text)?;
    let asset_b = hex_root(asset_hex).map_err(|_| "Invalid asset id")?; let asset = AssetId(asset_b);
    let mut seen_roots = std::collections::HashSet::new();
    let root_b: Vec<[u8; 32]> = roots.iter().map(|r| hex_root(r)).collect::<R<_>>()?;
    for r in &root_b { if !seen_roots.insert(*r) { return Err("An output root appears twice in the transaction list".into()); } }
    let mut by_root: std::collections::HashMap<[u8; 32], (u64, u64, String)> = std::collections::HashMap::new();
    let mut opened = std::collections::HashSet::new();
    for o in openings {
        let bytes = hex::decode(o).map_err(|_| "An opening does not decode")?;
        let op = NativeOpening::from_bytes(&bytes).map_err(|_| "An opening does not decode")?;
        let root = op.root().0;
        if !opened.insert(root) { return Err("Two openings give the same root".into()); }
        let NativeOpening::TokenBalance(b) = op else { continue };
        if b.asset != asset || b.owner != owner || !seen_roots.contains(&root) { continue; }
        by_root.insert(root, (b.units, b.unlock_height, hex::encode(op.to_bytes().map_err(|e| e.to_string())?)));
    }
    let (mut total, mut outs, mut proof_openings) = (0u128, Vec::new(), Vec::new());
    for r in &root_b { if let Some((units, unlock, hexo)) = by_root.get(r) {
        total = total.checked_add(*units as u128).ok_or("Overflow")?;
        outs.push(json!({ "root": hex::encode(r), "units": units.to_string(), "unlock_height": unlock }));
        proof_openings.push(hexo.clone()); } }
    Ok(json!({ "units": total.to_string(), "outputs": outs,
        "proof": { "v": 1, "asset_id": asset_hex, "owner": owner_text, "openings": proof_openings, "tx_output_roots": roots } }))
}
fn strings(v: &Value, k: &str, max: usize) -> R<Vec<String>> {
    let a = v[k].as_array().ok_or_else(|| format!("Missing {k}"))?; if a.len() > max { return Err(format!("Too many {k}")); }
    a.iter().map(|x| x.as_str().map(str::to_owned).or_else(|| x["opening_hex"].as_str().map(str::to_owned)).ok_or_else(|| format!("Invalid {k}"))).collect()
}
fn trade_received(v: &Value) -> R<Value> {
    received(s(v, "owner")?, s(v, "asset_id")?, &strings(v, "tx_output_roots", 4096)?, &strings(v, "openings", 4096)?)
}

#[derive(serde::Serialize, serde::Deserialize)]
struct RSummary { logical_txid: [u8; 32], inputs: Vec<(u32, Address)>, outputs: Vec<(u32, u64, Address)>, fee_micronoid: u64, confirmed_height: u64, confirmed_unix: u64 }
#[derive(serde::Serialize, serde::Deserialize)]
struct RReceipt { construction_marker: u8, paged_spend: Vec<u8>, tx_index: u16, tx_count: u16, merkle_path: [[u8; 32]; 8], claimed_root: [u8; 32], claimed_height: u64, summary: RSummary }

fn path_ok(leaf: [u8; 32], path: &[[u8; 32]; 8], index: usize, count: usize, root: [u8; 32]) -> bool {
    use noid_poseidon2b::native::{compress, compress_with_tag, domain::TAG_TXROOT};
    if !(1..=256).contains(&count) || index >= count { return false; }
    let mut cur = leaf;
    for (level, sib) in path.iter().enumerate() { cur = if (index >> level) & 1 == 1 { compress(sib, &cur) } else { compress(&cur, sib) }; }
    let mut c = [0u8; 32]; c[..16].copy_from_slice(&(count as u128).to_le_bytes());
    compress_with_tag(TAG_TXROOT, &cur, &c) == root
}

/// Parse a receipt and re-derive its transaction from the bytes it carries: the transaction id, its place in the block's
/// transaction tree, and every live output. Its summary must match exactly. Whether that block is on the chain is the
/// verifier's own check against its node (receipt_checked_against_chain: false).
fn receipt_outputs(receipt_hex: &str) -> R<(String, u64, Vec<String>, Value)> {
    let (txid, height, outs, _, spent) = receipt_parts(receipt_hex)?;
    Ok((txid, height, outs.iter().map(|o| hex::encode(o.2 .0)).collect(), spent))
}
type Parts = (String, u64, Vec<(u32, u64, Address)>, Vec<(u32, Address)>, Value);
fn receipt_parts(receipt_hex: &str) -> R<Parts> {
    let bytes = hex::decode(receipt_hex).map_err(|_| "Invalid receipt")?;
    let r: RReceipt = bincode::deserialize(&bytes).map_err(|_| "Invalid receipt")?;
    if bincode::serialize(&r).map_err(|_| "Invalid receipt")? != bytes || r.construction_marker != 2 { return Err("Invalid receipt".into()); }
    let (pages, txid, fee) = if r.paged_spend.starts_with(b"NAR1") {
        let b = &r.paged_spend[4..]; if b.len() < 424 { return Err("Invalid receipt".into()); }
        let header = parano1d_authorization::native::header::BlockHeader::from_bytes(&b[..212]).map_err(|_| "Invalid receipt header")?;
        if header.height != r.claimed_height || header.tx_root != r.claimed_root || header.timestamp != r.summary.confirmed_unix { return Err("The receipt's block header differs from its claim".into()); }
        let intent = NativeIntent::from_bytes(&b[424..]).map_err(|e| e.to_string())?;
        let facts = intent.validate_structure().map_err(|e| e.to_string())?;
        (intent.pages, facts.logical_txid.0, facts.fee)
    } else {
        let intent = noid_tx::PagedSpendIntent::from_bytes(&r.paged_spend).map_err(|e| e.to_string())?;
        let facts = noid_tx::validate_paged_spend(&intent.pages).map_err(|e| e.to_string())?;
        (intent.pages, facts.logical_txid.0, facts.fee)
    };
    if fee != r.summary.fee_micronoid || r.summary.confirmed_height != r.claimed_height { return Err("The receipt's summary differs from its transaction".into()); }
    let ins: Vec<(u32, Address)> = pages.iter().flat_map(|p| p.body.live_inputs().map(|(_, i)| (i.slot_index, p.body.input_owner))).collect();
    if ins != r.summary.inputs { return Err("The receipt's inputs differ from its transaction".into()); }
    if txid != r.summary.logical_txid { return Err("The receipt's transaction id differs from its bytes".into()); }
    if !path_ok(txid, &r.merkle_path, r.tx_index as usize, r.tx_count as usize, r.claimed_root) { return Err("The receipt's inclusion path does not reach its block".into()); }
    let outs: Vec<(u32, u64, Address)> = pages.iter().flat_map(|p| p.body.live_outputs().map(|(_, o)| (o.slot_index, o.amount, o.owner))).collect();
    if outs != r.summary.outputs { return Err("The receipt's outputs differ from its transaction".into()); }
    // The inputs it spends (slot and creation id): a trade execution spends the exact funding inputs of each order it fills.
    let spent: Vec<Value> = pages.iter().flat_map(|p| p.body.live_inputs().map(|(_, i)| json!({ "slot_index": i.slot_index, "creation_id": i.creation_id.to_string() }))).collect();
    Ok((hex::encode(txid), r.claimed_height, outs, ins, json!(spent)))
}
/// iOS only, build 101/298 (owner 14 Dec: "same with receive"): who paid, read from the receipt's own bytes. Each
/// spent input names its owner's address; the distinct ones are returned, in order. Whether the receipt is on the chain
/// is the caller's check against its own node.
fn receipt_senders(v: &Value) -> R<Value> {
    let (txid, height, _, ins, _) = receipt_parts(s(v, "receipt_hex")?)?;
    let mut senders: Vec<String> = Vec::new();
    for (_, owner) in ins { let text = owner.to_string(); if !senders.contains(&text) { senders.push(text); } }
    Ok(json!({ "txid": txid, "height": height, "senders": senders, "receipt_checked_against_chain": false }))
}
/// iOS only, build 101/298 (owner 14 Dec: "I don't want about, I want exact"): the NOID a transaction paid `owner`,
/// re-derived from the receipt's own bytes. NOID outputs carry their amount and owner in the clear (a native output's
/// owner is only its opening's root, so it can never match an address). Refused when the same transaction also spends
/// a NOID coin of `owner`, because its outputs could then hold change as well as a payment, and the answer would not be exact.
fn receipt_paid_to(v: &Value) -> R<Value> {
    let owner = canonical_owner(s(v, "owner")?)?;
    let (txid, height, outs, ins, spent) = receipt_parts(s(v, "receipt_hex")?)?;
    if ins.iter().any(|i| i.1 == owner) { return Err("This transaction also spends this wallet's coins".into()); }
    let mut total: u128 = 0; let mut paid = Vec::new();
    for o in outs.iter().filter(|o| o.2 == owner) {
        total = total.checked_add(o.1 as u128).ok_or("Overflow")?;
        paid.push(json!({ "slot_index": o.0, "micronoid": o.1.to_string() }));
    }
    if total > u64::MAX as u128 { return Err("Overflow".into()); }
    Ok(json!({ "txid": txid, "height": height, "micronoid": total.to_string(), "outputs": paid, "tx_inputs": spent, "receipt_checked_against_chain": false }))
}
fn trade_received_check(v: &Value) -> R<Value> {
    let p = &v["proof"]; if p["v"].as_u64() != Some(1) { return Err("Unknown proof version".into()); }
    let (txid, height, roots, _) = receipt_outputs(s(v, "receipt_hex")?)?;
    let proof_roots = strings(p, "tx_output_roots", 4096)?;
    if proof_roots != roots { return Err("The proof is for another transaction".into()); }
    let openings = strings(p, "openings", 4096)?;
    let mut r = received(s(p, "owner")?, s(p, "asset_id")?, &roots, &openings)?;
    if r["outputs"].as_array().map_or(0, |a| a.len()) != openings.len() || openings.is_empty() { return Err("An opening in the proof is not an output of this transaction".into()); }
    r["txid"] = json!(txid); r["height"] = json!(height); r["receipt_checked_against_chain"] = json!(false);
    if let Some(o) = r.as_object_mut() { o.remove("proof"); }
    Ok(r)
}

/// The engine's entry points, by op name. None when the op isn't one of these.
pub(crate) fn run(v: &Value) -> Option<R<Value>> {
    Some(match v["op"].as_str()? {
        "trade_received" => trade_received(v),
        "trade_received_check" => trade_received_check(v),
        "receipt_outputs" => receipt_outputs(match s(v, "receipt_hex") { Ok(h) => h, Err(e) => return Some(Err(e)) })
            .map(|(txid, height, roots, inputs)| json!({ "txid": txid, "height": height, "tx_output_roots": roots, "tx_inputs": inputs, "receipt_checked_against_chain": false })),
        "trade_funding" => trade_funding(v),
        "receipt_paid_to" => receipt_paid_to(v),
        "receipt_senders" => receipt_senders(v),
        "token_openings" => token_openings(v),
        _ => return None,
    })
}

/// iOS only: the canonical opening of each token holding, rebuilt from the verified holdings fields (asset, owner, units,
/// unlock height), with its root. `trade_received` recomputes every root itself, so a wrong field can only fail to match.
fn token_openings(v: &Value) -> R<Value> {
    let items = v["items"].as_array().ok_or("Missing items")?;
    if items.len() > 4096 { return Err("Too many items".into()); }
    let mut out = Vec::new();
    for item in items {
        let asset = AssetId(hex_root(s(item, "asset_id")?).map_err(|_| "Invalid asset id")?);
        let owner = canonical_owner(s(item, "owner")?)?;
        let units: u64 = s(item, "units")?.parse().map_err(|_| "Invalid units")?;
        let unlock_height: u64 = item["unlock_height"].as_str().unwrap_or("0").parse().map_err(|_| "Invalid unlock height")?;
        let opening = NativeOpening::TokenBalance(noid_tx::native_assets::TokenBalance { asset, owner, units, unlock_height });
        out.push(json!({ "opening_hex": hex::encode(opening.to_bytes().map_err(|e| e.to_string())?), "root": hex::encode(opening.root().0) }));
    }
    Ok(json!({ "openings": out }))
}

/// iOS only (not part of the shared engine): the funding inputs an order commits to, read from the plan's own
/// unsigned intent before signing. A trade execution spends exactly these (website, 13 Dec 18:20), so a receipt whose
/// `tx_inputs` contain every one of them is this order's execution.
fn trade_funding(v: &Value) -> R<Value> {
    use noid_tx::native_assets::trade::TradeIntent;
    let bytes = hex::decode(s(v, "intent_hex")?).map_err(|_| "Invalid intent")?;
    let intent = TradeIntent::from_bytes(&bytes).map_err(|_| "Not a trade intent")?;
    let funding: Vec<Value> = intent.funding.iter()
        .map(|c| json!({ "slot_index": c.input.slot_index, "creation_id": c.input.creation_id.to_string() })).collect();
    if funding.is_empty() { return Err("A trade intent with no funding".into()); }
    let id = intent.authorization_id().map_err(|_| "Invalid trade intent")?;
    Ok(json!({ "funding": funding, "authorization_id": hex::encode(id.0), "valid_from": intent.policy.valid_from, "valid_until": intent.policy.valid_until }))
}

#[cfg(test)]
mod tests {
    /// Every case of the shared vector: the same request gives exactly the same answer (or the same refusal).
    #[test] fn the_shared_vector_matches() {
        let raw = include_str!("testdata/trade-received-1213.json");
        let doc: serde_json::Value = serde_json::from_str(raw).unwrap();
        let cases = doc["cases"].as_array().expect("cases");
        assert!(cases.len() >= 16, "vector has {} cases", cases.len());
        for case in cases {
            let name = case["name"].as_str().unwrap_or("?");
            let got = match super::run(&case["input"]).expect(name) { Ok(mut v) => { v["ok"] = serde_json::json!(true); v } Err(e) => serde_json::json!({"ok": false, "error": e}) };
            assert_eq!(got, case["output"], "case {name}");
        }
    }
    /// An opening rebuilt from fields hashes to the same root the vector's opening has.
    #[test] fn a_rebuilt_opening_matches_the_vector() {
        let doc: serde_json::Value = serde_json::from_str(include_str!("testdata/trade-received-1213.json")).unwrap();
        let case = &doc["cases"][0];
        let expected_root = case["output"]["outputs"][0]["root"].as_str().unwrap();
        let opening_hex = case["output"]["proof"]["openings"][0].as_str().unwrap();
        let op = noid_tx::native_assets::NativeOpening::from_bytes(&hex::decode(opening_hex).unwrap()).unwrap();
        let noid_tx::native_assets::NativeOpening::TokenBalance(b) = op else { panic!("not a token") };
        let got = super::run(&serde_json::json!({"op":"token_openings","items":[{"asset_id":hex::encode(b.asset.0),"owner":b.owner.to_string(),"units":b.units.to_string(),"unlock_height":b.unlock_height.to_string()}]})).unwrap().unwrap();
        assert_eq!(got["openings"][0]["root"], expected_root);
        assert_eq!(got["openings"][0]["opening_hex"], opening_hex);
    }
    #[test] fn receipt_paid_to_refuses_bad_input() {
        assert!(super::run(&serde_json::json!({"op":"receipt_paid_to","receipt_hex":"00","owner":"x"})).unwrap().is_err());
        assert!(super::run(&serde_json::json!({"op":"receipt_paid_to","owner":"x"})).unwrap().is_err());
        assert!(super::run(&serde_json::json!({"op":"receipt_senders","receipt_hex":"00"})).unwrap().is_err());
    }
    #[test] fn trade_funding_refuses_what_is_not_a_trade_intent() {
        assert!(super::run(&serde_json::json!({"op":"trade_funding","intent_hex":"00ff"})).unwrap().is_err());
        assert!(super::run(&serde_json::json!({"op":"trade_funding","intent_hex":"zz"})).unwrap().is_err());
    }
}
